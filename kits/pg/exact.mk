// Why: financial imports need plain dates and amounts without an
// intermediate instant or floating-point value.
//
// What: CivilDate and Decimal adapters for Param and Row.
//
// How: date uses PostgreSQL's epoch and finite DATE range. NUMERIC
// uses the existing exact spelling and the checked std.decimal parser.

import std.decimal
import std.time

// PostgreSQL src/include/datatype/timestamp.h, IS_VALID_DATE.
// The upper bound is exclusive. Both exclude the infinity sentinels.
const FirstDate: i64 = -2_451_545
const PastDate: i64 = 2_147_483_494 - 2_451_545

/// Encode a Gregorian day in the finite PostgreSQL date range.
/// OutOfRange before Julian day zero or after 5874897-12-31.
/// O(1), no allocation. The parameter owns its day count.
export Param.CivilDate(date: time.CivilDate): time.OutOfRange!Param {
    days := date.Days() - PgEpochUnixDays
    if days < FirstDate || days >= PastDate {
        fail time.OutOfRange
    }
    return Param.Date(days: Trunc[i32](days))
}

// The legacy Date getter takes four-digit AD dates. The civil adapter
// also reads PostgreSQL's wider ISO years and BC suffix. Mk year 0 is 1 BC.
ParseCivilText(s: str): ?time.CivilDate {
    b := s.AsBytes()
    bc := s.EndsWith(" BC")
    end := b.Len() - (if bc { 3 } else { 0 })
    n := end - 6
    if n < 4 || n > 7 || b[n] != b'-' || b[n + 3] != b'-' {
        return none
    }
    year := ParseDigits(b, 0, n) else return none
    if year == 0 {
        return none
    }
    y := if bc { 1 - year } else { year }
    month := ParseDigits(b, n + 1, 2) else return none
    day := ParseDigits(b, n + 4, 2) else return none
    date := time.CivilDate.New(Trunc[i32](y), int(month), int(day)) else return none
    _ = Param.CivilDate(date) else return none
    return some(date)
}

/// Decode a finite DATE in binary or ISO text, including BC. Null,
/// missing, non-DATE, infinite and invalid values give TypeMismatch.
/// O(1), no allocation. The result is independent of the row.
export Row.CivilDate(self, col: int): Error!time.CivilDate {
    oid := self.ColOid(col)
    if oid == OidDate {
        if field := self.GetField(col) {
            if field.desc.format == 1 && field.raw.Len() == 4 {
                days := i64(GetBeI32(field.raw, 0))
                if days >= FirstDate && days < PastDate {
                    return time.CivilDate.FromDays(days + PgEpochUnixDays).Must()
                }
            } else if field.desc.format == 0 && field.raw.Len() <= 16 {
                text := str.From(field.raw) else fail TypeMismatch(col, oid, want: "finite date")
                if date := ParseCivilText(text) {
                    return date
                }
            }
        }
    }
    fail TypeMismatch(col, oid, want: "finite date")
}

/// Bind a decimal as exact NUMERIC text with the original scale. Uses
/// at most 21 bytes in a or returns OutOfMemory. The result borrows a.
export Param.Decimal(a: &Arena, amount: decimal.Decimal): OutOfMemory!Param from a {
    var buf: [21]u8 = Zero()
    return Param.Numeric(text: try a.Dup(amount.FormatInto(mut buf)))
}

/// Decode a finite NUMERIC without rounding or changing scale. Missing,
/// null, other types and values outside std.decimal give TypeMismatch.
/// Malformed binary groups give Protocol. Work is linear in the expanded
/// spelling, allocated in a for binary input. OutOfMemory can leave
/// scratch in a. The result owns its coefficient and scale.
export Row.Decimal(self, a: &Arena, col: int): Error!decimal.Decimal {
    oid := self.ColOid(col)
    if oid != OidNumeric {
        fail TypeMismatch(col, oid, want: "decimal")
    }
    text := try self.Numeric(a, col)
    return decimal.Parse(text) else fail TypeMismatch(col, oid, want: "decimal")
}
