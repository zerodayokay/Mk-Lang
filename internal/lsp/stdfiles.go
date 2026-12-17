// Why: std and `mk explain` texts live inside the binary, but an editor can only
// open files.
//
// What: the files the server writes under the cache directory: the read-only std
// copy (stdDisk, stdModuleDir, which follows std/pkg.mk's per-OS module
// directories) and explainURI's `mk explain` texts.
//
// How: each check's SourceMap holds every std file it loaded with its text, so the
// server writes them from there, read-only; no driver export and no import
// of mk/std is needed.

package lsp

import (
	"crypto/sha256"
	"encoding/hex"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"mk/internal/driver"
	"mk/internal/source"
)

const stdCopySentinel = ".mk-std-complete"

// stdDisk is the directory holding std's files on disk: --std when given,
// else the materialised copy of the embedded std (materialised once per mk
// build ID under <cache>/lsp/std-<buildID[:16]>/).
func (s *Server) stdDisk() string {
	if s.opt.StdDir != "" {
		return s.opt.StdDir
	}
	if s.stdCopy == "" {
		s.ensureStdMaterialized("")
	}
	return s.stdCopy
}

// ensureStdMaterialized writes the complete embedded standard library once per
// mk build ID into <cache>/lsp/std-<buildID[:16]>/ when --std and MK_STD are
// not set. Safe to call repeatedly (no-op once populated).
func (s *Server) ensureStdMaterialized(cacheDir string) {
	if s.opt.StdDir != "" || os.Getenv("MK_STD") != "" {
		return
	}
	if s.stdCopy != "" {
		return
	}
	cache := cacheDir
	if cache == "" {
		cache = s.stdCacheDir()
	}
	if cache == "" {
		return
	}
	bid := driver.BuildID().String()
	if len(bid) > 16 {
		bid = bid[:16]
	}
	dir := filepath.Join(cache, "lsp", "std-"+bid)
	if err := driver.MaterializeAllStd(dir); err == nil {
		s.stdCopy = dir
		s.stdList = nil
	}
}

// cacheDirOf is the cache directory a root's checks use.
func (s *Server) cacheDirOf(r *root) string {
	if s.isStdRoot(r) {
		return s.stdCacheDir()
	}
	cfgRoot := r.dir
	if r.file != "" {
		cfgRoot = r.file
	}
	dir, err := driver.CacheDirFor(cfgRoot, s.opt.CacheDir)
	if err != nil {
		return ""
	}
	return dir
}

// materializeStd writes the std files of a check's SourceMap, read-only,
// under <cache>/lsp/std-<hash>/, where the hash covers every materialized std
// path and text, so an edited MK_STD, a new embedded std, or a newly imported
// lazy std module gets a clean immutable directory. A directory already there
// is used as it is. Worker only.
func (s *Server) materializeStd(r *root, sm *source.SourceMap) {
	if s.opt.StdDir != "" || sm == nil || s.isStdRoot(r) {
		return
	}
	if os.Getenv("MK_STD") == "" {
		s.ensureStdMaterialized(s.cacheDirOf(r))
		if s.stdCopy != "" {
			return
		}
	}
	changed := false
	for _, f := range sm.Files() {
		if !strings.HasPrefix(f.Path, "std/") {
			continue
		}
		if s.stdSeen == nil {
			s.stdSeen = map[string]*source.File{}
		}
		if prev, ok := s.stdSeen[f.Path]; !ok || prev.Text != f.Text {
			s.stdSeen[f.Path] = f
			changed = true
		}
	}
	if !changed || len(s.stdSeen) == 0 {
		return
	}
	cache := s.cacheDirOf(r)
	if cache == "" {
		return
	}
	paths := make([]string, 0, len(s.stdSeen))
	for p := range s.stdSeen {
		paths = append(paths, p)
	}
	sort.Strings(paths)
	h := sha256.New()
	for _, p := range paths {
		f := s.stdSeen[p]
		h.Write([]byte(f.Path))
		h.Write([]byte{0})
		h.Write([]byte(f.Text))
		h.Write([]byte{0})
	}
	dir := filepath.Join(cache, "lsp", "std-"+hex.EncodeToString(h.Sum(nil))[:16])
	if _, err := os.Stat(filepath.Join(dir, stdCopySentinel)); err == nil {
		s.stdCopy = dir
		s.stdList = nil
		return
	}
	// Write a temporary sibling and rename it, so a second server sharing
	// the cache never sees half a tree.
	parent := filepath.Dir(dir)
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return
	}
	tmp, err := os.MkdirTemp(parent, "std-tmp-")
	if err != nil {
		return
	}
	for _, p := range paths {
		f := s.stdSeen[p]
		dst := filepath.Join(tmp, filepath.FromSlash(strings.TrimPrefix(f.Path, "std/")))
		if os.MkdirAll(filepath.Dir(dst), 0o755) != nil || os.WriteFile(dst, []byte(f.Text), 0o444) != nil {
			removeTree(tmp)
			return
		}
	}
	if os.WriteFile(filepath.Join(tmp, stdCopySentinel), []byte("ok\n"), 0o444) != nil {
		removeTree(tmp)
		return
	}
	// Remove an incomplete target lacking the sentinel before renaming.
	if _, err := os.Stat(dir); err == nil {
		if _, serr := os.Stat(filepath.Join(dir, stdCopySentinel)); serr == nil {
			removeTree(tmp)
			s.stdCopy = dir
			s.stdList = nil
			return
		}
		removeTree(dir)
	}
	if err := os.Rename(tmp, dir); err != nil {
		removeTree(tmp)
		if _, serr := os.Stat(filepath.Join(dir, stdCopySentinel)); serr != nil {
			return
		}
	}
	pruneStaleStdTrees(parent, filepath.Base(dir))
	s.stdCopy = dir
	s.stdList = nil
}

func pruneStaleStdTrees(parent, keepName string) {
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
		removeTree(filepath.Join(parent, name))
	}
}

// removeTree removes a tree whose files are read-only.
func removeTree(dir string) {
	_ = filepath.WalkDir(dir, func(p string, e fs.DirEntry, err error) error {
		if err == nil && !e.IsDir() {
			_ = os.Chmod(p, 0o644)
		}
		return nil
	})
	_ = os.RemoveAll(dir)
}

// stdFiles lists std's .mk files on disk, sorted, test files last.
func (s *Server) stdFiles() []string {
	dir := s.stdDisk()
	if dir == "" {
		return nil
	}
	if s.stdList != nil && s.stdListDir == dir {
		return s.stdList
	}
	var main, tests []string
	_ = filepath.WalkDir(dir, func(p string, e fs.DirEntry, err error) error {
		// A manifest is no module file, except std.pkg's own std/pkg/pkg.mk.
		if err != nil || e.IsDir() || !strings.HasSuffix(p, ".mk") || e.Name() == "pkg.mk" && filepath.Base(filepath.Dir(p)) != "pkg" {
			return nil
		}
		if strings.HasPrefix(e.Name(), "tests_") || strings.HasSuffix(e.Name(), "_test.mk") {
			tests = append(tests, p)
		} else {
			main = append(main, p)
		}
		return nil
	})
	sort.Strings(main)
	sort.Strings(tests)
	s.stdList, s.stdListDir = append(main, tests...), dir
	return s.stdList
}

// stdModuleDir is the directory of a std module path (`std.fs`), or "".
func (s *Server) stdModuleDir(mod string) string {
	rest, ok := strings.CutPrefix(mod, "std.")
	if !ok || s.stdDisk() == "" {
		return ""
	}
	dir := joinModule(s.stdDisk(), rest)
	// A module std's manifest selects per target (std.sys is sys/windows
	// here, std.linux is linux/other): this OS's directory, as std/pkg.mk
	// names it, else the one subdirectory that holds sources.
	if es, err := os.ReadDir(dir); err == nil {
		var subs []string
		for _, e := range es {
			if !e.IsDir() && strings.HasSuffix(e.Name(), ".mk") {
				return dir
			}
			if e.IsDir() && hasMkFile(filepath.Join(dir, e.Name())) {
				subs = append(subs, filepath.Join(dir, e.Name()))
			}
		}
		if sub := selectedModuleDir(s.stdDisk(), rest); sub != "" && isDir(sub) {
			return sub
		}
		if sub := filepath.Join(dir, runtime.GOOS); isDir(sub) {
			return sub
		}
		if len(subs) == 1 {
			return subs[0]
		}
	}
	return dir
}

// selectModule reads one `pkg.Module(name: "linux", dir: "linux/other")` of
// a manifest's line.
var selectModule = regexp.MustCompile(`pkg\.Module\(name: "([^"]+)", dir: "([^"]+)"\)`)

// selectedModuleDir is the directory std/pkg.mk selects for module rest on
// this OS, or "" when the manifest names none.
func selectedModuleDir(std, rest string) string {
	raw, err := os.ReadFile(filepath.Join(std, "pkg.mk"))
	if err != nil {
		return ""
	}
	for _, l := range strings.Split(string(raw), "\n") {
		if !strings.Contains(l, `os: "`+runtime.GOOS+`"`) {
			continue
		}
		for _, m := range selectModule.FindAllStringSubmatch(l, -1) {
			if m[1] == rest {
				return filepath.Join(std, filepath.FromSlash(m[2]))
			}
		}
	}
	return ""
}

func hasMkFile(dir string) bool {
	es, _ := os.ReadDir(dir)
	for _, e := range es {
		if !e.IsDir() && strings.HasSuffix(e.Name(), ".mk") {
			return true
		}
	}
	return false
}

// explainURI is a file URI holding `mk explain code`'s text, written once
// under <cache>/lsp/explain/, or "" when the code has no entry. It is the
// diagnostic's codeDescription.href.
func (s *Server) explainURI(r *root, code string) string {
	if u, ok := s.explained[code]; ok {
		return u
	}
	entry, ok := driver.Explain(code)
	if !ok {
		s.explained[code] = ""
		return ""
	}
	cache := s.cacheDirOf(r)
	if cache == "" {
		return ""
	}
	p := filepath.Join(cache, "lsp", "explain", code+".txt")
	text := entry.Text()
	if old, err := os.ReadFile(p); err != nil || string(old) != text {
		if os.MkdirAll(filepath.Dir(p), 0o755) != nil {
			return ""
		}
		_ = os.Chmod(p, 0o644)
		if os.WriteFile(p, []byte(text), 0o444) != nil {
			return ""
		}
	}
	u := pathURI(p)
	s.explained[code] = u
	return u
}

// stdDeclIndex caches the scanned declarations of a std directory on disk so
// repeated lexical lookups avoid re-statting and linearly scanning every file.
type stdDeclIndex struct {
	all         []hit
	byDir       map[string][]hit
	byName      map[string][]hit
	implByPart  map[string][]hit
	types       []hit
	typeAliases []hit
	fileText    map[string]string
	typeInfo    map[string]*typeInfo
}

const maxGlobalStdIdx = 3

type stdIdxEntry struct {
	done chan struct{}
	idx  *stdDeclIndex
	used uint64
}

var (
	globalStdIdxMu  sync.Mutex
	globalStdIdxSeq uint64
	globalStdIdx    = map[string]*stdIdxEntry{}
)

func evictStdFiles(dir string) {
	globalStdFiles.Range(func(k, _ any) bool {
		if ks, ok := k.(string); ok && within(ks, dir) {
			globalStdFiles.Delete(k)
		}
		return true
	})
}

func invalidateStdIndex(path string) {
	globalStdIdxMu.Lock()
	for k := range globalStdIdx {
		if within(path, k) {
			delete(globalStdIdx, k)
		}
	}
	globalStdIdxMu.Unlock()
}

func (s *Server) stdIndex() *stdDeclIndex {
	disk := s.stdDisk()
	if disk == "" {
		return nil
	}
	key := pathKey(disk)
	globalStdIdxMu.Lock()
	globalStdIdxSeq++
	seq := globalStdIdxSeq
	e, ok := globalStdIdx[key]
	if ok {
		e.used = seq
	} else {
		for len(globalStdIdx) >= maxGlobalStdIdx {
			var evictKey string
			var oldest uint64
			for k, ent := range globalStdIdx {
				select {
				case <-ent.done:
					if evictKey == "" || ent.used < oldest {
						evictKey, oldest = k, ent.used
					}
				default:
				}
			}
			if evictKey == "" {
				break
			}
			delete(globalStdIdx, evictKey)
			evictStdFiles(evictKey)
		}
		e = &stdIdxEntry{done: make(chan struct{}), used: seq}
		globalStdIdx[key] = e
	}
	globalStdIdxMu.Unlock()
	if ok {
		<-e.done
		return e.idx
	}
	defer close(e.done)
	idx := &stdDeclIndex{
		byDir:      map[string][]hit{},
		byName:     map[string][]hit{},
		implByPart: map[string][]hit{},
		fileText:   map[string]string{},
	}
	for _, p := range s.stdFiles() {
		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		l := newLines(source.Normalize(raw))
		toks := scan(l.s)
		ds := decls(l.s, toks)
		fk := pathKey(p)
		idx.fileText[fk] = l.s
		f := srcFile{path: p, key: fk, text: l, toks: toks, decls: ds}
		dk := pathKey(filepath.Dir(p))
		var walk func(ds []decl)
		walk = func(ds []decl) {
			for _, d := range ds {
				h := hit{f: f, decl: d}
				idx.all = append(idx.all, h)
				idx.byDir[dk] = append(idx.byDir[dk], h)
				if d.Name != "" {
					idx.byName[d.Name] = append(idx.byName[d.Name], h)
				}
				if d.Detail == "impl" {
					iface, typ := implParts(d.Name)
					if iface != "" {
						idx.implByPart[iface] = append(idx.implByPart[iface], h)
					}
					if typ != "" && typ != iface {
						idx.implByPart[typ] = append(idx.implByPart[typ], h)
					}
				}
				if isTypeDecl(d) {
					idx.types = append(idx.types, h)
				}
				if d.Detail == "type" {
					idx.typeAliases = append(idx.typeAliases, h)
				}
				walk(d.Children)
			}
		}
		walk(ds)
	}
	idx.typeInfo = map[string]*typeInfo{}
	addTypeHits(idx.typeInfo, idx.types)
	e.idx = idx
	return idx
}

func (s *Server) openStdOverlay(idx *stdDeclIndex, dir string) (map[string]bool, []string) {
	disk := s.stdDisk()
	if disk == "" {
		return nil, nil
	}
	var openKeys map[string]bool
	var openPaths []string
	wantDir := ""
	if dir != "" {
		wantDir = pathKey(dir)
	}
	for _, d := range s.docs.all() {
		if !within(d.path, disk) {
			continue
		}
		if wantDir != "" && pathKey(filepath.Dir(d.path)) != wantDir {
			continue
		}
		k := pathKey(d.path)
		if idx != nil && !d.bom {
			if t, ok := idx.fileText[k]; ok && t == d.text.s {
				continue
			}
		}
		if openKeys == nil {
			openKeys = map[string]bool{}
		}
		openKeys[k] = true
		openPaths = append(openPaths, d.path)
	}
	return openKeys, openPaths
}

// searchStd walks std's files on disk (stdfiles.go), or those of one std
// module directory when dir is not "".
func (s *Server) searchStd(dir string, pred func(decl) bool) []hit {
	idx := s.stdIndex()
	if idx == nil {
		return nil
	}
	src := idx.all
	if dir != "" {
		src = idx.byDir[pathKey(dir)]
	}
	openKeys, openPaths := s.openStdOverlay(idx, dir)
	var out []hit
	for _, h := range src {
		if !pred(h.decl) {
			continue
		}
		if openKeys != nil && openKeys[h.f.key] {
			continue
		}
		out = append(out, h)
	}
	if len(openPaths) > 0 {
		out = append(out, s.searchPaths(openPaths, pred)...)
	}
	return out
}

// searchStdNamed returns std declarations named name matching pred in O(1).
func (s *Server) searchStdNamed(name string, pred func(decl) bool) []hit {
	idx := s.stdIndex()
	if idx == nil {
		return nil
	}
	openKeys, openPaths := s.openStdOverlay(idx, "")
	var out []hit
	for _, h := range idx.byName[name] {
		if openKeys != nil && openKeys[h.f.key] {
			continue
		}
		if pred == nil || pred(h.decl) {
			out = append(out, h)
		}
	}
	if len(openPaths) > 0 {
		out = append(out, s.searchPaths(openPaths, func(d decl) bool {
			return d.Name == name && (pred == nil || pred(d))
		})...)
	}
	return out
}

// searchStdImpls returns std impl declarations whose interface or type is part.
func (s *Server) searchStdImpls(part string) []hit {
	idx := s.stdIndex()
	if idx == nil {
		return nil
	}
	openKeys, openPaths := s.openStdOverlay(idx, "")
	var out []hit
	for _, h := range idx.implByPart[part] {
		if openKeys != nil && openKeys[h.f.key] {
			continue
		}
		out = append(out, h)
	}
	if len(openPaths) > 0 {
		out = append(out, s.searchPaths(openPaths, func(d decl) bool {
			if d.Detail != "impl" {
				return false
			}
			iface, typ := implParts(d.Name)
			return iface == part || typ == part
		})...)
	}
	return out
}

// searchStdTypes returns std's top-level type declarations (scanTypes).
func (s *Server) searchStdTypes() []hit {
	idx := s.stdIndex()
	if idx == nil {
		return nil
	}
	openKeys, openPaths := s.openStdOverlay(idx, "")
	if openKeys == nil {
		return idx.types
	}
	out := make([]hit, 0, len(idx.types))
	for _, h := range idx.types {
		if !openKeys[h.f.key] {
			out = append(out, h)
		}
	}
	if len(openPaths) > 0 {
		out = append(out, s.searchPaths(openPaths, isTypeDecl)...)
	}
	return out
}

// searchStdTypeAliases returns std's `type Name = ...` declarations (errorSetsOf).
func (s *Server) searchStdTypeAliases() []hit {
	idx := s.stdIndex()
	if idx == nil {
		return nil
	}
	openKeys, openPaths := s.openStdOverlay(idx, "")
	if openKeys == nil {
		return idx.typeAliases
	}
	out := make([]hit, 0, len(idx.typeAliases))
	for _, h := range idx.typeAliases {
		if !openKeys[h.f.key] {
			out = append(out, h)
		}
	}
	if len(openPaths) > 0 {
		out = append(out, s.searchPaths(openPaths, func(d decl) bool { return d.Detail == "type" })...)
	}
	return out
}
