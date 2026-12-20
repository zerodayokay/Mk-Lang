// Why: territory assignments must be reproducible regardless of input order.
// What: index boundaries, IANA identifiers, rejected data and the source pin.
// How: compare a small shuffled zone.tab fixture and preserve an existing file
// when the input digest is wrong.

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTerritoryTable(t *testing.T) {
	t.Parallel()
	rows := []string{
		"UM\t+1917+16637\tPacific/Wake\tWake Island",
		"US\t+415100-0873900\tAmerica/Chicago",
		"UM\t+2813-17722\tPacific/Midway",
		"ER\t+1520+03853\tAfrica/Asmara",
	}
	first, err := territoryTable("# Public domain\n" + strings.Join(rows, "\n") + "\n")
	if err != nil {
		t.Fatal(err)
	}
	second, err := territoryTable(strings.Join([]string{rows[3], rows[1], rows[2], rows[0]}, "\n"))
	if err != nil {
		t.Fatal(err)
	}
	if first != second {
		t.Fatal("output depends on input order")
	}
	for _, part := range []string{
		`ZoneRegions: [3]str`, `"ER", "UM", "US",`,
		`ZoneOffsets: [4]u16`, "0, 1, 3, 4,",
		`TerritoryZones: [4]str`, `"Africa/Asmara", "Pacific/Midway", "Pacific/Wake",`,
		`"America/Chicago",`,
	} {
		if !strings.Contains(first, part) {
			t.Fatalf("missing %q in\n%s", part, first)
		}
	}
	for _, bad := range []string{
		"", "# no assignments", "UM\t+0000+00000",
		"PN,UM\t+0000+00000\tPacific/Pitcairn",
		"ER\t+0000+00000\tAfrica/\"Asmara",
		rows[0] + "\n" + rows[0], rows[0] + "\nPN\t+0000+00000\tPacific/Wake",
	} {
		if _, err := territoryTable(bad); err == nil {
			t.Fatalf("accepted %q", bad)
		}
	}
}

func TestTerritorySourcePin(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	in := filepath.Join(dir, "zone.tab")
	out := filepath.Join(dir, "territories.mk")
	if err := os.WriteFile(in, []byte("ER\t+1520+03853\tAfrica/Asmara\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(out, []byte("unchanged"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := generateTerritories(in, out); err == nil || !strings.Contains(err.Error(), "SHA-256 mismatch") {
		t.Fatalf("unpinned input: %v", err)
	}
	if got, err := os.ReadFile(out); err != nil || string(got) != "unchanged" {
		t.Fatalf("output after failed validation: %q, %v", got, err)
	}
}
