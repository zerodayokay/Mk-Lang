// Why: a report can sort the same text many times. Repeating normalization
// and table lookup for every comparison dominates work and scratch space.
//
// What: Collator.SortKey and SortKey.Compare, with explicit compatibility.
//
// How: store nonzero weights level by level. Zero separators put a shorter
// prefix first. Write French secondary weights in reverse order. A copy of
// the resolved settings lets a key outlive its provider and the input.

// Keys record effective settings, including resolved tailoring. This has
// no borrowed fields, even when the collation came from a locale extension.
struct Settings {
    version: u64
    locale_idx: int
    tailor_off: int
    tailor_cnt: int
    usage: Usage
    sensitivity: Sensitivity
    case_first: CaseFirst
    minimal: bool
    numeric: bool
    backwards_secondary: bool
    ignore_punctuation: bool
}

Settings.Same(&self, other: &Settings): bool {
    return self.version == other.version && self.minimal == other.minimal &&
        self.locale_idx == other.locale_idx && self.tailor_off == other.tailor_off &&
        self.tailor_cnt == other.tailor_cnt && self.usage == other.usage &&
        self.sensitivity == other.sensitivity && self.case_first == other.case_first &&
        self.numeric == other.numeric && self.backwards_secondary == other.backwards_secondary &&
        self.ignore_punctuation == other.ignore_punctuation
}

/// Weights for an in-memory sort. Only the result arena must remain live.
/// Rebuild keys on settings or data changes. The representation is private.
export plain view struct SortKey {
    settings: Settings
    weights: []u16
}

/// Normalize and project `input` once. Reset `scratch` between rows if it
/// is separate from `result_arena`. The result uses two bytes per retained
/// weight plus two zero separators. Scratch scales with the normalized
/// input and its collation elements. A failed build publishes no key.
export Collator.SortKey(
    &self,
    result_arena: &Arena,
    scratch: &Arena,
    input: str,
): OutOfMemory!SortKey from result_arena {
    ces := try self.BuildCEs(scratch, input)
    cfg := self.settings
    case_only := cfg.sensitivity == Sensitivity.Case
    accents := cfg.sensitivity == Sensitivity.Accent || cfg.sensitivity == Sensitivity.Variant
    cases := case_only || cfg.sensitivity == Sensitivity.Variant
    var primary := 0
    var secondary := 0
    var tertiary := 0
    for ce in ces {
        if ce.p != 0 { primary += 1 }
        if accents && ce.s != 0 { secondary += 1 }
        if cases && AdjustTertiary(ce, cfg.case_first, case_only) != 0 { tertiary += 1 }
    }
    // Each element holds three u16 values. The counts fit in the space
    // already occupied by ces, with two extra zero weights as separators.
    weights := try result_arena.Slice[u16](primary + secondary + tertiary + 2)
    var ip := 0
    var isec := primary + 1
    var it := primary + secondary + 2
    if cfg.backwards_secondary {
        isec = primary + secondary
    }
    for ce in ces {
        if ce.p != 0 {
            weights[ip] = ce.p
            ip += 1
        }
        if accents && ce.s != 0 {
            weights[isec] = ce.s
            isec += if cfg.backwards_secondary { -1 } else { 1 }
        }
        if cases {
            w := AdjustTertiary(ce, cfg.case_first, case_only)
            if w != 0 {
                weights[it] = w
                it += 1
            }
        }
    }
    return SortKey(settings: cfg, weights: weights[..])
}

/// Whether the resolved data, locale and options permit comparing two keys.
export noalloc nosuspend SortKey.Compatible(&self, other: &SortKey): bool {
    return self.settings.Same(&other.settings)
}

/// Returns the same -1, 0 or 1 as `Collator.Compare`, or `none`
/// before reading any weights. Work is linear in the common prefix.
export noalloc nosuspend SortKey.Compare(&self, other: &SortKey): ?int {
    if !self.Compatible(other) {
        return none
    }
    n := self.weights.Len()
    m := other.weights.Len()
    var i := 0
    for i < n && i < m {
        a := self.weights[i]
        b := other.weights[i]
        if a != b { return some(if a < b { -1 } else { 1 }) }
        i += 1
    }
    return some(if n < m { -1 } else if n > m { 1 } else { 0 })
}
