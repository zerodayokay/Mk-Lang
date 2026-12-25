// Why: full Unicode 18.0.0 SpecialCasing.txt + UnicodeData.txt case tables in
// std/text/case_full.mk must never drift from UCD 18.0.0 or mistranscribe any
// multi-codepoint, Final_Sigma, Lithuanian, Turkish, or Azeri mapping.
//
// What: TestSTDTEXT_CaseFullTablesUpToDate (verifies/regenerates the generated
// tables in text/case_full.mk from UnicodeData.txt and SpecialCasing.txt with
// -update), TestSTDTEXT_CaseFullDifferential (tests all 1,112,064 Unicode
// scalars for ToUpperFull and ToLowerFull against UCD 18.0.0), and
// TestSTDTEXT_CaseFullContextAndLocales (tests Final_Sigma, lt, tr, az, const).
//
// How: builds a complete Go model directly from UCD 18.0.0 SpecialCasing.txt
// and UnicodeData.txt in $MK_EVIDENCE/ucd and runs compiled Mk binaries over
// the full scalar range and edge-case corpus via buildNative/runProgram.

package std

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"
)

const caseFullPath = "text/case_full.mk"

type ucdCaseSpec struct {
	version    string
	simpleLo   map[rune]rune
	simpleUp   map[rune]rune
	uncondLo   map[rune][]rune
	uncondUp   map[rune][]rune
	condCount  int
	knownConds map[string]bool
}

func parseCodePoints(s string) ([]rune, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, nil
	}
	parts := strings.Fields(s)
	out := make([]rune, len(parts))
	for i, p := range parts {
		v, err := strconv.ParseUint(p, 16, 32)
		if err != nil {
			return nil, err
		}
		out[i] = rune(v)
	}
	return out, nil
}

func loadUCDCaseSpec(dir string) (*ucdCaseSpec, error) {
	spec := &ucdCaseSpec{
		simpleLo:   make(map[rune]rune),
		simpleUp:   make(map[rune]rune),
		uncondLo:   make(map[rune][]rune),
		uncondUp:   make(map[rune][]rune),
		knownConds: make(map[string]bool),
	}
	udBytes, err := os.ReadFile(filepath.Join(dir, "UnicodeData.txt"))
	if err != nil {
		return nil, err
	}
	for _, rawLine := range strings.Split(strings.ReplaceAll(string(udBytes), "\r\n", "\n"), "\n") {
		if rawLine == "" {
			continue
		}
		fields := strings.Split(rawLine, ";")
		if len(fields) < 15 {
			return nil, fmt.Errorf("UnicodeData.txt: unexpected field count %d in %q", len(fields), rawLine)
		}
		cpVal, err := strconv.ParseUint(strings.TrimSpace(fields[0]), 16, 32)
		if err != nil {
			return nil, err
		}
		cp := rune(cpVal)
		if fields[12] != "" {
			upVal, err := strconv.ParseUint(strings.TrimSpace(fields[12]), 16, 32)
			if err != nil {
				return nil, err
			}
			if rune(upVal) != cp {
				spec.simpleUp[cp] = rune(upVal)
			}
		}
		if fields[13] != "" {
			loVal, err := strconv.ParseUint(strings.TrimSpace(fields[13]), 16, 32)
			if err != nil {
				return nil, err
			}
			if rune(loVal) != cp {
				spec.simpleLo[cp] = rune(loVal)
			}
		}
	}

	scBytes, err := os.ReadFile(filepath.Join(dir, "SpecialCasing.txt"))
	if err != nil {
		return nil, err
	}
	for _, rawLine := range strings.Split(strings.ReplaceAll(string(scBytes), "\r\n", "\n"), "\n") {
		if spec.version == "" && strings.HasPrefix(rawLine, "# SpecialCasing-") {
			ver := strings.TrimPrefix(rawLine, "# SpecialCasing-")
			ver = strings.TrimSuffix(strings.TrimSpace(ver), ".txt")
			spec.version = ver
		}
		if idx := strings.IndexByte(rawLine, '#'); idx >= 0 {
			rawLine = rawLine[:idx]
		}
		rawLine = strings.TrimSpace(rawLine)
		if rawLine == "" {
			continue
		}
		fields := strings.Split(rawLine, ";")
		if len(fields) < 4 {
			return nil, fmt.Errorf("SpecialCasing.txt: short line %q", rawLine)
		}
		cpVal, err := strconv.ParseUint(strings.TrimSpace(fields[0]), 16, 32)
		if err != nil {
			return nil, err
		}
		cp := rune(cpVal)
		loSeq, err := parseCodePoints(fields[1])
		if err != nil {
			return nil, err
		}
		upSeq, err := parseCodePoints(fields[3])
		if err != nil {
			return nil, err
		}
		cond := ""
		if len(fields) >= 5 {
			cond = strings.Join(strings.Fields(fields[4]), " ")
		}
		if cond == "" {
			spec.uncondLo[cp] = loSeq
			spec.uncondUp[cp] = upSeq
		} else {
			spec.condCount++
			spec.knownConds[cond] = true
		}
	}
	return spec, nil
}

func genCaseFullBlock(spec *ucdCaseSpec) string {
	type ruleKey struct {
		loKind uint8
		loStr  string
		loDelt int32
		upKind uint8
		upStr  string
		upDelt int32
	}
	type ruleEnt struct {
		loKind uint8
		loArg  int32
		upKind uint8
		upArg  int32
	}
	var multiPool []rune
	multiIdx := make(map[string]int32)
	internMulti := func(rs []rune) int32 {
		var key strings.Builder
		for _, r := range rs {
			key.WriteRune(r)
		}
		k := key.String()
		if arg, ok := multiIdx[k]; ok {
			return arg
		}
		if len(rs) > 15 {
			panic(fmt.Sprintf("multi-codepoint expansion len %d > 15", len(rs)))
		}
		off := len(multiPool)
		multiPool = append(multiPool, rs...)
		arg := int32((off << 4) | len(rs))
		multiIdx[k] = arg
		return arg
	}

	rules := []ruleEnt{{loKind: 0, loArg: 0, upKind: 0, upArg: 0}}
	ruleMap := map[ruleKey]uint16{{}: 0}

	maxScalar := rune(63)
	checkMax := func(cp rune) {
		if cp > maxScalar {
			maxScalar = cp
		}
	}
	for cp := range spec.simpleLo {
		checkMax(cp)
	}
	for cp := range spec.simpleUp {
		checkMax(cp)
	}
	for cp := range spec.uncondLo {
		checkMax(cp)
	}
	for cp := range spec.uncondUp {
		checkMax(cp)
	}
	// Round up to end of 64-scalar block.
	maxScalar = ((maxScalar>>6)+1)*64 - 1
	numPages := int(maxScalar+1) / 64

	encodeSeq := func(cp rune, seq []rune, simple map[rune]rune) (uint8, int32, string) {
		if seq != nil {
			if len(seq) == 1 && seq[0] == cp {
				return 0, 0, ""
			}
			if len(seq) == 1 {
				return 1, int32(seq[0] - cp), ""
			}
			var sb strings.Builder
			for _, r := range seq {
				sb.WriteRune(r)
			}
			return 2, internMulti(seq), sb.String()
		}
		if r, ok := simple[cp]; ok && r != cp {
			return 1, int32(r - cp), ""
		}
		return 0, 0, ""
	}

	var blocks [][64]uint16
	blockMap := make(map[[64]uint16]uint16)
	var zeroBlk [64]uint16
	blocks = append(blocks, zeroBlk)
	blockMap[zeroBlk] = 0
	pageIdx := make([]uint16, numPages)

	for p := 0; p < numPages; p++ {
		var blk [64]uint16
		base := rune(p * 64)
		for off := 0; off < 64; off++ {
			cp := base + rune(off)
			loK, loA, loS := encodeSeq(cp, spec.uncondLo[cp], spec.simpleLo)
			upK, upA, upS := encodeSeq(cp, spec.uncondUp[cp], spec.simpleUp)
			rk := ruleKey{loKind: loK, loStr: loS, upKind: upK, upStr: upS}
			if loK == 1 {
				rk.loDelt = loA
			}
			if upK == 1 {
				rk.upDelt = upA
			}
			id, ok := ruleMap[rk]
			if !ok {
				id = uint16(len(rules))
				ruleMap[rk] = id
				rules = append(rules, ruleEnt{loKind: loK, loArg: loA, upKind: upK, upArg: upA})
			}
			blk[off] = id
		}
		bi, ok := blockMap[blk]
		if !ok {
			bi = uint16(len(blocks))
			blockMap[blk] = bi
			blocks = append(blocks, blk)
		}
		pageIdx[p] = bi
	}

	var out strings.Builder
	fmt.Fprintf(&out, "// BEGIN GENERATED CASE_FULL TABLES (std/std-text_casefull_test.go -update)\n")
	fmt.Fprintf(&out, "// UCD SpecialCasing version: %s\n", spec.version)
	fmt.Fprintf(&out, "const CaseMaxScalar: u32 = u32(0x%04X)\n", maxScalar)
	if len(multiPool) == 0 {
		multiPool = []rune{0}
	}
	fmt.Fprintf(&out, "const CaseMulti: [%d]u32 = [", len(multiPool))
	for i, r := range multiPool {
		if i > 0 {
			if i%10 == 0 {
				out.WriteString(",\n    ")
			} else {
				out.WriteString(", ")
			}
		} else {
			out.WriteString("\n    ")
		}
		fmt.Fprintf(&out, "u32(0x%04X)", r)
	}
	out.WriteString(",\n]\n")

	fmt.Fprintf(&out, "const CaseRules: [%d]CaseRule = [\n", len(rules))
	for _, r := range rules {
		fmt.Fprintf(&out, "    CaseRule(lo_kind: u8(%d), lo_arg: %d, up_kind: u8(%d), up_arg: %d),\n",
			r.loKind, r.loArg, r.upKind, r.upArg)
	}
	out.WriteString("]\n")

	fmt.Fprintf(&out, "const CasePageIdx: [%d]u16 = [", len(pageIdx))
	for i, p := range pageIdx {
		if i > 0 {
			if i%16 == 0 {
				out.WriteString(",\n    ")
			} else {
				out.WriteString(", ")
			}
		} else {
			out.WriteString("\n    ")
		}
		fmt.Fprintf(&out, "u16(%d)", p)
	}
	out.WriteString(",\n]\n")

	fmt.Fprintf(&out, "const CaseBlocks: [%d]u16 = [", len(blocks)*64)
	idx := 0
	for _, blk := range blocks {
		for _, v := range blk {
			if idx > 0 {
				if idx%16 == 0 {
					out.WriteString(",\n    ")
				} else {
					out.WriteString(", ")
				}
			} else {
				out.WriteString("\n    ")
			}
			fmt.Fprintf(&out, "u16(%d)", v)
			idx++
		}
	}
	out.WriteString(",\n]\n")
	out.WriteString("// END GENERATED CASE_FULL TABLES")
	return out.String()
}

func TestSTDTEXT_CaseFullTablesUpToDate(t *testing.T) {
	needUCD(t)
	spec, err := loadUCDCaseSpec(ucdDir())
	if err != nil {
		t.Fatal(err)
	}
	if spec.version != "18.0.0" {
		t.Fatalf("expected SpecialCasing 18.0.0, got %q", spec.version)
	}
	expectedConds := map[string]bool{
		"Final_Sigma":          true,
		"lt After_Soft_Dotted": true,
		"lt More_Above":        true,
		"lt":                   true,
		"tr After_I":           true,
		"az After_I":           true,
		"tr Not_Before_Dot":    true,
		"az Not_Before_Dot":    true,
		"tr":                   true,
		"az":                   true,
	}
	for k := range spec.knownConds {
		if !expectedConds[k] {
			t.Fatalf("unhandled UCD SpecialCasing condition %q", k)
		}
	}

	genBlock := genCaseFullBlock(spec)
	src := readText(t, caseFullPath)
	startMarker := "// BEGIN GENERATED CASE_FULL TABLES"
	endMarker := "// END GENERATED CASE_FULL TABLES"
	sIdx := strings.Index(src, startMarker)
	eIdx := strings.Index(src, endMarker)
	if sIdx < 0 || eIdx < sIdx {
		t.Fatalf("%s missing generated block markers", caseFullPath)
	}
	eIdx += len(endMarker)
	updated := src[:sIdx] + genBlock + src[eIdx:]
	if *update {
		if err := os.WriteFile(caseFullPath, []byte(updated), 0o644); err != nil {
			t.Fatal(err)
		}
		return
	}
	if src != updated {
		t.Errorf("%s generated tables differ from UCD %s; run go test ./std -run TestSTDTEXT_CaseFullTablesUpToDate -update", caseFullPath, spec.version)
	}
}

func goDefaultUpperChar(spec *ucdCaseSpec, cp rune) string {
	if seq, ok := spec.uncondUp[cp]; ok {
		return string(seq)
	}
	if r, ok := spec.simpleUp[cp]; ok {
		return string(r)
	}
	return string(cp)
}

func goDefaultLowerChar(spec *ucdCaseSpec, cp rune) string {
	if seq, ok := spec.uncondLo[cp]; ok {
		return string(seq)
	}
	if r, ok := spec.simpleLo[cp]; ok {
		return string(r)
	}
	return string(cp)
}

func TestSTDTEXT_CaseFullDifferential(t *testing.T) {
	needUCD(t)
	spec, err := loadUCDCaseSpec(ucdDir())
	if err != nil {
		t.Fatal(err)
	}
	// Differential test: Mk iterates every valid scalar 0..0x10FFFF (skipping
	// surrogates) and checks FNV-1a hash of ToUpperFull and ToLowerFull against Go.
	src := `import std.text

HashBytes(h: u64, bs: []u8): u64 {
    var acc := h
    for b in bs {
        acc = (acc ^ Cast[u64](b)) *% u64(1099511628211)
    }
    return (acc ^ u64(0xFF)) *% u64(1099511628211)
}

export Main(sys: &System): WriteError!void {
    var ar := Arena.New(sys.heap) else {
        try sys.Print("oom\n", ())
        return
    }
    defer ar.Free()

    var lo_hash: u64 = 14695981039346656037
    var up_hash: u64 = 14695981039346656037
    var sub := ar.Sub() else { return }
    defer sub.Free()
    var cp := u32(0)
    for cp <= u32(0x10FFFF) {
        if cp == u32(0xD800) {
            cp = u32(0xE000)
        }
        sub.Reset()
        var t := Text.New(&sub)
        t.PushChar(Cast[char](cp)) else { return }
        s := t.Done()
        up := text.ToUpperFull(&sub, s) else { return }
        dn := text.ToLowerFull(&sub, s) else { return }
        up_hash = HashBytes(up_hash, up.AsBytes())
        lo_hash = HashBytes(lo_hash, dn.AsBytes())
        cp += u32(1)
    }
    try sys.Print("{up},{lo}\n", (up: up_hash, lo: lo_hash))
}
`
	var upHash uint64 = 14695981039346656037
	var loHash uint64 = 14695981039346656037
	hashBytes := func(h uint64, bs []byte) uint64 {
		for _, b := range bs {
			h = (h ^ uint64(b)) * 1099511628211
		}
		return (h ^ 0xFF) * 1099511628211
	}
	for cp := rune(0); cp <= utf8.MaxRune; cp++ {
		if cp >= 0xD800 && cp <= 0xDFFF {
			continue
		}
		upStr := goDefaultUpperChar(spec, cp)
		loStr := goDefaultLowerChar(spec, cp)
		upHash = hashBytes(upHash, []byte(upStr))
		loHash = hashBytes(loHash, []byte(loStr))
	}
	wantOut := fmt.Sprintf("%d,%d\n", upHash, loHash)
	gotOut := s8Run(t, nil, src, false)
	if gotOut != wantOut {
		t.Fatalf("all-1,112,064 scalar differential hash mismatch:\ngot:  %s\nwant: %s", gotOut, wantOut)
	}
}

func TestSTDTEXT_CaseFullContextAndLocales(t *testing.T) {
	src := `import std.text

export Main(sys: &System): WriteError!void {
    var ar := Arena.New(sys.heap) else { return }
    defer ar.Free()

    cases := [
        text.ToUpperFull(&ar, "Straße \u{DF} \u{1E9E} \u{1DF95} \u{FB03}") else { return },
        text.ToLowerFull(&ar, "\u{0130}STANBUL \u{039F}\u{03A3} \u{03A3} \u{039F}\u{03A3}\u{039F} \u{039F}\u{03A3}'\u{039F} \u{039F}\u{03A3}.") else { return },
        text.ToLowerFull(&ar, "\u{0391}\u{03A3}\u{02B0} \u{0391}\u{02B0}\u{03A3} \u{02B0}\u{03A3} \u{0391}\u{03A3}\u{0345} \u{0391}\u{0345}\u{03A3} \u{0345}\u{03A3} \u{0391}\u{03A3}\u{0345}\u{0391} \u{03A3}\u{0308}") else { return },
        text.ToLowerLocale(&ar, "I J \u{012E} I\u{0300} J\u{0300} \u{012E}\u{0300} \u{00CC} \u{00CD} \u{0128}", text.CaseLocale.Lithuanian) else { return },
        text.ToUpperLocale(&ar, "i\u{0307} j\u{0307} \u{012F}\u{0307} i\u{0323}\u{0307} a\u{0307}", text.CaseLocale.Lithuanian) else { return },
        text.ToLowerLocale(&ar, "\u{0130} I I\u{0307} I\u{0323}\u{0307} ABC", text.CaseLocale.Turkish) else { return },
        text.ToUpperLocale(&ar, "i \u{0131} a i\u{0307}", text.CaseLocale.Turkish) else { return },
        text.ToLowerLocale(&ar, "\u{0130} I I\u{0307}", text.CaseLocale.Azeri) else { return },
        text.ToUpperLocale(&ar, "i \u{0131}", text.CaseLocale.Azeri) else { return },
    ]
    for s in cases {
        try sys.Print("{s}\n", (s))
    }
}
`
	want := strings.Join([]string{
		"STRASSE SS \u1E9E SS FFI",
		"i\u0307stanbul \u03BF\u03C2 \u03C3 \u03BF\u03C3\u03BF \u03BF\u03C3'\u03BF \u03BF\u03C2.",
		"\u03B1\u03C2\u02B0 \u03B1\u02B0\u03C2 \u02B0\u03C3 \u03B1\u03C2\u0345 \u03B1\u0345\u03C2 \u0345\u03C3 \u03B1\u03C3\u0345\u03B1 \u03C3\u0308",
		"i j \u012F i\u0307\u0300 j\u0307\u0300 \u012F\u0307\u0300 i\u0307\u0300 i\u0307\u0301 i\u0307\u0303",
		"I J \u012E I\u0323 A\u0307",
		"i \u0131 i i\u0323 abc",
		"\u0130 I A \u0130\u0307",
		"i \u0131 i",
		"\u0130 I",
	}, "\n") + "\n"

	got := s8Run(t, nil, src, false)
	if got != want {
		t.Fatalf("context/locale mismatch:\ngot:\n%s\nwant:\n%s", got, want)
	}
}
