// Why: a std source directory may implement a different import name, or
// be absent from the host build. Its path still owns the input digest.
// What: stdFuzzModules and stdFuzzSelections.
// How: read the literal targets list used in std/pkg.mk without linking
// the compiler into the gate. Keep an empty name for inactive directories
// and leave ordinary module directories out of the map.

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
)

func stdFuzzModules(root string) (map[string]string, error) {
	file := filepath.Join(root, "std", "pkg.mk")
	data, err := os.ReadFile(file)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	host := runtime.GOOS
	if host == "darwin" {
		host = "macos"
	}
	arch := "x86_64"
	if runtime.GOARCH == "arm64" && host != "windows" {
		arch = "aarch64"
	}
	mods, err := stdFuzzSelections(string(data), host, arch)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", file, err)
	}
	return mods, nil
}

// Fields may appear in any order. Match against blanked strings and
// comments so neither can introduce a module or change a list boundary.
var fuzzTargetsField = regexp.MustCompile(`\btargets\s*:\s*`)
var fuzzSelectCall = regexp.MustCompile(`^\s*pkg\s*\.\s*Select\s*\(([^\[\]()]*?)\bmodules\s*:\s*\[([^\[\]]*)\]([^()]*)\)\s*,?`)
var fuzzModuleCall = regexp.MustCompile(`^\s*pkg\s*\.\s*Module\s*\(([^()]*)\)\s*,?`)
var fuzzStringField = regexp.MustCompile(`\b(arch|os|name|dir)\s*:\s*(r?"[^"]*")`)

func stdFuzzSelections(text, host, arch string) (map[string]string, error) {
	code := mkCodeOnly(text, false)
	field := fuzzTargetsField.FindStringIndex(code)
	if field == nil {
		return nil, nil
	}
	errSyntax := fmt.Errorf("expected literal targets with pkg.Select and pkg.Module")
	if !strings.HasPrefix(code[field[1]:], "[") {
		return nil, errSyntax
	}
	fields := func(start, end int, to map[string]string) error {
		// An unsupported field expression must not turn an explicit
		// architecture into a wildcard.
		rest := fuzzStringField.ReplaceAllString(code[start:end], "")
		if tail := strings.Trim(rest, " ,\t\r\n"); tail != "" && tail != "..zero" {
			return errSyntax
		}
		for _, m := range fuzzStringField.FindAllStringSubmatchIndex(code[start:end], -1) {
			name := code[start+m[2] : start+m[3]]
			raw := text[start+m[4] : start+m[5]]
			if strings.HasPrefix(raw, "r") {
				to[name] = raw[2 : len(raw)-1]
				continue
			}
			val, err := strconv.Unquote(raw)
			if err != nil {
				return err
			}
			to[name] = val
		}
		return nil
	}
	mods := make(map[string]string)
	for pos := field[1] + 1; ; {
		if strings.HasPrefix(strings.TrimSpace(code[pos:]), "]") {
			return mods, nil
		}
		s := fuzzSelectCall.FindStringSubmatchIndex(code[pos:])
		if s == nil {
			return nil, errSyntax
		}
		sel := make(map[string]string)
		if fields(pos+s[2], pos+s[3], sel) != nil || fields(pos+s[6], pos+s[7], sel) != nil || sel["os"] == "" {
			return nil, errSyntax
		}
		active := sel["os"] == host && (sel["arch"] == "" || sel["arch"] == arch)
		for at, end := pos+s[4], pos+s[5]; strings.TrimSpace(code[at:end]) != ""; {
			m := fuzzModuleCall.FindStringSubmatchIndex(code[at:end])
			mod := make(map[string]string)
			if m == nil || fields(at+m[2], at+m[3], mod) != nil || mod["dir"] == "" || mod["name"] == "" {
				return nil, errSyntax
			}
			dir := normPkg("std/" + mod["dir"])
			if active {
				mods[dir] = "std." + mod["name"]
			} else if _, exists := mods[dir]; !exists {
				mods[dir] = ""
			}
			at += m[1]
		}
		pos += s[1]
	}
}
