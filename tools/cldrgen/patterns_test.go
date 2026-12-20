// Why: an exact pattern can be absent even when CLDR supplies the local
// ordering and punctuation. The era indices must agree with the reader.
// What: tests for generated weekday skeletons and pre-Meiji era names.
// How: small tables exercise narrow fields, quoted text and all era widths.

package main

import (
	"slices"
	"testing"
)

func TestCompleteWeekdayDate(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		avail map[string]string
		want  string
	}{
		{map[string]string{"MMMMEEEEd": "d MMMM, EEEE", "MMMEd": "wrong"}, "d MMMM, EEEE"},
		{map[string]string{"MMMEd": "E, MMM d", "MMMMEd": "E, d. MMMM"}, "EEEE, d. MMMM"},
		{map[string]string{"MMMEd": "M月d日(E)", "MMMEEEEd": "M月d日EEEE"}, "M月d日EEEE"},
		{map[string]string{"MMMEd": "E, d MMM"}, "EEEE, d MMMM"},
		{map[string]string{"MMMEd": "EEE 'E MMM' ''d LLL"}, "EEEE 'E MMM' ''d LLLL"},
		{map[string]string{"MEd": "E, M/d"}, ""},
	} {
		completeWeekdayDate(tc.avail)
		if got := tc.avail["MMMMEEEEd"]; got != tc.want {
			t.Errorf("expanded %q, want %q", got, tc.want)
		}
	}
}

func TestCompleteJapaneseEras(t *testing.T) {
	t.Parallel()
	modern := func() []string { return []string{"Meiji", "Taisho", "Showa", "Heisei", "Reiwa"} }
	j := &calLocaleData{erasW: modern(), erasA: modern(), erasN: modern()}
	g := &calLocaleData{erasW: []string{"Before Christ", "Anno Domini"}, erasA: []string{"BC", "AD"}, erasN: []string{"B", "A"}}
	cals := map[string]*calLocaleData{"japanese": j, "gregory": g}
	completeJapaneseEras(cals)
	completeJapaneseEras(cals)
	if !slices.Equal(j.erasW, append(modern(), g.erasW...)) ||
		!slices.Equal(j.erasA, append(modern(), g.erasA...)) ||
		!slices.Equal(j.erasN, append(modern(), g.erasN...)) {
		t.Fatalf("Japanese era names at three widths: %q, %q, %q", j.erasW, j.erasA, j.erasN)
	}
}
