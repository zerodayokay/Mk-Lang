// Why: a vector instruction or a stack store cannot establish a vectorized loop or a spill.
// What: evidence from the optimizing compiler for the very object under inspection.
// How: read the LLVM remark stream's scalar keys, retaining pass, verdict, and arguments.
package driver

import (
	"bufio"
	"os"
	"strconv"
	"strings"
)

type Optimization struct {
	Kind    string            `json:"kind"`
	Pass    string            `json:"pass"`
	Name    string            `json:"name"`
	Symbol  string            `json:"symbol"`
	Message string            `json:"message"`
	Values  map[string]string `json:"values,omitempty"`
}

func remarkScalar(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && s[0] == '\'' && s[len(s)-1] == '\'' {
		return strings.ReplaceAll(s[1:len(s)-1], "''", "'")
	}
	if strings.HasPrefix(s, "\"") {
		if x, err := strconv.Unquote(s); err == nil {
			return x
		}
	}
	return s
}

func readOptimizations(file string, names map[string]string) (map[string][]Optimization, error) {
	f, err := os.Open(file)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	out := map[string][]Optimization{}
	scan := bufio.NewScanner(f)
	scan.Buffer(nil, 4<<20)
	var rec Optimization
	for scan.Scan() {
		line := strings.TrimSpace(scan.Text())
		if kind, ok := strings.CutPrefix(line, "--- !"); ok {
			rec = Optimization{Kind: kind}
			continue
		}
		if line == "..." {
			if rec.Symbol != "" && rec.Pass != "" && (rec.Kind != "Analysis" || rec.Pass != "inline") {
				out[rec.Symbol] = append(out[rec.Symbol], rec)
			}
			continue
		}
		key, value, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		v := remarkScalar(value)
		switch key {
		case "Pass":
			rec.Pass = v
		case "Name":
			rec.Name = v
		case "Function":
			rec.Symbol = v
		default:
			if arg, ok := strings.CutPrefix(key, "- "); ok {
				if arg != "String" {
					if rec.Values == nil {
						rec.Values = map[string]string{}
					}
					rec.Values[arg] = v
					if names[v] != "" {
						v = names[v]
					}
				}
				rec.Message += v
			}
		}
	}
	return out, scan.Err()
}
