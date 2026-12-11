// Why: requests on one editor snapshot should not repeat lexical scans.
// What: fileInfo, the snapshot's code tokens, items, bracket depths, locals
// and unsafe intervals.
// How: bracket links and item boundaries let the index read structure once,
// even when brackets do not balance. Lookups only read the finished index.

package lsp

import "sort"

type fileInfo struct {
	ct     []token
	items  []fileItem
	depth  []int // depth before each token, plus the depth at EOF
	close  []int // closing token for each opener, or len(ct)
	braces []int // opening brace offsets
	unsafe [][2]int
}

type fileItem struct {
	first, last int // inclusive code token indexes
	methods     []fileItem
	locals      map[string]fileLocalName
}

// fileStructure is the bracket and line context used to build fileInfo.
type fileStructure struct {
	text        string
	ct          []token
	depth       []int
	parent      []int // innermost open bracket before each token, or -1
	block       []int // innermost open brace before each token, or -1
	close       []int // closing token for each opener, or len(ct)
	nextBlock   []int // first brace outside brackets, from this token on
	parenEnd    []int // end of the run of ')' starting at this token
	patternHead []int // line head of a pattern ending at this token, or -1
}

// fileInfo uses the index of the same snapshot that supplied the text and
// tokens. For a disk snapshot the caller keeps the index for its request.
func (f srcFile) fileInfo() *fileInfo {
	if d := f.text.doc; d != nil {
		return d.fileInfo()
	}
	return newFileInfo(f.text.s, f.toks)
}

func newFileInfo(text string, toks []token) *fileInfo {
	ct := code(toks)
	p := readFileStructure(text, ct)
	f := &fileInfo{ct: ct, depth: p.depth, close: p.close}
	if len(ct) == 0 {
		return f
	}
	first := 0
	for k, tok := range ct {
		if k > 0 && p.depth[k] == 0 && tok.NL && !p.continuesItem(k) {
			f.items = append(f.items, p.readItem(first, k-1))
			first = k
		}
		if p.word(k) == "{" {
			f.braces = append(f.braces, tok.Start)
		}
		if p.word(k) == "unsafe" && k+2 < len(ct) && ct[k+1].Kind == tString && p.word(k+2) == "{" {
			f.addUnsafe(tok.Start, ct[min(p.close[k+2], len(ct)-1)].End)
		}
	}
	f.items = append(f.items, p.readItem(first, len(ct)-1))
	return f
}

func readFileStructure(text string, ct []token) fileStructure {
	n := len(ct)
	p := fileStructure{
		text: text, ct: ct, depth: make([]int, n+1),
		parent: make([]int, n), block: make([]int, n), close: make([]int, n),
		nextBlock: make([]int, n+1), parenEnd: make([]int, n), patternHead: make([]int, n),
	}
	open, brace := -1, -1
	for k, tok := range ct {
		p.parent[k], p.block[k] = open, brace
		p.depth[k+1] = p.depth[k]
		w := p.word(k)
		switch w {
		case "{", "(", "[":
			open, p.close[k] = k, n
			if w == "{" {
				brace = k
			}
			p.depth[k+1]++
		case "}", ")", "]":
			// Bracket kinds do not have to match in an unfinished buffer.
			if open >= 0 {
				p.close[open] = k
				open, brace = p.parent[open], p.block[open]
				p.depth[k+1]--
			}
		}
		p.patternHead[k] = -1
		if class(text, tok) != classKeyword && (tok.Kind == tIdent || w == "." || w == "(") {
			if tok.NL {
				if w != "(" {
					p.patternHead[k] = k
				}
			} else if k > 0 {
				p.patternHead[k] = p.patternHead[k-1]
			}
		}
	}
	p.nextBlock[n] = n
	for k := n - 1; k >= 0; k-- {
		p.nextBlock[k] = p.nextBlock[k+1]
		p.parenEnd[k] = k
		switch p.word(k) {
		case "{":
			p.nextBlock[k] = k
		case "(", "[":
			p.nextBlock[k] = p.nextBlock[min(p.close[k]+1, n)]
		case ")":
			if p.word(k+1) == ")" {
				p.parenEnd[k] = p.parenEnd[k+1]
			}
		}
	}
	return p
}

func (p *fileStructure) word(k int) string { return word(p.text, p.ct, k) }

func (p *fileStructure) continuesItem(k int) bool {
	return continuesItem(p.text, p.ct, k)
}

func (p *fileStructure) readItem(a, b int) fileItem {
	item := fileItem{first: a, last: b, locals: p.readLocals(a, b)}
	if open := p.methodBody(a, b); open <= b {
		end := min(p.close[open], b)
		depth := p.depth[open] + 1
		for k := open + 1; k < end; k++ {
			if p.depth[k] != depth || (k != open+1 && !p.ct[k].NL) {
				continue
			}
			name := k
			if p.word(k) == "export" {
				name++
			}
			name = skipEffects(p.text, p.ct, name)
			if name >= end || !isIdent(p.ct, name) || (p.word(name+1) != "(" && p.word(name+1) != "[") {
				continue
			}
			last := name
			for last+1 < end && (p.depth[last+1] != depth || !p.ct[last+1].NL) {
				last++
			}
			item.methods = append(item.methods, fileItem{first: k, last: last, locals: p.readLocals(k, last)})
		}
	}
	return item
}

func (p *fileStructure) methodBody(a, b int) int {
	for k := a; k <= b; k++ {
		switch p.word(k) {
		case "export", "linear", "mut", "plain", "view", "naked", "unsafe", "open":
		case "packed", "align":
			if p.word(k+1) == "(" {
				k = p.close[k+1]
			}
		case "impl":
			return p.nextBlock[k+1]
		case "interface":
			if k < b && isIdent(p.ct, k+1) {
				return p.nextBlock[k+2]
			}
			return b + 1
		default:
			return b + 1
		}
	}
	return b + 1
}

// itemOf finds the most specific item containing token k.
func (f *fileInfo) itemOf(k int) *fileItem {
	if k < 0 || k >= len(f.ct) {
		return nil
	}
	i := sort.Search(len(f.items), func(i int) bool { return f.items[i].last >= k })
	item := &f.items[i]
	// Two method ranges can overlap if 'export' is on a separate line.
	// Their ends coincide, so the first covering range wins.
	j := sort.Search(len(item.methods), func(j int) bool { return item.methods[j].last >= k })
	if j < len(item.methods) && item.methods[j].first <= k {
		return &item.methods[j]
	}
	return item
}

func (f *fileInfo) addUnsafe(start, end int) {
	if n := len(f.unsafe); n > 0 && start <= f.unsafe[n-1][1] {
		f.unsafe[n-1][1] = max(f.unsafe[n-1][1], end)
		return
	}
	f.unsafe = append(f.unsafe, [2]int{start, end})
}

func (f *fileInfo) inUnsafe(off int) bool {
	i := sort.Search(len(f.unsafe), func(i int) bool { return f.unsafe[i][1] > off })
	return i < len(f.unsafe) && f.unsafe[i][0] <= off
}

type fileLocalName struct {
	sites      []fileLocal
	steps      []localStep // visibility changes, needed only for names declared more than once
	firstParam bool        // whether the first declaration colors this spelling as a parameter
}

type fileLocal struct {
	start int
	end   int // last visible byte offset, or -1 if the local reaches the item end
	param bool
}

type localStep struct {
	from int // first byte offset at which this step applies
	at   int // the active declaration's start, or -1
}

const (
	fileNotLocal = iota
	fileBinding
	fileLoop
	fileParam
)

func (p *fileStructure) readLocals(a, b int) map[string]fileLocalName {
	var out map[string]fileLocalName
	for k := a; k <= b; k++ {
		if !isIdent(p.ct, k) {
			continue
		}
		kind := p.localKind(a, b, k)
		if kind == fileNotLocal {
			continue
		}
		if out == nil {
			out = make(map[string]fileLocalName)
		}
		site := fileLocal{start: p.ct[k].Start, end: -1, param: kind == fileParam}
		if end := p.localEnd(a, b, k, kind); end < b {
			site.end = p.ct[end].End
		}
		name := p.word(k)
		entry := out[name]
		if len(entry.sites) == 0 {
			entry.firstParam = p.word(k+1) == ":" && p.word(k+2) != "=" && p.parameter(a, k)
		}
		entry.sites = append(entry.sites, site)
		out[name] = entry
	}
	for name, entry := range out {
		if len(entry.sites) > 1 {
			entry.indexVisibility(p.ct[b].End + 1)
			out[name] = entry
		}
	}
	return out
}

// hasSite reports whether this spelling is a declaration at off.
func (n fileLocalName) hasSite(off int) bool {
	i := sort.Search(len(n.sites), func(i int) bool { return n.sites[i].start >= off })
	return i < len(n.sites) && n.sites[i].start == off
}

func (p *fileStructure) localKind(a, b, k int) int {
	prev, next := p.word(k-1), p.word(k+1)
	switch {
	case next == ":" && k+2 <= b && p.word(k+2) == "=" && p.ct[k+2].Start == p.ct[k+1].End:
		return fileBinding
	case prev == "var":
		return fileBinding
	case next == "," || next == "in":
		if prev == "for" && p.startsFor(k-1) || prev == "mut" && k > a && p.startsFor(k-2) {
			return fileLoop
		}
	}
	if next == ":" && (prev == "(" || prev == "," || prev == "const") && p.parameter(a, k) {
		return fileParam
	}
	if prev == "," && (next == "in" || p.word(k-3) == "for") {
		return fileLoop
	}
	if (prev == "(" || prev == "," || prev == ":" && isIdent(p.ct, k-2) && (p.word(k-3) == "(" || p.word(k-3) == ",")) && p.pattern(a, b, k, next) {
		return fileBinding
	}
	if prev == "else" && next == "{" || next == ":" && p.ct[k].NL && p.word(k+2) != "for" && p.parent[k] >= a && p.word(p.parent[k]) == "{" {
		return fileBinding
	}
	return fileNotLocal
}

func (p *fileStructure) startsFor(k int) bool {
	if p.word(k) != "for" {
		return false
	}
	prev := p.word(k - 1)
	return p.ct[k].NL || prev == ":" || prev == "{"
}

func (p *fileStructure) parameter(a, k int) bool {
	open := p.parent[k]
	if open < a {
		return false
	}
	switch p.word(open) {
	case "[":
		return true
	case "(":
		return p.word(open-1) == "fn" || p.nextBlock[a] >= open
	}
	return false
}

func (p *fileStructure) pattern(a, b, k int, next string) bool {
	if next != ")" && next != "," {
		return false
	}
	open := p.parent[k]
	if open < a || p.word(open) != "(" || p.close[open] >= b {
		return false
	}
	last := p.close[open]
	if last+1 < b && p.word(last+1) == ")" {
		last = min(p.parenEnd[last+1], b-1)
	}
	switch p.word(last + 1) {
	case ":":
		return p.word(last+2) == "="
	case "{":
		// A match arm's pattern starts at the head of its line.
		if open > 0 {
			h := p.patternHead[open-1]
			return h > a || open == a && h == open-1
		}
	}
	return false
}

func (p *fileStructure) localEnd(a, b, k, kind int) int {
	switch kind {
	case fileLoop:
		return p.blockEnd(k+1, b)
	case fileParam:
		if open := p.parent[k]; open >= a && p.word(open) == "(" && p.word(open-1) == "fn" {
			if end := p.close[open]; end < b {
				return p.blockEnd(end+1, b)
			}
		}
	case fileBinding:
		if open := p.block[k]; open >= a {
			return min(p.close[open], b)
		}
	}
	return b
}

func (p *fileStructure) blockEnd(from, b int) int {
	if open := p.nextBlock[from]; open <= b {
		return min(p.close[open], b)
	}
	return b
}

// indexVisibility keeps the newest still-visible declaration on top of a
// stack. Older declarations below it need no expiry event until exposed.
func (n *fileLocalName) indexVisibility(end int) {
	active := make([]fileLocal, 0, len(n.sites))
	for _, site := range n.sites {
		active = n.expire(active, site.start+1)
		active = append(active, site)
		n.step(site.start+1, site.start)
	}
	n.expire(active, end)
}

func (n *fileLocalName) expire(active []fileLocal, before int) []fileLocal {
	for len(active) > 0 {
		end := active[len(active)-1].end
		if end < 0 || end >= before {
			break
		}
		at := -1
		for len(active) > 0 {
			top := active[len(active)-1]
			if top.end < 0 || top.end > end {
				at = top.start
				break
			}
			active = active[:len(active)-1]
		}
		n.step(end+1, at)
	}
	return active
}

func (n *fileLocalName) step(from, at int) {
	if i := len(n.steps) - 1; i >= 0 && n.steps[i].from == from {
		n.steps[i].at = at
		return
	}
	n.steps = append(n.steps, localStep{from: from, at: at})
}

// localDecl finds the visible declaration of name in item at byte offset off.
// The latest earlier declaration wins. With none earlier, the first later
// declaration can be a parameter, but only before the next opening brace.
// If probes is non-nil, it accumulates name lookups and ordered comparisons.
func (f *fileInfo) localDecl(item *fileItem, off int, name string, probes *int) (int, bool) {
	if item == nil {
		return -1, false
	}
	if probes != nil {
		(*probes)++
	}
	n := item.locals[name]
	if len(n.sites) == 0 {
		return -1, false
	}
	if len(n.sites) == 1 {
		s := n.sites[0]
		if s.start < off && (s.end < 0 || off <= s.end) {
			return s.start, true
		}
	} else {
		i := searchLocal(len(n.steps), func(i int) bool { return n.steps[i].from > off }, probes) - 1
		if i >= 0 && n.steps[i].at >= 0 {
			return n.steps[i].at, true
		}
	}
	i := searchLocal(len(n.sites), func(i int) bool { return n.sites[i].start >= off }, probes)
	if i < len(n.sites) && n.sites[i].param {
		start := n.sites[i].start
		j := searchLocal(len(f.braces), func(j int) bool { return f.braces[j] >= off }, probes)
		if j == len(f.braces) || start < f.braces[j] {
			return start, true
		}
	}
	return -1, false
}

func searchLocal(n int, after func(int) bool, probes *int) int {
	if probes == nil {
		return sort.Search(n, after)
	}
	return sort.Search(n, func(i int) bool {
		(*probes)++
		return after(i)
	})
}
