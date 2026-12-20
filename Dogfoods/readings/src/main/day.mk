// Why: a daily report belongs to a local calendar date, even before
// the Unix epoch or outside the nanosecond clock range.
// What: a civil day, month length and start in Unix seconds.
// How: resolve midnight on a fixed-offset calendar and check both the
// period bounds and an independent conversion through Time when possible.

import std.time
import std.math

Day(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 4 { fail Invalid }
    n := args[2].ParseInt() else fail Invalid
    delta := args[3].ParseInt() else fail Invalid
    if n < time.MinCivilDay || n > time.MaxCivilDay || delta < -86400 || delta > 86400 { fail Invalid }
    date := time.CivilDate.FromDays(n) else fail Invalid
    f := date.Fields()
    zone := time.Zone.Fixed(Cast[i32](delta))
    local := n * 86400
    midnight := zone.ResolveSec(local) else fail Invalid
    p := zone.PeriodAtSec(midnight)
    expected := math.SubOverflow(local, delta)
    if expected.overflow || midnight != expected.value ||
        p.start != time.PeriodNoStart || p.end != time.PeriodNoEnd ||
        zone.OffsetAtSec(midnight) != Cast[i32](delta) {
        fail Inconsistent
    }
    if midnight >= -9223372036 && midnight <= 9223372036 {
        instant := time.FromDate(f.year, f.month, f.day, 0, 0, 0, 0, &zone) else fail Inconsistent
        if instant.Unix() != midnight { fail Inconsistent }
    }
    try sys.Print(
        "date {year} {month} {day} month-days {days} start {midnight}\n",
        (year: f.year, month: f.month, day: f.day, days: date.DaysInMonth(), midnight),
    )
}
