# intl

Pure-Mk, zero-C, zero-`unsafe` internationalization kit (ICU4X zero-copy architecture) backed by deterministic offline-compiled Unicode CLDR 47.0.0 + UCA 16.0.0 binary data (`MKCLDR01`). Covers all 12 ECMA-402 / Unicode internationalization domains with zero startup deserialization cost across every Mk target.

## Install

Add `intl` offline from the toolchain's `kits/` directory:

```sh
mk install --kit intl
```

Or declare it in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "global_app",
    mk: "0.14",
    bins: [pkg.Bin(name: "global_app", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "intl", kit: "intl")],
)
```

Import the root provider module (`import intl`) plus whichever submodules you need (`import intl.locale`, `import intl.number`, `import intl.datetime`, etc.). See the [kits guide](../../doc/kits.md) for `MK_KITS`, local `replace` overrides, and `mk vendor` offline builds.

## Quick start

```mk
import intl
import intl.collator
import intl.datetime
import intl.locale
import intl.number
import intl.segmenter

export Main(sys: &System): locale.InvalidLocale|OutOfMemory|WriteError!void {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    // Demand-paged zero-copy CLDR 47 + UCA 16 provider (zero startup cost)
    p := intl.BakedFull()

    // Resolve requested locales
    req := ["de-DE"]
    de := try locale.LookupMatcher(&arena, &p, &req, "en")

    // Format currency
    var num_opts := number.NumberOptions.Default()
    num_opts.style = number.NumberStyle.Currency
    num_opts.currency = "EUR"
    nf := number.NumberFormat.New(&p, &de, num_opts)
    price := try nf.FormatF64(&arena, 1234.5)

    // Format a UTC epoch timestamp in a target IANA time zone
    var dt_opts := datetime.DateTimeOptions.Default()
    dt_opts.date_style = datetime.DateStyle.Long
    dt_opts.time_style = datetime.DateStyle.Short
    dt_opts.time_zone = "Europe/Berlin"
    dtf := try datetime.DateTimeFormat.New(&arena, &p, &de, dt_opts)
    stamp := try dtf.FormatEpochMs(&arena, 1721068245678)

    // UCA 16.0.0 collation with numeric sorting
    var col_opts := collator.CollatorOptions.Default()
    col_opts.numeric = true
    col := try collator.Collator.New(&arena, &p, &de, col_opts)
    cmp := try col.Compare(&arena, "item2", "item10")

    // Zero-allocation word segmentation
    var segs := segmenter.Segmenter.New(&p, segmenter.Granularity.Word, "Hallo, Welt! 42")
    var words := 0
    for seg := segs.Next() {
        if seg.is_word_like {
            words += 1
        }
    }

    try sys.Print("{price} | {stamp} | cmp={cmp} | words={words}\n", (price, stamp, cmp, words))
}
```

## Data profiles

`intl` reads `MKCLDR01` binary tables directly as zero-copy slices with no startup parsing or heap allocation:

| Entry point | Size | When to use |
|---|---|---|
| `intl.BakedFull()` | ~3.95 MiB static read-only blob | Selected CLDR 47 locales and UCA 16.0.0. The OS pages in the sections you use. |
| `intl.BakedMinimal()` | ~90 KiB static read-only blob | Compact binaries needing core locales with minimal binary footprint |
| `intl.FromBytes(data)` | Caller-managed (`[]u8`) | Validates and wraps externally loaded or `mmap`'d `.mkcldr` blobs (`blob.InvalidBlob!blob.Provider`) |

## Modules

| Module | Key types & entry points | Coverage |
|---|---|---|
| `intl` / `intl.blob` | `BakedFull`, `BakedMinimal`, `FromBytes`, `Provider`, `InvalidBlob` | Zero-copy validated `MKCLDR01` 16-section binary provider |
| `intl.locale` | `Locale` (`Parse`, `Canonicalize`, `Maximize`, `Minimize`, `Format`, `-u-*` accessors), `WeekInfo`, `TextInfo`, `HourCycles`, `Calendars`, `Collations`, `NumberingSystems`, `TimeZones`, `LookupMatcher`, `BestFitMatcher`, `ResolveLocale`, `SupportedLocales` | BCP-47 / UTS-35 tags, likely subtags, locale info, and locale matching |
| `intl.segmenter` | `Segmenter` (`New`, `Next`, `Containing`), `Granularity` (`Grapheme`, `Word`, `Sentence`), `Segment` | UAX 29 grapheme/word/sentence breaks plus CJK/SE-Asian word dictionary |
| `intl.plural` | `PluralRules` (`New`, `Select`, `SelectDecimal`, `SelectI64`, `SelectF64`, `SelectRange`), `PluralType`, `PluralCategory`, `Operands` | Compiled CLDR 47 plural bytecode VM (cardinal, ordinal, and plural ranges) |
| `intl.number` | `NumberFormat` (`New`, `FormatF64`, `FormatI64`, `FormatDecimal`, `FormatToParts`, `FormatRange`, `FormatRangeToParts`), `NumberOptions`, `DecVal`, `RoundingMode` | ECMA-402 v3 decimal/percent/currency/unit, compact/scientific/engineering, all 9 rounding modes, rounding increment/priority, `trailingZeroDisplay`, all 96 CLDR numbering systems |
| `intl.list` | `ListFormat` (`New`, `Format`, `FormatToParts`), `ListType`, `ListStyle` | Conjunction, disjunction, and unit lists in long, short, and narrow styles |
| `intl.relative` | `RelativeTimeFormat` (`New`, `Format`, `FormatToParts`), `RelativeUnit`, `RelativeStyle`, `NumericMode` | All 8 relative units (`year`..`second`) in `auto` and `always` numeric modes |
| `intl.duration` | `Duration`, `DurationFormat` (`New`, `Format`, `FormatToParts`), `DurationOptions`, `DurationStyle` | Years through nanoseconds in `long`, `short`, `narrow`, and `digital` styles |
| `intl.display` | `DisplayNames` (`New`, `Of`), `DisplayType`, `DisplayStyle`, `FallbackMode`, `LanguageDisplay` | DisplayNames v2 for language, region, script, currency, calendar, and `dateTimeField` |
| `intl.calendar` | `CalendarId`, `IsoDate`, `CalendarDate`, `FromIso`, `ToIso`, `FromEpochDays`, `ToEpochDays`, `ToIsoFromMonthCode` | Bidirectional conversions for all 18 ECMA-402 / Temporal calendars: `iso8601`, `gregory`, `buddhist`, `chinese`, `coptic`, `dangi`, `ethioaa`, `ethiopic`, `hebrew`, `indian`, `islamic-civil`, `islamic-tbla`, `islamic-umalqura`, `japanese`, `persian`, `roc`, `islamic`, `islamic-rgsa` |
| `intl.datetime` | `DateTimeFormat` (`New`, `FormatEpochMs`, `FormatEpochMsToParts`, `FormatRange`, `FormatRangeToParts`), `DateTimeOptions`, `DateStyle`, `FieldWidth`, `TimeZoneNameStyle` | `dateStyle`/`timeStyle`, component skeletons, all 6 `timeZoneName` forms, `hourCycle`, `fractionalSecondDigits`, reusing [`std.time.tzdata`](../../doc/std/time.md) |
| `intl.collator` | `Collator` (`New`, `Compare`, `SortKey`), `SortKey`, `CollatorOptions`, `Usage`, `Sensitivity`, `CaseFirst` | UCA 16.0.0 3-level DUCET collation with CLDR tailorings (including `fr-CA` backwards secondary), `ignorePunctuation`, `numeric`, `caseFirst`, and CJK implicit weights |

## Repeated sorting

Use `Collator.Compare` for a single comparison. For a repeated sort, build
one `SortKey` per row. The key owns no resources and borrows only the
result arena. A separate scratch arena holds normalized text and collation
elements. Reset it after each row. A failed build leaves earlier keys
valid. Reset or free the result arena when the report is done.

```mk
import intl.collator

export ByName(
    c: &collator.Collator,
    a: &Arena,
    scratch: mut Arena,
    names: []str,
): OutOfMemory![]int from a {
    var table := List[collator.SortKey].New(a)
    try table.Reserve(names.Len())
    for name in names {
        try table.Push(try c.SortKey(a, &scratch, name))
        scratch.Reset()
    }
    keys := table.Done()[..]
    indices := try a.Slice[int](names.Len())
    for i in 0..names.Len() { indices[i] = i }
    indices.Sort(fn(x: &int, y: &int): bool {
        cmp := keys[*x].Compare(&keys[*y]).Must()
        return cmp < 0 || (cmp == 0 && *x < *y)
    })
    return indices[..]
}
```

Every key above comes from the same collator, so the comparison has a
value. For keys from different sources, check `Compatible` or handle the
`none` returned by `Compare`. Compatibility requires the same provider
version hash, full or minimal profile, resolved locale index, tailoring,
and effective comparison options. Full and minimal blobs built together
share a version hash and can have different tables. Use one profile
throughout a sort. Treat custom provider version identifiers as part of
the data contract and change them when replacing tables.

Each key stores settings plus two bytes per retained weight and two zero
separators. Comparing keys allocates nothing and reads only through the
first difference. Numeric mode orders ASCII digit runs by significant
length and value, ignoring leading zeros. Keep the input indices as
tie-breakers for equivalent spellings. Rebuild keys when changing data
or configuration. There is no persistent key format.

A collator keeps two words marking ASCII characters that can start a
contraction. Construction reads the leading ASCII rows in the selected
provider's sorted contraction table. A single character in the dense
prefix uses a checked index. Other characters use binary search. A pair
can still match when a longer sequence with the same prefix fails. An
actual U+0000 following a shorter match gets its own weight lookup.

## Decimal input and rounding

Use `number.DecVal.ParseExact` for finite decimal text that must survive
conversion without loss. It accepts an optional sign, decimal point and
base-ten exponent. It rejects whitespace and malformed input with
`InvalidDecimal`. It returns `DecimalRange` for a nonzero digit beyond
the 800-digit coefficient or an exponent outside the expansion limit.
Leading and trailing zeros cost no coefficient precision.

```mk
import intl.number

export RoundPrice(input: str): number.InvalidDecimal|number.DecimalRange!number.DecVal {
    n := try number.DecVal.ParseExact(input)
    return n.RoundFrac(2, 2, 5, number.RoundingMode.HalfEven)
}
```

Here `"1.025"` rounds to `1.00` and `"1.075"` rounds to `1.10`. Pass the
result to `NumberFormat.FormatDecimal` with matching display settings to
localize it. `RawDecimalStr` emits unsigned digits, with the sign available
separately in `neg`. Parsing and rounding use fixed space. Formatting costs
space proportional to the output, including all group separators.

`FromStr` still accepts prefixes and special values. If the input would
lose significant digits it keeps 799 plus a guard and a record of a
nonzero tail. Rounding through 799 significant digits stays exact. At
greater precision it drops the unavailable tail. In a struct literal,
set the first `len` bytes to numeric digits and zero unused bytes. Exact
coefficients can use all 800 slots. The requested precision and result
must fit. All [ECMA-402 increments](https://tc39.es/ecma402/#sec-setnumberformatdigitoptions)
work across this range. When significant and fraction limits both apply,
[rounding priority](https://tc39.es/ecma402/#sec-formatnumerictostring)
compares the magnitudes of the rounding units before display padding.

The absolute exponent of the leading digit can reach the larger of
10,000 and twice the mantissa digit count. Beyond that, `FromStr`
returns signed infinity or zero. This limits the cost of expanding a
short input. Native decimal text such as `"1e400"` remains finite.
JavaScript adapters must apply the [ECMA-402 string conversion](https://tc39.es/ecma402/#sec-tointlmathematicalvalue)
range check themselves.

`DecVal.FromI64` and `DecVal.FromU64` preserve every integer digit,
including the magnitude of the smallest signed value. `DurationFormat`
accepts the same signed range in each field. In digital output it carries
subseconds into seconds before applying `fractional_digits`. For example,
10,000,000,000 seconds and one nanosecond keep all nine fractional places.
Only the first displayed field carries the sign, including a leading zero.

The full profile includes the Georgian lari symbol and name. With a
currency code next to a decimal digit, the format can add a nonbreaking
space. It appears as a separate literal in `FormatToParts`. An existing
separator stays in place. Locale patterns supply the order and punctuation
of weekday, month and day. For example, German uses `Donnerstag, 2. April`
and Japanese uses `4月2日木曜日` for the same long fields.

## Calendar years and leap months

Use `CalendarDate.year` for arithmetic and `era_year` for display. Dates
before 1868-09-08 use the Gregorian CE or BCE era in the Japanese
calendar. An ISO year keeps its sign, and ISO year zero is valid. In a
calendar with one named era, the display year stops at one when the
arithmetic year goes below it.

In the Persian calendar, year −1 ends just before year 1. Pass a nonzero
year to `ToEpochDays` or `ToIso`. Their unchecked conversions still treat
year zero as year 1. The checked month-code conversion
`ToIsoFromMonthCode` returns `none` for year zero.

For Chinese and Dangi, `month` counts from the start of the year and
`month_code` identifies the named month. The leap month after `M04` is
`M04L`. In English its numeric display is `4bis`. The next month displays
as `5`. The leap marker is part of the month token.

The conversion and formatting tests cover both ends of the signed
64-bit millisecond range. Persian, Chinese and Dangi use astronomical
estimates. Beyond 10,000 years from 2000, the calculations continue
the mean motions and hold the slow corrections at their boundary
values. This keeps distant dates reversible. It cannot predict actual
observations that far away.

## Time zones by territory

`Locale.TimeZones(&arena)` uses the region in the parsed locale. For
`en-UM` it returns `Pacific/Midway` and `Pacific/Wake` in that order.
A language on its own, such as `en`, returns `none`. A specified region
without zones returns an empty slice. The lookup keeps its existing
signature and borrows a read-only slice without allocating.

The index covers 418 IANA assignments across 247 territories in both
profiles. It follows the [ECMA-402 territory lookup](https://tc39.es/ecma402/#sec-use-of-iana-time-zone-database)
using `zone.tab`. Two territories can have separate names even when
their clocks agree. For Eritrea, the listed name is `Africa/Asmara`.
`DateTimeFormat` accepts the link `Africa/Asmera` and uses Asmara's
historical offsets with the localized name from CLDR.

## Testing & regenerating data

Run the full test suite from `kits/intl`:

```sh
mk test
```

To regenerate both blobs, run the following from the repository root with `DATA` set to the directory containing the pinned CLDR and UCA files. The generator verifies their SHA-256 digests before writing either file.

```sh
go run ./tools/cldrgen \
  -cldr "$DATA/cldr-json-47.0.0.tar.gz" \
  -uca "$DATA/allkeys-16.0.0.txt" \
  -out-full kits/intl/data/intl_full.mkcldr \
  -out-min kits/intl/data/intl_min.mkcldr
```

To rebuild the territory index alone, extract `zone.tab` from
[IANA tzdata2026c](https://data.iana.org/time-zones/releases/tzdata2026c.tar.gz)
into the same data directory. This mode checks the file digest and
leaves both CLDR blobs untouched.

```sh
go run ./tools/cldrgen -zone-tab "$DATA/zone.tab"
```
