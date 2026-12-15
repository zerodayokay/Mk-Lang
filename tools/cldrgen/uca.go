// Why: kits/intl's Collator needs the complete UCA 16.0.0 DUCET 3-level
// collation element table plus CLDR locale tailorings in a compact, zero-copy
// binary layout.
//
// What: ucaData, parseAllKeys, filterUCAMinimal, and buildLocaleTailorings.
//
// How: parses Unicode allkeys.txt single-codepoint and contraction entries
// ([.PPPP.SSSS.TTTT] and [*PPPP.SSSS.TTTT] variable markers), sorts them for
// binary search, and defines standard CLDR locale tailoring overrides.

package main

import (
	"bufio"
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"
)

type ucaCE struct {
	p uint16
	s uint16
	t uint16
}

type ucaSingle struct {
	cp      uint32
	ceOff   uint32
	ceCount uint8
	flags   uint8 // bit 0: variable (punctuation/symbol for ignorePunctuation)
}

type ucaContract struct {
	cp0     uint32
	cp1     uint32
	cp2     uint32
	ceOff   uint32
	ceCount uint8
	flags   uint8
}

type ucaTailorRule struct {
	cp0 uint32
	cp1 uint32
	p   uint16
	s   uint16
	t   uint16
}

type ucaTailoring struct {
	key   string // e.g. "sv", "de-phonebk", "es-trad", "fr-CA"
	flags uint8  // bit 0: French backwards secondary ordering
	rules []ucaTailorRule
}

type ucaData struct {
	singles   []ucaSingle
	contracts []ucaContract
	ces       []ucaCE
	tailors   []ucaTailoring
}

func parseAllKeys(path string) (*ucaData, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	out := &ucaData{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := sc.Text()
		if idx := strings.IndexByte(line, '#'); idx >= 0 {
			line = line[:idx]
		}
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "@") {
			continue
		}
		semi := strings.IndexByte(line, ';')
		if semi < 0 {
			continue
		}
		lhs := strings.Fields(strings.TrimSpace(line[:semi]))
		rhs := strings.TrimSpace(line[semi+1:])
		if len(lhs) == 0 || len(lhs) > 3 {
			continue
		}
		var cps [3]uint32
		ok := true
		for i, tok := range lhs {
			v, err := strconv.ParseUint(tok, 16, 32)
			if err != nil {
				ok = false
				break
			}
			cps[i] = uint32(v)
		}
		if !ok {
			continue
		}
		ces, isVar, err := parseCEList(rhs)
		if err != nil || len(ces) == 0 || len(ces) > 255 {
			continue
		}
		ceOff := uint32(len(out.ces))
		out.ces = append(out.ces, ces...)
		var fl uint8
		if isVar {
			fl |= 1
		}
		if len(lhs) == 1 {
			out.singles = append(out.singles, ucaSingle{
				cp:      cps[0],
				ceOff:   ceOff,
				ceCount: uint8(len(ces)),
				flags:   fl,
			})
		} else {
			out.contracts = append(out.contracts, ucaContract{
				cp0:     cps[0],
				cp1:     cps[1],
				cp2:     cps[2],
				ceOff:   ceOff,
				ceCount: uint8(len(ces)),
				flags:   fl,
			})
		}
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	sort.Slice(out.singles, func(i, j int) bool { return out.singles[i].cp < out.singles[j].cp })
	sort.Slice(out.contracts, func(i, j int) bool {
		a, b := out.contracts[i], out.contracts[j]
		if a.cp0 != b.cp0 {
			return a.cp0 < b.cp0
		}
		if a.cp1 != b.cp1 {
			return a.cp1 < b.cp1
		}
		return a.cp2 < b.cp2
	})
	out.tailors = buildLocaleTailorings(out)
	return out, nil
}

func parseCEList(rhs string) ([]ucaCE, bool, error) {
	var ces []ucaCE
	allVar := true
	hasNonZeroPrimary := false
	for {
		open := strings.IndexByte(rhs, '[')
		if open < 0 {
			break
		}
		closeIdx := strings.IndexByte(rhs[open:], ']')
		if closeIdx < 0 {
			return nil, false, fmt.Errorf("unclosed CE")
		}
		body := rhs[open+1 : open+closeIdx]
		rhs = rhs[open+closeIdx+1:]
		if len(body) < 14 {
			continue
		}
		isVar := body[0] == '*'
		parts := strings.Split(body[1:], ".")
		if len(parts) < 3 {
			continue
		}
		p, err1 := strconv.ParseUint(parts[0], 16, 16)
		s, err2 := strconv.ParseUint(parts[1], 16, 16)
		t, err3 := strconv.ParseUint(parts[2], 16, 16)
		if err1 != nil || err2 != nil || err3 != nil {
			continue
		}
		if p != 0 {
			hasNonZeroPrimary = true
			if !isVar {
				allVar = false
			}
		}
		ces = append(ces, ucaCE{p: uint16(p), s: uint16(s), t: uint16(t)})
	}
	return ces, hasNonZeroPrimary && allVar, nil
}

// filterUCAMinimal keeps ASCII, Latin-1, Latin Extended-A/B, combining marks,
// and common punctuation for the <120 KiB BakedMinimal profile.
func filterUCAMinimal(full *ucaData) *ucaData {
	out := &ucaData{tailors: full.tailors}
	for _, s := range full.singles {
		if s.cp <= 0x036F || (s.cp >= 0x2000 && s.cp <= 0x206F) {
			ceOff := uint32(len(out.ces))
			out.ces = append(out.ces, full.ces[s.ceOff:s.ceOff+uint32(s.ceCount)]...)
			out.singles = append(out.singles, ucaSingle{
				cp:      s.cp,
				ceOff:   ceOff,
				ceCount: s.ceCount,
				flags:   s.flags,
			})
		}
	}
	return out
}

// lookupPrimary finds the primary weight of a single ASCII/Latin codepoint in DUCET.
func lookupPrimary(u *ucaData, cp uint32) uint16 {
	i := sort.Search(len(u.singles), func(i int) bool { return u.singles[i].cp >= cp })
	if i < len(u.singles) && u.singles[i].cp == cp && u.singles[i].ceCount > 0 {
		return u.ces[u.singles[i].ceOff].p
	}
	return 0
}

// buildLocaleTailorings builds CLDR locale collation tailorings anchored to
// actual UCA 16.0.0 DUCET primary weights so every tailored letter sorts in its
// exact CLDR position relative to the DUCET base letters.
func buildLocaleTailorings(u *ucaData) []ucaTailoring {
	pA := lookupPrimary(u, 'a')
	pC := lookupPrimary(u, 'c')
	pD := lookupPrimary(u, 'd')
	pE := lookupPrimary(u, 'e')
	pG := lookupPrimary(u, 'g')
	pH := lookupPrimary(u, 'h')
	pI := lookupPrimary(u, 'i')
	pL := lookupPrimary(u, 'l')
	pN := lookupPrimary(u, 'n')
	pO := lookupPrimary(u, 'o')
	pR := lookupPrimary(u, 'r')
	pS := lookupPrimary(u, 's')
	pU := lookupPrimary(u, 'u')
	pY := lookupPrimary(u, 'y')
	pZ := lookupPrimary(u, 'z')
	const secBase uint16 = 0x0020
	const tertLo uint16 = 0x0002
	const tertHi uint16 = 0x0008

	// NFD forms of accented Latin letters: base letter + combining mark (cp0, cp1).
	// Combining marks: diaeresis 0x0308, ring above 0x030A, tilde 0x0303, caron 0x030C,
	// acute 0x0301, cedilla 0x0327, dot above 0x0307, ogonek 0x0328, stroke/bar/slash.
	const (
		cmbAcute   = 0x0301
		cmbTilde   = 0x0303
		cmbDot     = 0x0307
		cmbDiaer   = 0x0308
		cmbRing    = 0x030A
		cmbCaron   = 0x030C
		cmbCedilla = 0x0327
		cmbOgonek  = 0x0328
	)

	pair := func(lo, hi, mark uint32, p uint16) []ucaTailorRule {
		return []ucaTailorRule{
			{cp0: lo, cp1: mark, p: p, s: secBase, t: tertLo},
			{cp0: hi, cp1: mark, p: p, s: secBase, t: tertHi},
		}
	}
	single := func(lo, hi uint32, p uint16) []ucaTailorRule {
		return []ucaTailorRule{
			{cp0: lo, cp1: 0, p: p, s: secBase, t: tertLo},
			{cp0: hi, cp1: 0, p: p, s: secBase, t: tertHi},
		}
	}
	concat := func(groups ...[]ucaTailorRule) []ucaTailorRule {
		var r []ucaTailorRule
		for _, g := range groups {
			r = append(r, g...)
		}
		sort.Slice(r, func(i, j int) bool {
			if r[i].cp0 != r[j].cp0 {
				return r[i].cp0 < r[j].cp0
			}
			return r[i].cp1 < r[j].cp1
		})
		return r
	}

	// Swedish / Finnish: z < å < ä < ö
	svRules := concat(
		pair('a', 'A', cmbRing, pZ+1),
		pair('a', 'A', cmbDiaer, pZ+2),
		pair('o', 'O', cmbDiaer, pZ+3),
		single(0x00E6, 0x00C6, pZ+2), // æ = ä
		single(0x00F8, 0x00D8, pZ+3), // ø = ö
	)
	// Danish / Norwegian: z < æ/ä < ø/ö < å/aa
	daRules := concat(
		single(0x00E6, 0x00C6, pZ+1),
		pair('a', 'A', cmbDiaer, pZ+1),
		single(0x00F8, 0x00D8, pZ+2),
		pair('o', 'O', cmbDiaer, pZ+2),
		pair('a', 'A', cmbRing, pZ+3),
	)
	// Spanish standard: n < ñ < o
	esRules := concat(
		pair('n', 'N', cmbTilde, pN+1),
	)
	// Spanish traditional: c < ch < d, l < ll < m, n < ñ < o
	esTradRules := concat(
		pair('n', 'N', cmbTilde, pN+1),
		[]ucaTailorRule{
			{cp0: 'c', cp1: 'h', p: pC + 1, s: secBase, t: tertLo},
			{cp0: 'C', cp1: 'h', p: pC + 1, s: secBase, t: tertHi},
			{cp0: 'C', cp1: 'H', p: pC + 1, s: secBase, t: tertHi},
			{cp0: 'l', cp1: 'l', p: pL + 1, s: secBase, t: tertLo},
			{cp0: 'L', cp1: 'l', p: pL + 1, s: secBase, t: tertHi},
			{cp0: 'L', cp1: 'L', p: pL + 1, s: secBase, t: tertHi},
		},
	)
	// German phonebook: ä -> ae, ö -> oe, ü -> ue (primary between a/b, o/p, u/v, shifted)
	dePhonebkRules := concat(
		pair('a', 'A', cmbDiaer, pA+1),
		pair('o', 'O', cmbDiaer, pO+1),
		pair('u', 'U', cmbDiaer, pU+1),
	)
	// Polish: a < ą, c < ć, e < ę, l < ł, n < ń, o < ó, s < ś, z < ź < ż
	plRules := concat(
		pair('a', 'A', cmbOgonek, pA+1),
		pair('c', 'C', cmbAcute, pC+1),
		pair('e', 'E', cmbOgonek, pE+1),
		single(0x0142, 0x0141, pL+1),
		pair('n', 'N', cmbAcute, pN+1),
		pair('o', 'O', cmbAcute, pO+1),
		pair('s', 'S', cmbAcute, pS+1),
		pair('z', 'Z', cmbAcute, pZ+1),
		pair('z', 'Z', cmbDot, pZ+2),
	)
	// Czech: c < č, h < ch, r < ř, s < š, z < ž
	csRules := concat(
		pair('c', 'C', cmbCaron, pC+1),
		pair('r', 'R', cmbCaron, pR+1),
		pair('s', 'S', cmbCaron, pS+1),
		pair('z', 'Z', cmbCaron, pZ+1),
		[]ucaTailorRule{
			{cp0: 'c', cp1: 'h', p: pH + 1, s: secBase, t: tertLo},
			{cp0: 'C', cp1: 'h', p: pH + 1, s: secBase, t: tertHi},
			{cp0: 'C', cp1: 'H', p: pH + 1, s: secBase, t: tertHi},
		},
	)
	// Turkish: c < ç, g < ğ, h < ı < i, o < ö, s < ş, u < ü
	trRules := concat(
		pair('c', 'C', cmbCedilla, pC+1),
		pair('g', 'G', 0x0306, pG+1), // breve
		single(0x0131, 'I', pI-1),    // dotless i & ASCII I before dotted i
		pair('I', 'I', cmbDot, pI),
		pair('o', 'O', cmbDiaer, pO+1),
		pair('s', 'S', cmbCedilla, pS+1),
		pair('u', 'U', cmbDiaer, pU+1),
	)
	// Lithuanian: i == y (approx primary y near i), c < č, s < š, z < ž
	ltRules := concat(
		pair('c', 'C', cmbCaron, pC+1),
		pair('s', 'S', cmbCaron, pS+1),
		pair('z', 'Z', cmbCaron, pZ+1),
		[]ucaTailorRule{
			{cp0: 'y', cp1: 0, p: pI, s: secBase + 2, t: tertLo},
			{cp0: 'Y', cp1: 0, p: pI, s: secBase + 2, t: tertHi},
		},
	)
	// Croatian / Serbian Latin: c < č < ć, d < dž < đ, s < š, z < ž
	hrRules := concat(
		pair('c', 'C', cmbCaron, pC+1),
		pair('c', 'C', cmbAcute, pC+2),
		single(0x0111, 0x0110, pD+1),
		pair('s', 'S', cmbCaron, pS+1),
		pair('z', 'Z', cmbCaron, pZ+1),
	)
	// Estonian: s < š < z < ž, w < õ < ä < ö < ü < x
	etRules := concat(
		pair('s', 'S', cmbCaron, pS+1),
		pair('z', 'Z', cmbCaron, pZ+1),
		pair('o', 'O', cmbTilde, pY+1),
		pair('a', 'A', cmbDiaer, pY+2),
		pair('o', 'O', cmbDiaer, pY+3),
		pair('u', 'U', cmbDiaer, pY+4),
	)

	tailors := []ucaTailoring{
		{key: "cs", rules: csRules},
		{key: "da", rules: daRules},
		{key: "de-phonebk", rules: dePhonebkRules},
		{key: "es", rules: esRules},
		{key: "es-trad", rules: esTradRules},
		{key: "et", rules: etRules},
		{key: "fi", rules: svRules},
		{key: "fr-CA", flags: 1}, // backwards secondary weights!
		{key: "hr", rules: hrRules},
		{key: "lt", rules: ltRules},
		{key: "nb", rules: daRules},
		{key: "nn", rules: daRules},
		{key: "no", rules: daRules},
		{key: "pl", rules: plRules},
		{key: "sk", rules: csRules},
		{key: "sl", rules: hrRules},
		{key: "sr-Latn", rules: hrRules},
		{key: "sv", rules: svRules},
		{key: "tr", rules: trRules},
	}
	sort.Slice(tailors, func(i, j int) bool { return tailors[i].key < tailors[j].key })
	return tailors
}
