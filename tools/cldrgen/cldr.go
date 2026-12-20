// Why: kits/intl requires authoritative CLDR 47 supplemental metadata and
// per-locale formatting, calendar, unit, timezone, and display-name tables.
//
// What: cldrBundle types, fullLocaleSet, loadCLDR (single-pass tar.gz reader),
// and supplemental JSON parsers.
//
// How: streams cldr-json-47.0.0.tar.gz once, decoding supplemental JSONs and
// dispatching selected locale files to cldr_locale.go.

package main

import (
	"archive/tar"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sort"
	"strconv"
	"strings"
)

type weekInfoData struct {
	firstDay  uint8
	minDays   uint8
	wkndStart uint8
	wkndEnd   uint8
}

type timePrefData struct {
	preferred   uint8
	allowedMask uint8
}

type currFracData struct {
	digits     uint8
	cashDigits uint8
	cashRound  uint8
}

type numSymbolsData struct {
	ns      string
	decimal string
	group   string
	percent string
	plus    string
	minus   string
	approx  string
	exp     string
	inf     string
	nan     string
	timeSep string
}

type compactEntryData struct {
	pow10 uint8
	cat   uint8
	zeros uint8
	pat   string
}

type currLocaleData struct {
	code      string
	sym       string
	narrow    string
	name      string
	nameOne   string
	nameOther string
}

type numLocaleData struct {
	defaultNS    string
	minGrouping  uint8
	stdDec       string
	pct          string
	currStd      string
	currAcct     string
	sci          string
	rangePat     string
	symbols      []numSymbolsData
	compactShort []compactEntryData
	compactLong  []compactEntryData
	currencies   []currLocaleData
}

type relUnitData struct {
	display string
	relM2   string
	relM1   string
	rel0    string
	relP1   string
	relP2   string
	future  [6]string
	past    [6]string
}

type unitStyleData struct {
	per string
	pat [6]string
}

type unitLocaleData struct {
	compoundPer string
	digitalSep  string
	units       map[string][3]unitStyleData
}

type calLocaleData struct {
	datePats         [4]string
	timePats         [4]string
	dtPats           [4]string
	amW, pmW         string
	amA, pmA         string
	amN, pmN         string
	wdW, wdA, wdN    [7]string
	monthsW          []string
	monthsA          []string
	monthsN          []string
	erasW            []string
	erasA            []string
	erasN            []string
	avail            map[string]string
	intervalFallback string
	intervals        map[string]string
}

type tzMzNames struct {
	longStd, longDst, longGen    string
	shortStd, shortDst, shortGen string
}

type tzLocaleData struct {
	hourFmt     string
	gmtFmt      string
	gmtZero     string
	regFmt      string
	regDst      string
	regStd      string
	fallbackFmt string
	mzs         map[string]tzMzNames
	cities      map[string]string
}

type dispLocaleData struct {
	lang     map[string]string
	script   map[string]string
	region   map[string]string
	currency map[string]string
	calendar map[string]string
	dtField  map[string]string
}

type localeData struct {
	tag   string
	rtl   bool
	num   *numLocaleData
	lists [9][4]string
	hasLs bool
	rel   [24]relUnitData
	hasRl bool
	units *unitLocaleData
	disp  *dispLocaleData
	cals  map[string]*calLocaleData
	tz    *tzLocaleData
}

type cldrBundle struct {
	locales       []string
	parentMap     map[string]string
	likelySubtags map[string]string
	aliasLang     map[string]string
	aliasScript   map[string]string
	aliasRegion   map[string]string
	aliasVariant  map[string]string
	aliasSubdiv   map[string]string
	aliasZone     map[string]string
	weekData      map[string]weekInfoData
	timeData      map[string]timePrefData
	calPref       map[string]string
	rtlScripts    []string
	bcp47Cal      []string
	bcp47Co       []string
	bcp47Nu       []string
	numSystems    map[string]string
	pluralsCard   map[string][]byte
	pluralsOrd    map[string][]byte
	pluralRanges  map[string][36]uint8
	currFracs     map[string]currFracData
	zoneToMz      map[string]string
	locData       map[string]*localeData
}

func fullLocaleSet() map[string]bool {
	list := []string{
		"und", "en", "en-001", "en-AU", "en-CA", "en-GB", "en-IN", "en-NZ", "en-SG", "en-ZA",
		"af", "am", "ar", "ar-AE", "ar-DZ", "ar-EG", "ar-IQ", "ar-MA", "ar-SA", "ar-TN",
		"as", "az", "be", "bg", "bn", "bn-IN", "bs", "ca", "cs", "cy", "da",
		"de", "de-AT", "de-CH", "el",
		"es", "es-419", "es-AR", "es-CL", "es-CO", "es-MX", "es-PE", "es-US",
		"et", "eu", "fa", "fa-AF", "fi", "fil",
		"fr", "fr-BE", "fr-CA", "fr-CH",
		"ga", "gd", "gl", "gu", "he", "hi", "hi-Latn", "hr", "hu", "hy",
		"id", "is", "it", "it-CH", "ja", "jv", "ka", "kk", "km", "kn", "ko", "ky",
		"lo", "lt", "lv", "mk", "ml", "mn", "mr", "ms", "my",
		"nb", "ne", "nl", "nl-BE", "nn", "no", "or", "pa", "pl", "ps",
		"pt", "pt-PT", "ro", "ru", "sd", "si", "sk", "sl", "sq", "sr", "sr-Latn",
		"sv", "sw", "ta", "te", "th", "tk", "tr", "uk", "ur", "ur-IN", "uz", "vi",
		"yue", "yue-Hans", "zh", "zh-Hans", "zh-Hant", "zh-Hant-HK", "zh-Hant-MO", "zh-SG", "zu",
	}
	m := make(map[string]bool, len(list))
	for _, s := range list {
		m[s] = true
	}
	return m
}

func loadCLDR(tarGzPath string, wantLocales map[string]bool) (*cldrBundle, error) {
	f, err := os.Open(tarGzPath)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return nil, err
	}
	defer gz.Close()

	b := &cldrBundle{
		parentMap:     map[string]string{},
		likelySubtags: map[string]string{},
		aliasLang:     map[string]string{},
		aliasScript:   map[string]string{},
		aliasRegion:   map[string]string{},
		aliasVariant:  map[string]string{},
		aliasSubdiv:   map[string]string{},
		aliasZone:     map[string]string{},
		weekData:      map[string]weekInfoData{},
		timeData:      map[string]timePrefData{},
		calPref:       map[string]string{},
		rtlScripts:    []string{"Adlm", "Arab", "Hebr", "Mand", "Mend", "Nkoo", "Rohg", "Samr", "Syrc", "Thaa", "Yezi"},
		numSystems:    map[string]string{},
		pluralsCard:   map[string][]byte{},
		pluralsOrd:    map[string][]byte{},
		pluralRanges:  map[string][36]uint8{},
		currFracs:     map[string]currFracData{},
		zoneToMz:      map[string]string{},
		locData:       map[string]*localeData{},
	}
	getLoc := func(tag string) *localeData {
		ld := b.locData[tag]
		if ld == nil {
			ld = &localeData{tag: tag, cals: map[string]*calLocaleData{}}
			b.locData[tag] = ld
		}
		return ld
	}
	_ = getLoc("und")

	tr := tar.NewReader(gz)
	const prefix = "cldr-json-47.0.0/cldr-json/"
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
		if hdr.Typeflag != tar.TypeReg || !strings.HasPrefix(hdr.Name, prefix) {
			continue
		}
		rel := hdr.Name[len(prefix):]
		switch rel {
		case "cldr-core/supplemental/likelySubtags.json":
			err = parseLikelySubtags(tr, b)
		case "cldr-core/supplemental/aliases.json":
			err = parseAliases(tr, b)
		case "cldr-core/supplemental/plurals.json":
			err = parsePlurals(tr, b, false)
		case "cldr-core/supplemental/ordinals.json":
			err = parsePlurals(tr, b, true)
		case "cldr-core/supplemental/pluralRanges.json":
			err = parsePluralRanges(tr, b)
		case "cldr-core/supplemental/numberingSystems.json":
			err = parseNumberingSystems(tr, b)
		case "cldr-core/supplemental/weekData.json":
			err = parseWeekData(tr, b)
		case "cldr-core/supplemental/timeData.json":
			err = parseTimeData(tr, b)
		case "cldr-core/supplemental/calendarPreferenceData.json":
			err = parseCalPref(tr, b)
		case "cldr-core/supplemental/currencyData.json":
			err = parseCurrencyData(tr, b)
		case "cldr-core/supplemental/parentLocales.json":
			err = parseParentLocales(tr, b)
		case "cldr-core/supplemental/metaZones.json":
			err = parseMetaZones(tr, b)
		case "cldr-bcp47/bcp47/calendar.json":
			err = parseBcp47Keys(tr, "ca", &b.bcp47Cal)
		case "cldr-bcp47/bcp47/collation.json":
			err = parseBcp47Keys(tr, "co", &b.bcp47Co)
		case "cldr-bcp47/bcp47/number.json":
			err = parseBcp47Keys(tr, "nu", &b.bcp47Nu)
		default:
			err = handleLocaleFile(rel, tr, wantLocales, getLoc)
		}
		if err != nil {
			return nil, fmt.Errorf("%s: %w", rel, err)
		}
	}

	for _, ld := range b.locData {
		completeJapaneseEras(ld.cals)
	}
	if en := b.locData["en"]; en != nil {
		und := getLoc("und")
		if und.num == nil && en.num != nil {
			und.num = en.num
		}
		if !und.hasLs && en.hasLs {
			und.lists = en.lists
			und.hasLs = true
		}
		if !und.hasRl && en.hasRl {
			und.rel = en.rel
			und.hasRl = true
		}
		if und.units == nil && en.units != nil {
			und.units = en.units
		}
		if und.disp == nil && en.disp != nil {
			und.disp = en.disp
		}
		if und.tz == nil && en.tz != nil {
			und.tz = en.tz
		}
		for cal, cd := range en.cals {
			if und.cals[cal] == nil {
				und.cals[cal] = cd
			}
		}
	}

	for tag := range b.locData {
		b.locales = append(b.locales, tag)
	}
	sort.Strings(b.locales)
	sort.Strings(b.rtlScripts)
	return b, nil
}

func decodeJSON(r io.Reader, dst any) error {
	return json.NewDecoder(r).Decode(dst)
}

func parseLikelySubtags(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			LikelySubtags map[string]string `json:"likelySubtags"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for k, v := range doc.Supplemental.LikelySubtags {
		b.likelySubtags[k] = v
	}
	return nil
}

func parseAliases(r io.Reader, b *cldrBundle) error {
	type entry struct {
		Replacement string `json:"_replacement"`
	}
	var doc struct {
		Supplemental struct {
			Metadata struct {
				Alias struct {
					Lang   map[string]entry `json:"languageAlias"`
					Script map[string]entry `json:"scriptAlias"`
					Terr   map[string]entry `json:"territoryAlias"`
					Var    map[string]entry `json:"variantAlias"`
					Subdiv map[string]entry `json:"subdivisionAlias"`
					Zone   map[string]entry `json:"zoneAlias"`
				} `json:"alias"`
			} `json:"metadata"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	al := doc.Supplemental.Metadata.Alias
	for k, v := range al.Lang {
		if v.Replacement != "" {
			b.aliasLang[strings.ReplaceAll(k, "_", "-")] = strings.ReplaceAll(v.Replacement, "_", "-")
		}
	}
	for k, v := range al.Script {
		if v.Replacement != "" {
			b.aliasScript[k] = v.Replacement
		}
	}
	for k, v := range al.Terr {
		if v.Replacement != "" {
			b.aliasRegion[k] = v.Replacement
		}
	}
	for k, v := range al.Var {
		if v.Replacement != "" {
			b.aliasVariant[k] = v.Replacement
		}
	}
	for k, v := range al.Subdiv {
		if v.Replacement != "" {
			b.aliasSubdiv[k] = v.Replacement
		}
	}
	for k, v := range al.Zone {
		if v.Replacement != "" {
			b.aliasZone[k] = v.Replacement
		}
	}
	return nil
}

func parsePlurals(r io.Reader, b *cldrBundle, ordinal bool) error {
	var doc struct {
		Supplemental map[string]json.RawMessage `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	key := "plurals-type-cardinal"
	dst := b.pluralsCard
	if ordinal {
		key = "plurals-type-ordinal"
		dst = b.pluralsOrd
	}
	var table map[string]map[string]string
	if err := json.Unmarshal(doc.Supplemental[key], &table); err != nil {
		return err
	}
	for lang, rules := range table {
		code, err := compilePluralRules(rules)
		if err != nil {
			return fmt.Errorf("%s %s: %w", key, lang, err)
		}
		dst[lang] = code
	}
	return nil
}

func parsePluralRanges(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			Plurals map[string]map[string]string `json:"plurals"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for lang, rules := range doc.Supplemental.Plurals {
		var mat [36]uint8
		for i := range mat {
			mat[i] = uint8(i % 6)
		}
		for k, v := range rules {
			rest, ok := strings.CutPrefix(k, "pluralRange-start-")
			if !ok {
				continue
			}
			parts := strings.Split(rest, "-end-")
			if len(parts) != 2 {
				continue
			}
			c0, ok0 := pluralCategoryCode(parts[0])
			c1, ok1 := pluralCategoryCode(parts[1])
			cr, okr := pluralCategoryCode(v)
			if ok0 && ok1 && okr {
				mat[int(c0)*6+int(c1)] = cr
			}
		}
		b.pluralRanges[lang] = mat
	}
	return nil
}

func parseNumberingSystems(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			NumberingSystems map[string]struct {
				Type   string `json:"_type"`
				Digits string `json:"_digits"`
			} `json:"numberingSystems"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for name, ns := range doc.Supplemental.NumberingSystems {
		if ns.Type == "numeric" && ns.Digits != "" {
			b.numSystems[name] = ns.Digits
		}
	}
	return nil
}

func weekdayNum(s string) uint8 {
	switch s {
	case "mon":
		return 1
	case "tue":
		return 2
	case "wed":
		return 3
	case "thu":
		return 4
	case "fri":
		return 5
	case "sat":
		return 6
	case "sun":
		return 7
	default:
		return 1
	}
}

func parseWeekData(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			WeekData struct {
				MinDays      map[string]string `json:"minDays"`
				FirstDay     map[string]string `json:"firstDay"`
				WeekendStart map[string]string `json:"weekendStart"`
				WeekendEnd   map[string]string `json:"weekendEnd"`
			} `json:"weekData"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	wd := doc.Supplemental.WeekData
	regions := map[string]bool{}
	for k := range wd.MinDays {
		regions[k] = true
	}
	for k := range wd.FirstDay {
		regions[k] = true
	}
	for k := range wd.WeekendStart {
		regions[k] = true
	}
	for k := range wd.WeekendEnd {
		regions[k] = true
	}
	for reg := range regions {
		if strings.Contains(reg, "-alt-") {
			continue
		}
		info := weekInfoData{firstDay: 1, minDays: 1, wkndStart: 6, wkndEnd: 7}
		if s, ok := wd.FirstDay[reg]; ok {
			info.firstDay = weekdayNum(s)
		}
		if s, ok := wd.MinDays[reg]; ok {
			if n, err := strconv.Atoi(s); err == nil {
				info.minDays = uint8(n)
			}
		}
		if s, ok := wd.WeekendStart[reg]; ok {
			info.wkndStart = weekdayNum(s)
		}
		if s, ok := wd.WeekendEnd[reg]; ok {
			info.wkndEnd = weekdayNum(s)
		}
		b.weekData[reg] = info
	}
	return nil
}

func hcCode(sym string) (uint8, bool) {
	switch sym {
	case "H":
		return 0, true
	case "h":
		return 1, true
	case "K":
		return 2, true
	case "k":
		return 3, true
	default:
		return 0, false
	}
}

func parseTimeData(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			TimeData map[string]struct {
				Preferred string `json:"_preferred"`
				Allowed   string `json:"_allowed"`
			} `json:"timeData"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for k, v := range doc.Supplemental.TimeData {
		pref, ok := hcCode(v.Preferred)
		if !ok {
			pref = 0
		}
		var mask uint8
		for _, f := range strings.Fields(v.Allowed) {
			if len(f) > 0 {
				if c, ok := hcCode(f[:1]); ok {
					mask |= 1 << c
				}
			}
		}
		if mask == 0 {
			mask = 1 << pref
		}
		b.timeData[strings.ReplaceAll(k, "_", "-")] = timePrefData{preferred: pref, allowedMask: mask}
	}
	return nil
}

func parseCalPref(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			CalPref map[string][]string `json:"calendarPreferenceData"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for reg, list := range doc.Supplemental.CalPref {
		norm := make([]string, 0, len(list))
		for _, c := range list {
			if c == "gregorian" {
				c = "gregory"
			}
			norm = append(norm, c)
		}
		b.calPref[reg] = strings.Join(norm, ",")
	}
	return nil
}

func parseCurrencyData(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			CurrencyData struct {
				Fractions map[string]struct {
					Digits     string `json:"_digits"`
					CashDigits string `json:"_cashDigits"`
					CashRound  string `json:"_cashRounding"`
				} `json:"fractions"`
			} `json:"currencyData"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for code, fr := range doc.Supplemental.CurrencyData.Fractions {
		if len(code) != 3 {
			continue
		}
		d, _ := strconv.Atoi(fr.Digits)
		cd := d
		if fr.CashDigits != "" {
			cd, _ = strconv.Atoi(fr.CashDigits)
		}
		cr, _ := strconv.Atoi(fr.CashRound)
		b.currFracs[code] = currFracData{digits: uint8(d), cashDigits: uint8(cd), cashRound: uint8(cr)}
	}
	return nil
}

func parseParentLocales(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			ParentLocales struct {
				ParentLocale map[string]string `json:"parentLocale"`
			} `json:"parentLocales"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	for k, v := range doc.Supplemental.ParentLocales.ParentLocale {
		if v == "root" {
			v = "und"
		}
		b.parentMap[k] = v
	}
	return nil
}

func parseMetaZones(r io.Reader, b *cldrBundle) error {
	var doc struct {
		Supplemental struct {
			MetaZones struct {
				Info struct {
					Timezone map[string]any `json:"timezone"`
				} `json:"metazoneInfo"`
			} `json:"metaZones"`
		} `json:"supplemental"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	var walk func(prefix string, node any)
	walk = func(prefix string, node any) {
		switch v := node.(type) {
		case map[string]any:
			for k, child := range v {
				next := k
				if prefix != "" {
					next = prefix + "/" + k
				}
				walk(next, child)
			}
		case []any:
			var best string
			for _, item := range v {
				m, ok := item.(map[string]any)
				if !ok {
					continue
				}
				um, ok := m["usesMetazone"].(map[string]any)
				if !ok {
					continue
				}
				mz, _ := um["_mzone"].(string)
				to, _ := um["_to"].(string)
				if mz != "" && (to == "" || best == "") {
					best = mz
				}
			}
			if best != "" && prefix != "" {
				b.zoneToMz[prefix] = best
			}
		}
	}
	walk("", doc.Supplemental.MetaZones.Info.Timezone)
	return nil
}

func parseBcp47Keys(r io.Reader, key string, dst *[]string) error {
	var doc struct {
		Keyword struct {
			U map[string]map[string]any `json:"u"`
		} `json:"keyword"`
	}
	if err := decodeJSON(r, &doc); err != nil {
		return err
	}
	sub := doc.Keyword.U[key]
	var out []string
	for k := range sub {
		if strings.HasPrefix(k, "_") {
			continue
		}
		out = append(out, k)
	}
	sort.Strings(out)
	*dst = out
	return nil
}
