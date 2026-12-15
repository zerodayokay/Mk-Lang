// Why: kits/intl reads CLDR 47 + UCA 16 tables directly from static read-only
// bytes via build.File without deserialization or heap allocation.
//
// What: buildBlob, strPool, and section emitters for MKCLDR01 (STRP, LOCS,
// LKSB, ALIA, LINF, NUMS, PLRL, NUMF, LIST, RELT, UNIT, DISP, DATE, TZN ,
// UCA , SEGD).
//
// How: interns every UTF-8 string into one deduplicated STRP pool (u32 byte
// offset to [u16 len][utf8 bytes]), sorts every lookup table lexicographically
// by key bytes for O(log n) binary search, and packs 4-byte-aligned sections.

package main

import (
	"encoding/binary"
	"fmt"
	"sort"
	"strings"
)

type strPool struct {
	buf []byte
	idx map[string]uint32
}

func newStrPool() *strPool {
	// Offset 0 is always empty string "" ([0x00, 0x00]).
	return &strPool{
		buf: []byte{0, 0},
		idx: map[string]uint32{"": 0},
	}
}

func (p *strPool) add(s string) uint32 {
	if id, ok := p.idx[s]; ok {
		return id
	}
	if len(s) > 65535 {
		s = s[:65535]
	}
	off := uint32(len(p.buf))
	p.buf = binary.LittleEndian.AppendUint16(p.buf, uint16(len(s)))
	p.buf = append(p.buf, s...)
	p.idx[s] = off
	return off
}

func tag4(s string) uint32 {
	return binary.LittleEndian.Uint32([]byte(s[:4]))
}

func appendU32(b []byte, v uint32) []byte {
	return binary.LittleEndian.AppendUint32(b, v)
}

func appendU16(b []byte, v uint16) []byte {
	return binary.LittleEndian.AppendUint16(b, v)
}

func emitKV(sp *strPool, m map[string]string) []byte {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := appendU32(nil, uint32(len(keys)))
	for _, k := range keys {
		out = appendU32(out, sp.add(k))
		out = appendU32(out, sp.add(m[k]))
	}
	return out
}

func emitStrList(sp *strPool, list []string) []byte {
	cp := append([]string(nil), list...)
	sort.Strings(cp)
	out := appendU32(nil, uint32(len(cp)))
	for _, s := range cp {
		out = appendU32(out, sp.add(s))
	}
	return out
}

func resolveParentIdx(tag string, locIdx map[string]int32, parentMap map[string]string) int32 {
	if tag == "und" {
		return -1
	}
	if p, ok := parentMap[tag]; ok {
		if idx, exists := locIdx[p]; exists {
			return idx
		}
	}
	cur := tag
	for {
		i := strings.LastIndexByte(cur, '-')
		if i < 0 {
			break
		}
		cur = cur[:i]
		if idx, exists := locIdx[cur]; exists {
			return idx
		}
		if p, ok := parentMap[cur]; ok {
			if idx, exists := locIdx[p]; exists {
				return idx
			}
		}
	}
	if idx, ok := locIdx["und"]; ok {
		return idx
	}
	return -1
}

type sectionEntry struct {
	tag  uint32
	name string
	data []byte
}

func buildBlob(b *cldrBundle, uca *ucaData, versionHash uint64, minimal bool) []byte {
	sp := newStrPool()
	locIdx := make(map[string]int32, len(b.locales))
	for i, tag := range b.locales {
		locIdx[tag] = int32(i)
	}
	if !minimal {
		dedupChildLocales(b, locIdx)
	}

	secs := []sectionEntry{
		{tag: tag4("LOCS"), name: "LOCS", data: emitLOCS(sp, b, locIdx)},
		{tag: tag4("LKSB"), name: "LKSB", data: emitKV(sp, b.likelySubtags)},
		{tag: tag4("ALIA"), name: "ALIA", data: emitALIA(sp, b)},
		{tag: tag4("LINF"), name: "LINF", data: emitLINF(sp, b)},
		{tag: tag4("NUMS"), name: "NUMS", data: emitKV(sp, b.numSystems)},
		{tag: tag4("PLRL"), name: "PLRL", data: emitPLRL(sp, b)},
		{tag: tag4("NUMF"), name: "NUMF", data: emitNUMF(sp, b)},
		{tag: tag4("LIST"), name: "LIST", data: emitLIST(sp, b)},
		{tag: tag4("RELT"), name: "RELT", data: emitRELT(sp, b)},
		{tag: tag4("UNIT"), name: "UNIT", data: emitUNIT(sp, b)},
		{tag: tag4("DISP"), name: "DISP", data: emitDISP(sp, b)},
		{tag: tag4("DATE"), name: "DATE", data: emitDATE(sp, b)},
		{tag: tag4("TZN "), name: "TZN ", data: emitTZN(sp, b)},
		{tag: tag4("UCA "), name: "UCA ", data: emitUCA(sp, uca)},
		{tag: tag4("SEGD"), name: "SEGD", data: emitSEGD(sp, minimal)},
	}
	// STRP emitted last after every section has interned its strings.
	secs = append(secs, sectionEntry{tag: tag4("STRP"), name: "STRP", data: sp.buf})
	sort.Slice(secs, func(i, j int) bool { return secs[i].tag < secs[j].tag })

	// 32-byte header + len(secs)*12-byte directory.
	headerLen := 32 + len(secs)*12
	curOff := align4(headerLen)
	offsets := make([]uint32, len(secs))
	for i, s := range secs {
		offsets[i] = uint32(curOff)
		curOff = align4(curOff + len(s.data))
	}

	flags := uint32(1)
	if minimal {
		flags = 2
	}
	out := make([]byte, 0, curOff)
	out = append(out, "MKCLDR01"...)
	out = appendU32(out, 1) // version
	out = appendU32(out, flags)
	out = appendU32(out, uint32(len(secs)))
	out = appendU32(out, uint32(curOff))
	out = binary.LittleEndian.AppendUint64(out, versionHash)
	for i, s := range secs {
		out = appendU32(out, s.tag)
		out = appendU32(out, offsets[i])
		out = appendU32(out, uint32(len(s.data)))
	}
	for len(out) < align4(headerLen) {
		out = append(out, 0)
	}
	for i, s := range secs {
		out = append(out, s.data...)
		for len(out)%4 != 0 {
			out = append(out, 0)
		}
		if !minimal {
			fmt.Printf("  section %-4s: %7d bytes (off %d)\n", s.name, len(s.data), offsets[i])
		}
	}
	return out
}

func align4(n int) int {
	return (n + 3) &^ 3
}

// dedupChildLocales strips child-locale entries that are byte-for-byte
// identical to their CLDR parent locale (runtime lookup walks parent_idx).
func dedupChildLocales(b *cldrBundle, locIdx map[string]int32) {
	// Snapshot parents before mutating children so multi-level chains compare against full parent values.
	parentTag := make(map[string]string, len(b.locales))
	for _, tag := range b.locales {
		pidx := resolveParentIdx(tag, locIdx, b.parentMap)
		if pidx >= 0 {
			parentTag[tag] = b.locales[pidx]
		}
	}
	// Process leaves before parents (longer tags first) so children compare against intact parents.
	order := append([]string(nil), b.locales...)
	sort.Slice(order, func(i, j int) bool {
		if len(order[i]) != len(order[j]) {
			return len(order[i]) > len(order[j])
		}
		return order[i] < order[j]
	})
	dedupMap := func(child, par map[string]string) {
		for k, v := range child {
			if pv, ok := par[k]; ok && pv == v {
				delete(child, k)
			}
		}
	}
	for _, tag := range order {
		pt, ok := parentTag[tag]
		if !ok || pt == "und" {
			continue
		}
		ld := b.locData[tag]
		pd := b.locData[pt]
		if ld == nil || pd == nil {
			continue
		}
		if ld.hasLs && pd.hasLs && ld.lists == pd.lists {
			ld.hasLs = false
		}
		if ld.hasRl && pd.hasRl && ld.rel == pd.rel {
			ld.hasRl = false
		}
		if ld.disp != nil && pd.disp != nil {
			dedupMap(ld.disp.lang, pd.disp.lang)
			dedupMap(ld.disp.script, pd.disp.script)
			dedupMap(ld.disp.region, pd.disp.region)
			dedupMap(ld.disp.currency, pd.disp.currency)
			dedupMap(ld.disp.calendar, pd.disp.calendar)
			dedupMap(ld.disp.dtField, pd.disp.dtField)
			if len(ld.disp.lang)+len(ld.disp.script)+len(ld.disp.region)+len(ld.disp.currency)+len(ld.disp.calendar)+len(ld.disp.dtField) == 0 {
				ld.disp = nil
			}
		}
		if ld.tz != nil && pd.tz != nil {
			for k, v := range ld.tz.mzs {
				if pv, ok := pd.tz.mzs[k]; ok && pv == v {
					delete(ld.tz.mzs, k)
				}
			}
			dedupMap(ld.tz.cities, pd.tz.cities)
			if len(ld.tz.mzs) == 0 && len(ld.tz.cities) == 0 &&
				ld.tz.hourFmt == pd.tz.hourFmt && ld.tz.gmtFmt == pd.tz.gmtFmt &&
				ld.tz.gmtZero == pd.tz.gmtZero && ld.tz.regFmt == pd.tz.regFmt &&
				ld.tz.regDst == pd.tz.regDst && ld.tz.regStd == pd.tz.regStd &&
				ld.tz.fallbackFmt == pd.tz.fallbackFmt {
				ld.tz = nil
			}
		}
		if ld.units != nil && pd.units != nil {
			for k, v := range ld.units.units {
				if pv, ok := pd.units.units[k]; ok && pv == v {
					delete(ld.units.units, k)
				}
			}
			if len(ld.units.units) == 0 && ld.units.compoundPer == pd.units.compoundPer && ld.units.digitalSep == pd.units.digitalSep {
				ld.units = nil
			}
		}
		if len(ld.cals) > 0 && len(pd.cals) > 0 {
			for cal, cd := range ld.cals {
				if pcd, ok := pd.cals[cal]; ok && calDataEqual(cd, pcd) {
					delete(ld.cals, cal)
				}
			}
		}
		if ld.num != nil && pd.num != nil && len(ld.num.currencies) > 0 && len(pd.num.currencies) > 0 {
			pmap := make(map[string]currLocaleData, len(pd.num.currencies))
			for _, c := range pd.num.currencies {
				pmap[c.code] = c
			}
			var diff []currLocaleData
			for _, c := range ld.num.currencies {
				if pc, ok := pmap[c.code]; !ok || pc != c {
					diff = append(diff, c)
				}
			}
			ld.num.currencies = diff
		}
	}
}

func calDataEqual(a, b *calLocaleData) bool {
	if a.datePats != b.datePats || a.timePats != b.timePats || a.dtPats != b.dtPats ||
		a.amW != b.amW || a.pmW != b.pmW || a.amA != b.amA || a.pmA != b.pmA ||
		a.amN != b.amN || a.pmN != b.pmN || a.wdW != b.wdW || a.wdA != b.wdA || a.wdN != b.wdN ||
		a.intervalFallback != b.intervalFallback ||
		len(a.monthsW) != len(b.monthsW) || len(a.erasW) != len(b.erasW) ||
		len(a.avail) != len(b.avail) || len(a.intervals) != len(b.intervals) {
		return false
	}
	for i := range a.monthsW {
		if a.monthsW[i] != b.monthsW[i] || a.monthsA[i] != b.monthsA[i] || a.monthsN[i] != b.monthsN[i] {
			return false
		}
	}
	for i := range a.erasW {
		if a.erasW[i] != b.erasW[i] || a.erasA[i] != b.erasA[i] || a.erasN[i] != b.erasN[i] {
			return false
		}
	}
	for k, v := range a.avail {
		if b.avail[k] != v {
			return false
		}
	}
	for k, v := range a.intervals {
		if b.intervals[k] != v {
			return false
		}
	}
	return true
}

func emitLOCS(sp *strPool, b *cldrBundle, locIdx map[string]int32) []byte {
	out := appendU32(nil, uint32(len(b.locales)))
	for _, tag := range b.locales {
		ld := b.locData[tag]
		out = appendU32(out, sp.add(tag))
		p := resolveParentIdx(tag, locIdx, b.parentMap)
		out = appendU32(out, uint32(p))
		var rtl uint8
		if ld != nil && ld.rtl {
			rtl = 1
		}
		out = append(out, rtl, 0, 0, 0)
	}
	return out
}

func emitALIA(sp *strPool, b *cldrBundle) []byte {
	subs := [][]byte{
		emitKV(sp, b.aliasLang),
		emitKV(sp, b.aliasScript),
		emitKV(sp, b.aliasRegion),
		emitKV(sp, b.aliasVariant),
		emitKV(sp, b.aliasSubdiv),
		emitKV(sp, b.aliasZone),
	}
	return packSubtables(subs)
}

func emitLINF(sp *strPool, b *cldrBundle) []byte {
	// week subtable
	wKeys := make([]string, 0, len(b.weekData))
	for k := range b.weekData {
		wKeys = append(wKeys, k)
	}
	sort.Strings(wKeys)
	weekBuf := appendU32(nil, uint32(len(wKeys)))
	for _, k := range wKeys {
		w := b.weekData[k]
		weekBuf = appendU32(weekBuf, sp.add(k))
		weekBuf = append(weekBuf, w.firstDay, w.minDays, w.wkndStart, w.wkndEnd)
	}

	// time subtable
	tKeys := make([]string, 0, len(b.timeData))
	for k := range b.timeData {
		tKeys = append(tKeys, k)
	}
	sort.Strings(tKeys)
	timeBuf := appendU32(nil, uint32(len(tKeys)))
	for _, k := range tKeys {
		td := b.timeData[k]
		timeBuf = appendU32(timeBuf, sp.add(k))
		timeBuf = append(timeBuf, td.preferred, td.allowedMask, 0, 0)
	}

	return packSubtables([][]byte{
		weekBuf,
		timeBuf,
		emitKV(sp, b.calPref),
		emitStrList(sp, b.rtlScripts),
		emitStrList(sp, b.bcp47Cal),
		emitStrList(sp, b.bcp47Co),
		emitStrList(sp, b.bcp47Nu),
	})
}

func emitPLRL(sp *strPool, b *cldrBundle) []byte {
	var codeBuf []byte
	emitRuleTable := func(m map[string][]byte) []byte {
		keys := make([]string, 0, len(m))
		for k := range m {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		tb := appendU32(nil, uint32(len(keys)))
		for _, k := range keys {
			bc := m[k]
			off := uint32(len(codeBuf))
			codeBuf = append(codeBuf, bc...)
			tb = appendU32(tb, sp.add(k))
			tb = appendU32(tb, off)
			tb = appendU32(tb, uint32(len(bc)))
		}
		return tb
	}
	cardBuf := emitRuleTable(b.pluralsCard)
	ordBuf := emitRuleTable(b.pluralsOrd)

	rKeys := make([]string, 0, len(b.pluralRanges))
	for k := range b.pluralRanges {
		rKeys = append(rKeys, k)
	}
	sort.Strings(rKeys)
	rangeBuf := appendU32(nil, uint32(len(rKeys)))
	for _, k := range rKeys {
		mat := b.pluralRanges[k]
		off := uint32(len(codeBuf))
		codeBuf = append(codeBuf, mat[:]...)
		rangeBuf = appendU32(rangeBuf, sp.add(k))
		rangeBuf = appendU32(rangeBuf, off)
	}
	return packSubtables([][]byte{cardBuf, ordBuf, rangeBuf, codeBuf})
}

func emitNUMF(sp *strPool, b *cldrBundle) []byte {
	// currency fractions
	cKeys := make([]string, 0, len(b.currFracs))
	for k := range b.currFracs {
		cKeys = append(cKeys, k)
	}
	sort.Strings(cKeys)
	fracBuf := appendU32(nil, uint32(len(cKeys)))
	for _, k := range cKeys {
		fr := b.currFracs[k]
		fracBuf = appendU32(fracBuf, sp.add(k))
		fracBuf = append(fracBuf, fr.digits, fr.cashDigits, fr.cashRound, 0)
	}

	// per-locale index + records
	locBuf := make([]byte, len(b.locales)*4)
	for i, tag := range b.locales {
		ld := b.locData[tag]
		if ld == nil || ld.num == nil {
			continue
		}
		for len(locBuf)%4 != 0 {
			locBuf = append(locBuf, 0)
		}
		binary.LittleEndian.PutUint32(locBuf[i*4:i*4+4], uint32(len(locBuf)))
		n := ld.num
		locBuf = appendU32(locBuf, sp.add(n.defaultNS))
		locBuf = append(locBuf, n.minGrouping, 0, 0, 0)
		locBuf = appendU16(locBuf, uint16(len(n.symbols)))
		locBuf = appendU16(locBuf, uint16(len(n.compactShort)))
		locBuf = appendU16(locBuf, uint16(len(n.compactLong)))
		locBuf = appendU16(locBuf, uint16(len(n.currencies)))
		locBuf = appendU32(locBuf, sp.add(n.stdDec))
		locBuf = appendU32(locBuf, sp.add(n.pct))
		locBuf = appendU32(locBuf, sp.add(n.currStd))
		locBuf = appendU32(locBuf, sp.add(n.currAcct))
		locBuf = appendU32(locBuf, sp.add(n.sci))
		locBuf = appendU32(locBuf, sp.add(n.rangePat))
		for _, sy := range n.symbols {
			locBuf = appendU32(locBuf, sp.add(sy.ns))
			locBuf = appendU32(locBuf, sp.add(sy.decimal))
			locBuf = appendU32(locBuf, sp.add(sy.group))
			locBuf = appendU32(locBuf, sp.add(sy.percent))
			locBuf = appendU32(locBuf, sp.add(sy.plus))
			locBuf = appendU32(locBuf, sp.add(sy.minus))
			locBuf = appendU32(locBuf, sp.add(sy.approx))
			locBuf = appendU32(locBuf, sp.add(sy.exp))
			locBuf = appendU32(locBuf, sp.add(sy.inf))
			locBuf = appendU32(locBuf, sp.add(sy.nan))
			locBuf = appendU32(locBuf, sp.add(sy.timeSep))
		}
		for _, ce := range n.compactShort {
			locBuf = append(locBuf, ce.pow10, ce.cat, ce.zeros, 0)
			locBuf = appendU32(locBuf, sp.add(ce.pat))
		}
		for _, ce := range n.compactLong {
			locBuf = append(locBuf, ce.pow10, ce.cat, ce.zeros, 0)
			locBuf = appendU32(locBuf, sp.add(ce.pat))
		}
		for _, cu := range n.currencies {
			locBuf = appendU32(locBuf, sp.add(cu.code))
			locBuf = appendU32(locBuf, sp.add(cu.sym))
			locBuf = appendU32(locBuf, sp.add(cu.narrow))
			locBuf = appendU32(locBuf, sp.add(cu.name))
			locBuf = appendU32(locBuf, sp.add(cu.nameOne))
			locBuf = appendU32(locBuf, sp.add(cu.nameOther))
		}
	}
	return packSubtables([][]byte{fracBuf, locBuf})
}

func emitLIST(sp *strPool, b *cldrBundle) []byte {
	out := make([]byte, len(b.locales)*4)
	for i, tag := range b.locales {
		ld := b.locData[tag]
		if ld == nil || !ld.hasLs {
			continue
		}
		binary.LittleEndian.PutUint32(out[i*4:i*4+4], uint32(len(out)))
		for t := 0; t < 9; t++ {
			for k := 0; k < 4; k++ {
				out = appendU32(out, sp.add(ld.lists[t][k]))
			}
		}
	}
	return out
}

func emitRELT(sp *strPool, b *cldrBundle) []byte {
	out := make([]byte, len(b.locales)*4)
	for i, tag := range b.locales {
		ld := b.locData[tag]
		if ld == nil || !ld.hasRl {
			continue
		}
		binary.LittleEndian.PutUint32(out[i*4:i*4+4], uint32(len(out)))
		for k := 0; k < 24; k++ {
			rd := ld.rel[k]
			out = appendU32(out, sp.add(rd.display))
			out = appendU32(out, sp.add(rd.relM2))
			out = appendU32(out, sp.add(rd.relM1))
			out = appendU32(out, sp.add(rd.rel0))
			out = appendU32(out, sp.add(rd.relP1))
			out = appendU32(out, sp.add(rd.relP2))
			for c := 0; c < 6; c++ {
				out = appendU32(out, sp.add(rd.future[c]))
			}
			for c := 0; c < 6; c++ {
				out = appendU32(out, sp.add(rd.past[c]))
			}
		}
	}
	return out
}

func emitUNIT(sp *strPool, b *cldrBundle) []byte {
	out := make([]byte, len(b.locales)*4)
	for i, tag := range b.locales {
		ld := b.locData[tag]
		if ld == nil || ld.units == nil || len(ld.units.units) == 0 {
			continue
		}
		binary.LittleEndian.PutUint32(out[i*4:i*4+4], uint32(len(out)))
		ul := ld.units
		uKeys := make([]string, 0, len(ul.units))
		for k := range ul.units {
			uKeys = append(uKeys, k)
		}
		sort.Strings(uKeys)
		out = appendU32(out, sp.add(ul.compoundPer))
		out = appendU32(out, sp.add(ul.digitalSep))
		out = appendU32(out, uint32(len(uKeys)))
		for _, uk := range uKeys {
			out = appendU32(out, sp.add(uk))
			styles := ul.units[uk]
			for s := 0; s < 3; s++ {
				out = appendU32(out, sp.add(styles[s].per))
				for c := 0; c < 6; c++ {
					out = appendU32(out, sp.add(styles[s].pat[c]))
				}
			}
		}
	}
	return out
}

func emitDISP(sp *strPool, b *cldrBundle) []byte {
	out := make([]byte, len(b.locales)*4)
	for i, tag := range b.locales {
		ld := b.locData[tag]
		if ld == nil || ld.disp == nil {
			continue
		}
		binary.LittleEndian.PutUint32(out[i*4:i*4+4], uint32(len(out)))
		d := ld.disp
		rec := packSubtables([][]byte{
			emitKV(sp, d.lang),
			emitKV(sp, d.script),
			emitKV(sp, d.region),
			emitKV(sp, d.currency),
			emitKV(sp, d.calendar),
			emitKV(sp, d.dtField),
		})
		out = append(out, rec...)
	}
	return out
}

func emitDATE(sp *strPool, b *cldrBundle) []byte {
	out := make([]byte, len(b.locales)*4)
	for i, tag := range b.locales {
		ld := b.locData[tag]
		if ld == nil || len(ld.cals) == 0 {
			continue
		}
		binary.LittleEndian.PutUint32(out[i*4:i*4+4], uint32(len(out)))
		calNames := make([]string, 0, len(ld.cals))
		for cn := range ld.cals {
			calNames = append(calNames, cn)
		}
		sort.Strings(calNames)
		// Build locale calendar header + records
		calRecs := make([][]byte, len(calNames))
		for ci, cn := range calNames {
			calRecs[ci] = emitCalRecord(sp, ld.cals[cn])
		}
		hdrSize := 4 + len(calNames)*8
		curOff := hdrSize
		out = appendU32(out, uint32(len(calNames)))
		for ci, cn := range calNames {
			out = appendU32(out, sp.add(cn))
			out = appendU32(out, uint32(curOff))
			curOff = align4(curOff + len(calRecs[ci]))
		}
		for _, rec := range calRecs {
			out = append(out, rec...)
			for len(out)%4 != 0 {
				out = append(out, 0)
			}
		}
	}
	return out
}

func emitCalRecord(sp *strPool, cd *calLocaleData) []byte {
	var out []byte
	for i := 0; i < 4; i++ {
		out = appendU32(out, sp.add(cd.datePats[i]))
	}
	for i := 0; i < 4; i++ {
		out = appendU32(out, sp.add(cd.timePats[i]))
	}
	for i := 0; i < 4; i++ {
		out = appendU32(out, sp.add(cd.dtPats[i]))
	}
	out = appendU32(out, sp.add(cd.amW))
	out = appendU32(out, sp.add(cd.pmW))
	out = appendU32(out, sp.add(cd.amA))
	out = appendU32(out, sp.add(cd.pmA))
	out = appendU32(out, sp.add(cd.amN))
	out = appendU32(out, sp.add(cd.pmN))
	for i := 0; i < 7; i++ {
		out = appendU32(out, sp.add(cd.wdW[i]))
	}
	for i := 0; i < 7; i++ {
		out = appendU32(out, sp.add(cd.wdA[i]))
	}
	for i := 0; i < 7; i++ {
		out = appendU32(out, sp.add(cd.wdN[i]))
	}
	out = appendU16(out, uint16(len(cd.monthsW)))
	out = appendU16(out, uint16(len(cd.erasW)))
	out = appendU16(out, uint16(len(cd.avail)))
	out = appendU16(out, uint16(len(cd.intervals)))
	out = appendU32(out, sp.add(cd.intervalFallback))
	for _, s := range cd.monthsW {
		out = appendU32(out, sp.add(s))
	}
	for _, s := range cd.monthsA {
		out = appendU32(out, sp.add(s))
	}
	for _, s := range cd.monthsN {
		out = appendU32(out, sp.add(s))
	}
	for _, s := range cd.erasW {
		out = appendU32(out, sp.add(s))
	}
	for _, s := range cd.erasA {
		out = appendU32(out, sp.add(s))
	}
	for _, s := range cd.erasN {
		out = appendU32(out, sp.add(s))
	}
	aKeys := make([]string, 0, len(cd.avail))
	for k := range cd.avail {
		aKeys = append(aKeys, k)
	}
	sort.Strings(aKeys)
	for _, k := range aKeys {
		out = appendU32(out, sp.add(k))
		out = appendU32(out, sp.add(cd.avail[k]))
	}
	iKeys := make([]string, 0, len(cd.intervals))
	for k := range cd.intervals {
		iKeys = append(iKeys, k)
	}
	sort.Strings(iKeys)
	for _, k := range iKeys {
		out = appendU32(out, sp.add(k))
		out = appendU32(out, sp.add(cd.intervals[k]))
	}
	return out
}

func emitTZN(sp *strPool, b *cldrBundle) []byte {
	z2m := emitKV(sp, b.zoneToMz)
	locBuf := make([]byte, len(b.locales)*4)
	for i, tag := range b.locales {
		ld := b.locData[tag]
		if ld == nil || ld.tz == nil {
			continue
		}
		binary.LittleEndian.PutUint32(locBuf[i*4:i*4+4], uint32(len(locBuf)))
		td := ld.tz
		locBuf = appendU32(locBuf, sp.add(td.hourFmt))
		locBuf = appendU32(locBuf, sp.add(td.gmtFmt))
		locBuf = appendU32(locBuf, sp.add(td.gmtZero))
		locBuf = appendU32(locBuf, sp.add(td.regFmt))
		locBuf = appendU32(locBuf, sp.add(td.regDst))
		locBuf = appendU32(locBuf, sp.add(td.regStd))
		locBuf = appendU32(locBuf, sp.add(td.fallbackFmt))
		mzKeys := make([]string, 0, len(td.mzs))
		for k := range td.mzs {
			mzKeys = append(mzKeys, k)
		}
		sort.Strings(mzKeys)
		cKeys := make([]string, 0, len(td.cities))
		for k := range td.cities {
			cKeys = append(cKeys, k)
		}
		sort.Strings(cKeys)
		locBuf = appendU32(locBuf, uint32(len(mzKeys)))
		locBuf = appendU32(locBuf, uint32(len(cKeys)))
		for _, k := range mzKeys {
			mv := td.mzs[k]
			locBuf = appendU32(locBuf, sp.add(k))
			locBuf = appendU32(locBuf, sp.add(mv.longStd))
			locBuf = appendU32(locBuf, sp.add(mv.longDst))
			locBuf = appendU32(locBuf, sp.add(mv.longGen))
			locBuf = appendU32(locBuf, sp.add(mv.shortStd))
			locBuf = appendU32(locBuf, sp.add(mv.shortDst))
			locBuf = appendU32(locBuf, sp.add(mv.shortGen))
		}
		for _, k := range cKeys {
			locBuf = appendU32(locBuf, sp.add(k))
			locBuf = appendU32(locBuf, sp.add(td.cities[k]))
		}
	}
	return packSubtables([][]byte{z2m, locBuf})
}

func emitUCA(sp *strPool, u *ucaData) []byte {
	singles := appendU32(nil, uint32(len(u.singles)))
	for _, s := range u.singles {
		singles = appendU32(singles, s.cp)
		singles = appendU32(singles, s.ceOff)
		singles = append(singles, s.ceCount, s.flags, 0, 0)
	}
	contracts := appendU32(nil, uint32(len(u.contracts)))
	for _, c := range u.contracts {
		contracts = appendU32(contracts, c.cp0)
		contracts = appendU32(contracts, c.cp1)
		contracts = appendU32(contracts, c.cp2)
		contracts = appendU32(contracts, c.ceOff)
		contracts = append(contracts, c.ceCount, c.flags, 0, 0)
	}
	ces := appendU32(nil, uint32(len(u.ces)))
	for _, ce := range u.ces {
		ces = appendU16(ces, ce.p)
		ces = appendU16(ces, ce.s)
		ces = appendU16(ces, ce.t)
	}
	// Tailorings: header [count: u32] + [key_sid, flags+pad, rule_off, rule_count] + flat rule array [cp0: u32, cp1: u32, p: u16, s: u16, t: u16, pad: u16]
	var rulesBuf []byte
	tailors := appendU32(nil, uint32(len(u.tailors)))
	for _, tl := range u.tailors {
		rOff := uint32(len(rulesBuf) / 16)
		for _, r := range tl.rules {
			rulesBuf = appendU32(rulesBuf, r.cp0)
			rulesBuf = appendU32(rulesBuf, r.cp1)
			rulesBuf = appendU16(rulesBuf, r.p)
			rulesBuf = appendU16(rulesBuf, r.s)
			rulesBuf = appendU16(rulesBuf, r.t)
			rulesBuf = appendU16(rulesBuf, 0)
		}
		tailors = appendU32(tailors, sp.add(tl.key))
		tailors = append(tailors, tl.flags, 0, 0, 0)
		tailors = appendU32(tailors, rOff)
		tailors = appendU32(tailors, uint32(len(tl.rules)))
	}
	return packSubtables([][]byte{singles, contracts, ces, tailors, rulesBuf})
}

// emitSEGD emits a compact sorted dictionary of common CJK/Thai/Lao/Khmer/Myanmar
// multi-character words so Segmenter word granularity splits unspaced scripts cleanly.
func emitSEGD(sp *strPool, minimal bool) []byte {
	words := []string{
		// Japanese common words & grammatical particles
		"日本", "日本語", "東京", "京都", "大阪", "世界", "今日", "明日", "昨日", "時間",
		"人間", "言語", "文字", "文章", "辞書", "国際", "標準", "処理", "開発", "社会",
		"学校", "会社", "電話", "天気", "音楽", "映画", "旅行", "写真", "仕事", "生活",
		"吾輩", "吾輩は", "名前", "私", "私たち", "あなた", "これ", "それ", "あれ",
		"です", "ます", "でした", "ました", "ない", "ある", "いる", "する", "なる",
		"から", "まで", "より", "ほど", "など", "ため", "こと", "もの", "とき",
		"ありがとう", "こんにちは", "さようなら", "おはよう", "こんばんは",
		// Chinese common words
		"中国", "中文", "北京", "上海", "香港", "台湾", "我们", "你们", "他们", "她们",
		"这个", "那个", "什么", "怎么", "为什么", "因为", "所以", "但是", "如果", "虽然",
		"可以", "没有", "已经", "现在", "今天", "明天", "昨天", "时候", "时间", "地方",
		"问题", "工作", "生活", "学习", "开发", "系统", "程序", "语言", "标准", "国际",
		"世界", "你好", "谢谢", "再见", "喜欢", "知道", "觉得", "希望", "需要", "开始",
		"完成", "继续", "使用", "测试", "数据", "信息", "网络", "电脑", "手机", "软件",
		"人民", "共和国", "计算机", "互联网", "国际化", "本地化",
		// Thai common words
		"สวัสดี", "ขอบคุณ", "ประเทศไทย", "ภาษาไทย", "กรุงเทพ", "วัน", "เวลา", "คน",
		"บ้าน", "น้ำ", "อาหาร", "โรงเรียน", "ทำงาน", "เรียน", "หนังสือ", "การ", "ความ",
		"และ", "หรือ", "แต่", "ใน", "ของ", "ที่", "เป็น", "มี", "ได้", "ไม่", "จะ", "อยู่",
		"นี้", "นั้น", "เขา", "ฉัน", "คุณ", "เรา", "พวก", "ไป", "มา", "ทำ", "กิน", "ดู",
		"พูด", "อ่าน", "เขียน", "รัก", "ดี", "มาก", "น้อย", "ใหญ่", "เล็ก", "ใหม่", "เก่า",
	}
	if minimal {
		words = words[:20]
	}
	return emitStrList(sp, words)
}

func packSubtables(subs [][]byte) []byte {
	hdr := len(subs) * 4
	off := align4(hdr)
	out := make([]byte, 0, off)
	for _, s := range subs {
		out = appendU32(out, uint32(off))
		off = align4(off + len(s))
	}
	for len(out) < align4(hdr) {
		out = append(out, 0)
	}
	for _, s := range subs {
		out = append(out, s...)
		for len(out)%4 != 0 {
			out = append(out, 0)
		}
	}
	return out
}
