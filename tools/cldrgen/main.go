// Why: kits/intl needs deterministic, zero-copy binary CLDR 47 + UCA 16 data
// blobs compiled offline from pinned official Unicode archives.
//
// What: CLI entry point for tools/cldrgen, SHA-256 verification of pinned
// inputs, and generation of the MKCLDR01 blobs or the IANA territory index.
//
// How: streams cldr-json-47.0.0.tar.gz and allkeys-16.0.0.txt directly using
// Go stdlib only, validates their SHA-256 digests, and writes deterministic
// MKCLDR01 binary files. The separate -zone-tab mode reads only zone.tab.

package main

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

const (
	pinnedCldrSHA256 = "a8eb68592eb8f6ab9f67f23fdc7a2b73eb1ea2217d15581b7c9a4dc1b2ba82f4"
	pinnedUcaSHA256  = "7b47769f4a95615ada83b6812dea1d2a76d74580b1e4d7af48d383eb902017f0"
)

func sha256File(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func main() {
	cldrPath := flag.String("cldr", `V:\Mk-evidence\cldr-intl\cldr-json-47.0.0.tar.gz`, "path to pinned cldr-json-47.0.0.tar.gz")
	ucaPath := flag.String("uca", `V:\Mk-evidence\cldr-intl\allkeys-16.0.0.txt`, "path to pinned allkeys-16.0.0.txt")
	outFull := flag.String("out-full", `kits\intl\data\intl_full.mkcldr`, "output path for full MKCLDR01 blob")
	outMin := flag.String("out-min", `kits\intl\data\intl_min.mkcldr`, "output path for minimal MKCLDR01 blob")
	skipVerify := flag.Bool("skip-verify", false, "skip pinned SHA-256 verification")
	zoneTab := flag.String("zone-tab", "", "generate only the territory index from IANA tzdata2026c zone.tab")
	territories := flag.String("out-territories", "kits/intl/locale/territories.mk", "output path for the territory index")
	flag.Parse()

	if *zoneTab != "" {
		if err := generateTerritories(*zoneTab, *territories); err != nil {
			fmt.Fprintf(os.Stderr, "cldrgen: %v\n", err)
			os.Exit(1)
		}
		fmt.Printf("cldrgen: wrote %s\n", *territories)
		return
	}

	cldrSum, err := sha256File(*cldrPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "cldrgen: read cldr: %v\n", err)
		os.Exit(1)
	}
	ucaSum, err := sha256File(*ucaPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "cldrgen: read uca: %v\n", err)
		os.Exit(1)
	}
	if !*skipVerify {
		if !strings.EqualFold(cldrSum, pinnedCldrSHA256) {
			fmt.Fprintf(os.Stderr, "cldrgen: cldr SHA-256 mismatch: got %s, want %s\n", cldrSum, pinnedCldrSHA256)
			os.Exit(1)
		}
		if !strings.EqualFold(ucaSum, pinnedUcaSHA256) {
			fmt.Fprintf(os.Stderr, "cldrgen: uca SHA-256 mismatch: got %s, want %s\n", ucaSum, pinnedUcaSHA256)
			os.Exit(1)
		}
	}

	comb := sha256.Sum256([]byte(cldrSum + ":" + ucaSum))
	versionHash := binary.LittleEndian.Uint64(comb[:8])

	fmt.Printf("cldrgen: loading UCA 16.0.0 from %s...\n", *ucaPath)
	ucaData, err := parseAllKeys(*ucaPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "cldrgen: parse uca: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("cldrgen: loaded %d single CEs, %d contractions, %d CE entries\n",
		len(ucaData.singles), len(ucaData.contracts), len(ucaData.ces))

	fmt.Printf("cldrgen: loading CLDR 47.0.0 from %s...\n", *cldrPath)
	cldrFull, err := loadCLDR(*cldrPath, fullLocaleSet())
	if err != nil {
		fmt.Fprintf(os.Stderr, "cldrgen: load full cldr: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("cldrgen: loaded %d full locales\n", len(cldrFull.locales))

	fullBlob := buildBlob(cldrFull, ucaData, versionHash, false)
	if err := writeAtomically(*outFull, fullBlob); err != nil {
		fmt.Fprintf(os.Stderr, "cldrgen: write full blob: %v\n", err)
		os.Exit(1)
	}
	fullSum := sha256.Sum256(fullBlob)
	fmt.Printf("cldrgen: wrote %s (%d bytes, %.2f MiB, sha256=%x)\n",
		*outFull, len(fullBlob), float64(len(fullBlob))/(1024*1024), fullSum[:8])

	cldrMin := filterCLDRMinimal(cldrFull)
	ucaMin := filterUCAMinimal(ucaData)
	minBlob := buildBlob(cldrMin, ucaMin, versionHash, true)
	if err := writeAtomically(*outMin, minBlob); err != nil {
		fmt.Fprintf(os.Stderr, "cldrgen: write minimal blob: %v\n", err)
		os.Exit(1)
	}
	minSum := sha256.Sum256(minBlob)
	fmt.Printf("cldrgen: wrote %s (%d bytes, %.2f KiB, sha256=%x)\n",
		*outMin, len(minBlob), float64(len(minBlob))/1024.0, minSum[:8])
}

func writeAtomically(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}
