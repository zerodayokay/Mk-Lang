// Why: kits/intl's PluralRules needs fast, zero-allocation evaluation of every
// CLDR 47 cardinal, ordinal, and plural-range rule without parsing rule text
// at runtime.
//
// What: compilePluralRules (CLDR UTS-35 rule string -> compact bytecode) and
// pluralCategoryCode.
//
// How: strips `@integer`/`@decimal` samples, parses `or` / `and` clauses and
// `<operand> [% <mod>] (=|!=) <range_list>`, and encodes each rule in fixed
// little-endian bytecode matching kits/intl/plural/plural.mk.

package main

import (
	"encoding/binary"
	"fmt"
	"strconv"
	"strings"
)

const (
	catZero  uint8 = 0
	catOne   uint8 = 1
	catTwo   uint8 = 2
	catFew   uint8 = 3
	catMany  uint8 = 4
	catOther uint8 = 5
)

func pluralCategoryCode(name string) (uint8, bool) {
	switch name {
	case "zero":
		return catZero, true
	case "one":
		return catOne, true
	case "two":
		return catTwo, true
	case "few":
		return catFew, true
	case "many":
		return catMany, true
	case "other":
		return catOther, true
	default:
		return catOther, false
	}
}

func operandCode(sym string) (uint8, bool) {
	switch sym {
	case "n":
		return 0, true
	case "i":
		return 1, true
	case "v":
		return 2, true
	case "w":
		return 3, true
	case "f":
		return 4, true
	case "t":
		return 5, true
	case "c", "e":
		return 6, true
	default:
		return 0, false
	}
}

type pluralRange struct {
	lo uint32
	hi uint32
}

type pluralRel struct {
	opFlags uint8
	mod     uint32
	ranges  []pluralRange
}

// compilePluralRules compiles one language's map of "pluralRule-count-<cat>" -> ruleText
// into MKCLDR01 bytecode. Categories are emitted in standard CLDR order:
// zero, one, two, few, many (other is implicit fall-through at 0xFF).
func compilePluralRules(rules map[string]string) ([]byte, error) {
	order := []struct {
		key string
		cat uint8
	}{
		{"pluralRule-count-zero", catZero},
		{"pluralRule-count-one", catOne},
		{"pluralRule-count-two", catTwo},
		{"pluralRule-count-few", catFew},
		{"pluralRule-count-many", catMany},
	}
	var out []byte
	for _, item := range order {
		raw, ok := rules[item.key]
		if !ok {
			continue
		}
		// Strip samples (@integer ..., @decimal ...).
		if idx := strings.IndexByte(raw, '@'); idx >= 0 {
			raw = raw[:idx]
		}
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		orParts := strings.Split(raw, " or ")
		out = append(out, item.cat, uint8(len(orParts)))
		for _, orPart := range orParts {
			andParts := strings.Split(strings.TrimSpace(orPart), " and ")
			out = append(out, uint8(len(andParts)))
			for _, relStr := range andParts {
				rel, err := parsePluralRelation(strings.TrimSpace(relStr))
				if err != nil {
					return nil, fmt.Errorf("plural rule %q: %w", relStr, err)
				}
				out = append(out, rel.opFlags)
				out = binary.LittleEndian.AppendUint32(out, rel.mod)
				out = append(out, uint8(len(rel.ranges)))
				for _, rg := range rel.ranges {
					out = binary.LittleEndian.AppendUint32(out, rg.lo)
					out = binary.LittleEndian.AppendUint32(out, rg.hi)
				}
			}
		}
	}
	out = append(out, 0xFF)
	return out, nil
}

func parsePluralRelation(s string) (pluralRel, error) {
	var neg bool
	var lhs, rhs string
	if idx := strings.Index(s, "!="); idx >= 0 {
		neg = true
		lhs = strings.TrimSpace(s[:idx])
		rhs = strings.TrimSpace(s[idx+2:])
	} else if idx := strings.IndexByte(s, '='); idx >= 0 {
		lhs = strings.TrimSpace(s[:idx])
		rhs = strings.TrimSpace(s[idx+1:])
	} else {
		return pluralRel{}, fmt.Errorf("missing operator")
	}
	var opSym string
	var mod uint32
	var hasMod bool
	if idx := strings.IndexByte(lhs, '%'); idx >= 0 {
		opSym = strings.TrimSpace(lhs[:idx])
		mVal, err := strconv.ParseUint(strings.TrimSpace(lhs[idx+1:]), 10, 32)
		if err != nil {
			return pluralRel{}, err
		}
		mod = uint32(mVal)
		hasMod = true
	} else {
		opSym = lhs
	}
	op, ok := operandCode(opSym)
	if !ok {
		return pluralRel{}, fmt.Errorf("unknown operand %q", opSym)
	}
	flags := op
	if neg {
		flags |= 8
	}
	if hasMod {
		flags |= 16
	}
	var ranges []pluralRange
	for _, part := range strings.Split(rhs, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		if dots := strings.Index(part, ".."); dots >= 0 {
			lo, err := strconv.ParseUint(strings.TrimSpace(part[:dots]), 10, 32)
			if err != nil {
				return pluralRel{}, err
			}
			hi, err := strconv.ParseUint(strings.TrimSpace(part[dots+2:]), 10, 32)
			if err != nil {
				return pluralRel{}, err
			}
			ranges = append(ranges, pluralRange{lo: uint32(lo), hi: uint32(hi)})
		} else {
			v, err := strconv.ParseUint(part, 10, 32)
			if err != nil {
				return pluralRel{}, err
			}
			ranges = append(ranges, pluralRange{lo: uint32(v), hi: uint32(v)})
		}
	}
	return pluralRel{opFlags: flags, mod: mod, ranges: ranges}, nil
}
