// Why: a function's signature is what callers in other modules compile
// against, so its hash decides when they recheck; it must cover every
// public fact of the signature and nothing positional.
//
// What: writeGenerics, writeSig and their readers (the store form) and
// Hasher.Signature (mk.sig).
//
// How: mk.sig writes the item key, name, receiver, generics with bounds,
// params, result, error set, flows (the automatic result source included),
// contracts by body hash and text, variadic, exported, extern, the cpu
// clause's feature set and, outside the literal form, the type parameters
// of SharedBeforeFail; never a span. Contract bodies are always hashed: a
// missing one is an ICE, never a key fallback.

package iface

import (
	"mk/internal/source"
	"mk/internal/types"
)

// writeGenerics writes generic parameters: const, name, bounds, type, span.
func (w *walker) writeGenerics(gs []types.GenericParam) {
	w.e.Uvarint(uint64(len(gs)))
	for i := range gs {
		g := &gs[i]
		w.e.Bool(g.Const)
		w.sym(g.Name)
		w.writeBounds(g.Bounds)
		w.typ(g.Type)
		w.span(g.Span)
	}
}

func (w *walker) writeBounds(bs []types.Bound) {
	w.e.Uvarint(uint64(len(bs)))
	for i := range bs {
		w.writeBound(&bs[i])
	}
}

func (w *walker) writeBound(b *types.Bound) {
	w.e.Uvarint(uint64(b.Kind))
	w.item(b.Item)
	w.genericArgs(b.Args)
	w.e.Uvarint(uint64(b.Inner))
}

// writeSig writes a signature. literal omits the item key and name (the
// literal form of mk.fn tag 2, hash form only). In hash form a contract
// is its kind, its body's mk.body hash and its text; in store form, its
// kind, its predicate item, its span and its text.
func (w *walker) writeSig(s *types.Signature, literal bool) {
	e := w.e
	if !literal {
		w.item(s.Item)
		w.sym(s.Name)
	}
	// Low two bits retain the receiver. Unqualified signatures are unchanged.
	flags := uint64(s.Receiver) | uint64(s.Effects)<<2
	if len(s.Validity) > 0 {
		flags |= 512
	}
	if s.GPU {
		flags |= 1024
	}
	if s.Shader != nil {
		flags |= 2048
	}
	e.Uvarint(flags)
	if len(s.Validity) > 0 {
		e.Uvarint(uint64(len(s.Validity)))
		for _, v := range s.Validity {
			e.Uvarint(uint64(v.Param))
			e.String(v.Event)
			e.Bool(v.Invalidates)
		}
	}
	if s.Shader != nil {
		e.Uvarint(uint64(s.Shader.Stage))
		if s.Shader.Stage == types.ShaderCompute {
			w.constArg(s.Shader.Workgroup[0])
			w.constArg(s.Shader.Workgroup[1])
			w.constArg(s.Shader.Workgroup[2])
		}
	}
	w.writeGenerics(s.Generics)
	e.Uvarint(uint64(s.OwnGenerics))
	e.Uvarint(uint64(len(s.Params)))
	for i := range s.Params {
		p := &s.Params[i]
		w.sym(p.Name)
		w.typ(p.Type)
		e.Bool(p.Const)
		e.Bool(p.Var)
		e.Uvarint(uint64(p.Into))
		w.writeIntoTargets(p.IntoTargets)
		w.span(p.Span)
	}
	w.typ(s.Result)
	w.errset(s.Errors)
	w.writeSources(s.Flows.Sources)
	w.writeFieldSources(s.Flows.Fields)
	e.Bool(s.Flows.Declared)
	w.writeStores(s.Flows.Stores)
	w.writeEnds(s.Flows.Ends)
	e.Bool(s.Flows.Ambiguous)
	e.Bool(s.Flows.ClauseError)
	e.Uvarint(uint64(len(s.Contracts)))
	for _, c := range s.Contracts {
		e.Uvarint(uint64(c.Kind))
		if w.store() {
			w.item(c.Body)
			w.span(c.Span)
			e.String(c.Text) // E0706's clause fact on a cached callee
		} else {
			e.Hash(w.h.Body(w.h.needBody(c.Body)))
			// The clause's text too: check folds a same-module clause from its
			// AST and matches a restatement by this text, and two clauses that
			// check tells apart can lower to one body. `requires SizeOf[T]() +
			// SizeOf[u8]() < 4` does not fold and `requires SizeOf[T]() + 1 <
			// 4` does, but both lower to the same body, so without the text a
			// caller would keep the old verdict from a warm cache.
			e.String(c.Text)
		}
	}
	e.Bool(s.Variadic)
	e.Bool(s.Exported)
	e.Bool(s.Extern)
	w.writeStrings(s.CPU) // the cpu clause's closure
	if !literal {
		// Stage 7's (borrow, bottom-up by SCC), and a public fact: a body
		// edit that changes it rechecks the callers in other modules. A fn
		// literal's content name is its literal form, which a hash may take
		// before stage 7 has run, so that form leaves it out; no other
		// module calls a literal.
		w.writeU32s(s.SharedBeforeFail)
	}
	if w.store() {
		// The declaration's spelling of its aliases: display only, so
		// not in the hash, which a spelling-only edit then keeps.
		w.writeStrings(s.Spelled)
		// Private lifetime contracts are store-only so private body edits
		// never perturb public API hashes (mk.sig / APIHash).
		w.writeBoundaryOpt(s.Boundary)
	}
	w.span(s.Span)
}

// writeU32s writes a count and the numbers.
func (w *walker) writeU32s(xs []uint32) {
	w.e.Uvarint(uint64(len(xs)))
	for _, x := range xs {
		w.e.Uvarint(uint64(x))
	}
}

func (w *walker) writeOriginBits(bs types.OriginBits) {
	w.e.Uvarint(uint64(len(bs)))
	for _, word := range bs {
		w.e.Uvarint(word)
	}
}

func (w *walker) writeOriginPair(p types.OriginPair) {
	w.writeOriginBits(p.Shared)
	w.writeOriginBits(p.Exclusive)
}

func (w *walker) writeBoundaryOpt(b *types.BoundarySummary) {
	e := w.e
	if b == nil {
		e.Bool(false)
		return
	}
	e.Bool(true)
	e.Uvarint(uint64(b.NumParams))
	e.Uvarint(uint64(len(b.PathOrigins)))
	for _, po := range b.PathOrigins {
		e.Uvarint(uint64(po.Param))
		e.Uvarint(uint64(len(po.Path)))
		for _, step := range po.Path {
			e.Uvarint(uint64(step))
		}
	}
	e.Uvarint(uint64(len(b.Returns)))
	for _, r := range b.Returns {
		e.Bool(r.Whole)
		e.Uvarint(uint64(r.Field))
		w.writeOriginPair(r.OriginPair)
	}
	e.Uvarint(uint64(len(b.Writes)))
	for _, wd := range b.Writes {
		e.Uvarint(uint64(wd.Param))
		e.Uvarint(uint64(len(wd.Path)))
		for _, step := range wd.Path {
			e.Uvarint(uint64(step))
		}
		w.writeOriginPair(wd.OriginPair)
	}
	w.writeOriginPair(b.WriteGlobal)
	e.Uvarint(uint64(len(b.MustEndOnSuccess)))
	for _, p := range b.MustEndOnSuccess {
		e.Uvarint(uint64(p))
	}
}

// sig is the mk.sig hash of s, in literal form when literal is set.
func (h *Hasher) sig(s *types.Signature, literal bool) source.Hash {
	var e Encoder
	w := walker{e: &e, h: h}
	w.writeSig(s, literal)
	return e.sum(DomSig)
}

// Signature is the mk.sig hash of s. Every contract body must be
// available through the body accessor: an absent one is an ICE.
func (h *Hasher) Signature(s *types.Signature) source.Hash { return h.sig(s, false) }

// readGenerics reads what writeGenerics wrote.
func (r *reader) readGenerics(d *Decoder) []types.GenericParam {
	n := d.Count(4)
	if n == 0 {
		return nil
	}
	out := make([]types.GenericParam, n)
	for i := range out {
		g := &out[i]
		g.Const = d.Bool()
		g.Name = r.sym(d)
		g.Bounds = r.readBounds(d)
		g.Type = r.typ(d, 0)
		g.Span = r.span(d)
	}
	return out
}

func (r *reader) readBounds(d *Decoder) []types.Bound {
	n := d.Count(3)
	if n == 0 {
		return nil
	}
	out := make([]types.Bound, n)
	for i := range out {
		out[i] = r.readBound(d)
	}
	return out
}

func (r *reader) readBound(d *Decoder) types.Bound {
	b := types.Bound{Kind: types.BoundKind(d.U8()), Item: r.item(d), Args: r.readGenericArgs(d, 0)}
	b.Inner = types.BoundKind(d.U8())
	if b.Kind > types.BoundZero {
		d.Failf("bound kind %d", b.Kind)
	}
	if b.Inner > types.BoundZero || b.Inner == types.BoundFields {
		d.Failf("inner bound kind %d", b.Inner)
	}
	return b
}

// readSig reads a store-form signature.
func (r *reader) readSig(d *Decoder) types.Signature {
	s := types.Signature{Item: r.item(d), Name: r.sym(d)}
	flags := d.Uvarint()
	if flags >= 4096 {
		d.Failf("invalid signature flags %d", flags)
	}
	s.Receiver = types.Receiver(flags & 3)
	s.Effects = types.Effects((flags >> 2) & 127)
	s.GPU = flags&1024 != 0
	if flags&512 != 0 {
		for n := d.Count(3); n > 0; n-- {
			s.Validity = append(s.Validity, types.Validity{Param: types.ParamIndex(d.U32()), Event: d.String(), Invalidates: d.Bool()})
		}
	}
	if flags&2048 != 0 {
		st := types.ShaderStage(d.U8())
		if st < types.ShaderCompute || st > types.ShaderFragment {
			d.Failf("invalid shader stage %d", st)
		}
		sh := &types.ShaderInfo{Stage: st}
		if st == types.ShaderCompute {
			sh.Workgroup[0] = r.readConstArg(d, 0)
			sh.Workgroup[1] = r.readConstArg(d, 0)
			sh.Workgroup[2] = r.readConstArg(d, 0)
		}
		s.Shader = sh
	}
	s.Generics = r.readGenerics(d)
	s.OwnGenerics = d.U32()
	n := d.Count(7)
	if n > 0 {
		s.Params = make([]types.Param, n)
	}
	for i := range s.Params {
		p := &s.Params[i]
		p.Name = r.sym(d)
		p.Type = r.typ(d, 0)
		p.Const = d.Bool()
		p.Var = d.Bool()
		p.Into = types.ParamIndex(d.U32())
		p.IntoTargets = r.readIntoTargets(d, 0)
		p.Span = r.span(d)
	}
	for _, v := range s.Validity {
		if v.Param == 0 || int(v.Param) > len(s.Params) || v.Event == "" {
			d.Failf("invalid event parameter %d", v.Param)
		}
	}
	s.Result = r.typ(d, 0)
	s.Errors = r.errset(d, 0)
	s.Flows.Sources = r.readSources(d, 0)
	s.Flows.Fields = r.readFieldSources(d, 0)
	s.Flows.Declared = d.Bool()
	s.Flows.Stores = r.readStores(d, 0)
	s.Flows.Ends = r.readEnds(d)
	s.Flows.Ambiguous = d.Bool()
	s.Flows.ClauseError = d.Bool()
	n = d.Count(3)
	for i := 0; i < n; i++ {
		c := types.Contract{Kind: types.ContractKind(d.U8()), Body: r.item(d), Span: r.span(d)}
		c.Text = d.String()
		s.Contracts = append(s.Contracts, c)
	}
	s.Variadic = d.Bool()
	s.Exported = d.Bool()
	s.Extern = d.Bool()
	s.CPU = readStrings(d)
	s.SharedBeforeFail = readSharedBeforeFail(d, len(s.Generics))
	s.Spelled = readStrings(d)
	s.Boundary = r.readBoundaryOpt(d)
	s.Span = r.span(d)
	return s
}

// readSharedBeforeFail reads what writeU32s wrote for
// Signature.SharedBeforeFail: indexes into generics generics long, strictly
// increasing.
func readSharedBeforeFail(d *Decoder, generics int) []uint32 {
	n := d.Count(1)
	if n == 0 {
		return nil
	}
	out := make([]uint32, n)
	for i := range out {
		out[i] = d.U32()
		if int(out[i]) >= generics || i > 0 && out[i] <= out[i-1] {
			d.Failf("shared-before-fail index %d of %d generics", out[i], generics)
			return nil
		}
	}
	return out
}

func (r *reader) readOriginBits(d *Decoder) types.OriginBits {
	n := d.Count(1)
	if n == 0 {
		return nil
	}
	out := make(types.OriginBits, n)
	for i := range out {
		out[i] = d.Uvarint()
	}
	return out
}

func (r *reader) readOriginPair(d *Decoder) types.OriginPair {
	return types.OriginPair{
		Shared:    r.readOriginBits(d),
		Exclusive: r.readOriginBits(d),
	}
}

func (r *reader) readBoundaryOpt(d *Decoder) *types.BoundarySummary {
	if !d.Bool() {
		return nil
	}
	b := &types.BoundarySummary{NumParams: d.U32()}
	nPath := d.Count(2)
	if nPath > types.MaxBoundaryPathOrigins {
		d.Failf("boundary path origins %d exceeds cap %d", nPath, types.MaxBoundaryPathOrigins)
		return nil
	}
	if nPath > 0 {
		b.PathOrigins = make([]types.BoundaryPathOrigin, nPath)
	}
	for i := range b.PathOrigins {
		p := types.ParamIndex(d.U32())
		if p == types.NoParam || uint32(p) > b.NumParams {
			d.Failf("boundary path origin param %d out of 1..%d", p, b.NumParams)
			return nil
		}
		m := d.Count(1)
		if m == 0 || m > types.MaxBoundaryPathSteps {
			d.Failf("boundary path steps %d out of 1..%d", m, types.MaxBoundaryPathSteps)
			return nil
		}
		path := make([]uint32, m)
		for j := range path {
			path[j] = d.U32()
		}
		b.PathOrigins[i] = types.BoundaryPathOrigin{Param: p, Path: path}
	}
	nRet := d.Count(4)
	if nRet > 0 {
		b.Returns = make([]types.ReturnDest, nRet)
	}
	for i := range b.Returns {
		b.Returns[i] = types.ReturnDest{
			Whole:      d.Bool(),
			Field:      d.U32(),
			OriginPair: r.readOriginPair(d),
		}
	}
	nWrite := d.Count(4)
	if nWrite > 0 {
		b.Writes = make([]types.WriteDest, nWrite)
	}
	for i := range b.Writes {
		p := types.ParamIndex(d.U32())
		if p == types.NoParam || uint32(p) > b.NumParams {
			d.Failf("boundary write param %d out of 1..%d", p, b.NumParams)
			return nil
		}
		m := d.Count(1)
		var path []uint32
		if m > 0 {
			path = make([]uint32, m)
			for j := range path {
				path[j] = d.U32()
			}
		}
		b.Writes[i] = types.WriteDest{
			Param:      p,
			Path:       path,
			OriginPair: r.readOriginPair(d),
		}
	}
	b.WriteGlobal = r.readOriginPair(d)
	nEnd := d.Count(1)
	if nEnd > 0 {
		b.MustEndOnSuccess = make([]types.ParamIndex, nEnd)
	}
	for i := range b.MustEndOnSuccess {
		p := types.ParamIndex(d.U32())
		if p == types.NoParam || uint32(p) > b.NumParams {
			d.Failf("boundary must-end param %d out of 1..%d", p, b.NumParams)
			return nil
		}
		b.MustEndOnSuccess[i] = p
	}
	if d.Err != nil {
		return nil
	}
	return b
}
