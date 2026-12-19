// Why: a missing row or a changed result can make a regression look cheap.
// What: the workload's line format and deterministic regression limits.
// How: require the same workloads, observations and results. Compare
// upper bounds only once the complete workload has been accounted for.

package main

import (
	_ "embed"
	"encoding/json/v2"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
)

//go:embed limits.txt
var defaultLimits string

type readings map[string]map[string]uint64

// json null is not a measurement. Decode through pointers to preserve
// that distinction. The v2 decoder also rejects duplicate object keys.
func (r *readings) UnmarshalJSON(b []byte) error {
	var input map[string]map[string]*uint64
	if err := json.Unmarshal(b, &input); err != nil {
		return err
	}
	rows := readings{}
	for name, fields := range input {
		row := map[string]uint64{}
		for key, n := range fields {
			if n == nil {
				return fmt.Errorf("%s: null measurement %s", name, key)
			}
			row[key] = *n
		}
		rows[name] = row
	}
	*r = rows
	return nil
}

type excess struct {
	Workload string `json:"workload"`
	Metric   string `json:"metric"`
	Value    uint64 `json:"value"`
	Limit    uint64 `json:"limit"`
}

func parseReadings(text string) (readings, error) {
	rows := readings{}
	for i, line := range strings.Split(text, "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 || strings.HasPrefix(fields[0], "#") {
			continue
		}
		name := fields[0]
		if _, exists := rows[name]; exists {
			return nil, fmt.Errorf("line %d: repeated workload %q", i+1, name)
		}
		row := map[string]uint64{}
		for _, kv := range fields[1:] {
			key, raw, ok := strings.Cut(kv, "=")
			value, err := strconv.ParseUint(raw, 10, 64)
			if !ok || key == "" || err != nil {
				return nil, fmt.Errorf("line %d: invalid measurement %q", i+1, kv)
			}
			if _, exists := row[key]; exists {
				return nil, fmt.Errorf("line %d: repeated field %q", i+1, key)
			}
			row[key] = value
		}
		if _, ok := row["checksum"]; !ok || row["items"] == 0 || len(row) < 3 {
			return nil, fmt.Errorf("line %d: missing items, checksum or observations for %s", i+1, name)
		}
		rows[name] = row
	}
	if len(rows) == 0 {
		return nil, fmt.Errorf("no workload readings")
	}
	return rows, nil
}

func identity(metric string) bool {
	switch metric {
	case "items", "checksum", "input", "fills", "keys", "kept":
		return true
	}
	return false
}

// checkReadings returns an error for incomplete or incompatible results.
// A complete run above budget is still useful and can go into history.
func checkReadings(rows, limits readings) ([]excess, error) {
	over := []excess{}
	for _, name := range slices.Sorted(maps.Keys(limits)) {
		expected := limits[name]
		got, ok := rows[name]
		if !ok {
			return nil, fmt.Errorf("missing workload %s", name)
		}
		for _, key := range slices.Sorted(maps.Keys(expected)) {
			limit := expected[key]
			n, ok := got[key]
			if !ok {
				return nil, fmt.Errorf("%s: missing field %s", name, key)
			}
			if identity(key) {
				if n != limit {
					return nil, fmt.Errorf("%s: %s = %d, want %d", name, key, n, limit)
				}
			} else if n > limit {
				over = append(over, excess{name, key, n, limit})
			}
		}
		if len(got) != len(expected) {
			return nil, fmt.Errorf("%s: unexpected fields", name)
		}
	}
	if len(rows) != len(limits) {
		return nil, fmt.Errorf("unexpected workloads")
	}
	return over, nil
}

func parseLimits(override string) (readings, error) {
	ref, err := parseReadings(defaultLimits)
	if err != nil || override == "" {
		return ref, err
	}
	limits, err := parseReadings(override)
	if err != nil {
		return nil, err
	}
	// A local budget can tighten a ceiling without changing the input.
	if _, err := checkReadings(limits, ref); err != nil {
		return nil, err
	}
	return limits, nil
}
