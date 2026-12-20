// Why: separates per-locale CLDR JSON parsing and BakedMinimal profile
// pruning from supplemental loading to keep each Go file compact.
//
// What: handleLocaleFile, per-locale parsers (numbers, currencies, lists,
// layout, dateFields, units, displayNames, calendars, timeZoneNames), and
// filterCLDRMinimal.
//
// How: decodes each locale JSON file into localeData fields and strips
// non-essential entries for the <120 KiB minimal profile.

package main

import (
	"encoding/json"
	"io"
	"sort"
	"strconv"
	"strings"
)

var sanctionedUnits = map[string]string{
	"area-acre":                "acre",
	"area-hectare":             "hectare",
	"digital-bit":              "bit",
	"digital-byte":             "byte",
	"digital-gigabyte":         "gigabyte",
	"digital-kilobyte":         "kilobyte",
	"digital-megabyte":         "megabyte",
	"digital-petabyte":         "petabyte",
	"digital-terabyte":         "terabyte",
	"duration-day":             "day",
	"duration-hour":            "hour",
	"duration-microsecond":     "microsecond",
	"duration-millisecond":     "millisecond",
	"duration-minute":          "minute",
	"duration-month":           "month",
	"duration-nanosecond":      "nanosecond",
	"duration-second":          "second",
	"duration-week":            "week",
	"duration-year":            "year",
	"angle-degree":             "degree",
	"length-centimeter":        "centimeter",
	"length-foot":              "foot",
	"length-inch":              "inch",
	"length-kilometer":         "kilometer",
	"length-meter":             "meter",
	"length-mile":              "mile",
	"length-mile-scandinavian": "mile-scandinavian",
	"length-millimeter":        "millimeter",
	"length-yard":              "yard",
	"mass-gram":                "gram",
	"mass-kilogram":            "kilogram",
	"mass-ounce":               "ounce",
	"mass-pound":               "pound",
	"mass-stone":               "stone",
	"concentr-percent":         "percent",
	"temperature-celsius":      "celsius",
	"temperature-fahrenheit":   "fahrenheit",
	"volume-fluid-ounce":       "fluid-ounce",
	"volume-gallon":            "gallon",
	"volume-liter":             "liter",
	"volume-milliliter":        "milliliter",
}

var majorCurrencies = map[string]bool{
	"AED": true, "AFN": true, "ALL": true, "AMD": true, "ANG": true, "AOA": true, "ARS": true, "AUD": true,
	"AWG": true, "AZN": true, "BAM": true, "BBD": true, "BDT": true, "BGN": true, "BHD": true, "BIF": true,
	"BMD": true, "BND": true, "BOB": true, "BRL": true, "BSD": true, "BTN": true, "BWP": true, "BYN": true,
	"BZD": true, "CAD": true, "CDF": true, "CHF": true, "CLP": true, "CNH": true, "CNY": true, "COP": true,
	"CRC": true, "CUP": true, "CVE": true, "CZK": true, "DJF": true, "DKK": true, "DOP": true, "DZD": true,
	"EGP": true, "ERN": true, "ETB": true, "EUR": true, "FJD": true, "FKP": true, "GBP": true, "GEL": true,
	"GHS": true, "GIP": true, "GMD": true, "GNF": true, "GTQ": true, "GYD": true, "HKD": true, "HNL": true,
	"HRK": true, "HTG": true, "HUF": true, "IDR": true, "ILS": true, "INR": true, "IQD": true, "IRR": true,
	"ISK": true, "JMD": true, "JOD": true, "JPY": true, "KES": true, "KGS": true, "KHR": true, "KMF": true,
	"KPW": true, "KRW": true, "KWD": true, "KYD": true, "KZT": true, "LAK": true, "LBP": true, "LKR": true,
	"LRD": true, "LSL": true, "LYD": true, "MAD": true, "MDL": true, "MGA": true, "MKD": true, "MMK": true,
	"MNT": true, "MOP": true, "MRU": true, "MUR": true, "MVR": true, "MWK": true, "MXN": true, "MYR": true,
	"MZN": true, "NAD": true, "NGN": true, "NIO": true, "NOK": true, "NPR": true, "NZD": true, "OMR": true,
	"PAB": true, "PEN": true, "PGK": true, "PHP": true, "PKR": true, "PLN": true, "PYG": true, "QAR": true,
	"RON": true, "RSD": true, "RUB": true, "RWF": true, "SAR": true, "SBD": true, "SCR": true, "SDG": true,
	"SEK": true, "SGD": true, "SHP": true, "SLE": true, "SOS": true, "SRD": true, "SSP": true, "STN": true,
	"SYP": true, "SZL": true, "THB": true, "TJS": true, "TMT": true, "TND": true, "TOP": true, "TRY": true,
	"TTD": true, "TWD": true, "TZS": true, "UAH": true, "UGX": true, "USD": true, "UYU": true, "UZS": true,
	"VES": true, "VND": true, "VUV": true, "WST": true, "XAF": true, "XCD": true, "XOF": true, "XPF": true,
	"XXX": true, "YER": true, "ZAR": true, "ZMW": true, "ZWL": true,
}

func ensureDisp(ld *localeData) *dispLocaleData {
	if ld.disp == nil {
		ld.disp = &dispLocaleData{
			lang: map[string]string{}, script: map[string]string{}, region: map[string]string{},
			currency: map[string]string{}, calendar: map[string]string{}, dtField: map[string]string{},
		}
	}
	return ld.disp
}

func handleLocaleFile(rel string, r io.Reader, want map[string]bool, getLoc func(string) *localeData) error {
	parts := strings.Split(rel, "/")
	if len(parts) != 4 || parts[1] != "main" {
		return nil
	}
	pack, loc, file := parts[0], parts[2], parts[3]
	if loc == "root" {
		loc = "und"
	}
	if !want[loc] {
		return nil
	}
	switch {
	case pack == "cldr-numbers-full" && file == "numbers.json":
		return parseLocaleNumbers(r, getLoc(loc))
	case pack == "cldr-numbers-full" && file == "currencies.json":
		return parseLocaleCurrencies(r, getLoc(loc))
	case pack == "cldr-misc-full" && file == "listPatterns.json":
		return parseLocaleLists(r, getLoc(loc))
	case pack == "cldr-misc-full" && file == "layout.json":
		return parseLocaleLayout(r, getLoc(loc))
	case pack == "cldr-dates-full" && file == "dateFields.json":
		return parseLocaleDateFields(r, getLoc(loc))
	case pack == "cldr-dates-full" && file == "timeZoneNames.json":
		return parseLocaleTzNames(r, getLoc(loc))
	case pack == "cldr-dates-full" && file == "ca-gregorian.json":
		return parseLocaleCalendar(r, getLoc(loc), "gregorian", "gregory")
	case pack == "cldr-units-full" && file == "units.json":
		return parseLocaleUnits(r, getLoc(loc))
	case pack == "cldr-localenames-full" && (file == "languages.json" || file == "scripts.json" || file == "territories.json" || file == "localeDisplayNames.json"):
		return parseLocaleDisplayNames(r, getLoc(loc), file)
	case strings.HasPrefix(pack, "cldr-cal-") && strings.HasPrefix(file, "ca-") && strings.HasSuffix(file, ".json"):
		cldrCal := strings.TrimSuffix(strings.TrimPrefix(file, "ca-"), ".json")
		canon := cldrCal
		if cldrCal == "gregorian" {
			canon = "gregory"
		}
		if loc == "en" || loc == "und" || loc == "ar" || loc == "de" || loc == "es" || loc == "fa" || loc == "fr" || loc == "he" || loc == "hi" || loc == "id" || loc == "it" || loc == "ja" || loc == "ko" || loc == "nl" || loc == "pl" || loc == "pt" || loc == "ru" || loc == "th" || loc == "tr" || loc == "uk" || loc == "vi" || loc == "zh" || loc == "zh-Hant" || loc == "am" {
			return parseLocaleCalendar(r, getLoc(loc), cldrCal, canon)
		}
	}
	return nil
}

func parseLocaleNumbers(r io.Reader, ld *localeData) error {
	var doc struct {
		Main map[string]struct {
			Numbers map[string]json.RawMessage `json:"numbers"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for _, body := range doc.Main {
		n := ld.num
		if n == nil {
			n = &numLocaleData{defaultNS: "latn", minGrouping: 1, stdDec: "#,##0.###", pct: "#,##0%", currStd: "¤#,##0.00", currAcct: "¤#,##0.00", sci: "#E0", rangePat: "{0}–{1}"}
			ld.num = n
		}
		var defNS string
		if raw, ok := body.Numbers["defaultNumberingSystem"]; ok {
			_ = json.Unmarshal(raw, &defNS)
			if defNS != "" {
				n.defaultNS = defNS
			}
		}
		var mg string
		if raw, ok := body.Numbers["minimumGroupingDigits"]; ok {
			_ = json.Unmarshal(raw, &mg)
			if v, err := strconv.Atoi(mg); err == nil && v >= 1 && v <= 9 {
				n.minGrouping = uint8(v)
			}
		}
		wantNS := map[string]bool{"latn": true, n.defaultNS: true}
		nsOrder := make([]string, 0, len(wantNS))
		for k := range wantNS {
			nsOrder = append(nsOrder, k)
		}
		sort.Strings(nsOrder)
		for _, ns := range nsOrder {
			if raw, ok := body.Numbers["symbols-numberSystem-"+ns]; ok {
				var sm map[string]string
				if json.Unmarshal(raw, &sm) == nil {
					n.symbols = append(n.symbols, numSymbolsData{
						ns: ns, decimal: sm["decimal"], group: sm["group"], percent: sm["percentSign"],
						plus: sm["plusSign"], minus: sm["minusSign"], approx: sm["approximatelySign"],
						exp: sm["exponential"], inf: sm["infinity"], nan: sm["nan"], timeSep: sm["timeSeparator"],
					})
				}
			}
		}
		primaryNS := n.defaultNS
		if _, ok := body.Numbers["decimalFormats-numberSystem-"+primaryNS]; !ok {
			primaryNS = "latn"
		}
		if raw, ok := body.Numbers["decimalFormats-numberSystem-"+primaryNS]; ok {
			var df struct {
				Standard string `json:"standard"`
				Short    struct {
					DecimalFormat map[string]string `json:"decimalFormat"`
				} `json:"short"`
				Long struct {
					DecimalFormat map[string]string `json:"decimalFormat"`
				} `json:"long"`
			}
			if json.Unmarshal(raw, &df) == nil {
				if df.Standard != "" {
					n.stdDec = df.Standard
				}
				n.compactShort = parseCompactMap(df.Short.DecimalFormat)
				n.compactLong = parseCompactMap(df.Long.DecimalFormat)
			}
		}
		if raw, ok := body.Numbers["percentFormats-numberSystem-"+primaryNS]; ok {
			var pf struct {
				Standard string `json:"standard"`
			}
			if json.Unmarshal(raw, &pf) == nil && pf.Standard != "" {
				n.pct = pf.Standard
			}
		}
		if raw, ok := body.Numbers["currencyFormats-numberSystem-"+primaryNS]; ok {
			var cf struct {
				Standard   string `json:"standard"`
				Accounting string `json:"accounting"`
			}
			if json.Unmarshal(raw, &cf) == nil {
				if cf.Standard != "" {
					n.currStd = cf.Standard
				}
				if cf.Accounting != "" {
					n.currAcct = cf.Accounting
				}
			}
		}
		if raw, ok := body.Numbers["scientificFormats-numberSystem-"+primaryNS]; ok {
			var sf struct {
				Standard string `json:"standard"`
			}
			if json.Unmarshal(raw, &sf) == nil && sf.Standard != "" {
				n.sci = sf.Standard
			}
		}
		if raw, ok := body.Numbers["miscPatterns-numberSystem-"+primaryNS]; ok {
			var mp map[string]string
			if json.Unmarshal(raw, &mp) == nil && mp["range"] != "" {
				n.rangePat = mp["range"]
			}
		}
	}
	return nil
}

func parseCompactMap(m map[string]string) []compactEntryData {
	var out []compactEntryData
	for k, pat := range m {
		if pat == "" || pat == "0" {
			continue
		}
		idx := strings.Index(k, "-count-")
		if idx < 0 {
			continue
		}
		magStr := k[:idx]
		catStr := k[idx+len("-count-"):]
		if strings.Contains(catStr, "-") {
			continue
		}
		cat, ok := pluralCategoryCode(catStr)
		if !ok {
			continue
		}
		pow := len(magStr) - 1
		if pow < 3 || pow > 15 {
			continue
		}
		zeros := strings.Count(pat, "0")
		if zeros == 0 {
			continue
		}
		out = append(out, compactEntryData{pow10: uint8(pow), cat: cat, zeros: uint8(zeros), pat: pat})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].pow10 != out[j].pow10 {
			return out[i].pow10 < out[j].pow10
		}
		return out[i].cat < out[j].cat
	})
	return out
}

var tier1DispLocales = map[string]bool{
	"und": true, "en": true, "en-001": true, "en-GB": true,
	"ar": true, "bn": true, "cs": true, "da": true, "de": true, "el": true,
	"es": true, "es-419": true, "fa": true, "fi": true, "fr": true, "fr-CA": true,
	"he": true, "hi": true, "hr": true, "hu": true, "id": true, "it": true,
	"ja": true, "ko": true, "ms": true, "nb": true, "nl": true, "pl": true,
	"pt": true, "pt-PT": true, "ro": true, "ru": true, "sk": true, "sv": true,
	"th": true, "tr": true, "uk": true, "vi": true, "zh": true, "zh-Hans": true, "zh-Hant": true,
}

var coreDispRegions = map[string]bool{
	"001": true, "419": true, "AE": true, "AR": true, "AT": true, "AU": true, "BE": true, "BR": true,
	"CA": true, "CH": true, "CL": true, "CN": true, "CO": true, "CZ": true, "DE": true, "DK": true,
	"EG": true, "ES": true, "EU": true, "FI": true, "FR": true, "GB": true, "GR": true, "HK": true,
	"HU": true, "ID": true, "IE": true, "IL": true, "IN": true, "IR": true, "IT": true, "JP": true,
	"KR": true, "MO": true, "MX": true, "MY": true, "NG": true, "NL": true, "NO": true, "NZ": true,
	"PE": true, "PH": true, "PK": true, "PL": true, "PT": true, "RO": true, "RU": true, "SA": true,
	"SE": true, "SG": true, "TH": true, "TR": true, "TW": true, "UA": true, "US": true, "VN": true,
	"ZA": true, "ZZ": true,
}

var coreDispCurrencies = map[string]bool{
	"USD": true, "EUR": true, "GBP": true, "JPY": true, "CNY": true, "CHF": true, "CAD": true, "AUD": true,
	"NZD": true, "INR": true, "BRL": true, "RUB": true, "KRW": true, "MXN": true, "SGD": true, "HKD": true,
	"TWD": true, "SEK": true, "NOK": true, "DKK": true, "PLN": true, "TRY": true, "ZAR": true, "AED": true,
	"SAR": true, "ILS": true, "THB": true, "IDR": true, "MYR": true, "PHP": true, "VND": true, "CZK": true,
	"HUF": true, "RON": true, "UAH": true, "ARS": true, "CLP": true, "COP": true, "PEN": true, "EGP": true,
	"NGN": true, "PKR": true, "BDT": true, "GEL": true, "XXX": true,
}

func parseLocaleCurrencies(r io.Reader, ld *localeData) error {
	var doc struct {
		Main map[string]struct {
			Numbers struct {
				Currencies map[string]map[string]string `json:"currencies"`
			} `json:"numbers"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	if ld.num == nil {
		ld.num = &numLocaleData{defaultNS: "latn", minGrouping: 1, stdDec: "#,##0.###", pct: "#,##0%", currStd: "¤#,##0.00", currAcct: "¤#,##0.00", sci: "#E0", rangePat: "{0}–{1}"}
	}
	disp := ensureDisp(ld)
	isTier1 := tier1DispLocales[ld.tag]
	for _, body := range doc.Main {
		var list []currLocaleData
		for code, vals := range body.Numbers.Currencies {
			if len(code) != 3 {
				continue
			}
			if !isTier1 && !coreDispCurrencies[code] {
				continue
			}
			if ld.tag != "en" && ld.tag != "und" && !majorCurrencies[code] {
				continue
			}
			sym := vals["symbol"]
			narrow := vals["symbol-alt-narrow"]
			if narrow == "" {
				narrow = sym
			}
			name := vals["displayName"]
			if name != "" {
				disp.currency[code] = name
			}
			nameOne := vals["displayName-count-one"]
			nameOther := vals["displayName-count-other"]
			if !isTier1 {
				nameOne = ""
				nameOther = ""
			}
			list = append(list, currLocaleData{
				code: code, sym: sym, narrow: narrow, name: name,
				nameOne: nameOne, nameOther: nameOther,
			})
		}
		sort.Slice(list, func(i, j int) bool { return list[i].code < list[j].code })
		ld.num.currencies = list
	}
	return nil
}

func parseLocaleLists(r io.Reader, ld *localeData) error {
	var doc struct {
		Main map[string]struct {
			ListPatterns map[string]map[string]string `json:"listPatterns"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	keys := [9]string{
		"listPattern-type-standard", "listPattern-type-standard-short", "listPattern-type-standard-narrow",
		"listPattern-type-or", "listPattern-type-or-short", "listPattern-type-or-narrow",
		"listPattern-type-unit", "listPattern-type-unit-short", "listPattern-type-unit-narrow",
	}
	for _, body := range doc.Main {
		for i, k := range keys {
			m := body.ListPatterns[k]
			ld.lists[i] = [4]string{m["start"], m["middle"], m["end"], m["2"]}
		}
		ld.hasLs = true
	}
	return nil
}

func parseLocaleLayout(r io.Reader, ld *localeData) error {
	var doc struct {
		Main map[string]struct {
			Layout struct {
				Orientation struct {
					CharOrder string `json:"characterOrder"`
				} `json:"orientation"`
			} `json:"layout"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for _, body := range doc.Main {
		ld.rtl = body.Layout.Orientation.CharOrder == "right-to-left"
	}
	return nil
}

func parseLocaleDateFields(r io.Reader, ld *localeData) error {
	var doc struct {
		Main map[string]struct {
			Dates struct {
				Fields map[string]json.RawMessage `json:"fields"`
			} `json:"dates"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	disp := ensureDisp(ld)
	units := [8]string{"year", "quarter", "month", "week", "day", "hour", "minute", "second"}
	suffixes := [3]string{"", "-short", "-narrow"}
	dtFields := []string{"era", "year", "quarter", "month", "weekOfYear", "weekday", "day", "dayperiod", "hour", "minute", "second", "timeZoneName"}
	for _, body := range doc.Main {
		for _, f := range dtFields {
			if raw, ok := body.Dates.Fields[f]; ok {
				var fm struct {
					DisplayName string `json:"displayName"`
				}
				if json.Unmarshal(raw, &fm) == nil && fm.DisplayName != "" {
					key := f
					if f == "dayperiod" {
						key = "dayPeriod"
					}
					disp.dtField[key] = fm.DisplayName
				}
			}
		}
		for ui, u := range units {
			for si, suf := range suffixes {
				raw, ok := body.Dates.Fields[u+suf]
				if !ok {
					continue
				}
				var fm struct {
					DisplayName string            `json:"displayName"`
					RelM2       string            `json:"relative-type--2"`
					RelM1       string            `json:"relative-type--1"`
					Rel0        string            `json:"relative-type-0"`
					RelP1       string            `json:"relative-type-1"`
					RelP2       string            `json:"relative-type-2"`
					Future      map[string]string `json:"relativeTime-type-future"`
					Past        map[string]string `json:"relativeTime-type-past"`
				}
				if json.Unmarshal(raw, &fm) != nil {
					continue
				}
				rd := relUnitData{
					display: fm.DisplayName, relM2: fm.RelM2, relM1: fm.RelM1,
					rel0: fm.Rel0, relP1: fm.RelP1, relP2: fm.RelP2,
				}
				fillRelPlurals(fm.Future, &rd.future)
				fillRelPlurals(fm.Past, &rd.past)
				ld.rel[ui*3+si] = rd
			}
		}
		ld.hasRl = true
	}
	return nil
}

func fillRelPlurals(m map[string]string, dst *[6]string) {
	names := [6]string{"zero", "one", "two", "few", "many", "other"}
	for i, n := range names {
		dst[i] = m["relativeTimePattern-count-"+n]
	}
}

func parseLocaleUnits(r io.Reader, ld *localeData) error {
	var doc struct {
		Main map[string]struct {
			Units map[string]json.RawMessage `json:"units"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	ul := &unitLocaleData{compoundPer: "{0}/{1}", digitalSep: ":", units: map[string][3]unitStyleData{}}
	styles := [3]string{"long", "short", "narrow"}
	cats := [6]string{"zero", "one", "two", "few", "many", "other"}
	for _, body := range doc.Main {
		if raw, ok := body.Units["durationUnit-type-hm"]; ok {
			var dm map[string]string
			if json.Unmarshal(raw, &dm) == nil {
				if pat := dm["durationUnitPattern"]; strings.Contains(pat, ".") {
					ul.digitalSep = "."
				}
			}
		}
		for si, st := range styles {
			raw, ok := body.Units[st]
			if !ok {
				continue
			}
			var stMap map[string]json.RawMessage
			if json.Unmarshal(raw, &stMap) != nil {
				continue
			}
			if st == "short" {
				if praw, ok := stMap["per"]; ok {
					var pm map[string]string
					if json.Unmarshal(praw, &pm) == nil && pm["compoundUnitPattern"] != "" {
						ul.compoundPer = pm["compoundUnitPattern"]
					}
				}
			}
			for cldrKey, simple := range sanctionedUnits {
				if !tier1DispLocales[ld.tag] && !strings.HasPrefix(cldrKey, "duration-") && simple != "meter" && simple != "kilometer" && simple != "kilogram" && simple != "celsius" && simple != "fahrenheit" && simple != "liter" && simple != "percent" && simple != "byte" && simple != "kilobyte" && simple != "megabyte" && simple != "gigabyte" {
					continue
				}
				uraw, ok := stMap[cldrKey]
				if !ok {
					continue
				}
				var um map[string]string
				if json.Unmarshal(uraw, &um) != nil {
					continue
				}
				arr := ul.units[simple]
				us := unitStyleData{per: um["perUnitPattern"]}
				for ci, cn := range cats {
					us.pat[ci] = um["unitPattern-count-"+cn]
				}
				arr[si] = us
				ul.units[simple] = arr
			}
		}
	}
	ld.units = ul
	return nil
}

func parseLocaleDisplayNames(r io.Reader, ld *localeData, file string) error {
	var doc struct {
		Main map[string]struct {
			Names struct {
				Languages   map[string]string            `json:"languages"`
				Scripts     map[string]string            `json:"scripts"`
				Territories map[string]string            `json:"territories"`
				Types       map[string]map[string]string `json:"types"`
			} `json:"localeDisplayNames"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	disp := ensureDisp(ld)
	isTier1 := tier1DispLocales[ld.tag]
	for _, body := range doc.Main {
		switch file {
		case "languages.json":
			for k, v := range body.Names.Languages {
				if strings.Contains(k, "-alt-") {
					continue
				}
				if ld.tag == "en" || ld.tag == "und" {
					disp.lang[k] = v
				} else if isTier1 && (len(k) == 2 || k == "fil" || k == "yue" || k == "und" || k == "zh-Hans" || k == "zh-Hant" || k == "pt-BR" || k == "pt-PT" || k == "es-419" || k == "fr-CA" || k == "en-GB" || k == "en-US") {
					disp.lang[k] = v
				} else if !isTier1 && (k == ld.tag || k == "en" || k == "zh" || k == "es" || k == "fr" || k == "de" || k == "ja" || k == "ar" || k == "ru" || k == "pt" || k == "hi") {
					disp.lang[k] = v
				}
			}
		case "scripts.json":
			for k, v := range body.Names.Scripts {
				if strings.Contains(k, "-alt-") {
					continue
				}
				if isTier1 || k == "Latn" || k == "Arab" || k == "Cyrl" || k == "Deva" || k == "Grek" || k == "Hans" || k == "Hant" || k == "Hebr" || k == "Jpan" || k == "Kore" || k == "Thai" || k == "Zzzz" {
					disp.script[k] = v
				}
			}
		case "territories.json":
			for k, v := range body.Names.Territories {
				if strings.Contains(k, "-alt-") {
					continue
				}
				if isTier1 || coreDispRegions[k] {
					disp.region[k] = v
				}
			}
		case "localeDisplayNames.json":
			for k, v := range body.Names.Types["calendar"] {
				if k == "gregorian" {
					k = "gregory"
				}
				disp.calendar[k] = v
			}
		}
	}
	return nil
}

func parseLocaleCalendar(r io.Reader, ld *localeData, cldrCal, canon string) error {
	var doc struct {
		Main map[string]struct {
			Dates struct {
				Calendars map[string]json.RawMessage `json:"calendars"`
			} `json:"dates"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for _, body := range doc.Main {
		raw, ok := body.Dates.Calendars[cldrCal]
		if !ok {
			continue
		}
		var cal struct {
			Months struct {
				Format map[string]map[string]string `json:"format"`
			} `json:"months"`
			MonthPatterns struct {
				Format  map[string]map[string]string `json:"format"`
				Numeric struct {
					All struct {
						Leap string `json:"leap"`
					} `json:"all"`
				} `json:"numeric"`
			} `json:"monthPatterns"`
			Days struct {
				Format map[string]map[string]string `json:"format"`
			} `json:"days"`
			DayPeriods struct {
				Format map[string]map[string]string `json:"format"`
			} `json:"dayPeriods"`
			Eras struct {
				EraNames  map[string]string `json:"eraNames"`
				EraAbbr   map[string]string `json:"eraAbbr"`
				EraNarrow map[string]string `json:"eraNarrow"`
			} `json:"eras"`
			DateFormats     map[string]any `json:"dateFormats"`
			TimeFormats     map[string]any `json:"timeFormats"`
			DateTimeFormats struct {
				Full             any                        `json:"full"`
				Long             any                        `json:"long"`
				Medium           any                        `json:"medium"`
				Short            any                        `json:"short"`
				AvailableFormats map[string]string          `json:"availableFormats"`
				IntervalFormats  map[string]json.RawMessage `json:"intervalFormats"`
			} `json:"dateTimeFormats"`
		}
		if json.Unmarshal(raw, &cal) != nil {
			continue
		}
		cd := &calLocaleData{avail: map[string]string{}, intervals: map[string]string{}}
		styleKeys := [4]string{"full", "long", "medium", "short"}
		for i, sk := range styleKeys {
			cd.datePats[i] = extractPatternStr(cal.DateFormats[sk])
			cd.timePats[i] = extractPatternStr(cal.TimeFormats[sk])
		}
		cd.dtPats[0] = extractPatternStr(cal.DateTimeFormats.Full)
		cd.dtPats[1] = extractPatternStr(cal.DateTimeFormats.Long)
		cd.dtPats[2] = extractPatternStr(cal.DateTimeFormats.Medium)
		cd.dtPats[3] = extractPatternStr(cal.DateTimeFormats.Short)
		cd.amW = cal.DayPeriods.Format["wide"]["am"]
		cd.pmW = cal.DayPeriods.Format["wide"]["pm"]
		cd.amA = cal.DayPeriods.Format["abbreviated"]["am"]
		cd.pmA = cal.DayPeriods.Format["abbreviated"]["pm"]
		cd.amN = cal.DayPeriods.Format["narrow"]["am"]
		cd.pmN = cal.DayPeriods.Format["narrow"]["pm"]
		wkeys := [7]string{"sun", "mon", "tue", "wed", "thu", "fri", "sat"}
		for i, wk := range wkeys {
			cd.wdW[i] = cal.Days.Format["wide"][wk]
			cd.wdA[i] = cal.Days.Format["abbreviated"][wk]
			cd.wdN[i] = cal.Days.Format["narrow"][wk]
		}
		maxM := 12
		if _, ok := cal.Months.Format["wide"]["13"]; ok {
			maxM = 13
		}
		for m := 1; m <= maxM; m++ {
			ms := strconv.Itoa(m)
			cd.monthsW = append(cd.monthsW, cal.Months.Format["wide"][ms])
			cd.monthsA = append(cd.monthsA, cal.Months.Format["abbreviated"][ms])
			cd.monthsN = append(cd.monthsN, cal.Months.Format["narrow"][ms])
		}
		if canon == "japanese" {
			for _, ek := range []string{"232", "233", "234", "235", "236"} {
				cd.erasW = append(cd.erasW, cal.Eras.EraNames[ek])
				cd.erasA = append(cd.erasA, cal.Eras.EraAbbr[ek])
				cd.erasN = append(cd.erasN, cal.Eras.EraNarrow[ek])
			}
		} else {
			for e := 0; e <= 2; e++ {
				ek := strconv.Itoa(e)
				w, ok1 := cal.Eras.EraNames[ek]
				a, ok2 := cal.Eras.EraAbbr[ek]
				n, ok3 := cal.Eras.EraNarrow[ek]
				if !ok1 && !ok2 && !ok3 {
					break
				}
				cd.erasW = append(cd.erasW, w)
				cd.erasA = append(cd.erasA, a)
				cd.erasN = append(cd.erasN, n)
			}
		}
		for skel, pat := range cal.DateTimeFormats.AvailableFormats {
			if !strings.Contains(skel, "-alt-") {
				cd.avail[skel] = pat
			}
		}
		completeWeekdayDate(cd.avail)
		// '@' cannot begin an LDML skeleton. Store the leap patterns in
		// the existing DATE record. Most text widths use the numeric form.
		if leap := cal.MonthPatterns.Numeric.All.Leap; leap != "" && (canon == "chinese" || canon == "dangi") {
			cd.avail["@leap"] = leap
			for _, width := range []string{"wide", "abbreviated", "narrow"} {
				if pat := cal.MonthPatterns.Format[width]["leap"]; pat != "" && pat != leap {
					cd.avail["@leap-"+width] = pat
				}
			}
		}
		for ik, iraw := range cal.DateTimeFormats.IntervalFormats {
			if ik == "intervalFormatFallback" {
				_ = json.Unmarshal(iraw, &cd.intervalFallback)
				continue
			}
			if !tier1DispLocales[ld.tag] || canon != "gregory" {
				continue
			}
			var sub map[string]string
			if json.Unmarshal(iraw, &sub) == nil {
				for diff, pat := range sub {
					cd.intervals[ik+"|"+diff] = pat
				}
			}
		}
		ld.cals[canon] = cd
	}
	return nil
}

func extractPatternStr(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case map[string]any:
		if s, ok := x["_value"].(string); ok {
			return s
		}
	}
	return ""
}

func parseLocaleTzNames(r io.Reader, ld *localeData) error {
	var doc struct {
		Main map[string]struct {
			Dates struct {
				TZN struct {
					HourFormat  string `json:"hourFormat"`
					GmtFormat   string `json:"gmtFormat"`
					GmtZero     string `json:"gmtZeroFormat"`
					RegionFmt   string `json:"regionFormat"`
					RegionDst   string `json:"regionFormat-type-daylight"`
					RegionStd   string `json:"regionFormat-type-standard"`
					FallbackFmt string `json:"fallbackFormat"`
					Metazone    map[string]struct {
						Long  map[string]string `json:"long"`
						Short map[string]string `json:"short"`
					} `json:"metazone"`
					Zone map[string]any `json:"zone"`
				} `json:"timeZoneNames"`
			} `json:"dates"`
		} `json:"main"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for _, body := range doc.Main {
		tzn := body.Dates.TZN
		isTier1 := tier1DispLocales[ld.tag]
		td := &tzLocaleData{
			hourFmt: tzn.HourFormat, gmtFmt: tzn.GmtFormat, gmtZero: tzn.GmtZero,
			regFmt: tzn.RegionFmt, regDst: tzn.RegionDst, regStd: tzn.RegionStd,
			fallbackFmt: tzn.FallbackFmt, mzs: map[string]tzMzNames{}, cities: map[string]string{},
		}
		for mz, mv := range tzn.Metazone {
			if !isTier1 && mz != "GMT" && !strings.HasPrefix(mz, "America_") && !strings.HasPrefix(mz, "Europe_") && !strings.HasPrefix(mz, "Asia_") && !strings.HasPrefix(mz, "Australia_") && mz != "Japan" && mz != "China" && mz != "Korea" && mz != "India" && mz != "Brasilia" && mz != "Moscow" && mz != "Arabian" {
				continue
			}
			td.mzs[mz] = tzMzNames{
				longStd: mv.Long["standard"], longDst: mv.Long["daylight"], longGen: mv.Long["generic"],
				shortStd: mv.Short["standard"], shortDst: mv.Short["daylight"], shortGen: mv.Short["generic"],
			}
		}
		if ld.tag == "en" || ld.tag == "und" {
			var walkCity func(prefix string, node any)
			walkCity = func(prefix string, node any) {
				m, ok := node.(map[string]any)
				if !ok {
					return
				}
				if city, ok := m["exemplarCity"].(string); ok && prefix != "" {
					td.cities[prefix] = city
				}
				for k, v := range m {
					if k == "exemplarCity" || k == "long" || k == "short" || strings.HasPrefix(k, "_") {
						continue
					}
					next := k
					if prefix != "" {
						next = prefix + "/" + k
					}
					walkCity(next, v)
				}
			}
			walkCity("", tzn.Zone)
		}
		ld.tz = td
	}
	return nil
}

func filterCLDRMinimal(full *cldrBundle) *cldrBundle {
	minLocs := map[string]bool{"und": true, "en": true, "en-001": true, "en-GB": true}
	out := &cldrBundle{
		parentMap: full.parentMap, likelySubtags: map[string]string{}, aliasLang: map[string]string{},
		aliasScript: full.aliasScript, aliasRegion: map[string]string{}, aliasVariant: full.aliasVariant,
		aliasSubdiv: map[string]string{}, aliasZone: map[string]string{}, weekData: full.weekData,
		timeData: full.timeData, calPref: full.calPref, rtlScripts: full.rtlScripts,
		bcp47Cal: full.bcp47Cal, bcp47Co: full.bcp47Co, bcp47Nu: full.bcp47Nu,
		numSystems: full.numSystems, pluralsCard: map[string][]byte{}, pluralsOrd: map[string][]byte{},
		pluralRanges: map[string][36]uint8{}, currFracs: full.currFracs, zoneToMz: map[string]string{},
		locData: map[string]*localeData{},
	}
	for _, k := range []string{"und", "en", "en-GB", "en-US", "de", "fr", "es", "it", "pt", "nl", "ru", "ja", "ko", "zh", "zh-Hans", "zh-Hant", "zh-TW", "zh-HK", "ar", "he", "hi", "th", "tr", "pl", "sv", "und-US", "und-GB", "und-DE", "und-FR", "und-JP", "und-CN", "und-TW", "und-KR", "und-IN", "und-BR", "und-Arab", "und-Cyrl", "und-Hans", "und-Hant", "und-Hebr", "und-Jpan", "und-Kore"} {
		if v, ok := full.likelySubtags[k]; ok {
			out.likelySubtags[k] = v
		}
	}
	for _, k := range []string{"iw", "in", "ji", "mo", "tl", "sh", "cmn", "no"} {
		if v, ok := full.aliasLang[k]; ok {
			out.aliasLang[k] = v
		}
	}
	for _, k := range []string{"BU", "DD", "FX", "SU", "TP", "UK", "YD", "YU", "ZR"} {
		if v, ok := full.aliasRegion[k]; ok {
			out.aliasRegion[k] = v
		}
	}
	for _, lang := range []string{"und", "root", "en", "de", "fr", "es", "ja", "zh", "ko", "ar", "ru", "pl"} {
		if v, ok := full.pluralsCard[lang]; ok {
			out.pluralsCard[lang] = v
		}
		if v, ok := full.pluralsOrd[lang]; ok {
			out.pluralsOrd[lang] = v
		}
		if v, ok := full.pluralRanges[lang]; ok {
			out.pluralRanges[lang] = v
		}
	}
	for _, z := range []string{"America/New_York", "America/Chicago", "America/Denver", "America/Los_Angeles", "Europe/London", "Europe/Paris", "Europe/Berlin", "Asia/Tokyo", "Asia/Shanghai", "Asia/Kolkata", "Australia/Sydney", "Etc/UTC"} {
		if mz, ok := full.zoneToMz[z]; ok {
			out.zoneToMz[z] = mz
		}
	}
	for tag := range minLocs {
		if ld, ok := full.locData[tag]; ok {
			cp := *ld
			if cp.num != nil {
				nc := *cp.num
				nc.currencies = nil
				for _, c := range cp.num.currencies {
					if c.code == "USD" || c.code == "EUR" || c.code == "GBP" || c.code == "JPY" || c.code == "CNY" || c.code == "CAD" || c.code == "AUD" || c.code == "CHF" || c.code == "INR" {
						nc.currencies = append(nc.currencies, c)
					}
				}
				cp.num = &nc
			}
			cp.disp = nil
			if cp.tz != nil {
				tc := *cp.tz
				tc.cities = nil
				cp.tz = &tc
			}
			// Keep only gregory in minimal profile to stay <120 KiB.
			if g := cp.cals["gregory"]; g != nil {
				cp.cals = map[string]*calLocaleData{"gregory": g}
			}
			out.locData[tag] = &cp
			out.locales = append(out.locales, tag)
		}
	}
	sort.Strings(out.locales)
	return out
}
