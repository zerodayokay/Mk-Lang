// Why: size-constrained binaries that only need en/und + core Unicode rules
// can embed the <100 KiB BakedMinimal profile instead of the 3.95 MiB full blob.
//
// What: BakedMinimal.
//
// How: references data/intl_min.mkcldr via std.build.File.

import std.build

const MinimalBytes: []u8 = build.File("data/intl_min.mkcldr")

/// Returns a zero-copy `Provider` backed by the compact (<100 KiB) minimal
/// embedded CLDR 47 + UCA 16 binary blob.
export BakedMinimal(): Provider {
    return Provider.FromBytes(MinimalBytes) else {
        e := MinimalBytes[0..0]
        return Provider(
            raw: e, version_hash: 0, is_minimal: true,
            strp: e, locs: e, lksb: e, alia: e,
            linf: e, nums: e, plrl: e, numf: e,
            list_sec: e, relt: e, unit_sec: e, disp: e,
            date_sec: e, tzn: e, uca: e, segd: e,
        )
    }
}
