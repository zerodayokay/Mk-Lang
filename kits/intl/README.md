# `kits/intl`

Pure-Mk, zero-C, zero-`unsafe` internationalization kit (ICU4X zero-copy architecture) backed by deterministic offline-compiled Unicode CLDR 47.0.0 + UCA 16.0.0 binary data (`MKCLDR01`).

## Install

From a toolchain with `kits/` or `MK_KITS`, add `intl` offline:

```
mk install --kit intl
```

That adds `pkg.Dep(name: "intl", kit: "intl")` to `pkg.mk`.

## Modules

- `intl` / `intl.blob`: zero-copy `Provider` (`BakedFull` ~3.94 MiB demand-paged static blob, `BakedMinimal` ~90 KiB compact profile, `FromBytes` for external/mmap'd `.mkcldr` blobs)
- `intl.locale`: BCP-47 / UTS-35 `Locale` (`Parse`, `Canonicalize`, `Maximize`, `Minimize`, `-u-*` extensions), Locale-info (`WeekInfo`, `TextInfo`, `HourCycles`, `Calendars`, `Collations`, `NumberingSystems`, `TimeZones`), and `LookupMatcher` / `BestFitMatcher` / `SupportedLocales`
- `intl.segmenter`: grapheme, word (UAX 29 + CJK/SE-Asian dictionary), and sentence `Segmenter` (`Next`, `Containing`)
- `intl.plural`: compiled CLDR 47 plural bytecode VM (`PluralRules`: cardinal, ordinal, `SelectRange`)
- `intl.number`: ECMA-402 v3 `NumberFormat` (decimal, percent, currency, unit, compact, scientific, engineering, all 9 rounding modes, rounding increment/priority, trailingZeroDisplay, all 96 CLDR numeric numbering systems, `FormatToParts`, `FormatRange`, `FormatRangeToParts`)
- `intl.list`: `ListFormat` (conjunction, disjunction, unit; long, short, narrow; `FormatToParts`)
- `intl.relative`: `RelativeTimeFormat` (all 8 units; auto/always; `FormatToParts`)
- `intl.duration`: `DurationFormat` (years..nanoseconds; long, short, narrow, digital; `FormatToParts`)
- `intl.display`: `DisplayNames` v2 (language, region, script, currency, calendar, dateTimeField)
- `intl.calendar`: exact bidirectional conversions for all 18 ECMA-402 / Temporal calendars (`iso8601`, `gregory`, `buddhist`, `chinese`, `coptic`, `dangi`, `ethioaa`, `ethiopic`, `hebrew`, `indian`, `islamic-civil`, `islamic-tbla`, `islamic-umalqura`, `japanese`, `persian`, `roc`, `islamic`, `islamic-rgsa`)
- `intl.datetime`: `DateTimeFormat` (`dateStyle`/`timeStyle`, component skeletons, all 6 `timeZoneName` forms, `hourCycle`, `fractionalSecondDigits`, `FormatEpochMsToParts`, `FormatRange`, `FormatRangeToParts`, reusing `std.time.tzdata`)
- `intl.collator`: UCA 16.0.0 DUCET 3-level `Collator` with CLDR locale tailorings (including `fr-CA` backwards secondary), `usage`, `sensitivity`, `ignorePunctuation`, `numeric`, `caseFirst`, and CJK implicit weights

## Regenerating CLDR + UCA Data

```
go run ./tools/cldrgen -cldr <path-to-cldr-json-47.0.0.tar.gz> -uca <path-to-allkeys-16.0.0.txt> -out kits/intl/data/intl_full.mkcldr -out-min kits/intl/data/intl_min.mkcldr
```
