// Why: dev (-O0) builds spend most of their compile time invoking clang on
// LLVM IR; emitting x86-64 COFF and ELF object files directly from MIR in pure
// Go eliminates clang process and pass overhead for supported packs while
// staying ABI-compatible with clang-compiled support and fallback packs.
//
// What: Unit, Func, Global, Config, Env, EmitResult, EmitPack, and pack-level
// eligibility and ABI classification helpers.
//
// How: checks target, profile, flags, every MIR statement/terminator in pack
// p and every const it can emit (constsReason) upfront via canEmitPack; unsupported constructs (inline asm, SIMD, atomics
// if needed, custom sections, cover/PGO/debug, or non-x86-64 targets) return a
// non-empty FallbackReason so the driver falls back cleanly per-pack to clang.
// Otherwise lowers every function and pack global directly to machine code and
// encodes COFF (Windows) or ELF64 (Linux).

package native

import (
	"fmt"
	"strconv"
	"strings"

	"mk/internal/abi"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// Env is what the native backend reads from typechecking and source mapping.
type Env interface {
	Table() *types.Table
	Items() *types.Items
	Consts() *types.ConstTable
	Layout(types.TypeID) *types.Layout
	Facts(types.TypeID) types.Facts
	Path(source.FileID) string
	LineCol(source.Pos) source.LineCol
}

// Config controls native object emission for one build.
type Config struct {
	Target           types.Target
	Profile          types.Profile
	CPU              string
	RootModule       string
	Main             types.Key
	Debug            bool
	Size             bool
	Cover            bool
	PGOGen           bool
	HasPGO           bool
	FramePointers    bool
	GeneralRegsOnly  bool
	TrapForm         bool
	NoBoundsChecks   bool
	NoOverflowChecks bool
	Library          bool
	Frames           map[string]string
	Lazy             map[string]bool
}

// Func is one monomorphized instance (or bodiless declaration) in the unit.
type Func struct {
	Symbol    string
	Key       string
	Item      types.ItemID
	Args      []types.GenericArg
	Body      *mir.Body
	Spawned   bool
	AddrTaken bool
	Local     bool
	Pack      int
	// Alias, when > 0, is the 1-based Funcs index of the canonical body this
	// instance shares; the instance itself has no body and Pack == -1, and a
	// call to it calls the canonical body's symbol.
	Alias int
}

// Global is one unit-wide variable global assigned to an owning pack.
type Global struct {
	Item   types.ItemID
	Pack   int
	Local  bool
	Define bool
}

// Unit is the closed-world set of instances, packs, and variable globals.
type Unit struct {
	Funcs   []Func
	Packs   [][]int
	Lookup  func(item types.ItemID, args []types.GenericArg) (int, bool)
	Globals []Global
}

// InternalError wraps an internal compiler error raised during native pack emission.
type InternalError struct {
	IE *source.InternalError
}

func (e *InternalError) Error() string {
	return "native: internal error in " + e.IE.Where + ": " + e.IE.What
}

// EmitResult is the outcome of EmitPack. When FallbackReason is non-empty,
// Object is nil and err is nil; the caller should compile the pack via clang.
type EmitResult struct {
	Object         []byte
	FallbackReason string
}

// EmitPack tries to emit pack p of u directly as an x86-64 COFF or ELF .o file.
func EmitPack(u *Unit, p int, env Env, cfg Config) (EmitResult, error) {
	if p < 0 || p >= len(u.Packs) {
		return EmitResult{}, fmt.Errorf("native: pack %d of %d", p, len(u.Packs))
	}
	pe := newPackEmit(u, p, env, cfg)
	if reason := pe.canEmitPack(); reason != "" {
		return EmitResult{FallbackReason: reason}, nil
	}
	var res EmitResult
	if ie := source.Guard(packLabel(u, p), source.Span{}, func() {
		mod, err := pe.emit()
		if err != nil {
			res.FallbackReason = err.Error()
			return
		}
		var obj []byte
		switch cfg.Target.OS {
		case types.OSWindows:
			obj, err = buildCOFF(mod)
		case types.OSLinux:
			obj, err = buildELF(mod)
		default:
			res.FallbackReason = "unsupported OS " + cfg.Target.Name
			return
		}
		if err != nil {
			res.FallbackReason = err.Error()
			return
		}
		res.Object = obj
	}); ie != nil {
		return EmitResult{}, &InternalError{IE: ie}
	}
	return res, nil
}

func packLabel(u *Unit, p int) string {
	if p >= 0 && p < len(u.Packs) && len(u.Packs[p]) > 0 {
		return u.Funcs[u.Packs[p][0]].Symbol
	}
	return fmt.Sprintf("pack%d", p)
}

func (pe *packEmit) canEmitPack() string {
	cfg := pe.cfg
	if cfg.Target.Arch != types.ArchX64 {
		return "non-x86-64 architecture"
	}
	if cfg.Target.OS != types.OSWindows && cfg.Target.OS != types.OSLinux {
		return "unsupported target OS " + cfg.Target.Name
	}
	if cfg.Profile.Optimized() {
		return "optimized profile"
	}
	switch {
	case cfg.Debug:
		return "debug info enabled"
	case cfg.Cover:
		return "coverage enabled"
	case cfg.PGOGen || cfg.HasPGO:
		return "PGO enabled"
	case cfg.GeneralRegsOnly:
		return "general-regs-only enabled"
	case cfg.Library:
		return "library build"
	case cfg.TrapForm:
		return "trap-form enabled"
	}
	for _, gl := range pe.unit.Globals {
		if gl.Pack != pe.p {
			continue
		}
		decl := pe.items.Get(gl.Item).Decl
		if cd, ok := decl.(*types.ConstDecl); ok && cd.Section != "" {
			return "custom section const"
		}
		gd, ok := decl.(*types.GlobalDecl)
		if !ok {
			continue
		}
		if gd.Section != "" {
			return "custom section global"
		}
		if _, al := pe.sizeAlign(gd.Type); cfg.Target.OS == types.OSWindows && al > pageBytes {
			return "over-page Windows static alignment"
		}
		if gd.Extern && gl.Define {
			return "export extern var"
		}
	}
	tails := pe.tailItems()
	_, hasFromC := pe.items.ByKey(keyFromCNeeded)
	for _, fi := range pe.unit.Packs[pe.p] {
		f := &pe.unit.Funcs[fi]
		if f.Body == nil {
			return "bodiless function in pack"
		}
		if keyCPU(f.Key) != "" {
			return "cpu feature variant"
		}
		it := pe.items.Get(f.Item)
		fd, ok := it.Decl.(*types.FuncDecl)
		if !ok {
			return "non-func member"
		}
		if fd.Naked || len(f.Body.Asms) > 0 {
			return "inline asm"
		}
		if fd.Sig.IsShader() {
			return "gpu shader"
		}
		if fd.Section != "" || len(fd.Sig.CPU) > 0 {
			return "custom section or cpu function"
		}
		if it.Exported && fd.Sig.Extern && hasFromC && !isStdPath(pe.items.Module(it.Module).Path) {
			return "export extern C thunk"
		}
		if tails[f.Item] && pe.hasByvalParam(fi) && cfg.Target.OS != types.OSWindows {
			return "tail-call byval split"
		}
		if reason := pe.canEmitBody(f.Body, tails); reason != "" {
			return reason
		}
	}
	return pe.constsReason()
}

func (pe *packEmit) canEmitBody(b *mir.Body, tails map[types.ItemID]bool) string {
	for i := range b.Locals {
		t := b.Locals[i].Type
		if reason := pe.checkTypeSupported(t); reason != "" {
			return reason
		}
		if _, al := pe.sizeAlign(t); al > 16 {
			return "over-16B local alignment"
		}
	}
	_, haveSysStack := pe.items.ByKey(keySystemStack)
	for bi := range b.Blocks {
		blk := &b.Blocks[bi]
		for si := range blk.Stmts {
			st := &blk.Stmts[si]
			switch st.Kind {
			case mir.StAssign:
				rv := &st.Rvalue
				switch rv.Kind {
				case mir.RvUse, mir.RvRef, mir.RvSlice, mir.RvUnary, mir.RvBinary,
					mir.RvCast, mir.RvAggregate, mir.RvRepeat, mir.RvLen, mir.RvDiscriminant,
					mir.RvFnRef, mir.RvGlobalRef, mir.RvConstRef, mir.RvSizeOf,
					mir.RvAlignOf, mir.RvFieldCount, mir.RvTypeIs, mir.RvFieldName, mir.RvConstArg,
					mir.RvZero:
				default:
					return "unsupported rvalue"
				}
				if rv.Kind == mir.RvFnRef {
					if reason := pe.fnRefReason(b, rv); reason != "" {
						return reason
					}
				}
				if rv.Kind == mir.RvGlobalRef && rv.Item != types.NoItem {
					if git := pe.items.Get(rv.Item); git != nil {
						if gd, ok := git.Decl.(*types.GlobalDecl); ok && gd.GPU {
							return "gpu var"
						}
					}
				}
				if rv.Kind == mir.RvCast && rv.Cast != mir.CastLossless && rv.Cast != mir.CastTrunc &&
					rv.Cast != mir.CastChecked && rv.Cast != mir.CastWidenErrors && rv.Cast != mir.CastNarrow {
					return "unsupported cast"
				}
			case mir.StScopeEnd, mir.StNop, mir.StConsume:
			case mir.StJoin:
				if _, ok := pe.runtimeFunc(keyJoin); !ok {
					return "missing runtime entry " + keyJoin.String()
				}
			case mir.StAsm:
				return "inline asm"
			default:
				return "unsupported statement"
			}
		}
		t := &blk.Term
		switch t.Kind {
		case mir.TermGoto, mir.TermSwitch, mir.TermReturn, mir.TermPanic, mir.TermUnreachable:
		case mir.TermCall, mir.TermTailCall:
			if t.Kind == mir.TermCall && t.Spawn != mir.NoLocal {
				if reason := pe.spawnReason(t); reason != "" {
					return reason
				}
			}
			switch t.Callee.Kind {
			case mir.CallDirect:
				it := pe.items.Get(t.Callee.Fn.Item)
				key := it.Key.String()
				if fd, ok := it.Decl.(*types.FuncDecl); ok && fd.Intrinsic && !supportBodies[key] {
					if strings.HasPrefix(key, "std.simd.") {
						return "simd intrinsic"
					}
					if k, ok := scopeEntries[key]; ok {
						if _, ok := pe.runtimeFunc(k); !ok {
							return "missing runtime entry " + k.String()
						}
					} else if !supportedIntrinsic(key) {
						return "unsupported intrinsic " + key
					}
				} else {
					args, ok := pe.calleeArgs(b, t)
					if !ok {
						return "non-constant const param"
					}
					if fi, ok := pe.findFunc(t.Callee.Fn.Item, args); ok {
						cf := &pe.unit.Funcs[fi]
						if keyCPU(cf.Key) != "" {
							return "cpu variant call"
						}
						if haveSysStack && pe.externOutsideStd(cf) {
							return "extern system-stack call"
						}
					} else {
						return "unresolved generic call"
					}
				}
			case mir.CallValue:
			case mir.CallBuiltin:
				return "compiler builtin"
			default:
				return "unsupported callee kind"
			}
		default:
			return "unsupported terminator"
		}
	}
	return ""
}

func (pe *packEmit) checkTypeSupported(t types.TypeID) string {
	ty := pe.tt.Get(t)
	switch ty.Kind {
	case types.KInt:
		if ty.Bits > 64 {
			return "128-bit integer"
		}
	case types.KNamed:
		if strings.HasPrefix(pe.items.Get(ty.Item).Key.String(), "std.simd.") {
			return "simd type"
		}
	}
	return ""
}

func keyCPU(key string) string {
	const (
		cpuOpen  = " @cpu("
		cpuClose = ")"
	)
	if !strings.HasSuffix(key, cpuClose) {
		return ""
	}
	i := strings.LastIndex(key, cpuOpen)
	if i < 0 {
		return ""
	}
	return key[i+len(cpuOpen) : len(key)-len(cpuClose)]
}

func isStdPath(p string) bool { return p == "std" || strings.HasPrefix(p, "std.") }

func (pe *packEmit) isExtern(f *Func) bool {
	fd, ok := pe.items.Get(f.Item).Decl.(*types.FuncDecl)
	return ok && fd.Sig.Extern
}

func (pe *packEmit) nakedFn(f *Func) bool {
	fd, ok := pe.items.Get(f.Item).Decl.(*types.FuncDecl)
	return ok && fd.Naked
}

func (pe *packEmit) funcSection(item types.ItemID) string {
	fd, ok := pe.items.Get(item).Decl.(*types.FuncDecl)
	if !ok {
		return ""
	}
	return fd.Section
}

func (pe *packEmit) externOutsideStd(f *Func) bool {
	if !pe.isExtern(f) {
		return false
	}
	it := pe.items.Get(f.Item)
	if mod := pe.items.Module(it.Module); mod != nil && mod.Std {
		return false
	}
	return true
}

func (pe *packEmit) hasByvalParam(fi int) bool {
	ls := pe.funcSigOf(fi)
	for _, s := range ls.s.Params {
		if s.Kind == abi.Indirect && s.Byval {
			return true
		}
	}
	return false
}

var (
	keyFromCNeeded    = types.ItemKey("std.task", "FromCNeeded")
	keyRunFromC       = types.ItemKey("std.task", "RunFromC")
	keyEnter          = types.ItemKey("std.task", "Enter")
	keySpawnAlloc     = types.ItemKey("std.task", "SpawnAlloc")
	keySpawn          = types.ItemKey("std.task", "Spawn")
	keyJoin           = types.ItemKey("std.task", "Join")
	keyCancel         = types.ItemKey("std.task", "Cancel")
	keyCancelAfter    = types.ItemKey("std.task", "CancelAfter")
	keyExpired        = types.ItemKey("std.task", "Expired")
	keyRemaining      = types.ItemKey("std.task", "Remaining")
	keySystemStack    = types.ItemKey("std.task", "SystemStack")
	keySystemStackDn  = types.ItemKey("std.task", "SystemStackDone")
	keyRem64          = types.ItemKey("std.math", "Rem64")
	keyRem32          = types.ItemKey("std.math", "Rem32")
	keyCoverCmp       = types.ItemKey("std.rt", "CoverCmp")
	keyProfileTable   = types.ItemKey("std.rt", "ProfileTable")
	keyProfileVPTable = types.ItemKey("std.rt", "ProfileVPTable")
	keyProfileVPTrgts = types.ItemKey("std.rt", "ProfileVPTargets")
)

var supportBodies = map[string]bool{
	"std.rt.CallMain":         true,
	"std.rt.ErrorName":        true,
	"std.rt.FuncTable":        true,
	"std.rt.ProfileTable":     true,
	"std.rt.ProfileVPTable":   true,
	"std.rt.ProfileVPTargets": true,
}

func (pe *packEmit) codegenCalled(fi int) bool {
	k := pe.items.Get(pe.unit.Funcs[fi].Item).Key
	hm := pe.hookModule()
	switch k {
	case keyEnter, keySpawnAlloc, keySpawn, keyJoin, keyCancel, keySystemStack, keySystemStackDn,
		keyRem64, keyRem32, keyCoverCmp, keyCancelAfter, keyExpired, keyRemaining,
		types.ItemKey(hm, "PanicAt"), types.ItemKey(hm, "PanicMsg"), types.ItemKey(hm, "PanicErr"):
		return true
	}
	return false
}

func (pe *packEmit) internalABI(fi int) bool {
	if pe.cfg.Target.Arch != types.ArchX64 || pe.cfg.Debug {
		return false
	}
	f := &pe.unit.Funcs[fi]
	if f.Body == nil || f.AddrTaken || f.Spawned || pe.isExtern(f) || pe.nakedFn(f) ||
		pe.funcSection(f.Item) != "" || f.Symbol == "mk.std.task.Start" || pe.codegenCalled(fi) {
		return false
	}
	k := pe.items.Get(f.Item).Key
	if k == keyFromCNeeded || k == keyRunFromC || k == types.ItemKey(pe.cfg.RootModule, "Main") ||
		(!pe.cfg.Main.IsZero() && k == pe.cfg.Main) {
		return false
	}
	if !pe.internalDiffers(f) || pe.tailItems()[f.Item] || pe.valueFns()[fi] {
		return false
	}
	return true
}

func (pe *packEmit) internalDiffers(f *Func) bool {
	b := f.Body
	params := make([]types.TypeID, b.ParamCount)
	for i := range params {
		params[i] = b.Locals[i+1].Type
	}
	res := b.Locals[mir.ReturnLocal].Type
	c := abi.Lower(pe.tt, pe.env.Layout, pe.cfg.Target, params, len(params), false, res)
	in := abi.LowerInternal(pe.tt, pe.env.Layout, pe.cfg.Target, params, res)
	return !abiSigEqual(c, in)
}

func abiSigEqual(a, b abi.Sig) bool {
	if !abiSlotEqual(a.Ret, b.Ret) || len(a.Params) != len(b.Params) || a.Fixed != b.Fixed || a.Variadic != b.Variadic {
		return false
	}
	for i := range a.Params {
		if !abiSlotEqual(a.Params[i], b.Params[i]) {
			return false
		}
	}
	return true
}

func abiSlotEqual(a, b abi.Slot) bool {
	if a.Kind != b.Kind || a.Byval != b.Byval || a.Ext != b.Ext ||
		a.Size != b.Size || a.Align != b.Align || a.AlignStack != b.AlignStack ||
		len(a.Parts) != len(b.Parts) {
		return false
	}
	for i := range a.Parts {
		if a.Parts[i] != b.Parts[i] {
			return false
		}
	}
	return true
}

func (pe *packEmit) tailItems() map[types.ItemID]bool {
	if pe.tails != nil {
		return pe.tails
	}
	s := map[types.ItemID]bool{}
	for fi := range pe.unit.Funcs {
		f := &pe.unit.Funcs[fi]
		if f.Body == nil {
			continue
		}
		for bi := range f.Body.Blocks {
			t := &f.Body.Blocks[bi].Term
			if t.Kind != mir.TermTailCall {
				continue
			}
			s[f.Item] = true
			if t.Callee.Kind == mir.CallDirect {
				s[t.Callee.Fn.Item] = true
			}
		}
	}
	pe.tails = s
	return s
}

func (pe *packEmit) valueFns() map[int]bool {
	if pe.vals != nil {
		return pe.vals
	}
	s := map[int]bool{}
	walkConst := func(id types.ConstID, seen map[types.ConstID]bool) {
		if id == types.NoConst || seen[id] {
			return
		}
		stack := []types.ConstID{id}
		for len(stack) > 0 {
			top := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			if top == types.NoConst || seen[top] {
				continue
			}
			seen[top] = true
			cv := pe.consts.Get(top)
			for _, r := range cv.Relocs {
				switch r.Kind {
				case types.RelocData:
					stack = append(stack, r.Data)
				case types.RelocFn:
					if fi, ok := pe.findFunc(r.Fn.Item, r.Fn.Args); ok {
						s[fi] = true
					}
				}
			}
		}
	}
	// The same consts codegen's walkPackConsts walks, so every pack, native
	// or LLVM, gives a function the same ABI: var global values, section
	// const values (emitted whether or not a body reads them), and every
	// const operand of a body, its operand and argument pools included.
	seenConst := map[types.ConstID]bool{}
	for _, gl := range pe.unit.Globals {
		switch d := pe.items.Get(gl.Item).Decl.(type) {
		case *types.GlobalDecl:
			if d.HasValue {
				walkConst(d.Value, seenConst)
			}
		case *types.ConstDecl:
			if d.Section != "" && d.HasValue {
				walkConst(d.Value, seenConst)
			}
		}
	}
	for fi := range pe.unit.Funcs {
		f := &pe.unit.Funcs[fi]
		if f.Body == nil {
			continue
		}
		b := f.Body
		for _, o := range b.Operands {
			if o.Kind == mir.OpConst {
				walkConst(o.Const, seenConst)
			}
		}
		for _, a := range b.Args {
			if a.Operand.Kind == mir.OpConst {
				walkConst(a.Operand.Const, seenConst)
			}
		}
		for bi := range b.Blocks {
			blk := &b.Blocks[bi]
			for si := range blk.Stmts {
				rv := &blk.Stmts[si].Rvalue
				for _, o := range []mir.Operand{rv.A, rv.B} {
					if o.Kind == mir.OpConst {
						walkConst(o.Const, seenConst)
					}
				}
				if rv.Kind == mir.RvFnRef {
					args := b.GenericArgs[rv.Fn.Args.Start:rv.Fn.Args.End()]
					if fi, ok := pe.findFunc(rv.Fn.Item, args); ok {
						s[fi] = true
					}
				}
				if rv.Kind == mir.RvConstRef || rv.Kind == mir.RvGlobalRef {
					if cd, ok := pe.items.Get(rv.Item).Decl.(*types.ConstDecl); ok && cd.HasValue {
						walkConst(cd.Value, seenConst)
					}
				}
			}
			for _, o := range []mir.Operand{blk.Term.On, blk.Term.Msg, blk.Term.Callee.Value} {
				if o.Kind == mir.OpConst {
					walkConst(o.Const, seenConst)
				}
			}
		}
		for _, a := range b.Asms {
			for _, op := range a.Operands {
				walkConst(op.Const, seenConst)
				if op.In.Kind == mir.OpConst {
					walkConst(op.In.Const, seenConst)
				}
				if op.Kind == mir.AsmSym {
					if _, isFn := pe.items.Get(op.Sym).Decl.(*types.FuncDecl); isFn {
						if fi, ok := pe.findFunc(op.Sym, nil); ok {
							s[fi] = true
						}
					}
				}
			}
		}
	}
	pe.vals = s
	return s
}

func (pe *packEmit) calleeArgs(b *mir.Body, t *mir.Terminator) ([]types.GenericArg, bool) {
	f := t.Callee.Fn
	args := append([]types.GenericArg(nil), b.GenericArgs[f.Args.Start:f.Args.End()]...)
	fd, ok := pe.items.Get(f.Item).Decl.(*types.FuncDecl)
	if !ok {
		return args, true
	}
	cargs := b.Args[t.Args.Start:t.Args.End()]
	for pi, p := range fd.Sig.Params {
		if !p.Const || pi >= len(cargs) {
			continue
		}
		o := cargs[pi].Operand
		var c types.ConstID
		switch o.Kind {
		case mir.OpConst:
			c = o.Const
		case mir.OpImm:
			sz, al := pe.sizeAlign(o.Type)
			buf := make([]byte, sz)
			types.StoreUint(buf, int(sz), o.Bits)
			c = pe.consts.Intern(types.ConstValue{Type: o.Type, Align: al, Bytes: buf})
		default:
			return nil, false
		}
		args = append(args, types.ConstGenericArg(types.ConstArg{Kind: types.CAValue, Value: c}))
	}
	return args, true
}

func argsKey(item types.ItemID, args []types.GenericArg) string {
	b := strconv.AppendUint(nil, uint64(item), 10)
	for _, a := range args {
		b = append(b, '|')
		if a.IsConst {
			b = append(b, 'c')
			b = strconv.AppendUint(b, uint64(a.Const.Kind), 10)
			b = append(b, ',')
			b = strconv.AppendUint(b, uint64(a.Const.Param), 10)
			b = append(b, ',')
			b = strconv.AppendUint(b, uint64(a.Const.Value), 10)
			b = append(b, ',')
			b = strconv.AppendUint(b, uint64(a.Const.Type), 10)
		} else {
			b = strconv.AppendUint(b, uint64(a.Type), 10)
		}
	}
	return string(b)
}
