// Why: mono instantiates generics over what check, lower and borrow
// produced, and a compile-time evaluation of a generic needs mono's
// instance body; both read the session through one interface.
//
// What: monoEnv, the mono.Env over the session (Body, OnerrRuns,
// RuntimeEntry, the impl lookups and the instance bodies eval asks for),
// monoOptions, and noWorld.
//
// How: bodies come from the body store, layouts and impls from check, guard
// decisions from borrow. Instance bodies for eval are made once per
// instance name with mono.InstantiateChecked and kept, or mono's refusal of
// the instance, with the reads their instantiation made (impl lookups,
// folded requires predicates and layouts, the struct and enum fields an
// error-set parameter's argument was judged by), so a change of any of
// them invalidates a cached evaluation.

package driver

import (
	"encoding/binary"
	"runtime"
	"sync"

	"mk/internal/eval"
	"mk/internal/iface"
	"mk/internal/mir"
	"mk/internal/mono"
	"mk/internal/source"
	"mk/internal/types"
)

// FuncEdges returns pre-recorded symbolic outgoing call edges for id when
// available from a front-end interface hit (without decoding bodies).
func (e *monoEnv) FuncEdges(id types.ItemID) ([]iface.CallEdge, bool) {
	if id == types.NoItem || e.w.items == nil || e.w.sem5 == nil {
		return nil, false
	}
	it := e.w.items.Get(id)
	if it == nil {
		return nil, false
	}
	if m := e.w.sem5.module(it.Module); m != nil && m.hit != nil {
		if fr, ok := m.hit.funcRefs[it.Key]; ok && len(fr.Edges) > 0 {
			return fr.Edges, true
		}
	}
	return nil, false
}

// Prefetch decodes undecoded lazy function results from module cache hits in
// parallel before mono's substitution workers inspect them. It waits on a local
// WaitGroup so concurrent instance-limit walks and native builds never share
// frontCache.preWG.
func (e *monoEnv) Prefetch(ids []types.ItemID) {
	fc := e.w.front
	if fc == nil || len(ids) == 0 {
		return
	}
	var es []*bodyEntry
	e.w.sem5.mu.RLock()
	for _, id := range ids {
		be := e.w.sem5.bodies[id]
		if be != nil && be.lazy != nil && !be.lazy.done.Load() {
			es = append(es, be)
		}
	}
	e.w.sem5.mu.RUnlock()
	if len(es) == 0 {
		return
	}
	if len(es) == 1 {
		es[0].lazy.once.Do(es[0].lazy.decode)
		return
	}
	workers := runtime.NumCPU()
	if e.w.cfg.Jobs > 0 && e.w.cfg.Jobs < workers {
		workers = e.w.cfg.Jobs
	}
	if workers <= 1 {
		for _, be := range es {
			be.lazy.once.Do(be.lazy.decode)
		}
		return
	}
	fc.preOnce.Do(func() { fc.preSem = make(chan struct{}, runtime.NumCPU()) })
	chunks := min(workers, len(es))
	chunkSize := (len(es) + chunks - 1) / chunks
	var errs []*source.InternalError
	var wg sync.WaitGroup
	for start := 0; start < len(es); start += chunkSize {
		end := min(start+chunkSize, len(es))
		chunk := es[start:end]
		idx := len(errs)
		errs = append(errs, nil)
		wg.Add(1)
		go func(idx int, chunk []*bodyEntry) {
			defer wg.Done()
			errs[idx] = source.Guard("prefetch", source.Span{}, func() {
				fc.preSem <- struct{}{}
				defer func() { <-fc.preSem }()
				for _, be := range chunk {
					be.lazy.once.Do(be.lazy.decode)
				}
			})
		}(idx, chunk)
	}
	wg.Wait()
	for _, ie := range errs {
		if ie != nil {
			panic(ie)
		}
	}
}

// monoEnv is mono.Env over the session: the body store, check's layouts and
// impl table, borrow's guard decisions. Every method is safe for concurrent
// use (the body store and check are; the instance cache takes its lock).
type monoEnv struct {
	w *world

	mu    sync.Mutex
	insts map[source.Hash]served // instance bodies for eval by InstanceName; lookup only
}

// served is one instance body for eval and the reads its instantiation
// made (readingEnv): eval records them with the body (eval.Body.Reads), so
// adding or removing an impl of Free invalidates a cached evaluation through
// an instance that resolved Release or folded HasFree, and a field edit
// that gives or takes an error set invalidates one the instance was
// refused to, or ran for.
type served struct {
	b     *mir.Body
	reads []types.Read
	// miss is mono's refusal of the instance (mono.SetMiss), b nil: its
	// generic's body writes a parameter as an error that the arguments
	// give a type that is no set.
	miss *mono.SetMiss
	// shared is mono's refusal of the instance (mono.SharedBeforeFailMiss),
	// b nil: an argument for a type parameter in Signature.SharedBeforeFail
	// holds a cell of a non-plain value.
	shared *mono.SharedBeforeFailMiss
}

// evalBody is sv as eval's body: ready, refused (BodySetMiss or
// BodySharedBeforeFail) or, with no body at all, poisoned.
func (sv served) evalBody() eval.Body {
	switch {
	case sv.b != nil:
		return eval.Body{MIR: sv.b, State: eval.BodyReady, Reads: sv.reads}
	case sv.miss != nil:
		return eval.Body{State: eval.BodySetMiss, Reads: sv.reads, Instance: sv.miss.Instance, SetArg: sv.miss.Arg}
	case sv.shared != nil:
		return eval.Body{
			State:     eval.BodySharedBeforeFail,
			Reads:     sv.reads,
			Instance:  sv.shared.Instance,
			Callee:    sv.shared.Callee,
			Param:     sv.shared.Param,
			SharedArg: sv.shared.Arg,
		}
	}
	return eval.Body{State: eval.BodyPoisoned}
}

// readingEnv is monoEnv for one instantiation: ImplMethod also keeps the
// reads of check's ImplOf, which monoEnv's own ImplMethod drops, and it is
// mono's BodyReader, LayoutReader and FieldsReader.
type readingEnv struct {
	*monoEnv
	reads types.ReadSet
}

func (r *readingEnv) ImplMethod(ifc types.ItemID, m uint32, self types.TypeID) (types.ItemID, []types.GenericArg, bool) {
	return r.monoEnv.implMethod(ifc, m, self, &r.reads)
}

// ReadBody (mono.BodyReader) keeps the body of a requires predicate the
// instance folded, as eval records a body it enters.
func (r *readingEnv) ReadBody(item types.ItemID) {
	r.reads.Add(types.Read{Kind: types.ReadBody, Key: r.w.items.Get(item).Key})
}

// ReadFields (mono.FieldsReader) records ReadFields "all" of a struct or
// enum whose fields the instantiation read to judge an argument against
// an error-set parameter, whether or not it refused the instance, so a
// warm build redoes an evaluation that ran or was refused the instance
// when one of those fields changes.
func (r *readingEnv) ReadFields(item types.ItemID) {
	r.reads.Add(types.Read{Kind: types.ReadFields, Key: r.w.items.Get(item).Key, Name: "all"})
}

// ReadShape (mono.ShapeReader) records ReadShape of a struct or enum whose
// shape a closed SharedBeforeFail judgement depends on, so a warm build
// invalidates when an inline type flips between plain and non-plain.
func (r *readingEnv) ReadShape(item types.ItemID) {
	r.reads.Add(types.Read{Kind: types.ReadShape, Key: r.w.items.Get(item).Key})
}

// ReadLayout (mono.LayoutReader) records ReadLayout for every named or error
// type a by-value walk of t reaches, matching eval's noteType, so a folded
// requires predicate or substituted SizeOf argument invalidates a warm front
// cache when a private or generic layout it read changes.
func (r *readingEnv) ReadLayout(t types.TypeID) {
	w := r.w
	if w.sem5 == nil {
		return
	}
	s := w.sem5
	tab := w.tab
	seen := map[types.TypeID]bool{}
	seenErr := map[types.ItemID]bool{}
	var visit func(types.TypeID)
	visit = func(cur types.TypeID) {
		if cur == types.NoType || seen[cur] {
			return
		}
		seen[cur] = true
		ty := tab.Get(cur)
		switch ty.Kind {
		case types.KNamed:
			it := w.items.Get(ty.Item)
			l := s.chk.Layout(cur)
			h := s.hash.Layout(&l)
			name := s.hash.LayoutName(ty.Args)
			r.reads.Add(types.Read{Kind: types.ReadLayout, Key: it.Key, Name: name, Hash: h})
			for _, a := range ty.Args {
				if !a.IsConst {
					visit(a.Type)
				}
			}
		case types.KArray, types.KOptional:
			visit(ty.Elem)
		case types.KErrorUnion, types.KErrorSet:
			visit(ty.Elem)
			for _, m := range tab.Members(ty.Errors) {
				if !m.IsParam && !seenErr[m.Item] {
					seenErr[m.Item] = true
					it := w.items.Get(m.Item)
					if d, ok := it.Decl.(*types.ErrorDecl); ok {
						b := binary.AppendUvarint(nil, uint64(len(d.Fields)))
						for _, f := range d.Fields {
							l := s.chk.Layout(f.Type)
							lh := s.hash.Layout(&l)
							b = append(b, lh[:]...)
						}
						h := source.HashBytes("mk.eval.errorlayout.v1", b)
						r.reads.Add(types.Read{Kind: types.ReadLayout, Key: it.Key, Hash: h})
					}
				}
			}
		case types.KRecord:
			for _, f := range ty.Fields {
				visit(f.Type)
			}
		}
	}
	visit(t)
}

func (s *semantics) monoEnv(w *world) *monoEnv {
	s.monoOnce.Do(func() { s.menv = &monoEnv{w: w, insts: map[source.Hash]served{}} })
	return s.menv
}

func (e *monoEnv) Table() *types.Table       { return e.w.tab }
func (e *monoEnv) Items() *types.Items       { return e.w.items }
func (e *monoEnv) Consts() *types.ConstTable { return e.w.tab.Consts() }
func (e *monoEnv) Hasher() *iface.Hasher     { return e.w.sem5.hash }

// World answers every read with a zero hash (noWorld), so
// Instance.Content does not depend on the reads.
func (e *monoEnv) World() iface.World { return noWorld{} }

// Body is the item's MIR when stage 6 lowered it and stage 7 accepted it
// (or skipped it); nil for a bodiless item and for a body the build marked
// failed, which mono treats as an extern: no further work.
func (e *monoEnv) Body(id types.ItemID) *mir.Body {
	b := e.w.sem5.body(id)
	if b == nil || b.mir == nil || b.state != eval.BodyReady {
		return nil
	}
	return b.mir
}

// Layout is check's layout of a closed type.
func (e *monoEnv) Layout(t types.TypeID) *types.Layout {
	l := e.w.sem5.chk.Layout(t)
	return &l
}

// SitePos is where a hook's site at sp points, named as a panic site is:
// package-relative, not the SourceMap path, which is absolute for a package
// named by an absolute root. It keeps a dependency's canonical id; codegen
// shows the local name (codegen.displaySite).
func (e *monoEnv) SitePos(sp source.Span) (string, source.LineCol) {
	return e.w.sitePath(sp.File), e.w.sm.LineCol(source.Pos{File: sp.File, Off: sp.Start})
}

// OnerrRuns is borrow's decision for the guard ending block b of item's
// body. A body with a guard and no decision was not accepted by
// stage 7, which no instance body can be: an ICE.
func (e *monoEnv) OnerrRuns(item types.ItemID, b mir.BlockID) bool {
	be := e.w.sem5.body(item)
	if be == nil || int(b) >= len(be.onerr) {
		source.ICEf(source.Span{}, "driver: no onerr decision for block %d of %s", b, e.w.items.Get(item).Key)
	}
	return be.onerr[b]
}

// RuntimeEntry finds a std function by stable key.
func (e *monoEnv) RuntimeEntry(key types.Key) (types.ItemID, bool) { return e.w.items.ByKey(key) }

// ImplMethod resolves method m of interface iface on the closed type self:
// check's impl for (iface, self), its member named as the interface's
// method m, and the impl's generic arguments bound by matching its target
// against self (check's ImplArgs, the binding ImplOf's search made).
func (e *monoEnv) ImplMethod(ifc types.ItemID, m uint32, self types.TypeID) (types.ItemID, []types.GenericArg, bool) {
	var rs types.ReadSet
	return e.implMethod(ifc, m, self, &rs)
}

// implMethod is ImplMethod with ImplOf's reads kept in rs.
func (e *monoEnv) implMethod(ifc types.ItemID, m uint32, self types.TypeID, rs *types.ReadSet) (types.ItemID, []types.GenericArg, bool) {
	w := e.w
	d, ok := w.items.Get(ifc).Decl.(*types.InterfaceDecl)
	if !ok || int(m) >= len(d.Methods) {
		return types.NoItem, nil, false
	}
	impl, ok := w.sem5.chk.ImplOf(ifc, nil, self, rs)
	if !ok {
		return types.NoItem, nil, false
	}
	if impl == types.NoItem {
		// A structural yes (Format on an error set of several
		// members) has no impl item; mono intercepts it before asking,
		// so reaching here is a compiler bug.
		source.ICEf(source.Span{}, "ImplMethod: ImplOf answered a structural yes with no impl item; mono must intercept an error set's Format")
	}
	name := w.in.Str(d.Methods[m].Name)
	fn, ok := w.items.ByKey(types.ImplMemberKey(w.items.Get(impl).Key, name))
	if !ok {
		return types.NoItem, nil, false
	}
	args, ok := w.sem5.chk.ImplArgs(impl, self)
	if !ok {
		return types.NoItem, nil, false
	}
	return fn, args, true
}

// instance is the instance body of a generic fn with args, as eval asks for
// it (Program.Body), or mono's body of a non-generic caller of a Slice[T]
// function (args nil): mono.InstantiateChecked, once per instance name. nil
// when the generic body is not available (failed, bodiless) or mono
// refuses the instance.
func (e *monoEnv) instance(fn types.ItemID, args []types.GenericArg) *mir.Body {
	return e.instanceReads(fn, args).b
}

// instanceReads is instance with the reads the instantiation made, for
// eval.Body.Reads, and mono's refusal (served.miss or served.shared).
func (e *monoEnv) instanceReads(fn types.ItemID, args []types.GenericArg) served {
	w := e.w
	gb := e.Body(fn)
	if gb == nil {
		return served{}
	}
	key := w.sem5.hash.InstanceName(w.items.Get(fn).Key, args)
	e.mu.Lock()
	sv, ok := e.insts[key]
	e.mu.Unlock()
	if ok {
		return sv
	}
	re := &readingEnv{monoEnv: e}
	if len(args) > 0 {
		sv.shared = e.checkSharedBeforeFail(re, fn, args, mono.VisibleGenerics(gb))
	}
	if sv.shared == nil {
		sv.b, sv.miss = mono.InstantiateChecked(re, fn, args, w.monoOptions())
	}
	sv.reads = re.reads.Sorted()
	e.mu.Lock()
	if prev, ok := e.insts[key]; ok {
		sv = prev // first store wins, so every evaluation sees one body
	} else {
		e.insts[key] = sv
	}
	e.mu.Unlock()
	return sv
}

// callsSliceFn reports whether b calls a Slice[T] namespace function: a
// direct callee whose owner is an interface (only Slice[T] declares such
// functions). It mirrors mono's own test (slice.go), under which
// mono.Instantiate rewrites a non-generic body.
func callsSliceFn(items *types.Items, b *mir.Body) bool {
	for i := range b.Blocks {
		t := &b.Blocks[i].Term
		if t.Kind != mir.TermCall && t.Kind != mir.TermTailCall || t.Callee.Kind != mir.CallDirect || t.Callee.Fn.Item == types.NoItem {
			continue
		}
		it := items.Get(t.Callee.Fn.Item)
		if it.Owner == types.NoItem {
			continue
		}
		if _, ok := items.Get(it.Owner).Decl.(*types.InterfaceDecl); ok {
			return true
		}
	}
	return false
}

// monoOptions are the build's mono.Options. Validate is on, as for lower
// (the driver validates in dev and test builds of mk itself).
func (w *world) monoOptions() mono.Options {
	opt := mono.Options{Profile: w.cfg.Profile, Target: w.cfg.Target, Known: &w.sem5.known, Validate: true, LibcMode: w.libcBuild(),
		Jobs: w.cfg.Jobs, Debug: w.cfg.Debug}
	w.lazyMonoOptions(&opt) // lazylink.go
	return opt
}

// noWorld is the iface.World monoEnv gives mono: every part
// exists with a zero hash. Deterministic, and never stored.
type noWorld struct{}

func (noWorld) Part(types.Read) (source.Hash, bool) { return source.Hash{}, true }
