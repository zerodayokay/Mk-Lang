// Why: the pinned calendars omit some useful field widths and the modern
// Japanese record has no Gregorian eras for earlier dates.
// What: complete the records before making aliases or comparing parents.
// How: keep existing patterns, extend only the requested fields in nearby
// patterns, and append the local Gregorian names after the five modern eras.

package main

import "strings"

// The requested day has numeric width. Prefer a pattern with the same
// weekday width because its position may change with the width in Japanese.
// Retain numeric months with a unit suffix such as M月. Expanding that M
// into a localized month name would repeat the suffix.
func completeWeekdayDate(avail map[string]string) {
	const wide = "MMMMEEEEd"
	if avail[wide] != "" {
		return
	}
	for _, skel := range []string{"MMMEEEEd", "MMMMEd", "MMMEd"} {
		pat := avail[skel]
		if pat == "" {
			continue
		}
		var b strings.Builder
		quoted := false
		for i := 0; i < len(pat); {
			c := pat[i]
			if c == '\'' {
				quoted = !quoted
			}
			if quoted || c != 'E' && c != 'M' && c != 'L' {
				b.WriteByte(c)
				i++
				continue
			}
			end := i + 1
			for end < len(pat) && pat[end] == c {
				end++
			}
			if c == 'E' || end-i >= 3 {
				b.WriteString(strings.Repeat(string(c), 4))
			} else {
				b.WriteString(pat[i:end])
			}
			i = end
		}
		avail[wide] = b.String()
		return
	}
}

// The indices used by kits/intl/calendar are Meiji through Reiwa (0..4),
// followed by BCE and CE (5..6). Use the Gregorian strings from the same
// locale at all widths. Run once per locale, before sharing root tables.
func completeJapaneseEras(cals map[string]*calLocaleData) {
	j, g := cals["japanese"], cals["gregory"]
	if j == nil || g == nil || len(j.erasW) != 5 || len(g.erasW) < 2 {
		return
	}
	j.erasW = append(j.erasW, g.erasW[:2]...)
	j.erasA = append(j.erasA, g.erasA[:2]...)
	j.erasN = append(j.erasN, g.erasN[:2]...)
}
