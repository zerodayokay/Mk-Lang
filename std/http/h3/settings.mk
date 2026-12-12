// Why: HTTP/3 endpoints advertise connection parameters in a single initial
// SETTINGS frame (RFC 9114 7.2.4), and malformed, duplicate or HTTP/2-reserved
// identifiers must fail with the exact RFC 9114 connection error code.
//
// What: setting identifier constants (0x01, 0x06, 0x07), IsReservedH2Setting,
// Settings, InitialSettings, Settings.Apply, and EncodeSettings.
//
// How: Settings.Apply walks (id, value) varint pairs into a copy first so an
// error leaves self unchanged, rejects truncated pairs (H3FrameError), HTTP/2
// settings 0x02-0x05 and duplicate identifiers (H3SettingsError), and ignores
// unknown or GREASE identifiers using a bounded-depth binary trie when more than 32
// unknown identifiers appear.

/// RFC 9204 5: maximum QPACK dynamic table capacity (default 0).
export const SettingQpackMaxTableCapacity: u64 = 0x01

/// RFC 9114 7.2.4.1: maximum decoded HTTP field section size (default unlimited).
export const SettingMaxFieldSectionSize: u64 = 0x06

/// RFC 9204 5: maximum number of QPACK blocked streams (default 0).
export const SettingQpackBlockedStreams: u64 = 0x07

/// Reports whether id is one of the HTTP/2-only settings reserved in HTTP/3
/// (RFC 9114 7.2.4.1, Table 3: 0x02, 0x03, 0x04, 0x05). O(1); allocates
/// nothing.
export IsReservedH2Setting(id: u64): bool {
    return id == 0x02 || id == 0x03 || id == 0x04 || id == 0x05
}

/// HTTP/3 connection settings (RFC 9114 7.2.4.1, RFC 9204 5).
export struct Settings {
    /// SETTINGS_QPACK_MAX_TABLE_CAPACITY (0x01), default 0.
    export qpack_max_table_capacity: u64
    /// SETTINGS_MAX_FIELD_SECTION_SIZE (0x06), default none (unlimited).
    export max_field_section_size: ?u64
    /// SETTINGS_QPACK_BLOCKED_STREAMS (0x07), default 0.
    export qpack_blocked_streams: u64
}

/// Default HTTP/3 settings before the peer's SETTINGS frame arrives (RFC
/// 9114 7.2.4.2).
export const InitialSettings: Settings = Settings(
    qpack_max_table_capacity: 0,
    max_field_section_size: none,
    qpack_blocked_streams: 0,
)

// One unknown identifier per node. The root is index zero. A missing
// child is also zero because every child is appended after its parent.
// At depth d all identifiers in a subtree share their low d bits, so
// two different 62-bit identifiers must diverge by depth 62. No hashing,
// load-factor scans or per-node allocations are needed.
struct SettingNode {
    id: u64
    child: [2]int
}

InsertSetting(a: &Alloc, nodes: mut HeapList[SettingNode], id: u64): Violation|OutOfMemory!void {
    var slot := 0
    var rest := id
    if nodes.Len() == 0 {
        try nodes.Push(a, SettingNode(id: id, child: [0; 2]))
        return
    }
    for {
        node := nodes[slot]
        if node.id == id {
            fail Violation(code: H3SettingsError, stream: -1)
        }
        branch := Cast[int](rest & 1)
        next := node.child[branch]
        if next == 0 {
            fresh := nodes.Len()
            try nodes.Push(a, SettingNode(id: id, child: [0; 2]))
            nodes.ItemsMut()[slot].child[branch] = fresh
            return
        }
        slot = next
        rest = rest >> 1
    }
}

// Keep the common small case entirely on the stack. The first spill
// reserves room for all 32 saved identifiers and the new identifier.
TrackUnknown(a: &Alloc, small: mut [32]u64, n: mut int, nodes: mut HeapList[SettingNode], id: u64): Violation|OutOfMemory!void {
    if nodes.Len() == 0 {
        for i in 0..(*n) {
            if small[i] == id {
                fail Violation(code: H3SettingsError, stream: -1)
            }
        }
        if *n < small.Len() {
            small[*n] = id
            *n += 1
            return
        }
        try nodes.Reserve(a, 2 * small.Len())
        for i in 0..(*n) {
            try InsertSetting(a, nodes, small[i])
        }
    }
    try InsertSetting(a, nodes, id)
}

/// Decodes a SETTINGS frame payload (zero or more varint (id, value) pairs)
/// and updates self atomically on success (RFC 9114 7.2.4). Errors:
/// Violation(H3FrameError, -1) on a truncated pair; Violation(H3SettingsError,
/// -1) on reserved HTTP/2 settings 0x02-0x05 or duplicate setting identifiers;
/// OutOfMemory if tracking > 32 unknown identifiers cannot grow. O(pairs);
/// allocates nothing for <= 32 unknown identifiers.
export Settings.Apply(mut self, a: &Alloc, payload: []u8): Violation|OutOfMemory!void {
    var next := *self
    var seen_qcap := false
    var seen_max_fs := false
    var seen_blocked := false
    var seen_small: [32]u64 = [0; 32]
    var small_n := 0
    var nodes := HeapList[SettingNode].New(a)
    defer nodes.Free(a)

    var at := 0
    n := payload.Len()
    for at < n {
        ri := ReadVarint(payload, at) else {
            fail Violation(code: H3FrameError, stream: -1)
        }
        at += ri.n
        rv := ReadVarint(payload, at) else {
            fail Violation(code: H3FrameError, stream: -1)
        }
        at += rv.n
        id := ri.v
        val := rv.v
        if IsReservedH2Setting(id) {
            fail Violation(code: H3SettingsError, stream: -1)
        }
        if id == SettingQpackMaxTableCapacity {
            if seen_qcap {
                fail Violation(code: H3SettingsError, stream: -1)
            }
            seen_qcap = true
            next.qpack_max_table_capacity = val
        } else if id == SettingMaxFieldSectionSize {
            if seen_max_fs {
                fail Violation(code: H3SettingsError, stream: -1)
            }
            seen_max_fs = true
            next.max_field_section_size = some(val)
        } else if id == SettingQpackBlockedStreams {
            if seen_blocked {
                fail Violation(code: H3SettingsError, stream: -1)
            }
            seen_blocked = true
            next.qpack_blocked_streams = val
        } else {
            try TrackUnknown(a, mut seen_small, mut small_n, mut nodes, id)
        }
    }
    *self = next
}

// WriteSettingPair writes one (id, val) varint pair into out.
WriteSettingPair(out: mut []u8, id: u64, val: u64): int {
    n1 := WriteVarint(out, id)
    if n1 == 0 {
        return 0
    }
    n2 := WriteVarint(mut out[n1..], val)
    if n2 == 0 {
        return 0
    }
    return n1 + n2
}

/// Encodes a SETTINGS frame into out and returns the byte count written, or 0
/// if out is too short or any value exceeds MaxVarint (RFC 9114 7.2.4). Each
/// setting identifier appears at most once; include_grease adds a reserved
/// 0x21 setting (RFC 9114 7.2.4.1). O(1); allocates nothing.
export EncodeSettings(out: mut []u8, max_field_section_size: ?u64, qpack_cap: u64, qpack_blocked: u64, include_grease: bool): int {
    var payload: [64]u8 = [0; 64]
    var plen := 0
    if qpack_cap > 0 {
        n := WriteSettingPair(mut payload[plen..], SettingQpackMaxTableCapacity, qpack_cap)
        if n == 0 {
            return 0
        }
        plen += n
    }
    if mfs := max_field_section_size {
        n := WriteSettingPair(mut payload[plen..], SettingMaxFieldSectionSize, mfs)
        if n == 0 {
            return 0
        }
        plen += n
    }
    if qpack_blocked > 0 {
        n := WriteSettingPair(mut payload[plen..], SettingQpackBlockedStreams, qpack_blocked)
        if n == 0 {
            return 0
        }
        plen += n
    }
    if include_grease {
        n := WriteSettingPair(mut payload[plen..], 0x21, 0)
        if n == 0 {
            return 0
        }
        plen += n
    }
    hlen := WriteFrameHeader(out, FrameSettings, Cast[u64](plen))
    if hlen == 0 || out.Len() - hlen < plen {
        return 0
    }
    (mut out[hlen..hlen + plen]).CopyFrom(payload[0..plen])
    return hlen + plen
}
