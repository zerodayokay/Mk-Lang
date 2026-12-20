// Why: a locale with a region lists its assigned zones without guessing
// a region for an unqualified language.
// What: small territories, aliases, unassigned regions and large lists.
// How: check parsed locales against the IANA zone.tab assignments.

import blob
import std.mem
import std.time.tzdata

test "Locale territory zones are ordered and match the embedded zone names" (sys: &System) {
    calls := mem.Failing.New(sys.heap.Alloc(), -1)
    var out := try Arena.NewIn(calls.Alloc())
    defer out.Free()
    before := calls.Requests()
    p := blob.BakedFull()
    var loc := try Locale.Parse(sys.arena, &p, "en")
    var total := 0
    Assert(ZoneRegions.Len() == 247 && ZoneOffsets.Len() == ZoneRegions.Len() + 1)
    for i in 0..ZoneRegions.Len() {
        if i > 0 {
            Assert(blob.CompareBytes(ZoneRegions[i - 1].AsBytes(), ZoneRegions[i].AsBytes()) < 0)
        }
        loc.region = ZoneRegions[i]
        if zones := try loc.TimeZones(&out) {
            Assert(zones.Len() > 0 && int(ZoneOffsets[i]) == total)
            for j in 0..zones.Len() {
                name := zones[j]
                if j > 0 {
                    Assert(blob.CompareBytes(zones[j - 1].AsBytes(), name.AsBytes()) < 0)
                }
                if entry := tzdata.FindFold(name) {
                    Assert(entry.canonical == name)
                } else {
                    Assert(false)
                }
            }
            total += zones.Len()
        } else {
            Assert(false)
        }
    }
    Assert(total == 418 && total == TerritoryZones.Len())
    Assert(calls.Requests() == before)
}

test "Locale territory zones include small territories and sorted regional lists" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    p := blob.BakedFull()
    tags: [11]str = [
        "en-PN",
        "it-VA",
        "sv-AX",
        "en-GG",
        "fr-MF",
        "ti-ER",
        "ka-GE",
        "en-UK",
        "en-SJ",
        "en-NR",
        "en-TV",
    ]
    ids: [11]str = [
        "Pacific/Pitcairn", "Europe/Vatican", "Europe/Mariehamn", "Europe/Guernsey",
        "America/Marigot", "Africa/Asmara", "Asia/Tbilisi", "Europe/London",
        "Arctic/Longyearbyen", "Pacific/Nauru", "Pacific/Funafuti",
    ]
    for i in 0..tags.Len() {
        loc := try Locale.Parse(&a, &p, tags[i])
        if zones := try loc.TimeZones(&a) {
            Assert(zones.Len() == 1 && zones[0] == ids[i])
        } else {
            Assert(false)
        }
    }
    for tag in ["en-ZZ", "en-BV", "en-HM", "es-419"] {
        loc := try Locale.Parse(&a, &p, tag)
        if zones := try loc.TimeZones(&a) {
            Assert(zones.Len() == 0)
        } else {
            Assert(false)
        }
    }
    en := try Locale.Parse(&a, &p, "en")
    Assert((try en.TimeZones(&a)).IsNone())
    for profile in [blob.BakedMinimal(), p] {
        um := try Locale.Parse(&a, &profile, "en-UM")
        if zones := try um.TimeZones(&a) {
            Assert(zones.Len() == 2 && zones[0] == "Pacific/Midway" && zones[1] == "Pacific/Wake")
        } else {
            Assert(false)
        }
        us := try Locale.Parse(&a, &profile, "en-US")
        if zones := try us.TimeZones(&a) {
            Assert(zones.Len() == 29 && zones[0] == "America/Adak" && zones[28] == "Pacific/Honolulu")
        } else {
            Assert(false)
        }
    }
}
