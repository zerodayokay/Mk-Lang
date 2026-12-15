// Why: provide pure-Mk macOS Seatbelt (SBPL) sandbox policy construction and
// irreversible kernel containment via libSystem's sandbox_init on macOS while
// remaining cross-target compilable and testable on Windows and Linux.
//
// What: SeatbeltProfile, NewSeatbeltProfile, SetAllowProc, AllowReadPath,
// AllowWritePath, SetNetConnectAnyPort, AllowNetConnectPort, AllowNetBindPort,
// RenderSbpl, and ApplySeatbelt.
//
// How: validates all paths and ports upfront, emits a self-contained (version 1)
// deny-default SBPL profile with canonical /private aliases for macOS /tmp, /var,
// and /etc symlinks, and installs it via plat.MacosSandboxInit on Os.Macos.

import plat

const SeatbeltMaxPathBytes: int = 4096
const SeatbeltMaxRules: int = 256
const SeatbeltAsciiControlMax: u8 = 0x1F
const SeatbeltAsciiDel: u8 = 0x7F
const SeatbeltByteSlash: u8 = b'/'
const SeatbeltByteBackslash: u8 = b'\\'
const SeatbeltByteQuote: u8 = b'"'

/// SeatbeltProfile collects filesystem, process, and network allowlists for a
/// macOS deny-default SBPL sandbox profile.
export view struct SeatbeltProfile {
    allow_proc: bool
    read_paths: List[str]
    write_paths: List[str]
    net_connect_ports: List[u16]
    net_connect_any_port: bool
    net_bind_ports: List[u16]
}

/// NewSeatbeltProfile creates an empty deny-default Seatbelt profile in arena a.
export NewSeatbeltProfile(a: &Arena): SeatbeltProfile from a {
    return SeatbeltProfile(
        allow_proc: false,
        read_paths: List[str].New(a),
        write_paths: List[str].New(a),
        net_connect_ports: List[u16].New(a),
        net_connect_any_port: false,
        net_bind_ports: List[u16].New(a),
    )
}

/// SetAllowProc controls whether the sandboxed process may fork or exec children.
export SeatbeltProfile.SetAllowProc(mut self, allow: bool) {
    self.allow_proc = allow
}

/// SetNetConnectAnyPort allows outbound TCP/UDP connections on any remote port.
export SeatbeltProfile.SetNetConnectAnyPort(mut self, allow: bool) {
    self.net_connect_any_port = allow
}

ValidateSeatbeltPath(path: str): Error!void {
    bs := path.AsBytes()
    if bs.Len() == 0 {
        fail InvalidRule(reason: "seatbelt path must not be empty")
    }
    if bs.Len() > SeatbeltMaxPathBytes {
        fail InvalidRule(reason: "seatbelt path exceeds maximum length")
    }
    if bs[0] != SeatbeltByteSlash {
        fail InvalidRule(reason: "seatbelt path must be absolute")
    }
    for b in bs {
        if b == 0 || b <= SeatbeltAsciiControlMax || b == SeatbeltAsciiDel {
            fail InvalidRule(reason: "seatbelt path contains control or NUL byte")
        }
    }
}

PushSeatbeltPath(dst: mut List[str], a: &Arena into dst, path: str): Error!void {
    try ValidateSeatbeltPath(path)
    if dst.Len() >= SeatbeltMaxRules {
        fail InvalidRule(reason: "seatbelt path rule limit exceeded")
    }
    for existing in dst.Items() {
        if existing == path {
            return
        }
    }
    copied := try a.Dup(path)
    try dst.Push(copied)
}

/// AllowReadPath grants file-read-data beneath an absolute directory or file path.
export SeatbeltProfile.AllowReadPath(mut self, a: &Arena into self, path: str): Error!void {
    try PushSeatbeltPath(mut self.read_paths, a, path)
}

/// AllowWritePath grants file-write* beneath an absolute directory or file path
/// without granting file-read-data.
export SeatbeltProfile.AllowWritePath(mut self, a: &Arena into self, path: str): Error!void {
    try PushSeatbeltPath(mut self.write_paths, a, path)
}

PushSeatbeltPort(dst: mut List[u16], port: u16): Error!void {
    if port == 0 {
        fail InvalidRule(reason: "seatbelt network port must be > 0")
    }
    if dst.Len() >= SeatbeltMaxRules {
        fail InvalidRule(reason: "seatbelt network rule limit exceeded")
    }
    for existing in dst.Items() {
        if existing == port {
            return
        }
    }
    try dst.Push(port)
}

/// AllowNetConnectPort grants outbound TCP connections to remote port.
export SeatbeltProfile.AllowNetConnectPort(mut self, port: u16): Error!void {
    try PushSeatbeltPort(mut self.net_connect_ports, port)
}

/// AllowNetBindPort grants local TCP bind and inbound accept on port.
export SeatbeltProfile.AllowNetBindPort(mut self, port: u16): Error!void {
    try PushSeatbeltPort(mut self.net_bind_ports, port)
}

AppendSbplStr(out: mut List[u8], s: str): OutOfMemory!void {
    try out.Extend(s.AsBytes())
}

AppendSbplEscaped(out: mut List[u8], s: str): OutOfMemory!void {
    for b in s.AsBytes() {
        if b == SeatbeltByteBackslash || b == SeatbeltByteQuote {
            try out.Push(SeatbeltByteBackslash)
        }
        try out.Push(b)
    }
}

NeedsMacosPrivateAlias(path: str): bool {
    return path == "/tmp" || path.StartsWith("/tmp/") ||
        path == "/var" || path.StartsWith("/var/") ||
        path == "/etc" || path.StartsWith("/etc/")
}

AppendSubpathClause(out: mut List[u8], op: str, path: str): OutOfMemory!void {
    try AppendSbplStr(out, "(allow ")
    try AppendSbplStr(out, op)
    try AppendSbplStr(out, " (subpath \"")
    try AppendSbplEscaped(out, path)
    try AppendSbplStr(out, "\"))\n")
    if NeedsMacosPrivateAlias(path) {
        try AppendSbplStr(out, "(allow ")
        try AppendSbplStr(out, op)
        try AppendSbplStr(out, " (subpath \"/private")
        try AppendSbplEscaped(out, path)
        try AppendSbplStr(out, "\"))\n")
    }
}

AppendPortClause(out: mut List[u8], a: &Arena, op: str, dir: str, port: u16): OutOfMemory!void {
    line := try a.Fmt("(allow {o} ({d} tcp \"*:{p}\"))\n", (o: op, d: dir, p: port))
    try AppendSbplStr(out, line)
}

/// RenderSbpl renders a self-contained macOS Seatbelt SBPL (version 1) policy string.
export SeatbeltProfile.RenderSbpl(&self, a: &Arena): Error!str from a {
    var out := List[u8].New(a)
    try AppendSbplStr(mut out, "(version 1)\n")
    try AppendSbplStr(mut out, "(deny default)\n")
    try AppendSbplStr(mut out, "(allow process-info* (target self))\n")
    try AppendSbplStr(mut out, "(allow sysctl-read)\n")
    try AppendSbplStr(mut out, "(allow signal (target self))\n")
    try AppendSbplStr(mut out, "(allow file-read-metadata)\n")
    try AppendSbplStr(mut out, "(allow file-read-data (literal \"/dev/null\") (literal \"/dev/random\") (literal \"/dev/urandom\"))\n")
    try AppendSbplStr(mut out, "(allow file-write-data (literal \"/dev/null\"))\n")

    for p in self.read_paths.Items() {
        try AppendSubpathClause(mut out, "file-read-data", p)
    }
    for p in self.write_paths.Items() {
        try AppendSubpathClause(mut out, "file-write*", p)
    }

    if self.allow_proc {
        try AppendSbplStr(mut out, "(allow process-fork)\n")
        try AppendSbplStr(mut out, "(allow process-exec*)\n")
        try AppendSbplStr(mut out, "(allow file-read-data (subpath \"/usr/lib\") (subpath \"/System/Library\") (subpath \"/bin\") (subpath \"/usr/bin\"))\n")
    } else {
        try AppendSbplStr(mut out, "(deny process-fork)\n")
        try AppendSbplStr(mut out, "(deny process-exec*)\n")
    }

    if self.net_connect_any_port {
        try AppendSbplStr(mut out, "(allow network-outbound (remote tcp \"*:*\"))\n")
        try AppendSbplStr(mut out, "(allow network-outbound (remote udp \"*:*\"))\n")
    } else {
        for port in self.net_connect_ports.Items() {
            try AppendPortClause(mut out, a, "network-outbound", "remote", port)
        }
    }
    for port in self.net_bind_ports.Items() {
        try AppendPortClause(mut out, a, "network-bind", "local", port)
        try AppendPortClause(mut out, a, "network-inbound", "local", port)
    }

    done := out.Done()
    s := str.From(done[..]) else {
        fail InvalidRule(reason: "rendered SBPL policy is not valid UTF-8")
    }
    return s
}

/// ApplySeatbelt irreversibly confines the current macOS process under profile
/// via libSystem's sandbox_init. Fails with UnsupportedTarget on non-macOS hosts.
export ApplySeatbelt(a: &Arena, io: Io, profile: &SeatbeltProfile): Error!void {
    if Target.os != Os.Macos {
        fail UnsupportedTarget
    }
    sbpl := try profile.RenderSbpl(a)
    res := plat.MacosSandboxInit(a, io, sbpl)
    if res.code != 0 {
        fail OsFailed(code: res.code, op: "sandbox_init")
    }
}
