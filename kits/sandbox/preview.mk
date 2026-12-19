// Why: a caller needs to see which requests the platform can represent
// before it grants a path, opens a handle or changes process state.
//
// What: Landlock, Windows job and Seatbelt previews for a given Platform.
//
// How: share the serializers and ABI projection with the native calls.
// The caller supplies the ABI. These functions have no Io or OS effects.

/// Effective rights and counts after projecting onto the Kit's supported
/// Landlock rights for one ABI. Dropped bits include both handled rights
/// and requests within path and port rules. Counts include partial rules.
export struct LandlockPreview {
    export handled_fs: u64
    export handled_net: u64
    export dropped_fs: u64
    export dropped_net: u64
    export paths: int
    export ports: int
    export skipped_paths: int
    export skipped_ports: int
}

/// Reject an empty projection, lost rights or a skipped rule. O(1).
/// This says nothing about whether paths exist or the OS will accept them.
export LandlockPreview.RequireExact(self): InvalidRule!void {
    if self.handled_fs == 0 && self.handled_net == 0 {
        fail InvalidRule(reason: "no supported Landlock rights")
    }
    if self.dropped_fs != 0 || self.dropped_net != 0 || self.skipped_paths != 0 || self.skipped_ports != 0 {
        fail InvalidRule(reason: "the requested Landlock policy would lose rights or rules")
    }
}

CheckLandlockPath(path: str): InvalidRule!void {
    if path.Len() == 0 { fail InvalidRule(reason: "landlock path must not be empty") }
    if path.Has("\0") { fail InvalidRule(reason: "landlock path contains NUL") }
}

CheckLandlockPort(port: u64): InvalidRule!void {
    if port > 65535 { fail InvalidRule(reason: "landlock TCP port must be 0..65535") }
}

/// Project rules for a Linux target and a positive ABI version. A newer
/// kernel does not make extra rights known to this Kit. O(rules + path
/// bytes), no allocation. Recheck after editing the rules or changing ABI.
export Platform.PreviewLandlock(
    self, ruleset: &LandlockRuleset, abi: int,
): UnsupportedTarget|InvalidRule!LandlockPreview {
    try self.Require(Facility.Landlock)
    if abi < 1 { fail InvalidRule(reason: "Landlock ABI must be positive") }
    fs := ClampFsAccessForAbi(ruleset.handled_fs, abi)
    net := ClampNetAccessForAbi(ruleset.handled_net, abi)
    var p := LandlockPreview(
        handled_fs: fs,
        handled_net: net,
        dropped_fs: ruleset.handled_fs ^ fs,
        dropped_net: ruleset.handled_net ^ net,
        ..zero
    )
    for rule in ruleset.path_rules.Items() {
        try CheckLandlockPath(rule.path)
        effective := rule.access_fs & fs
        p.dropped_fs |= rule.access_fs ^ effective
        if effective == 0 { p.skipped_paths += 1 } else { p.paths += 1 }
    }
    for rule in ruleset.net_rules.Items() {
        try CheckLandlockPort(rule.port)
        effective := rule.access_net & net
        p.dropped_net |= rule.access_net ^ effective
        if effective == 0 { p.skipped_ports += 1 } else { p.ports += 1 }
    }
    return p
}

/// Windows configures CPU and UI separately from the extended limits.
/// Only the extended limit bytes borrow storage from the preview arena.
export struct JobPreview {
    export extended: []u8
    export ui_flags: u32
    export cpu_rate_percent_x100: u32
}

/// Validate a Windows job name and CPU rate. Return the same settings
/// CreateJob passes to Windows. O(name bytes), 144 bytes in a, no handle.
/// An empty name selects a private job. Nonpositive time caps are off.
export Platform.PreviewJob(self, a: &Arena, name: str, lim: WinJobLimits): Error!JobPreview from a {
    try self.Require(Facility.Job)
    if name.Has("\0") { fail InvalidRule(reason: "job name contains NUL") }
    if lim.cpu_rate_percent_x100 > 10000 {
        fail InvalidRule(reason: "cpu_rate_percent_x100 must be 0..10000")
    }
    return JobPreview(
        extended: try SerializeJobExtLimits(a, lim),
        ui_flags: lim.ui_restrict_flags,
        cpu_rate_percent_x100: lim.cpu_rate_percent_x100,
    )
}

/// Render the profile for macOS. Uses the same arena storage and time
/// as RenderSbpl. The returned text lives until a resets or is freed.
export Platform.PreviewSeatbelt(self, a: &Arena, profile: &SeatbeltProfile): Error!str from a {
    try self.Require(Facility.Seatbelt)
    return try profile.RenderSbpl(a)
}
