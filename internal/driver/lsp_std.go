// Why: mk lsp needs the embedded standard library's full module catalog and
// one-shot read-only materialization on startup without running a full std
// compile or importing mk/std directly from internal/lsp.
//
// What: StdModuleList and MaterializeAllStd.
//
// How: Walks std.FS using stdLayout and BuildID, memoizing the module list
// once and writing materialized files atomically via a temp sibling dir.

package driver

import (
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"mk/internal/types"
	"mk/std"
)

var (
	stdModListMu    sync.Mutex
	stdModListCache = map[string][]string{}
)

// StdModuleList returns the sorted list of importable standard library module
// paths embedded in the binary for the host target (excluding std-internal
// modules, target-excluded modules, and non-module directories).
func StdModuleList() []string {
	return StdModuleListFor(HostTarget())
}

// StdModuleListFor returns the sorted list of importable standard library
// module paths embedded in the binary for target (defaulting to HostTarget
// when target.Name is empty).
func StdModuleListFor(target types.Target) []string {
	if target.Name == "" {
		target = HostTarget()
	}
	stdModListMu.Lock()
	if cached, ok := stdModListCache[target.Name]; ok {
		stdModListMu.Unlock()
		return slices.Clone(cached)
	}
	stdModListMu.Unlock()

	notMod := map[string]bool{}
	for _, d := range stdLayout.NotModules {
		notMod[d] = true
	}
	targetDir := map[string]bool{}
	for _, d := range stdLayout.TargetDirs {
		targetDir[d] = true
	}
	seen := map[string]bool{}
	_ = fs.WalkDir(std.FS, ".", func(p string, e fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if e.IsDir() {
			if p == "." {
				return nil
			}
			if strings.HasPrefix(e.Name(), ".") || notMod[p] || targetDir[p] {
				return fs.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(p, ".mk") || isStdTestFile(p) {
			return nil
		}
		d := path.Dir(p)
		if d == "." || d == "" || notMod[d] || targetDir[d] {
			return nil
		}
		mod := "std." + dirToImport(d)
		if isStdInternal(mod) || !stdFormed(target, mod) || stdTargetRefused(mod, target.Name) {
			return nil
		}
		seen[mod] = true
		return nil
	})
	if !stdTargetRefused("std.linux", target.Name) && stdFormed(target, "std.linux") {
		seen["std.linux"] = true
	}
	out := make([]string, 0, len(seen))
	for m := range seen {
		out = append(out, m)
	}
	slices.Sort(out)

	stdModListMu.Lock()
	stdModListCache[target.Name] = out
	stdModListMu.Unlock()
	return slices.Clone(out)
}

const stdMaterializeSentinel = ".mk-std-complete"

// MaterializeAllStd writes the complete embedded standard library tree into
// dstDir, read-only, atomically via a temporary sibling directory and rename.
// When dstDir already holds a completed materialization, it returns nil
// immediately without rewriting files. Incomplete dstDir trees lacking the
// completion sentinel are replaced, and stale sibling std-* / old temp dirs
// are pruned.
func MaterializeAllStd(dstDir string) error {
	if dstDir == "" {
		return usagef("empty std destination directory")
	}
	if _, err := os.Stat(filepath.Join(dstDir, stdMaterializeSentinel)); err == nil {
		return nil
	}
	parent := filepath.Dir(dstDir)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return err
	}
	tmp, err := os.MkdirTemp(parent, "std-all-tmp-")
	if err != nil {
		return err
	}
	cleanup := func(dir string) {
		_ = filepath.WalkDir(dir, func(p string, e fs.DirEntry, err error) error {
			if err == nil && !e.IsDir() {
				_ = os.Chmod(p, 0o644)
			}
			return nil
		})
		_ = os.RemoveAll(dir)
	}
	walkErr := fs.WalkDir(std.FS, ".", func(p string, e fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if e.IsDir() {
			return nil
		}
		data, err := std.FS.ReadFile(p)
		if err != nil {
			return err
		}
		dst := filepath.Join(tmp, filepath.FromSlash(p))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		return os.WriteFile(dst, data, 0o444)
	})
	if walkErr != nil {
		cleanup(tmp)
		if _, serr := os.Stat(filepath.Join(dstDir, stdMaterializeSentinel)); serr == nil {
			return nil
		}
		return walkErr
	}
	if err := os.WriteFile(filepath.Join(tmp, stdMaterializeSentinel), []byte(BuildID().String()+"\n"), 0o444); err != nil {
		cleanup(tmp)
		return err
	}
	// Remove an incomplete dstDir lacking the completion sentinel before renaming.
	if _, err := os.Stat(dstDir); err == nil {
		if _, serr := os.Stat(filepath.Join(dstDir, stdMaterializeSentinel)); serr == nil {
			cleanup(tmp)
			return nil
		}
		cleanup(dstDir)
	}
	if err := os.Rename(tmp, dstDir); err != nil {
		cleanup(tmp)
		if _, serr := os.Stat(filepath.Join(dstDir, stdMaterializeSentinel)); serr == nil {
			return nil
		}
		return err
	}
	pruneStaleStdDirs(parent, filepath.Base(dstDir), cleanup)
	return nil
}

// pruneStaleStdDirs removes obsolete `std-*` trees and stale `std-all-tmp-*` /
// `std-tmp-*` directories under parent while keeping keepName intact.
func pruneStaleStdDirs(parent, keepName string, cleanup func(string)) {
	entries, err := os.ReadDir(parent)
	if err != nil {
		return
	}
	for _, e := range entries {
		name := e.Name()
		if !e.IsDir() || name == keepName || !strings.HasPrefix(name, "std-") {
			continue
		}
		isTemp := strings.HasPrefix(name, "std-all-tmp-") || strings.HasPrefix(name, "std-tmp-")
		if isTemp {
			info, err := e.Info()
			if err != nil || time.Since(info.ModTime()) < 5*time.Minute {
				continue
			}
		}
		cleanup(filepath.Join(parent, name))
	}
}
