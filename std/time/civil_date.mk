// Why: schedules and database dates need a calendar day independent of any
// clock reading, time zone or limit on the range of instants.
//
// What: CivilDate, MinCivilDay and MaxCivilDay.
//
// How: a private day count shares civil.mk's calendar conversions. Every
// i32 year fits well within their limit of 2^40 days. Differences between
// two valid day counts fit i64, so AddDays checks the delta before adding.

/// A date in the proleptic Gregorian calendar, with no time of day or zone.
/// Every i32 year is supported, including year 0 (1 BCE). The zero value
/// is 1970-01-01. Plain, Eq, Ord and Hash, ordered by day.
export struct CivilDate {
    days: i64
}

/// First day accepted by CivilDate.FromDays, January 1 of year -2147483648.
export const MinCivilDay: i64 = -784_353_015_833

/// Last day accepted by CivilDate.FromDays, December 31 of year 2147483647.
export const MaxCivilDay: i64 = 784_351_576_776

/// The given calendar date. OutOfRange if month is outside 1 to 12 or
/// day is outside 1 to the month's length. O(1), no allocation.
export CivilDate.New(year: i32, month: int, day: int): OutOfRange!CivilDate {
    y := i64(year)
    if month < 1 || month > 12 || day < 1 || day > DaysIn(y, month) {
        fail OutOfRange
    }
    return CivilDate(days: DaysFromCivil(y, month, day))
}

/// The date a signed number of days from 1970-01-01. OutOfRange below
/// MinCivilDay or above MaxCivilDay. O(1), no allocation.
export CivilDate.FromDays(days: i64): OutOfRange!CivilDate {
    if days < MinCivilDay || days > MaxCivilDay {
        fail OutOfRange
    }
    return CivilDate(days)
}

/// Whole calendar days since 1970-01-01, negative before that date.
/// O(1), no allocation.
export CivilDate.Days(self): i64 {
    return self.days
}

/// The year, month (1 to 12) and day of the month (from 1).
/// O(1), no allocation.
export CivilDate.Fields(self): (year: i32, month: int, day: int) {
    c := CivilFromDays(self.days)
    return (year: Cast[i32](c.year), month: c.month, day: c.day)
}

/// The weekday, 0 for Sunday through 6 for Saturday. O(1), no allocation.
export CivilDate.Weekday(self): int {
    return Weekday(self.days)
}

/// The number of days in this date's month, 28 to 31. O(1), no allocation.
export CivilDate.DaysInMonth(self): int {
    c := CivilFromDays(self.days)
    return DaysIn(c.year, c.month)
}

/// The date delta calendar days later, or earlier for a negative delta.
/// OutOfRange if the result would leave the i32 years, for any i64 delta.
/// O(1), no allocation.
export CivilDate.AddDays(self, delta: i64): OutOfRange!CivilDate {
    if delta < MinCivilDay - self.days || delta > MaxCivilDay - self.days {
        fail OutOfRange
    }
    return CivilDate(days: self.days + delta)
}

/// Equal calendar days. O(1), no allocation.
impl Eq for CivilDate {
    Eq(&self, other: &CivilDate): bool {
        return self.days == other.days
    }
}

/// The earlier date first. O(1), no allocation.
impl Ord for CivilDate {
    Less(&self, other: &CivilDate): bool {
        return self.days < other.days
    }
}

/// Hashes the signed day count. O(1), no allocation.
impl Hash for CivilDate {
    Hash(&self, h: mut Hasher) {
        h.U64(Trunc[u64](self.days))
    }
}
