// Why: translating monomorphized MIR into structured GPUIR bridges Mk's
// full type/borrow/generic system to SPIR-V 1.6 and HLSL SM 6.0+ while
// enforcing cross-module non-recursion (E1304), barrier-safe OOB/div0/shift
// lowering, helper inlining for refs/resources/workgroup memory, and exact
// capability inference.
//
// What: Compile(env, entry) -> (*Module, []*diag.Diagnostic), MIR type/const
// lowering, place/rvalue/statement lowering, helper inlining & sub-function
// emission, and cross-module Tarjan SCC recursion checking.
//
// How: checks call-graph acyclicity first, decodes the entry signature via
// caps.go, lowers MIR bodies through structurize.go, inlines helpers carrying
// refs/resources/workgroup/tokens/barriers, emits pure value helpers as GPUIR
// functions, and finishes with checkUniformity (E1305) and inferCapabilities.

package gpuir

import (
	"fmt"
	"math"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// Compile lowers a monomorphized shader entry point and all reachable `gpu`
// helpers into a verified structured GPUIR Module.
func Compile(env Env, entry *Instance) (*Module, []*diag.Diagnostic) {
	if entry == nil || entry.Body == nil {
		return nil, []*diag.Diagnostic{diag.New(diag.E1306, source.Span{}, "gpuir: missing shader entry body")}
	}
	it := env.Items().Get(entry.Item)
	if it == nil {
		return nil, []*diag.Diagnostic{diag.New(diag.E1306, source.Span{}, "gpuir: missing shader entry item")}
	}
	fd, ok := it.Decl.(*types.FuncDecl)
	if !ok || !fd.Sig.IsShader() {
		return nil, []*diag.Diagnostic{diag.New(diag.E1301, it.Span, "gpuir: entry is not a `shader` function")}
	}

	c := &compiler{
		env:            env,
		typeMap:        map[types.TypeID]TypeID{},
		structFieldMap: map[types.TypeID][]int32{},
		privMap:        map[types.ItemID]uint32{},
		helperFunc:     map[string]uint32{},
		mod: &Module{
			Name:  entry.Name,
			Entry: "main",
			Span:  it.Span,
			Types: NewTypeTable(),
		},
	}

	// 1. Cross-module recursion check via Tarjan SCC over concrete instances.
	if rdiags := c.checkRecursion(entry); len(rdiags) > 0 {
		return nil, rdiags
	}

	// 2. Create entry Func slot 0 and decode entry signature (bindings, I/O, prologue).
	entryFn := &Func{Name: "main", RetType: c.mod.Types.Void}
	c.mod.Funcs = append(c.mod.Funcs, entryFn)
	c.mod.EntryFunc = 0

	params, outPlan := c.decodeEntrySignature(entry)

	// 3. Lower entry body.
	entryCFG := analyzeCFG(entry.Body)
	if entryCFG.irreducible {
		c.err(diag.E1306, c.mod.Span, "shader control flow contains an irreducible loop")
		return nil, c.diags
	}
	fl := &funcLower{
		c:             c,
		mod:           c.mod,
		fn:            entryFn,
		body:          entry.Body,
		cfg:           entryCFG,
		isEntry:       true,
		outPlan:       outPlan,
		locals:        make([]localBinding, len(entry.Body.Locals)),
		aliasAssigned: make([]bool, len(entry.Body.Locals)),
	}
	var prologue []Stmt
	for p := uint32(1); p <= entry.Body.ParamCount; p++ {
		info := params[p]
		switch info.kind {
		case localBindValue:
			fl.locals[p] = localBinding{kind: localBindValue, local: info.local}
			prologue = append(prologue, info.prologue...)
		case localBindResource, localBindWorkgroup, localBindImmediate, localBindToken:
			fl.locals[p] = localBinding{kind: info.kind, id: info.id}
		}
	}
	fl.initNonParamLocals()
	bodyStmts := fl.emitRegion(entryCFG.resolve(mir.EntryBlock), mir.NoBlock, nil, LocalID(0xffffffff), false)
	entryFn.Body = append(prologue, bodyStmts...)

	// 4. GPUIR cleanup/optimization (DontUnroll loop hints & direct Uniform/Immediate forwarding).
	optimize(c.mod)

	// 5. Static uniformity check (E1305) & exact capability inference.
	c.diags = append(c.diags, checkUniformity(c.mod)...)
	c.diags = append(c.diags, inferCapabilities(c.mod)...)

	if len(c.diags) > 0 {
		return nil, c.diags
	}
	return c.mod, nil
}

type compiler struct {
	env            Env
	mod            *Module
	typeMap        map[types.TypeID]TypeID
	structFieldMap map[types.TypeID][]int32
	privMap        map[types.ItemID]uint32
	helperFunc     map[string]uint32
	diags          []*diag.Diagnostic
}

func (c *compiler) err(code diag.Code, at source.Span, msg string) {
	c.diags = append(c.diags, diag.New(code, at, msg))
}

// --- Function lowering & helper inlining ---

type bindLocalKind uint8

const (
	localBindNone bindLocalKind = iota
	localBindValue
	localBindRef
	localBindResource
	localBindWorkgroup
	localBindImmediate
	localBindToken
	localBindRayQuery
)

type localBinding struct {
	kind  bindLocalKind
	local LocalID // localBindValue, localBindRayQuery
	id    uint32  // localBindResource, localBindWorkgroup
	ref   LValue  // localBindRef (aliased place in enclosing Func)
	// For refs to resource/workgroup/immediate (e.g. &self on Uniform/Storage/Workgroup):
	refKind bindLocalKind
	refID   uint32
}

type funcLower struct {
	c             *compiler
	mod           *Module
	fn            *Func
	body          *mir.Body
	cfg           *cfgInfo
	isEntry       bool
	outPlan       entryOutputPlan
	locals        []localBinding
	aliasAssigned []bool
	inlined       bool       // the body is emitted in its caller's
	pending       []pendJoin // shared blocks emitted after an open switch
}

func (fl *funcLower) span(id mir.SpanID) source.Span {
	if int(id) < len(fl.body.Spans) {
		return fl.body.Spans[id]
	}
	return fl.mod.Span
}

func (fl *funcLower) blockSpan(bid mir.BlockID) source.Span {
	if int(bid) < len(fl.body.Blocks) {
		return fl.span(fl.body.Blocks[bid].Term.Span)
	}
	return fl.mod.Span
}

func (fl *funcLower) addTempLocal(prefix string, t TypeID) LocalID {
	id := LocalID(len(fl.fn.Locals))
	fl.fn.Locals = append(fl.fn.Locals, Local{Name: fmt.Sprintf("%s_%d", prefix, id), Type: t})
	return id
}

func (fl *funcLower) addRayQueryLocal(prefix string) LocalID {
	id := LocalID(len(fl.fn.Locals))
	fl.fn.Locals = append(fl.fn.Locals, Local{Name: fmt.Sprintf("%s_%d", prefix, id), Type: fl.mod.Types.RayQuery, IsRayQuery: true})
	return id
}

func (fl *funcLower) initNonParamLocals() {
	in := fl.c.env.Interner()
	live := liveMIRLocals(fl.body, fl.cfg)
	for i := 0; i < len(fl.body.Locals); i++ {
		if fl.locals[i].kind != localBindNone || !live[i] {
			continue
		}
		l := fl.body.Locals[i]
		lt := l.Type
		if lt == types.NoType || lt == types.Void || lt == types.Poison {
			continue
		}
		lt, enabled := fl.c.unwrapGPUWhen(lt)
		if !enabled {
			continue
		}
		tk := fl.c.env.Table().Kind(lt)
		if tk == types.KRef || tk == types.KMut {
			// Reference locals are bound dynamically when assigned via RvRef.
			continue
		}
		if gname, _, ok := fl.c.gpuTypeName(lt); ok {
			if gname == "RayQuery" {
				lid := fl.addRayQueryLocal("rq")
				fl.locals[i] = localBinding{kind: localBindRayQuery, local: lid}
				continue
			}
			if isResourceOrTokenTypeName(gname) {
				continue
			}
		}
		gt := fl.c.lowerType(lt)
		if gt == fl.mod.Types.Void {
			continue
		}
		name := in.Str(l.Name)
		if name == "" {
			name = fmt.Sprintf("t%d", i)
		}
		lid := fl.addTempLocal(sanitizeIdent(name), gt)
		fl.locals[i] = localBinding{kind: localBindValue, local: lid}
	}
}

func isResourceOrTokenTypeName(name string) bool {
	switch name {
	case "Uniform", "DynamicUniform", "Storage", "StorageMut", "Immediate", "Workgroup",
		"AccelStruct", "SamplerBind", "CompareSamplerBind",
		"Texture2D", "Texture2DArray", "Texture3D", "TextureCube", "TextureCubeArray", "Texture2DMS",
		"DepthTexture2D", "DepthTexture2DArray", "DepthTextureCube",
		"StorageTex2D", "StorageTex2DMut", "StorageTex2DArray", "StorageTex2DArrayMut",
		"StorageTex3D", "StorageTex3DMut",
		"ComputeCtx", "VertexCtx", "FragmentCtx", "WaveCtx", "IeeeFloatCtx":
		return true
	}
	return false
}

func (fl *funcLower) resolveBindingArg(op mir.Operand) (uint32, bool) {
	if op.Kind != mir.OpCopy && op.Kind != mir.OpMove {
		return 0, false
	}
	lb := fl.locals[op.Place.Local]
	if lb.kind == localBindResource {
		return lb.id, true
	}
	if lb.kind == localBindRef && lb.refKind == localBindResource {
		return lb.refID, true
	}
	return 0, false
}

func (fl *funcLower) resolveWorkgroupArg(op mir.Operand) (uint32, bool) {
	if op.Kind != mir.OpCopy && op.Kind != mir.OpMove {
		return 0, false
	}
	lb := fl.locals[op.Place.Local]
	if lb.kind == localBindWorkgroup {
		return lb.id, true
	}
	if lb.kind == localBindRef && lb.refKind == localBindWorkgroup {
		return lb.refID, true
	}
	return 0, false
}

func (fl *funcLower) resolveRayQueryArg(op mir.Operand) (LocalID, bool) {
	if op.Kind != mir.OpCopy && op.Kind != mir.OpMove {
		return 0, false
	}
	lb := fl.locals[op.Place.Local]
	if lb.kind == localBindRayQuery {
		return lb.local, true
	}
	if lb.kind == localBindRef && lb.refKind == localBindRayQuery {
		return lb.ref.Local, true
	}
	return 0, false
}

func (fl *funcLower) resolveRayQueryDest(p mir.Place) (LocalID, bool) {
	lb := fl.locals[p.Local]
	if lb.kind == localBindRayQuery {
		return lb.local, true
	}
	return 0, false
}

func (fl *funcLower) readLocalExpr(l mir.LocalID) *Expr {
	lb := fl.locals[l]
	if lb.kind != localBindValue {
		return nil
	}
	return &Expr{Kind: ExLocal, Type: fl.fn.Locals[lb.local].Type, Local: lb.local}
}

func (fl *funcLower) emitEntryStageOutputs(sp source.Span) []Stmt {
	retExpr := fl.readLocalExpr(mir.ReturnLocal)
	if retExpr == nil {
		return nil
	}
	tt := fl.mod.Types
	var out []Stmt
	plan := fl.outPlan
	switch fl.mod.Stage {
	case StageVertex:
		if plan.isClipPos {
			// ClipPos{xyzw: Vec4f} -> field 0.
			pos := &Expr{Kind: ExField, Type: tt.Vec(tt.F32, 4), A: retExpr, Field: 0}
			out = append(out, Stmt{Kind: StStageOut, Span: sp, Target: plan.posOutID, Value: pos})
		} else if plan.isVertexOut {
			// VertexOut{pos: Vec4f, out: V}
			pos := &Expr{Kind: ExField, Type: tt.Vec(tt.F32, 4), A: retExpr, Field: 0}
			out = append(out, Stmt{Kind: StStageOut, Span: sp, Target: plan.posOutID, Value: pos})
			vType := tt.Get(retExpr.Type).Fields[1].Type
			vExpr := &Expr{Kind: ExField, Type: vType, A: retExpr, Field: 1}
			for _, fm := range plan.fields {
				var val *Expr
				if fm.fieldIdx == 0xffffffff {
					val = vExpr
				} else {
					ft := tt.Get(vType).Fields[fm.fieldIdx].Type
					val = &Expr{Kind: ExField, Type: ft, A: vExpr, Field: fm.fieldIdx}
				}
				if fm.unwrap {
					ut := tt.Get(val.Type).Fields[0].Type
					val = &Expr{Kind: ExField, Type: ut, A: val, Field: 0}
				}
				out = append(out, Stmt{Kind: StStageOut, Span: sp, Target: fm.ioID, Value: val})
			}
		}
	case StageFragment:
		if plan.hasSingleOut {
			out = append(out, Stmt{Kind: StStageOut, Span: sp, Target: plan.singleOutID, Value: retExpr})
		} else {
			for _, fm := range plan.fields {
				var val *Expr
				if fm.fieldIdx == 0xffffffff {
					val = retExpr
				} else {
					ft := tt.Get(retExpr.Type).Fields[fm.fieldIdx].Type
					val = &Expr{Kind: ExField, Type: ft, A: retExpr, Field: fm.fieldIdx}
				}
				if fm.unwrap {
					ut := tt.Get(val.Type).Fields[0].Type
					val = &Expr{Kind: ExField, Type: ut, A: val, Field: 0}
				}
				out = append(out, Stmt{Kind: StStageOut, Span: sp, Target: fm.ioID, Value: val})
			}
		}
	}
	return out
}

// lowerStmt translates one MIR statement into zero or more GPUIR statements.
func (fl *funcLower) lowerStmt(st *mir.Statement) []Stmt {
	if st.Kind != mir.StAssign {
		return nil
	}
	sp := fl.span(st.Span)
	rv := &st.Rvalue

	// Handle reference creation `dst = &place` / `dst = mut place` via place aliasing.
	if rv.Kind == mir.RvRef {
		return fl.bindRefPlace(st.Place.Local, rv.Place, sp)
	}

	// Handle reference to module-level `const` (`&MY_CONST`) or `gpu var` (`mut MY_PRIV`).
	if rv.Kind == mir.RvGlobalRef {
		it := fl.c.env.Items().Get(rv.Item)
		if it != nil {
			if gd, ok := it.Decl.(*types.GlobalDecl); ok && gd.GPU {
				pid := fl.c.ensurePrivateVar(it, gd)
				fl.bindAlias(st.Place.Local, localBinding{
					kind:    localBindRef,
					refKind: localBindValue,
					ref:     LValue{IsPrivate: true, PrivateID: pid},
				}, sp)
				return nil
			}
			if cd, ok := it.Decl.(*types.ConstDecl); ok {
				valT := rv.Type
				if k := fl.c.env.Table().Kind(valT); k == types.KRef || k == types.KMut {
					valT = fl.c.env.Table().Get(valT).Elem
				}
				var cexpr *Expr
				if cd.Value != types.NoConst {
					cexpr = fl.lowerConstVal(valT, cd.Value)
				} else {
					cexpr = &Expr{Kind: ExZero, Type: fl.c.lowerType(valT)}
				}
				tmp := fl.addTempLocal("_constref", cexpr.Type)
				fl.bindAlias(st.Place.Local, localBinding{kind: localBindRef, refKind: localBindValue, ref: LValue{Local: tmp}}, sp)
				return []Stmt{{Kind: StAssign, Span: sp, LHS: LValue{Local: tmp}, RHS: cexpr}}
			}
		}
		fl.c.err(diag.E1301, sp, "GPU code cannot take a reference to a mutable global variable")
		return nil
	}

	// Copy/move of a resource, workgroup, token, immediate, or RayQuery handle.
	if rv.Kind == mir.RvUse && (rv.A.Kind == mir.OpCopy || rv.A.Kind == mir.OpMove) && rv.A.Place.Proj.Len == 0 {
		src := fl.locals[rv.A.Place.Local]
		if src.kind == localBindResource || src.kind == localBindWorkgroup ||
			src.kind == localBindImmediate || src.kind == localBindToken ||
			src.kind == localBindRef || src.kind == localBindRayQuery {
			if st.Place.Proj.Len == 0 {
				fl.bindAlias(st.Place.Local, src, sp)
				return nil
			}
		}
	}

	// Void assignments (including zero-sized gpu.When[false, T]) are no-ops.
	if pt := fl.body.PlaceType(st.Place); pt == types.Void || fl.c.lowerType(pt) == fl.mod.Types.Void {
		return nil
	}
	expr := fl.lowerRvalue(rv, sp)
	if expr == nil {
		return nil
	}
	return fl.assignDest(st.Place, expr, sp)
}

func sameAliasBinding(a, b localBinding) bool {
	if a.kind != b.kind || a.local != b.local || a.id != b.id || a.refKind != b.refKind || a.refID != b.refID {
		return false
	}
	if a.ref.Local != b.ref.Local || a.ref.IsPrivate != b.ref.IsPrivate || a.ref.PrivateID != b.ref.PrivateID || len(a.ref.Steps) != len(b.ref.Steps) {
		return false
	}
	for i := range a.ref.Steps {
		if a.ref.Steps[i].IsIndex != b.ref.Steps[i].IsIndex || a.ref.Steps[i].Field != b.ref.Steps[i].Field {
			return false
		}
		if a.ref.Steps[i].IsIndex {
			return false // distinct indexed alias across branches
		}
	}
	return true
}

func (fl *funcLower) bindAlias(dst mir.LocalID, lb localBinding, sp source.Span) {
	if int(dst) < len(fl.aliasAssigned) && fl.aliasAssigned[dst] {
		if !sameAliasBinding(fl.locals[dst], lb) {
			fl.c.err(diag.E1301, sp, "conditional GPU reference, resource, or RayQuery aliasing across branches is not supported")
			return
		}
	}
	fl.locals[dst] = lb
	if int(dst) < len(fl.aliasAssigned) {
		fl.aliasAssigned[dst] = true
	}
}

func (fl *funcLower) bindRefPlace(dst mir.LocalID, p mir.Place, sp source.Span) []Stmt {
	base := fl.locals[p.Local]
	switch base.kind {
	case localBindResource, localBindWorkgroup, localBindImmediate, localBindToken:
		fl.bindAlias(dst, localBinding{kind: localBindRef, refKind: base.kind, refID: base.id}, sp)
		return nil
	case localBindRayQuery:
		fl.bindAlias(dst, localBinding{kind: localBindRef, refKind: localBindRayQuery, ref: LValue{Local: base.local}}, sp)
		return nil
	case localBindRef:
		if base.refKind == localBindResource || base.refKind == localBindWorkgroup ||
			base.refKind == localBindImmediate || base.refKind == localBindToken || base.refKind == localBindRayQuery {
			fl.bindAlias(dst, base, sp)
			return nil
		}
	}
	lv, ok := fl.lowerLValue(p)
	if !ok {
		return nil
	}
	// Snapshot dynamic array index expressions at ref-creation time so later
	// mutations to index variables (`mut arr[i]` + `i += 1`) cannot re-index.
	var setup []Stmt
	for si := range lv.Steps {
		if lv.Steps[si].IsIndex && lv.Steps[si].Index != nil {
			idxE := lv.Steps[si].Index
			if idxE.Kind != ExConst {
				tmp := fl.addTempLocal("_refidx", idxE.Type)
				setup = append(setup, Stmt{Kind: StAssign, Span: sp, LHS: LValue{Local: tmp}, RHS: idxE})
				lv.Steps[si].Index = &Expr{Kind: ExLocal, Type: idxE.Type, Local: tmp}
			}
		}
	}
	fl.bindAlias(dst, localBinding{kind: localBindRef, refKind: localBindValue, ref: lv}, sp)
	return setup
}

func (fl *funcLower) assignDest(p mir.Place, val *Expr, sp source.Span) []Stmt {
	if pt := fl.body.PlaceType(p); pt == types.Void || fl.c.lowerType(pt) == fl.mod.Types.Void {
		return nil
	}
	lv, ok := fl.lowerLValue(p)
	if !ok {
		return nil
	}
	return []Stmt{{Kind: StAssign, Span: sp, LHS: lv, RHS: val}}
}

func (fl *funcLower) lowerLValue(p mir.Place) (LValue, bool) {
	base := fl.locals[p.Local]
	var lv LValue
	curMkT := fl.body.Locals[p.Local].Type
	switch base.kind {
	case localBindValue:
		lv = LValue{Local: base.local}
	case localBindRef:
		if base.refKind != localBindValue {
			return LValue{}, false
		}
		lv = LValue{
			Local:     base.ref.Local,
			IsPrivate: base.ref.IsPrivate,
			PrivateID: base.ref.PrivateID,
			Steps:     append([]LValueStep(nil), base.ref.Steps...),
		}
	default:
		return LValue{}, false
	}
	hasDowncast := false
	var downcastMkT types.TypeID
	var downcastSel mir.VariantSel
	var downcastVar uint32
	for _, pr := range fl.body.Proj(p) {
		switch pr.Kind {
		case mir.ProjDeref:
			// Already resolved through base.ref.
			curMkT = pr.Type
		case mir.ProjField:
			if _, enabled, isWhen := fl.c.gpuWhen(curMkT); isWhen {
				if !enabled {
					return LValue{}, false
				}
				curMkT = pr.Type
				continue
			}
			var fidx uint32
			if hasDowncast {
				if downcastSel == mir.SelSome {
					if fl.c.lowerType(pr.Type) == fl.mod.Types.Void {
						return LValue{}, false
					}
					fidx = 1
				} else {
					mapped, live := fl.enumFieldIndex(downcastMkT, downcastVar, pr.A)
					if !live {
						return LValue{}, false
					}
					fidx = mapped
				}
				hasDowncast = false
			} else {
				mapped, live := fl.c.mapStructField(curMkT, pr.A)
				if !live {
					return LValue{}, false
				}
				fidx = mapped
			}
			lv.Steps = append(lv.Steps, LValueStep{Field: fidx})
			curMkT = pr.Type
		case mir.ProjIndex:
			if hasDowncast {
				if fl.c.lowerType(curMkT) == fl.mod.Types.Void {
					return LValue{}, false
				}
				if downcastSel == mir.SelSome {
					lv.Steps = append(lv.Steps, LValueStep{Field: 1})
				} else if mapped, live := fl.enumFieldIndex(downcastMkT, downcastVar, 0); live {
					lv.Steps = append(lv.Steps, LValueStep{Field: mapped})
				} else {
					return LValue{}, false
				}
				hasDowncast = false
			}
			if fl.c.lowerType(pr.Type) == fl.mod.Types.Void {
				return LValue{}, false
			}
			idx := fl.readLocalExpr(mir.LocalID(pr.A))
			idx = fl.clampArrayIndex(curMkT, idx)
			lv.Steps = append(lv.Steps, LValueStep{IsIndex: true, Index: idx})
			curMkT = pr.Type
		case mir.ProjDowncast:
			// MIR follows ProjDowncast with ProjField(fieldIdx); combine into one flat field step.
			hasDowncast = true
			downcastMkT = curMkT
			downcastSel = pr.Sel
			downcastVar = pr.A
			curMkT = pr.Type
		}
	}
	if hasDowncast {
		if fl.c.lowerType(curMkT) == fl.mod.Types.Void {
			return LValue{}, false
		}
		if downcastSel == mir.SelSome {
			lv.Steps = append(lv.Steps, LValueStep{Field: 1})
		} else if mapped, live := fl.enumFieldIndex(downcastMkT, downcastVar, 0); live {
			lv.Steps = append(lv.Steps, LValueStep{Field: mapped})
		} else {
			return LValue{}, false
		}
	}
	return lv, true
}

func (fl *funcLower) lowerPlaceExpr(p mir.Place) *Expr {
	lv, ok := fl.lowerLValue(p)
	if !ok {
		return &Expr{Kind: ExZero, Type: fl.c.lowerType(fl.body.PlaceType(p))}
	}
	return fl.lvalueToExpr(lv)
}

func (fl *funcLower) lvalueToExpr(lv LValue) *Expr {
	tt := fl.mod.Types
	var curT TypeID
	var ex *Expr
	if lv.IsPrivate {
		curT = fl.mod.Privates[lv.PrivateID].Type
		ex = &Expr{Kind: ExPrivate, Type: curT, Target: lv.PrivateID}
	} else {
		curT = fl.fn.Locals[lv.Local].Type
		ex = &Expr{Kind: ExLocal, Type: curT, Local: lv.Local}
	}
	for _, s := range lv.Steps {
		ct := tt.Get(curT)
		if s.IsIndex {
			curT = ct.Elem
			ex = &Expr{Kind: ExIndex, Type: curT, A: ex, B: s.Index}
		} else {
			if ct.Kind == TyF16 && s.Field == 0 {
				// Direct read of F16.bits on scalar TyF16.
				curT = tt.U32
				ex = &Expr{Kind: ExCast, Type: tt.U32, CastOp: BitcastF16ToU16, A: ex}
				continue
			}
			switch ct.Kind {
			case TyVec:
				curT = ct.Elem
			case TyArray:
				curT = ct.Elem
			case TyStruct:
				curT = ct.Fields[s.Field].Type
			}
			ex = &Expr{Kind: ExField, Type: curT, A: ex, Field: s.Field}
		}
	}
	return ex
}

func (fl *funcLower) clampArrayIndex(arrMkT types.TypeID, idx *Expr) *Expr {
	tt := fl.mod.Types
	if idx == nil {
		return &Expr{Kind: ExConst, Type: tt.U32, Bits: 0}
	}
	if idx.Type == tt.I32 {
		idx = &Expr{Kind: ExCast, Type: tt.U32, CastOp: CastI32ToU32, A: idx}
	}
	ty := fl.c.env.Table().Get(arrMkT)
	if ty.Kind == types.KArray {
		if n, ok := fl.c.constArgInt(ty.Len); ok && n > 0 {
			maxIdx := &Expr{Kind: ExConst, Type: tt.U32, Bits: uint64(n - 1)}
			return &Expr{Kind: ExMath, Type: tt.U32, MathOp: MathMin, Args: []*Expr{idx, maxIdx}}
		}
	}
	return idx
}

func (fl *funcLower) enumFieldIndex(mkT types.TypeID, variant, fieldIdx uint32) (uint32, bool) {
	tt := fl.mod.Types
	ty := fl.c.env.Table().Get(mkT)
	if ty.Kind != types.KNamed {
		return 0, false
	}
	ed, ok := fl.c.env.Items().Get(ty.Item).Decl.(*types.EnumDecl)
	if !ok || int(variant) >= len(ed.Variants) {
		return 0, false
	}
	off := uint32(1)
	for vi := uint32(0); vi < variant; vi++ {
		for _, f := range ed.Variants[vi].Fields {
			ft := fl.c.substFieldType(ty, f.Type)
			if fl.c.lowerType(ft) != tt.Void {
				off++
			}
		}
	}
	v := ed.Variants[variant]
	if int(fieldIdx) >= len(v.Fields) {
		return 0, false
	}
	for fi := uint32(0); fi < fieldIdx; fi++ {
		ft := fl.c.substFieldType(ty, v.Fields[fi].Type)
		if fl.c.lowerType(ft) != tt.Void {
			off++
		}
	}
	ft := fl.c.substFieldType(ty, v.Fields[fieldIdx].Type)
	if fl.c.lowerType(ft) == tt.Void {
		return 0, false
	}
	return off, true
}

func (fl *funcLower) lowerOperand(op mir.Operand) *Expr {
	tt := fl.mod.Types
	switch op.Kind {
	case mir.OpCopy, mir.OpMove:
		return fl.lowerPlaceExpr(op.Place)
	case mir.OpImm:
		return fl.lowerImm(op.Type, op.Bits)
	case mir.OpConst:
		return fl.lowerConstVal(op.Type, op.Const)
	}
	return &Expr{Kind: ExZero, Type: tt.U32}
}

func (fl *funcLower) lowerImm(mkT types.TypeID, bits uint64) *Expr {
	tt := fl.mod.Types
	gt := fl.c.lowerType(mkT)
	switch tt.Get(gt).Kind {
	case TyBool:
		if bits != 0 {
			return &Expr{Kind: ExConst, Type: tt.Bool, Bits: 1}
		}
		return &Expr{Kind: ExConst, Type: tt.Bool, Bits: 0}
	case TyF32:
		if fl.c.env.Table().Get(mkT).Bits == 64 {
			f := float32(math.Float64frombits(bits))
			return &Expr{Kind: ExConst, Type: tt.F32, Bits: uint64(math.Float32bits(f))}
		}
		return &Expr{Kind: ExConst, Type: tt.F32, Bits: uint64(uint32(bits))}
	case TyI32:
		mkTy := fl.c.env.Table().Get(mkT)
		var v int32
		if mkTy.Kind == types.KInt && mkTy.Signed && mkTy.Bits == 8 {
			v = int32(int8(bits))
		} else if mkTy.Kind == types.KInt && mkTy.Signed && mkTy.Bits == 16 {
			v = int32(int16(bits))
		} else {
			v = int32(bits)
		}
		return &Expr{Kind: ExConst, Type: tt.I32, Bits: uint64(uint32(v))}
	case TyU32:
		return &Expr{Kind: ExConst, Type: tt.U32, Bits: uint64(uint32(bits))}
	}
	return &Expr{Kind: ExConst, Type: gt, Bits: bits}
}

func (fl *funcLower) lowerConstVal(mkT types.TypeID, cid types.ConstID) *Expr {
	return fl.c.decodeConstVal(mkT, cid)
}

func (fl *funcLower) lowerRvalue(rv *mir.Rvalue, sp source.Span) *Expr {
	tt := fl.mod.Types
	switch rv.Kind {
	case mir.RvUse:
		return fl.lowerOperand(rv.A)
	case mir.RvZero:
		return &Expr{Kind: ExZero, Type: fl.c.lowerType(rv.Type)}
	case mir.RvUnary:
		a := fl.lowerOperand(rv.A)
		uop := UnNeg
		switch rv.Un {
		case mir.Not:
			uop = UnNot
		case mir.BitNot:
			uop = UnBitNot
		}
		res := &Expr{Kind: ExUnary, Type: a.Type, UnOp: uop, A: a}
		if uop == UnBitNot || uop == UnNeg {
			return fl.narrowSub32Int(fl.body.OperandType(rv.A), res)
		}
		return res
	case mir.RvBinary:
		return fl.lowerBinary(rv)
	case mir.RvCast:
		return fl.lowerCast(rv)
	case mir.RvAggregate:
		return fl.lowerAggregate(rv)
	case mir.RvRepeat:
		gt := fl.c.lowerType(rv.Type)
		if gt == tt.Void {
			return &Expr{Kind: ExZero, Type: tt.Void}
		}
		n := tt.Get(gt).Len
		elem := fl.lowerOperand(rv.A)
		args := make([]*Expr, n)
		for i := range args {
			args[i] = elem
		}
		return &Expr{Kind: ExConstruct, Type: gt, Args: args}
	case mir.RvLen:
		pt := fl.body.PlaceType(rv.Place)
		ty := fl.c.env.Table().Get(pt)
		if ty.Kind == types.KArray {
			if n, ok := fl.c.constArgInt(ty.Len); ok {
				return &Expr{Kind: ExConst, Type: tt.I32, Bits: uint64(uint32(n))}
			}
		}
		return &Expr{Kind: ExConst, Type: tt.I32, Bits: 0}
	case mir.RvDiscriminant:
		ex := fl.lowerPlaceExpr(rv.Place)
		if tt.Get(ex.Type).Kind == TyU32 {
			return ex
		}
		return &Expr{Kind: ExField, Type: tt.U32, A: ex, Field: 0}
	case mir.RvConstArg:
		if rv.Len.Kind == types.CASizeOf {
			if v, ok := fl.c.constArgInt(rv.Len); ok {
				gt := fl.c.lowerType(rv.Type)
				return &Expr{Kind: ExConst, Type: gt, Bits: uint64(uint32(v))}
			}
		}
		if rv.Len.Value != types.NoConst {
			return fl.lowerConstVal(rv.Type, rv.Len.Value)
		}
		return &Expr{Kind: ExZero, Type: fl.c.lowerType(rv.Type)}
	case mir.RvConstRef:
		it := fl.c.env.Items().Get(rv.Item)
		if it != nil {
			if cd, ok := it.Decl.(*types.ConstDecl); ok && cd.Value != types.NoConst {
				return fl.lowerConstVal(rv.Type, cd.Value)
			}
		}
		return &Expr{Kind: ExZero, Type: fl.c.lowerType(rv.Type)}
	case mir.RvSizeOf:
		return &Expr{Kind: ExConst, Type: tt.I32, Bits: uint64(fl.c.typeSize(rv.Type))}
	case mir.RvAlignOf:
		al := uint32(4)
		if l := fl.c.env.Layout(rv.Type); l != nil {
			al = uint32(l.Shape.Align)
		}
		return &Expr{Kind: ExConst, Type: tt.I32, Bits: uint64(al)}
	case mir.RvFieldCount:
		cnt := 0
		if lay := fl.c.env.Layout(rv.Type); lay != nil {
			cnt = len(lay.Fields)
		}
		return &Expr{Kind: ExConst, Type: tt.I32, Bits: uint64(cnt)}
	}
	fl.c.err(diag.E1301, sp, fmt.Sprintf("unsupported GPU rvalue `%s`", rv.Kind))
	return nil
}

func (fl *funcLower) lowerBinary(rv *mir.Rvalue) *Expr {
	tt := fl.mod.Types
	a := fl.lowerOperand(rv.A)
	b := fl.lowerOperand(rv.B)
	var op BinOp
	switch rv.Bin {
	case mir.Add, mir.AddWrap, mir.AddNoWrap:
		op = BinAdd
	case mir.Sub, mir.SubWrap, mir.SubNoWrap:
		op = BinSub
	case mir.Mul, mir.MulWrap, mir.MulNoWrap:
		op = BinMul
	case mir.Div:
		op = BinDiv
	case mir.Rem:
		op = BinRem
	case mir.Shl:
		op = BinShl
	case mir.Shr:
		op = BinShr
	case mir.BitAnd:
		op = BinBitAnd
	case mir.BitOr:
		op = BinBitOr
	case mir.BitXor:
		op = BinBitXor
	case mir.Eq:
		op = BinEq
	case mir.Ne:
		op = BinNe
	case mir.Lt:
		op = BinLt
	case mir.Le:
		op = BinLe
	case mir.Gt:
		op = BinGt
	case mir.Ge:
		op = BinGe
	}
	resT := a.Type
	if rv.Bin.IsCompare() {
		resT = tt.Bool
	}
	// Ensure both operands share identical integer signedness if a compiler temp was narrowed.
	if op != BinShl && op != BinShr && a.Type != b.Type {
		if a.Type == tt.U32 && b.Type == tt.I32 {
			b = &Expr{Kind: ExCast, Type: tt.U32, CastOp: CastI32ToU32, A: b}
		} else if a.Type == tt.I32 && b.Type == tt.U32 {
			b = &Expr{Kind: ExCast, Type: tt.I32, CastOp: CastU32ToI32, A: b}
		}
	}
	// Branchless GPU safety guards:
	// 1. Integer / and %: guard divisor == 0 (and INT_MIN / -1 for signed i32).
	if (op == BinDiv || op == BinRem) && tt.IsInt(a.Type) {
		zero := &Expr{Kind: ExConst, Type: a.Type, Bits: 0}
		one := &Expr{Kind: ExConst, Type: a.Type, Bits: 1}
		bad := &Expr{Kind: ExBinary, Type: tt.Bool, BinOp: BinEq, A: b, B: zero}
		if tt.IsSignedInt(a.Type) {
			intMin := &Expr{Kind: ExConst, Type: tt.I32, Bits: 0x80000000}
			negOne := &Expr{Kind: ExConst, Type: tt.I32, Bits: 0xffffffff}
			ovf := &Expr{
				Kind:  ExBinary,
				Type:  tt.Bool,
				BinOp: BinLogAnd,
				A:     &Expr{Kind: ExBinary, Type: tt.Bool, BinOp: BinEq, A: a, B: intMin},
				B:     &Expr{Kind: ExBinary, Type: tt.Bool, BinOp: BinEq, A: b, B: negOne},
			}
			bad = &Expr{Kind: ExBinary, Type: tt.Bool, BinOp: BinLogOr, A: bad, B: ovf}
		}
		safeDiv := &Expr{Kind: ExSelect, Type: a.Type, A: bad, B: one, C: b}
		raw := &Expr{Kind: ExBinary, Type: a.Type, BinOp: op, A: a, B: safeDiv}
		return &Expr{Kind: ExSelect, Type: a.Type, A: bad, B: zero, C: raw}
	}
	// 2. Integer shifts: mask shift amount to 0..(bits-1) so SPIR-V/HLSL behavior is defined.
	opMkT := fl.body.OperandType(rv.A)
	opMkTy := fl.c.env.Table().Get(opMkT)
	if op == BinShl || op == BinShr {
		if b.Type != tt.U32 {
			b = &Expr{Kind: ExCast, Type: tt.U32, CastOp: CastI32ToU32, A: b}
		}
		mask := uint64(31)
		if opMkTy.Kind == types.KInt && (opMkTy.Bits == 8 || opMkTy.Bits == 16) {
			mask = uint64(opMkTy.Bits - 1)
		}
		b = &Expr{Kind: ExBinary, Type: tt.U32, BinOp: BinBitAnd, A: b, B: &Expr{Kind: ExConst, Type: tt.U32, Bits: mask}}
	}
	res := &Expr{Kind: ExBinary, Type: resT, BinOp: op, A: a, B: b}
	if op == BinAdd || op == BinSub || op == BinMul || op == BinShl {
		return fl.narrowSub32Int(opMkT, res)
	}
	return res
}

func (fl *funcLower) narrowSub32Int(mkT types.TypeID, res *Expr) *Expr {
	tt := fl.mod.Types
	ty := fl.c.env.Table().Get(mkT)
	if ty.Kind != types.KInt {
		return res
	}
	switch {
	case !ty.Signed && ty.Bits == 8:
		return &Expr{Kind: ExCast, Type: tt.U32, CastOp: MaskU8, A: res}
	case !ty.Signed && ty.Bits == 16:
		return &Expr{Kind: ExCast, Type: tt.U32, CastOp: MaskU16, A: res}
	case ty.Signed && ty.Bits == 8:
		return &Expr{Kind: ExCast, Type: tt.I32, CastOp: SextI8, A: res}
	case ty.Signed && ty.Bits == 16:
		return &Expr{Kind: ExCast, Type: tt.I32, CastOp: SextI16, A: res}
	}
	return res
}

func (fl *funcLower) lowerCast(rv *mir.Rvalue) *Expr {
	tt := fl.mod.Types
	a := fl.lowerOperand(rv.A)
	dst := fl.c.lowerType(rv.Type)
	dstTy := fl.c.env.Table().Get(rv.Type)

	// Narrowing masks for u8/u16/i8/i16 represented as u32/i32 in GPUIR.
	var res *Expr
	switch {
	case a.Type == dst:
		res = a
	case a.Type == tt.F32 && dst == tt.I32:
		res = &Expr{Kind: ExCast, Type: tt.I32, CastOp: CastF32ToI32, A: a}
	case a.Type == tt.F32 && dst == tt.U32:
		res = &Expr{Kind: ExCast, Type: tt.U32, CastOp: CastF32ToU32, A: a}
	case a.Type == tt.I32 && dst == tt.F32:
		res = &Expr{Kind: ExCast, Type: tt.F32, CastOp: CastI32ToF32, A: a}
	case a.Type == tt.U32 && dst == tt.F32:
		res = &Expr{Kind: ExCast, Type: tt.F32, CastOp: CastU32ToF32, A: a}
	case a.Type == tt.I32 && dst == tt.U32:
		res = &Expr{Kind: ExCast, Type: tt.U32, CastOp: CastI32ToU32, A: a}
	case a.Type == tt.U32 && dst == tt.I32:
		res = &Expr{Kind: ExCast, Type: tt.I32, CastOp: CastU32ToI32, A: a}
	case a.Type == tt.Bool && dst == tt.U32:
		res = &Expr{Kind: ExSelect, Type: tt.U32, A: a, B: &Expr{Kind: ExConst, Type: tt.U32, Bits: 1}, C: &Expr{Kind: ExConst, Type: tt.U32, Bits: 0}}
	case a.Type == tt.Bool && dst == tt.I32:
		res = &Expr{Kind: ExSelect, Type: tt.I32, A: a, B: &Expr{Kind: ExConst, Type: tt.I32, Bits: 1}, C: &Expr{Kind: ExConst, Type: tt.I32, Bits: 0}}
	default:
		res = a
	}
	if dstTy.Kind == types.KInt {
		switch {
		case !dstTy.Signed && dstTy.Bits == 8:
			return &Expr{Kind: ExCast, Type: tt.U32, CastOp: MaskU8, A: res}
		case !dstTy.Signed && dstTy.Bits == 16:
			return &Expr{Kind: ExCast, Type: tt.U32, CastOp: MaskU16, A: res}
		case dstTy.Signed && dstTy.Bits == 8:
			return &Expr{Kind: ExCast, Type: tt.I32, CastOp: SextI8, A: res}
		case dstTy.Signed && dstTy.Bits == 16:
			return &Expr{Kind: ExCast, Type: tt.I32, CastOp: SextI16, A: res}
		}
	}
	return res
}

func (fl *funcLower) lowerAggregate(rv *mir.Rvalue) *Expr {
	tt := fl.mod.Types
	gt := fl.c.lowerType(rv.Type)
	if gt == tt.Void {
		return &Expr{Kind: ExZero, Type: tt.Void}
	}
	ops := fl.body.Operands[rv.Ops.Start:rv.Ops.End()]
	switch rv.Agg {
	case mir.AggStruct, mir.AggRecord:
		args := make([]*Expr, 0, len(ops))
		for i, o := range ops {
			if _, live := fl.c.mapStructField(rv.Type, uint32(i)); !live {
				continue
			}
			args = append(args, fl.lowerOperand(o))
		}
		if tt.Get(gt).Kind == TyF16 && len(args) == 1 {
			return &Expr{Kind: ExCast, Type: tt.F16, CastOp: BitcastU16ToF16, A: args[0]}
		}
		return &Expr{Kind: ExConstruct, Type: gt, Args: args}
	case mir.AggArray:
		args := make([]*Expr, len(ops))
		for i, o := range ops {
			args[i] = fl.lowerOperand(o)
		}
		return &Expr{Kind: ExConstruct, Type: gt, Args: args}
	case mir.AggNone:
		return &Expr{Kind: ExZero, Type: gt}
	case mir.AggSome:
		if len(tt.Get(gt).Fields) == 1 {
			return &Expr{
				Kind: ExConstruct,
				Type: gt,
				Args: []*Expr{{Kind: ExConst, Type: tt.U32, Bits: 1}},
			}
		}
		return &Expr{
			Kind: ExConstruct,
			Type: gt,
			Args: []*Expr{{Kind: ExConst, Type: tt.U32, Bits: 1}, fl.lowerOperand(ops[0])},
		}
	case mir.AggEnum:
		discr := uint64(rv.Variant)
		if ty := fl.c.env.Table().Get(rv.Type); ty.Kind == types.KNamed {
			if ed, ok := fl.c.env.Items().Get(ty.Item).Decl.(*types.EnumDecl); ok && int(rv.Variant) < len(ed.Variants) {
				discr = uint64(uint32(ed.Variants[rv.Variant].Discr))
			}
		}
		if tt.Get(gt).Kind == TyU32 {
			return &Expr{Kind: ExConst, Type: tt.U32, Bits: discr}
		}
		fields := tt.Get(gt).Fields
		cargs := make([]*Expr, len(fields))
		cargs[0] = &Expr{Kind: ExConst, Type: tt.U32, Bits: discr}
		for i := 1; i < len(fields); i++ {
			cargs[i] = &Expr{Kind: ExZero, Type: fields[i].Type}
		}
		for i, o := range ops {
			fidx, live := fl.enumFieldIndex(rv.Type, rv.Variant, uint32(i))
			if !live {
				continue
			}
			cargs[fidx] = fl.lowerOperand(o)
		}
		return &Expr{Kind: ExConstruct, Type: gt, Args: cargs}
	}
	return &Expr{Kind: ExZero, Type: gt}
}

// lowerCallTerm dispatches a MIR TermCall to:
// 1. std.gpu / f32 intrinsic
// 2. inlined gpu helper (refs, resources, workgroup, tokens, RayQuery, small helpers)
// 3. GPUIR sub-function call (pure value helpers)
func (fl *funcLower) lowerCallTerm(t *mir.Terminator, sp source.Span) []Stmt {
	if t.Callee.Kind != mir.CallDirect {
		fl.c.err(diag.E1301, sp, "GPU code only supports direct function calls")
		return nil
	}
	args := fl.body.Args[t.Args.Start:t.Args.End()]
	it := fl.c.env.Items().Get(t.Callee.Fn.Item)
	if it == nil {
		fl.c.err(diag.E1306, sp, "gpuir: unresolved call target")
		return nil
	}
	if stmts, ok := fl.tryLowerIntrinsic(it, t, args, sp); ok {
		return stmts
	}
	if fd, ok := it.Decl.(*types.FuncDecl); !ok || !fd.Sig.IsGPU() {
		fl.c.err(diag.E1301, sp, fmt.Sprintf("GPU code cannot call non-`gpu` function `%s`", fl.c.env.Interner().Str(it.Name)))
		return nil
	}
	gargs := fl.body.GenericArgs[t.Callee.Fn.Args.Start:t.Callee.Fn.Args.End()]
	sub, ok := fl.c.env.LookupInstance(t.Callee.Fn.Item, gargs)
	if !ok || sub == nil || sub.Body == nil {
		fl.c.err(diag.E1301, sp, fmt.Sprintf("GPU helper `%s` has no monomorphized body", fl.c.env.Interner().Str(it.Name)))
		return nil
	}

	if fl.c.mustInline(sub) {
		return fl.inlineHelper(sub, args, t.Dest, sp)
	}

	// Emit or reuse pure-value GPUIR sub-function.
	fnIdx := fl.c.ensureHelperFunc(sub)
	callArgs := make([]*Expr, len(args))
	for i, a := range args {
		callArgs[i] = fl.lowerOperand(a.Operand)
	}
	retT := fl.c.mod.Funcs[fnIdx].RetType
	if retT == fl.mod.Types.Void || fl.body.PlaceType(t.Dest) == types.Void {
		return []Stmt{{Kind: StCall, Span: sp, Target: fnIdx, Args: callArgs}}
	}
	tmp := fl.addTempLocal("_call", retT)
	callSt := Stmt{Kind: StCall, Span: sp, Target: fnIdx, Args: callArgs, Dest: tmp, HasDest: true}
	return append([]Stmt{callSt}, fl.assignDest(t.Dest, &Expr{Kind: ExLocal, Type: retT, Local: tmp}, sp)...)
}
