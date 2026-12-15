// Why: binaries that use full CLDR 47 + UCA 16 internationalization embed the
// demand-paged intl_full.mkcldr blob via std.build.File without startup cost.
//
// What: BakedFull.
//
// How: references the static build.File slice and validates it into a Provider.

import std.build

const FullBytes: []u8 = build.File("data/intl_full.mkcldr")

/// Returns a zero-copy `Provider` backed by the full embedded CLDR 47 + UCA 16
/// binary blob (demand-paged read-only static data; zero startup cost).
export BakedFull(): Provider {
    return Provider.FromBytes(FullBytes) else {
        e := FullBytes[0..0]
        return Provider(
            raw: e, version_hash: 0, is_minimal: false,
            strp: e, locs: e, lksb: e, alia: e,
            linf: e, nums: e, plrl: e, numf: e,
            list_sec: e, relt: e, unit_sec: e, disp: e,
            date_sec: e, tzn: e, uca: e, segd: e,
        )
    }
}
