// Why: monomorphizing generic functions that differ only in phantom type
// parameters or identical-ABI non-carrier &T arguments multiplies LLVM IR and
// compile time without changing generated machine code, ABI, or backtraces.
//
// What: collector.polymorphize and its template eligibility, ABI-shape
// equivalence, structural MIR verification, and Hopcroft callee refinement.
//
// How: when !opt.Debug, generic functions without if-is tests, TypeKey calls,
// SizeOf, fields loops, or asm are checked to verify which parameters are either
// phantom or strictly behind non-dereferenced &T. Concrete instances whose &T
// arguments are non-carrier Freeze non-view types with matching &T Layout.Shape
// and identical structural MIR/callees are linked via Instance.ShareOf to the
// lowest-key canonical instance, preserving all Instances.List rows and keys
// while emitting only one shared body in Partition and codegen.

package mono

import (
	"strconv"
	"strings"

	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

type paramRole uint8

const (
	paramPhantom paramRole = iota
	paramNonCarrierRef
	paramExact
)

type itemPolyPlan struct {
	eligible bool
	roles    []paramRole
	sig      *types.Signature
	gb       *mir.Body
}

func maxRole(a, b paramRole) paramRole {
	if a > b {
		return a
	}
	return b
}

func (c *collector) polymorphize(out *Instances) {
	if c.opt.Debug || len(out.List) < 2 {
		return
	}
	plans := map[types.ItemID]*itemPolyPlan{}
	planOf := func(id types.ItemID) *itemPolyPlan {
		if p, ok := plans[id]; ok {
			return p
		}
		p := c.buildPolyPlan(id)
		plans[id] = p
		return p
	}

	// Build initial canonical equivalence key per instance. Instances ineligible
	// for sharing stay in singleton classes keyed by their own list index.
	baseKey := make([]string, len(out.List))
	eligible := make([]bool, len(out.List))
	refMaps := make([]map[types.TypeID]string, len(out.List))
	classOf := make([]int, len(out.List))

	for i := range out.List {
		inst := &out.List[i]
		classOf[i] = i
		p := planOf(inst.Item)
		if p == nil || !p.eligible || inst.Body == nil || inst.Generics == 0 || inst.Generics != len(p.roles) {
			continue
		}
		k, rmap, ok := c.polyInstanceKey(inst, p)
		if !ok {
			continue
		}
		// Hash structural body with eligible &T normalized and callees masked;
		// Hopcroft refinement below then splits on distinct canonical callees.
		bh := c.structBodyHash(inst.Body, inst.CPU, rmap, nil, classOf)
		h := source.NewHasher("mk.mono.poly.base.v1")
		h.String(k)
		h.Hash(bh)
		s := h.Sum()
		baseKey[i] = string(s[:])
		refMaps[i] = rmap
		eligible[i] = true
	}

	// Initial partition by baseKey.
	assignClasses := func(keys []string) (classes [][]int, nextClass []int) {
		byKey := map[string]int{}
		nextClass = make([]int, len(out.List))
		for i := range out.List {
			if !eligible[i] {
				nextClass[i] = len(classes)
				classes = append(classes, []int{i})
				continue
			}
			cid, ok := byKey[keys[i]]
			if !ok {
				cid = len(classes)
				byKey[keys[i]] = cid
				classes = append(classes, nil)
			}
			classes[cid] = append(classes[cid], i)
			nextClass[i] = cid
		}
		return classes, nextClass
	}

	classes, curClass := assignClasses(baseKey)

	// Iterative Hopcroft-style refinement until callee classes stabilize.
	refinedKeys := make([]string, len(out.List))
	for {
		for i := range out.List {
			if !eligible[i] {
				continue
			}
			bh := c.structBodyHash(out.List[i].Body, out.List[i].CPU, refMaps[i], out, curClass)
			h := source.NewHasher("mk.mono.poly.step.v1")
			h.String(baseKey[i])
			h.Hash(bh)
			s := h.Sum()
			refinedKeys[i] = string(s[:])
		}
		nextClasses, nextClass := assignClasses(refinedKeys)
		if len(nextClasses) == len(classes) {
			same := true
			for i := range curClass {
				if curClass[i] != nextClass[i] {
					same = false
					break
				}
			}
			if same {
				break
			}
		}
		classes = nextClasses
		curClass = nextClass
	}

	// Pick canonical representative (lowest sorted List index) per shared class.
	for _, cls := range classes {
		if len(cls) < 2 {
			continue
		}
		canon := cls[0]
		for _, member := range cls[1:] {
			out.List[member].ShareOf = canon + 1
			out.List[canon].AddrTaken = out.List[canon].AddrTaken || out.List[member].AddrTaken
			out.List[canon].Spawned = out.List[canon].Spawned || out.List[member].Spawned
		}
	}
}

func (c *collector) buildPolyPlan(id types.ItemID) *itemPolyPlan {
	it := c.env.Items().Get(id)
	if it == nil || it.Kind == types.KindLiteral {
		return &itemPolyPlan{}
	}
	fd, ok := it.Decl.(*types.FuncDecl)
	if !ok || fd.Sig.IsGPU() {
		return &itemPolyPlan{}
	}
	gb := c.env.Body(id)
	if gb == nil || len(gb.Asms) > 0 || hiddenGenerics(gb) > 0 {
		return &itemPolyPlan{}
	}
	vis := VisibleGenerics(gb)
	if vis == 0 {
		return &itemPolyPlan{}
	}
	for bi := range gb.Blocks {
		blk := &gb.Blocks[bi]
		for si := range blk.Stmts {
			switch blk.Stmts[si].Rvalue.Kind {
			case mir.RvTypeIs, mir.RvSizeOf, mir.RvAlignOf, mir.RvFieldCount, mir.RvFieldName:
				return &itemPolyPlan{}
			}
		}
		t := &blk.Term
		if t.Kind == mir.TermTypeTest {
			return &itemPolyPlan{}
		}
		if t.Kind == mir.TermCall || t.Kind == mir.TermTailCall {
			if t.Callee.Kind == mir.CallInterface {
				return &itemPolyPlan{}
			}
			if t.Callee.Kind == mir.CallDirect {
				if t.Callee.Fn.Item == types.NoItem {
					return &itemPolyPlan{}
				}
				cit := c.env.Items().Get(t.Callee.Fn.Item)
				if cit != nil {
					ck := cit.Key.String()
					if ck == "std.dyn.erased.Key" || strings.HasPrefix(ck, "std.raw.") || strings.HasPrefix(ck, "std.core.Slice") {
						return &itemPolyPlan{}
					}
					if cit.Owner != types.NoItem {
						if _, isIface := c.env.Items().Get(cit.Owner).Decl.(*types.InterfaceDecl); isIface {
							return &itemPolyPlan{}
						}
					}
				}
			}
		}
	}

	tab := c.env.Table()
	roles := make([]paramRole, vis)
	type checkKey struct {
		t        types.TypeID
		underRef bool
	}
	seen := map[checkKey]bool{}
	var checkConst func(types.ConstArg)
	var checkType func(types.TypeID, bool)

	checkConst = func(a types.ConstArg) {
		switch a.Kind {
		case types.CAParam:
			if int(a.Param) < vis {
				roles[a.Param] = paramExact
			}
		case types.CASizeOf:
			checkType(a.Type, false)
		}
	}

	checkType = func(t types.TypeID, underRef bool) {
		if t == types.NoType {
			return
		}
		ck := checkKey{t: t, underRef: underRef}
		if seen[ck] {
			return
		}
		seen[ck] = true
		ty := tab.Get(t)
		switch ty.Kind {
		case types.KParam:
			idx := int(ty.Index)
			if idx >= vis {
				return
			}
			if !underRef {
				roles[idx] = paramExact
			} else {
				roles[idx] = maxRole(roles[idx], paramNonCarrierRef)
			}
		case types.KRef:
			if tab.Get(ty.Elem).Kind == types.KParam {
				checkType(ty.Elem, true)
			} else {
				checkType(ty.Elem, false)
			}
		case types.KMut, types.KRawPtr, types.KSlice, types.KMutSlice, types.KOptional:
			checkType(ty.Elem, false)
		case types.KArray:
			checkConst(ty.Len)
			checkType(ty.Elem, false)
		case types.KErrorUnion, types.KErrorSet:
			for _, m := range tab.Members(ty.Errors) {
				if m.IsParam && int(m.Param) < vis {
					roles[m.Param] = paramExact
				}
			}
			checkType(ty.Elem, false)
		case types.KRecord:
			for _, f := range ty.Fields {
				checkType(f.Type, false)
			}
		case types.KNamed:
			for _, a := range ty.Args {
				if a.IsConst {
					checkConst(a.Const)
				} else {
					checkType(a.Type, false)
				}
			}
		case types.KFn:
			for _, p := range ty.Fn.Params {
				checkType(p.Type, false)
			}
			checkType(ty.Fn.Result, false)
			for _, m := range tab.Members(ty.Fn.Errors) {
				if m.IsParam && int(m.Param) < vis {
					roles[m.Param] = paramExact
				}
			}
			for _, s := range ty.Fn.Sources {
				for _, step := range s.Path {
					checkType(step.Type, false)
				}
			}
			for _, s := range ty.Fn.Stores {
				for _, step := range s.IntoPath {
					checkType(step.Type, false)
				}
			}
		}
	}

	// Inspect signature types.
	for _, p := range fd.Sig.Params {
		checkType(p.Type, false)
	}
	checkType(fd.Sig.Result, false)
	for _, m := range tab.Members(fd.Sig.Errors) {
		if m.IsParam && int(m.Param) < vis {
			roles[m.Param] = paramExact
		}
	}

	// Inspect body types except callee GenericArgs ranges (which may forward
	// KParam(k) safely to another eligible helper, verified by Hopcroft).
	for _, l := range gb.Locals {
		checkType(l.Type, false)
	}
	for _, pr := range gb.Projections {
		checkType(pr.Type, false)
	}
	for _, o := range gb.Operands {
		checkType(o.Type, false)
	}
	for _, a := range gb.Args {
		checkType(a.Operand.Type, false)
	}
	for _, lp := range gb.Loops {
		checkType(lp.FieldsOf, false)
	}

	// Track which GenericArgs slots belong to direct calls with bodies; any
	// GenericArg in RvFnRef, OpConst reloc, or bodiless call marks paramExact.
	callOwned := make([]bool, len(gb.GenericArgs))
	for bi := range gb.Blocks {
		blk := &gb.Blocks[bi]
		for si := range blk.Stmts {
			rv := &blk.Stmts[si].Rvalue
			if rv.Kind == mir.RvZero {
				checkType(rv.Type, false)
			}
			if rv.Kind == mir.RvRepeat || rv.Kind == mir.RvConstArg {
				checkConst(rv.Len)
			}
			if rv.Kind == mir.RvFnRef {
				for gi := rv.Fn.Args.Start; gi < rv.Fn.Args.End(); gi++ {
					ga := gb.GenericArgs[gi]
					if ga.IsConst {
						checkConst(ga.Const)
					} else {
						checkType(ga.Type, false)
					}
				}
			}
		}
		t := &blk.Term
		if isCall(t) && t.Callee.Kind == mir.CallDirect {
			hasBody := c.env.Body(t.Callee.Fn.Item) != nil
			for gi := t.Callee.Fn.Args.Start; gi < t.Callee.Fn.Args.End(); gi++ {
				if hasBody {
					callOwned[gi] = true
				}
			}
		}
	}
	for gi, ga := range gb.GenericArgs {
		if ga.IsConst {
			checkConst(ga.Const)
			continue
		}
		if callOwned[gi] && tab.Get(ga.Type).Kind == types.KParam {
			// Passing KParam directly to another body callee is resolved by
			// Hopcroft refinement; it does not read KParam's layout locally.
			continue
		}
		checkType(ga.Type, false)
	}

	hasShareable := false
	for _, r := range roles {
		if r != paramExact {
			hasShareable = true
			break
		}
	}
	return &itemPolyPlan{eligible: hasShareable, roles: roles, sig: &fd.Sig, gb: gb}
}

func isInterfaceType(env Env, t types.TypeID) bool {
	ty := env.Table().Get(t)
	if ty.Kind != types.KNamed || ty.Item == types.NoItem {
		return false
	}
	it := env.Items().Get(ty.Item)
	if it == nil {
		return false
	}
	_, ok := it.Decl.(*types.InterfaceDecl)
	return ok
}

func isNonCarrierPointee(env Env, t types.TypeID) (types.Shape, bool) {
	tab := env.Table()
	ty := tab.Get(t)
	switch ty.Kind {
	case types.KRef, types.KMut, types.KRawPtr, types.KSlice, types.KMutSlice, types.KStr,
		types.KFn, types.KOptional, types.KErrorUnion, types.KErrorSet,
		types.KParam, types.KSelf, types.KInfer, types.KPoison:
		return types.Shape{}, false
	}
	if isInterfaceType(env, t) {
		return types.Shape{}, false
	}
	l := env.Layout(t)
	if l == nil {
		return types.Shape{}, false
	}
	s := l.Shape
	if s.Carrier || s.View || s.LoanInterior || s.Opaque {
		return types.Shape{}, false
	}
	// Real check.Layout sets s.Kind != 0 and Freeze for non-carrier Freeze values.
	if s.Kind != 0 && (!s.Freeze || s.Kind != types.Plain) {
		return types.Shape{}, false
	}
	rl := env.Layout(tab.Ref(t))
	if rl == nil {
		return types.Shape{}, false
	}
	return rl.Shape, true
}

func hashShape(h interface {
	Uvarint(uint64)
	Bool(bool)
}, s types.Shape) {
	h.Uvarint(s.Size)
	h.Uvarint(uint64(s.Align))
	h.Uvarint(uint64(s.ABI.Kind))
	h.Uvarint(uint64(s.ABI.Count))
	h.Bool(s.ABI.Byval)
	for i := 0; i < int(s.ABI.Count) && i < len(s.ABI.Parts); i++ {
		p := s.ABI.Parts[i]
		h.Uvarint(uint64(p.Class))
		h.Uvarint(uint64(p.Bytes))
	}
	h.Uvarint(uint64(s.Kind))
	h.Bool(s.Carrier)
	h.Bool(s.View)
	h.Bool(s.MutView)
	h.Bool(s.PlainView)
	h.Bool(s.LoanInterior)
	h.Bool(s.Opaque)
	h.Bool(s.Send)
	h.Bool(s.Share)
	h.Bool(s.Freeze)
}

func (c *collector) polyInstanceKey(inst *Instance, plan *itemPolyPlan) (string, map[types.TypeID]string, bool) {
	h := source.NewHasher("mk.mono.poly.inst.v1")
	h.Uvarint(uint64(inst.Item))
	h.Uvarint(uint64(len(inst.CPU)))
	for _, cpu := range inst.CPU {
		h.String(cpu)
	}
	h.Uvarint(uint64(len(inst.Args)))
	refMap := map[types.TypeID]string{}
	tab := c.env.Table()

	for k, a := range inst.Args {
		if k >= inst.Generics {
			h.Bool(true)
			h.Uvarint(uint64(a.Const.Kind))
			h.Uvarint(uint64(a.Const.Value))
			h.Uvarint(uint64(a.Const.Type))
			continue
		}
		h.Bool(false)
		role := plan.roles[k]
		switch role {
		case paramPhantom:
			if a.IsConst {
				return "", nil, false
			}
			// Phantom arguments carry zero layout or runtime effect; even carrier
			// phantom tags collapse unless a forwarded call distinguishes them.
			h.Uvarint(1)
		case paramNonCarrierRef:
			if a.IsConst {
				return "", nil, false
			}
			refShape, ok := isNonCarrierPointee(c.env, a.Type)
			if !ok {
				return "", nil, false
			}
			sh := source.NewHasher("mk.mono.poly.refshape.v1")
			hashShape(sh, refShape)
			sig := sh.Sum()
			tag := "&:" + strconv.Itoa(k) + ":" + string(sig[:8])
			h.Uvarint(2)
			h.Hash(sig)
			refMap[tab.Ref(a.Type)] = tag
		default:
			h.Uvarint(3)
			if a.IsConst {
				h.Uvarint(uint64(a.Const.Kind))
				h.Uvarint(uint64(a.Const.Value))
				h.Uvarint(uint64(a.Const.Type))
			} else {
				h.Uvarint(uint64(a.Type))
			}
		}
	}
	sum := h.Sum()
	return string(sum[:]), refMap, true
}

// calleeKey is the key merge gives the instance r names from the body of an
// instance with feature set cpu: keyOf over its generic and const value
// arguments, with the features a direct call makes it inherit, which it
// also returns.
func (c *collector) calleeKey(cpu []string, r request) (Key, []string) {
	_, extra := c.instanceCPU(cpu, r)
	return c.keyCPU(keyOf(c.env, r.item, r.args), r.item, r.args, extra), extra
}

// structBodyHash hashes the MIR body structure of an instance with feature
// set cpu, canonicalizing eligible &T local types via refMap and resolving
// direct call/fn-ref targets through classOf when out != nil.
func (c *collector) structBodyHash(b *mir.Body, cpu []string, refMap map[types.TypeID]string, out *Instances, classOf []int) source.Hash {
	h := source.NewHasher("mk.mono.poly.body.v1")
	hashType := func(t types.TypeID) {
		if tag, ok := refMap[t]; ok {
			h.Bool(true)
			h.String(tag)
			return
		}
		h.Bool(false)
		h.Uvarint(uint64(t))
	}
	// hashFn hashes the callee a request names: before refinement (out ==
	// nil) its item only; after, the class of the instance collect keyed it
	// by (calleeKey), else its item, inherited features and exact arguments.
	hashFn := func(item types.ItemID, req func() request) {
		if out == nil || item == types.NoItem {
			h.Bool(false)
			h.Uvarint(uint64(item))
			return
		}
		r := req()
		k, extra := c.calleeKey(cpu, r)
		if idx, ok := out.index[k.Text]; ok {
			h.Bool(true)
			h.Uvarint(uint64(classOf[idx]))
			return
		}
		h.Bool(false)
		h.Uvarint(uint64(item))
		h.Uvarint(uint64(len(extra)))
		for _, f := range extra {
			h.String(f)
		}
		// No instance: the exact arguments, never refMap's placeholder, which
		// would make callees at different pointee types one.
		h.Uvarint(uint64(len(r.args)))
		for _, a := range r.args {
			if a.IsConst {
				h.Bool(true)
				h.Uvarint(uint64(a.Const.Kind))
				h.Uvarint(uint64(a.Const.Value))
				h.Uvarint(uint64(a.Const.Type))
			} else {
				h.Bool(false)
				h.Uvarint(uint64(a.Type))
			}
		}
	}
	hashOperand := func(o mir.Operand) {
		h.Uvarint(uint64(o.Kind))
		hashType(o.Type)
		switch o.Kind {
		case mir.OpCopy, mir.OpMove:
			h.Uvarint(uint64(o.Place.Local))
			h.Uvarint(uint64(o.Place.Proj.Start))
			h.Uvarint(uint64(o.Place.Proj.Len))
		case mir.OpImm:
			h.Uvarint(o.Bits)
		case mir.OpConst:
			h.Uvarint(uint64(o.Const))
		}
	}

	h.Uvarint(uint64(b.ParamCount))
	h.Uvarint(uint64(len(b.Locals)))
	for _, l := range b.Locals {
		hashType(l.Type)
		h.Uvarint(uint64(l.Kind))
		h.Uvarint(uint64(l.Param))
		h.Bool(l.Var)
	}
	h.Uvarint(uint64(len(b.Projections)))
	for _, p := range b.Projections {
		h.Uvarint(uint64(p.Kind))
		h.Bool(p.FieldLoop)
		h.Uvarint(uint64(p.Sel))
		h.Uvarint(uint64(p.A))
		hashType(p.Type)
	}
	h.Uvarint(uint64(len(b.Operands)))
	for _, o := range b.Operands {
		hashOperand(o)
	}
	h.Uvarint(uint64(len(b.Args)))
	for _, a := range b.Args {
		hashOperand(a.Operand)
		h.Uvarint(uint64(a.Mode))
	}
	h.Uvarint(uint64(len(b.Blocks)))
	for bi := range b.Blocks {
		blk := &b.Blocks[bi]
		h.Uvarint(uint64(len(blk.Stmts)))
		for si := range blk.Stmts {
			st := &blk.Stmts[si]
			h.Uvarint(uint64(st.Kind))
			switch st.Kind {
			case mir.StAssign:
				h.Uvarint(uint64(st.Place.Local))
				h.Uvarint(uint64(st.Place.Proj.Start))
				h.Uvarint(uint64(st.Place.Proj.Len))
				rv := &st.Rvalue
				h.Uvarint(uint64(rv.Kind))
				h.Uvarint(uint64(rv.Borrow))
				h.Uvarint(uint64(rv.Origin))
				h.Uvarint(uint64(rv.Un))
				h.Uvarint(uint64(rv.Bin))
				h.Uvarint(uint64(rv.Cast))
				h.Uvarint(uint64(rv.Agg))
				h.Bool(rv.HasLo)
				h.Bool(rv.HasHi)
				hashType(rv.Type)
				hashOperand(rv.A)
				hashOperand(rv.B)
				h.Uvarint(uint64(rv.Ops.Start))
				h.Uvarint(uint64(rv.Ops.Len))
				h.Uvarint(uint64(rv.Variant))
				h.Uvarint(uint64(rv.Item))
				if rv.Kind == mir.RvFnRef {
					hashFn(rv.Fn.Item, func() request { return c.fnRefReq(b, rv.Fn, st.Span) })
				} else if rv.Kind == mir.RvRepeat || rv.Kind == mir.RvConstArg {
					h.Uvarint(uint64(rv.Len.Kind))
					h.Uvarint(uint64(rv.Len.Param))
					h.Uvarint(uint64(rv.Len.Value))
					h.Uvarint(uint64(rv.Len.Type))
				}
			case mir.StScopeEnd, mir.StJoin:
				h.Uvarint(uint64(st.Local))
				h.Bool(st.Cancel)
			case mir.StConsume:
				h.Uvarint(uint64(st.Place.Local))
				h.Uvarint(uint64(st.Place.Proj.Start))
				h.Uvarint(uint64(st.Place.Proj.Len))
			}
		}
		t := &blk.Term
		h.Uvarint(uint64(t.Kind))
		h.Uvarint(uint64(t.Target))
		h.Bool(t.ElseExit)
		h.Uvarint(uint64(t.Default))
		h.Uvarint(uint64(t.Dest.Local))
		h.Uvarint(uint64(t.Dest.Proj.Start))
		h.Uvarint(uint64(t.Dest.Proj.Len))
		h.Bool(t.HasErr)
		h.Uvarint(uint64(t.Err.Kind))
		h.Uvarint(uint64(t.Err.Block))
		h.Uvarint(uint64(t.Err.Error))
		h.Uvarint(uint64(t.Spawn))
		h.Uvarint(uint64(t.Yes))
		h.Uvarint(uint64(t.No))
		h.Uvarint(uint64(t.Exit))
		h.Uvarint(uint64(t.Panic))
		h.Bool(t.HasMsg)
		h.Bool(t.NewError)
		hashOperand(t.On)
		hashOperand(t.Msg)
		h.Uvarint(uint64(t.Callee.Kind))
		h.Uvarint(uint64(t.Callee.Builtin))
		hashOperand(t.Callee.Value)
		if isCall(t) && t.Callee.Kind == mir.CallDirect {
			hashFn(t.Callee.Fn.Item, func() request { return c.callReq(b, t) })
		}
		h.Uvarint(uint64(t.Args.Start))
		h.Uvarint(uint64(t.Args.Len))
		if t.Cases.Len > 0 {
			for _, cs := range b.Cases[t.Cases.Start:t.Cases.End()] {
				h.Uvarint(cs.Value)
				h.Uvarint(uint64(cs.Target))
			}
		}
	}
	return h.Sum()
}
