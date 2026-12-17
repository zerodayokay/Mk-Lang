// Why: a single-file edit in a large workspace still pays OS file opens and
// scans for every untouched .mk file in StageLoad unless per-file import and
// digest metadata can be validated from ReadDir stat data alone.
//
// What: srcManifest, srcManifestEntry, statCUse, and world/frontCache helpers
// for stat-hinted source metadata (StdImports, HasRem, CUses, FileHash,
// ContentHash, TokenHash) keyed in cache.KindManifest per source tree.
//
// How: each disk srcTree gets one mutable manifest entry indexed by rel path,
// storing cache.FileStamp (size, mtime_ns, OS change identity, and stat time for
// Git-style 2s racy-window safety) alongside BuildID and file digests. Untouched
// files with a strong stamp outside the racy window skip disk reads via
// SourceMap.AddLazy and serve
// parseSummaryKeyOf and cimport/sysview checks directly from the manifest.
// Without a strong stamp, the ordinary source read and hash validate reuse.
// MK_CACHE_VERIFY=1 bypasses the skip and verifies every manifest field against
// the freshly read and parsed file.

package driver

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"

	"mk/internal/cache"
	"mk/internal/cimport"
	"mk/internal/diag"
	"mk/internal/iface"
	"mk/internal/source"
)

const (
	srcManifestVersion    = 2
	srcManifestMaxEntries = 8192
)

// statCUse stores the names used from one `import c.<View>` directive in a file.
type statCUse struct {
	View  string
	Names []string
}

// srcManifestEntry caches the StageLoad and StageParse file facts behind fi.
type srcManifestEntry struct {
	Stamp       cache.FileStamp
	BuildID     source.Hash
	FileHash    source.Hash // mk.file.v1 (SourceMap File.Hash)
	ContentHash source.Hash // mk.src.v1 (ParseSummary ContentHash)
	TokenHash   source.Hash // syntax.FileHash
	FileLen     uint32
	HasRem      bool
	StdImports  []string
	CUses       []statCUse
	Gen         uint64
}

type srcManifest struct {
	key     source.Hash
	mu      sync.Mutex
	gen     uint64
	dirty   bool
	entries map[string]srcManifestEntry
}

type statManSlot struct {
	once sync.Once
	man  *srcManifest
}

type statCache struct {
	mu    sync.Mutex
	slots map[source.Hash]*statManSlot
}

func (fc *frontCache) statCache() *statCache {
	fc.srcManOnce.Do(func() {
		fc.srcMan = &statCache{slots: map[source.Hash]*statManSlot{}}
	})
	return fc.srcMan
}

func srcManifestKey(t *srcTree) source.Hash {
	abs, err := filepath.Abs(t.osRoot)
	if err != nil {
		abs = t.osRoot
	}
	h := source.NewHasher("mk.driver.srcmanifest.v1")
	h.String(abs)
	h.String(t.sitePrefix)
	return h.Sum()
}

func encodeSrcManifest(m *srcManifest) []byte {
	keys := make([]string, 0, len(m.entries))
	for k := range m.entries {
		keys = append(keys, k)
	}
	slices.Sort(keys)

	var e iface.Encoder
	e.Uvarint(srcManifestVersion)
	e.Uvarint(m.gen)
	e.Uvarint(uint64(len(keys)))
	for _, rel := range keys {
		en := m.entries[rel]
		e.String(rel)
		e.Varint(en.Stamp.Size)
		e.Varint(en.Stamp.MtimeNs)
		e.Uvarint(en.Stamp.Ident[0])
		e.Uvarint(en.Stamp.Ident[1])
		e.Varint(en.Stamp.Written)
		e.Hash(en.BuildID)
		e.Hash(en.FileHash)
		e.Hash(en.ContentHash)
		e.Hash(en.TokenHash)
		e.Uvarint(uint64(en.FileLen))
		e.Bool(en.HasRem)
		e.Uvarint(uint64(len(en.StdImports)))
		for _, imp := range en.StdImports {
			e.String(imp)
		}
		e.Uvarint(uint64(len(en.CUses)))
		for _, u := range en.CUses {
			e.String(u.View)
			e.Uvarint(uint64(len(u.Names)))
			for _, n := range u.Names {
				e.String(n)
			}
		}
		e.Uvarint(en.Gen)
	}
	return e.Out()
}

func decodeSrcManifest(key source.Hash, raw []byte) (*srcManifest, error) {
	d := iface.NewDecoder(raw)
	if v := d.Uvarint(); d.Err == nil && v != srcManifestVersion {
		d.Failf("src manifest version %d", v)
	}
	gen := d.Uvarint()
	n := d.Count(100)
	entries := make(map[string]srcManifestEntry, n)
	for i := 0; i < n && d.Err == nil; i++ {
		rel := d.String()
		var en srcManifestEntry
		en.Stamp = cache.FileStamp{
			Size:    d.Varint(),
			MtimeNs: d.Varint(),
			Ident:   [2]uint64{d.Uvarint(), d.Uvarint()},
			Written: d.Varint(),
		}
		en.BuildID = d.Hash()
		en.FileHash = d.Hash()
		en.ContentHash = d.Hash()
		en.TokenHash = d.Hash()
		en.FileLen = d.U32()
		en.HasRem = d.Bool()
		ni := d.Count(1)
		if ni > 0 && d.Err == nil {
			en.StdImports = make([]string, ni)
			for j := range en.StdImports {
				en.StdImports[j] = d.String()
			}
		}
		nc := d.Count(1)
		if nc > 0 && d.Err == nil {
			en.CUses = make([]statCUse, nc)
			for j := range en.CUses {
				view := d.String()
				nn := d.Count(1)
				var names []string
				if nn > 0 && d.Err == nil {
					names = make([]string, nn)
					for k := range names {
						names[k] = d.String()
					}
				}
				en.CUses[j] = statCUse{View: view, Names: names}
			}
		}
		en.Gen = d.Uvarint()
		entries[rel] = en
	}
	if err := d.Done(); err != nil {
		return nil, err
	}
	return &srcManifest{key: key, gen: gen, entries: entries}, nil
}

func (fc *frontCache) readSrcManifest(key source.Hash) (*srcManifest, bool) {
	raw, ok, _ := fc.st.Get(cache.KindManifest, key)
	if !ok {
		return nil, false
	}
	m, err := decodeSrcManifest(key, raw)
	if err != nil {
		return nil, false
	}
	return m, true
}

func (fc *frontCache) treeManifestRead(t *srcTree) *srcManifest {
	if fc == nil || fc.noManifests || t == nil || t.osRoot == "" || t.mem != nil {
		return nil
	}
	key := srcManifestKey(t)
	sc := fc.statCache()
	sc.mu.Lock()
	sl := sc.slots[key]
	if sl == nil {
		sl = &statManSlot{}
		sc.slots[key] = sl
	}
	sc.mu.Unlock()
	sl.once.Do(func() {
		if m, ok := fc.readSrcManifest(key); ok {
			sl.man = m
		}
	})
	return sl.man
}

func (fc *frontCache) treeManifestWrite(t *srcTree) *srcManifest {
	if fc == nil || t == nil || t.osRoot == "" || t.mem != nil {
		return nil
	}
	key := srcManifestKey(t)
	if m, ok := fc.readSrcManifest(key); ok {
		return m
	}
	return &srcManifest{key: key, entries: map[string]srcManifestEntry{}}
}

func (m *srcManifest) lookup(rel string, fi os.FileInfo) (srcManifestEntry, bool) {
	if m == nil || fi == nil {
		return srcManifestEntry{}, false
	}
	m.mu.Lock()
	en, ok := m.entries[rel]
	m.mu.Unlock()
	if !ok || !en.Stamp.Matches(fi) {
		return srcManifestEntry{}, false
	}
	return en, true
}

func (m *srcManifest) trimLocked() {
	if len(m.entries) <= srcManifestMaxEntries {
		return
	}
	type item struct {
		rel string
		gen uint64
	}
	all := make([]item, 0, len(m.entries))
	for rel, en := range m.entries {
		all = append(all, item{rel: rel, gen: en.Gen})
	}
	slices.SortFunc(all, func(a, b item) int {
		if a.gen != b.gen {
			if a.gen < b.gen {
				return -1
			}
			return 1
		}
		return strings.Compare(a.rel, b.rel)
	})
	drop := len(all) - srcManifestMaxEntries
	for i := range drop {
		delete(m.entries, all[i].rel)
	}
}

func extractCUses(text string) []statCUse {
	if !strings.Contains(text, "c.") {
		return nil
	}
	want := cimport.Want{}
	cimport.Uses(text, want)
	if len(want) == 0 {
		return nil
	}
	views := make([]string, 0, len(want))
	for v := range want {
		views = append(views, v)
	}
	slices.Sort(views)
	out := make([]statCUse, 0, len(views))
	for _, v := range views {
		names := want[v]
		list := make([]string, 0, len(names))
		for n := range names {
			list = append(list, n)
		}
		slices.Sort(list)
		out = append(out, statCUse{View: v, Names: list})
	}
	return out
}

func applyStatCUses(uses []statCUse, want cimport.Want) {
	for _, u := range uses {
		dst := want[u.View]
		if dst == nil {
			dst = map[string]bool{}
			want[u.View] = dst
		}
		for _, n := range u.Names {
			dst[n] = true
		}
	}
}

func applyStatCUsesFiltered(uses []statCUse, keep func(view string, names []string) bool, want cimport.Want) {
	for _, u := range uses {
		if keep != nil && !keep(u.View, u.Names) {
			continue
		}
		dst := want[u.View]
		if dst == nil {
			dst = map[string]bool{}
			want[u.View] = dst
		}
		for _, n := range u.Names {
			dst[n] = true
		}
	}
}

func (w *world) statHitLookup(m *modNode, f *fileNode, keepSyntax bool) (srcManifestEntry, bool) {
	fc := w.front
	if fc == nil || fc.noManifests || w.customReadFile || w.keepsSyntax() || keepSyntax || f.prelude || m.tree == nil {
		return srcManifestEntry{}, false
	}
	if w.cfg.KeepSyntaxFor != nil && w.cfg.KeepSyntaxFor(m.tree.path(f.rel)) {
		return srcManifestEntry{}, false
	}
	fi, _, ok := m.tree.statInfo(f.rel)
	if !ok {
		return srcManifestEntry{}, false
	}
	man := fc.treeManifestRead(m.tree)
	if man == nil {
		return srcManifestEntry{}, false
	}
	en, hit := man.lookup(f.rel, fi)
	if !hit || uint64(en.FileLen) > w.maxFile || en.BuildID != w.buildID() {
		return srcManifestEntry{}, false
	}
	return en, true
}

func (f *fileNode) applyStatEntry(w *world, m *modNode, en *srcManifestEntry) {
	p := m.tree.path(f.rel)
	f.src = w.sm.AddLazy(p, en.FileHash, func() ([]byte, error) {
		return m.tree.readFile(f.rel)
	})
	w.noteSitePath(f.src.ID, m.tree.sitePath(f.rel))
	f.statHit = true
	f.statContentHash = en.ContentHash
	f.statTokenHash = en.TokenHash
	f.statCUses = en.CUses
	f.statStdImports = en.StdImports
	f.statHasRem = en.HasRem
}

func equalStatCUses(a, b []statCUse) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].View != b[i].View || !slices.Equal(a[i].Names, b[i].Names) {
			return false
		}
	}
	return true
}

func (fc *frontCache) verifyStatLoad(m *modNode, f *fileNode, raw []byte, imps []string, hasRem bool, scanKnown bool) {
	en := f.statVerify
	if en == nil || f.tooLarge || f.src == nil {
		return
	}
	key := srcManifestKey(m.tree)
	if f.src.Hash != en.FileHash {
		fc.mismatchKind("stat manifest", key, fmt.Sprintf("%s file hash differs", f.src.Path))
	}
	if uint32(len(f.src.Text)) != en.FileLen {
		fc.mismatchKind("stat manifest", key, fmt.Sprintf("%s length differs", f.src.Path))
	}
	if source.HashString("mk.src.v1", f.src.Text) != en.ContentHash {
		fc.mismatchKind("stat manifest", key, fmt.Sprintf("%s content hash differs", f.src.Path))
	}
	if !scanKnown {
		imps, hasRem = scanStdSource(raw)
	}
	if hasRem != en.HasRem || !slices.Equal(imps, en.StdImports) {
		fc.mismatchKind("stat manifest", key, fmt.Sprintf("%s std imports differ", f.src.Path))
	}
	if !equalStatCUses(extractCUses(f.src.Text), en.CUses) {
		fc.mismatchKind("stat manifest", key, fmt.Sprintf("%s c. uses differ", f.src.Path))
	}
}

func (fc *frontCache) verifyStatParse(m *modNode, f *fileNode) {
	en := f.statVerify
	if en == nil || f.sum == nil || m.tree == nil {
		return
	}
	if f.sum.FileAnchor.TokenHash != en.TokenHash {
		fc.mismatchKind("stat manifest", srcManifestKey(m.tree), fmt.Sprintf("%s token hash differs", f.src.Path))
	}
}

type statSnapshot struct {
	tree        *srcTree
	rel         string
	stamp       cache.FileStamp
	fileHash    source.Hash
	contentHash source.Hash
	tokenHash   source.Hash
	fileLen     uint32
	text        string
	stdImports  []string
	hasRem      bool
	scanKnown   bool
}

func (b *build) storeStatManifests(mods []*modNode, files []*fileNode, slots [][]*diag.Diagnostic) {
	fc := b.w.front
	if fc == nil || b.w.customReadFile || b.keepSyntax || b.w.keepsSyntax() {
		return
	}
	var snaps []statSnapshot
	now := fc.st.Now()
	for i, f := range files {
		if f.statHit || f.tooLarge || f.prelude || len(slots[i]) > 0 || f.sum == nil || f.src == nil {
			continue
		}
		m := mods[i]
		if m.tree == nil || m.tree.osRoot == "" || m.tree.mem != nil {
			continue
		}
		if _, overlay := m.tree.extra[f.rel]; overlay {
			continue
		}
		fi, statAt, ok := m.tree.statInfo(f.rel)
		if !ok {
			continue
		}
		stamp, ok := cache.StampOf(fi, statAt, now)
		if !ok {
			continue
		}
		text := f.src.Contents()
		snaps = append(snaps, statSnapshot{
			tree:        m.tree,
			rel:         f.rel,
			stamp:       stamp,
			fileHash:    f.src.Hash,
			contentHash: f.sum.ContentHash,
			tokenHash:   f.sum.FileAnchor.TokenHash,
			fileLen:     uint32(len(text)),
			text:        text,
			stdImports:  f.statStdImports,
			hasRem:      f.statHasRem,
			scanKnown:   f.statScanKnown,
		})
	}
	if len(snaps) == 0 {
		return
	}
	writeAll := func() {
		buildID := b.w.buildID()
		type group struct {
			tree  *srcTree
			items []statSnapshot
		}
		var groups []*group
		byTree := map[source.Hash]*group{}
		for _, s := range snaps {
			k := srcManifestKey(s.tree)
			g := byTree[k]
			if g == nil {
				g = &group{tree: s.tree}
				byTree[k] = g
				groups = append(groups, g)
			}
			g.items = append(g.items, s)
		}
		for _, g := range groups {
			man := fc.treeManifestWrite(g.tree)
			if man == nil {
				continue
			}
			man.mu.Lock()
			man.gen++
			gen := man.gen
			for _, s := range g.items {
				imps, hasRem := s.stdImports, s.hasRem
				if !s.scanKnown {
					imps, hasRem = scanStdSource([]byte(s.text))
				}
				man.entries[s.rel] = srcManifestEntry{
					Stamp:       s.stamp,
					BuildID:     buildID,
					FileHash:    s.fileHash,
					ContentHash: s.contentHash,
					TokenHash:   s.tokenHash,
					FileLen:     s.fileLen,
					HasRem:      hasRem,
					StdImports:  imps,
					CUses:       extractCUses(s.text),
					Gen:         gen,
				}
			}
			man.trimLocked()
			enc := encodeSrcManifest(man)
			man.mu.Unlock()
			_ = fc.st.Put(cache.KindManifest, man.key, enc)
		}
	}
	if fc.deferWrites {
		fc.writes("store src manifests", writeAll)
		return
	}
	writeAll()
}
