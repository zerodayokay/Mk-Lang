// Why: `gpu.When[const Enabled: bool, T]` and `gpu var` require dedicated
// compile-time type checks (layout specialization, soundness implicit bound,
// and GPU-invocation-private type validation) kept separate from gpu.go to
// stay well under the file-size invariant.
//
// What: Checker.gpuWhen, Checker.isGPUWorkgroupMut, Module.gpuWhenTypeBound,
// Checker.gpuWhenFunc, and Checker.checkGPUPrivateType.
//
// How: recognizes std.gpu's `When` struct and `mut gpu.Workgroup[U]` handles,
// enforces `T: Plain` or `mut gpu.Workgroup[U]` outside `std.gpu`, and
// validates that every `gpu var` holds a non-empty, layout-clean GPU value.

package check

import (
	"fmt"

	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

const boundGPUWhen = "Plain type or `mut gpu.Workgroup[U]`"

// gpuWhen reports whether t is `std.gpu.When[Enabled, T]`.
// When Enabled is a concrete compile-time bool, known is true and enabled is
// its value; when Enabled is an open const parameter, known is false.
func (c *Checker) gpuWhen(t types.TypeID) (elem types.TypeID, enabled bool, known bool, ok bool) {
	name, args, isGPU := c.gpuTypeName(t)
	if !isGPU || name != "When" || len(args) != 2 || !args[0].IsConst || args[1].IsConst {
		return types.NoType, false, false, false
	}
	elem = args[1].Type
	if args[0].Const.Kind == types.CAValue && args[0].Const.Value != types.NoConst {
		cv := c.cfg.Consts.Get(args[0].Const.Value)
		if len(cv.Bytes) > 0 {
			return elem, cv.Bytes[0] != 0, true, true
		}
		return elem, false, true, true
	}
	return elem, false, false, true
}

// unwrapGPUWhen repeatedly peels nested concrete `gpu.When[Enabled, T]`
// wrappers. Returns (inner, enabled, known):
//   - if any concrete wrapper has Enabled == false: (types.NoType, false, true)
//   - if an open const-generic wrapper is reached:  (cur, false, false)
//   - otherwise:                                    (innermost non-When type, true, true)
func (c *Checker) unwrapGPUWhen(t types.TypeID) (inner types.TypeID, enabled bool, known bool) {
	cur := t
	for depth := 0; depth < 32; depth++ {
		elem, en, kn, isWhen := c.gpuWhen(cur)
		if !isWhen {
			return cur, true, true
		}
		if !kn {
			return cur, false, false
		}
		if !en {
			return types.NoType, false, true
		}
		cur = elem
	}
	return cur, true, true
}

// isGPUWorkgroupMut reports whether t is `mut gpu.Workgroup[U]`.
func (c *Checker) isGPUWorkgroupMut(t types.TypeID) bool {
	if t == types.NoType || t == types.Poison {
		return false
	}
	ty := c.cfg.Types.Get(t)
	if ty.Kind != types.KMut {
		return false
	}
	name, _, ok := c.gpuTypeName(ty.Elem)
	return ok && name == "Workgroup"
}

// isGPUWhenItem reports whether it is `std.gpu.When`.
func (c *Checker) isGPUWhenItem(it types.ItemID) bool {
	if it == types.NoItem {
		return false
	}
	item := c.cfg.Items.Get(it)
	if item == nil || item.Kind != types.KindStruct || item.Owner != types.NoItem {
		return false
	}
	if c.cfg.Interner.Str(item.Name) != "When" {
		return false
	}
	mod := c.cfg.Items.Module(item.Module)
	return mod != nil && mod.Std && mod.Path == gpuModPath
}

// gpuWhenFunc reports whether it is a method owned by `std.gpu.When`.
func (c *Checker) gpuWhenFunc(it types.ItemID) bool {
	if it == types.NoItem {
		return false
	}
	item := c.cfg.Items.Get(it)
	return item != nil && item.Kind == types.KindFunc && item.Owner != types.NoItem && c.isGPUWhenItem(item.Owner)
}

// gpuWhenElemAllowed reports whether t is a legal T argument for `gpu.When[Enabled, T]`:
// either `Plain` or `mut gpu.Workgroup[U]`. This ensures `When.Get(&self): T from self`
// can never alias arbitrary CPU `mut` references.
func (c *Checker) gpuWhenElemAllowed(env *Env, t types.TypeID, rec recorder) bool {
	n := narrowed(c.cfg.Types, env, t)
	if n == types.NoType || n == types.Poison {
		return true
	}
	if c.isGPUWorkgroupMut(n) {
		return true
	}
	if elem, _, _, isWhen := c.gpuWhen(n); isWhen {
		return c.gpuWhenElemAllowed(env, elem, rec)
	}
	return c.satisfies(env, n, types.Bound{Kind: types.BoundPlain}, rec)
}

// gpuWhenTypeBound enforces `T: Plain` or `mut gpu.Workgroup[U]` on every
// `gpu.When[Enabled, T]` type expression outside `std.gpu`.
func (m *Module) gpuWhenTypeBound(env *Env, at source.Span, it *types.Item, args []types.GenericArg, gens []types.GenericParam, rec recorder) *diag.Diagnostic {
	c := m.c
	if !c.isGPUWhenItem(it.ID) || it.Module == m.ID || len(args) != 2 || args[1].IsConst {
		return nil
	}
	t := args[1].Type
	if c.gpuWhenElemAllowed(env, t, rec) {
		return nil
	}
	ts := c.cfg.Types.TypeString(t, gens)
	return diag.New(diag.E0701, at, "`"+ts+"` does not satisfy `gpu.When`'s `T` bound: must be a "+boundGPUWhen).
		Text("param", "T").Text("bound", boundGPUWhen).Text("type", ts)
}

// checkGPUPrivateType verifies that a `gpu var` declaration holds a valid,
// non-empty GPU invocation-private value type (no handles, references,
// 64-bit scalars, packed structs, or zero-sized types).
func (c *Checker) checkGPUPrivateType(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID) bool {
	if t == types.NoType || t == types.Poison || !c.closed(t) || c.sizeOnCycle(t) {
		return true
	}
	if c.isGPUOpaqueHandle(t) {
		*sink = append(*sink, diag.New(diag.E1301, at, "`gpu var` cannot hold GPU resource handle or opaque type `"+c.cfg.Types.TypeString(t, nil)+"`"))
		return false
	}
	if reason := c.gpuForbiddenType(t, false); reason != "" {
		*sink = append(*sink, diag.New(diag.E1301, at, fmt.Sprintf("`gpu var` type `%s` is unsupported on GPU: %s", c.cfg.Types.TypeString(t, nil), reason)))
		return false
	}
	if c.Facts(t).Kind != types.Plain {
		*sink = append(*sink, diag.New(diag.E1301, at, "`gpu var` type `"+c.cfg.Types.TypeString(t, nil)+"` must be `Plain`"))
		return false
	}
	if c.Layout(t).Shape.Size == 0 {
		*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` type `"+c.cfg.Types.TypeString(t, nil)+"` is zero-sized"))
		return false
	}
	return c.checkGPUPrivateRec(sink, at, t, 0)
}

func (c *Checker) checkGPUPrivateRec(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID, depth int) bool {
	if depth > 32 {
		*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` type nesting exceeds limit"))
		return false
	}
	if c.isGPUOpaqueHandle(t) {
		*sink = append(*sink, diag.New(diag.E1301, at, "`gpu var` cannot hold GPU resource handle or opaque type `"+c.cfg.Types.TypeString(t, nil)+"`"))
		return false
	}
	if c.isGPUCompactVertexType(t) {
		*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` cannot hold vertex-only packed type `"+c.cfg.Types.TypeString(t, nil)+"`"))
		return false
	}
	if inner, enabled, known := c.unwrapGPUWhen(t); known {
		if !enabled {
			return true
		}
		if inner != t {
			return c.checkGPUPrivateRec(sink, at, inner, depth)
		}
	}
	if leaf := c.gpuLeaf(t); leaf.ok {
		return true
	}
	ty := c.cfg.Types.Get(t)
	switch ty.Kind {
	case types.KArray:
		n, ok := c.gpuConstInt(ty.Len)
		if !ok {
			if ty.Len.Kind == types.CAParam {
				return true
			}
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` array length must be a positive constant"))
			return false
		}
		if n <= 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` array length must be positive"))
			return false
		}
		return c.checkGPUPrivateRec(sink, at, ty.Elem, depth+1)
	case types.KRecord:
		if len(ty.Fields) == 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` cannot hold empty record `"+c.cfg.Types.TypeString(t, nil)+"`"))
			return false
		}
		for _, f := range ty.Fields {
			if !c.checkGPUPrivateRec(sink, at, f.Type, depth+1) {
				return false
			}
		}
		return true
	case types.KNamed:
		it := c.cfg.Items.Get(ty.Item)
		sd, ok := c.declOfItem(it).(*types.StructDecl)
		if !ok {
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` cannot hold non-struct type `"+c.cfg.Types.TypeString(t, nil)+"`"))
			return false
		}
		if sd.Packed != 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` cannot hold `packed` struct `"+c.cfg.Types.TypeString(t, nil)+"`"))
			return false
		}
		live := 0
		for _, f := range sd.Fields {
			ft := c.subst(f.Type, ty.Args, types.NoType)
			unwrapped, enabled, known := c.unwrapGPUWhen(ft)
			if known && !enabled {
				continue
			}
			if known {
				ft = unwrapped
			}
			live++
			if !c.checkGPUPrivateRec(sink, at, ft, depth+1) {
				return false
			}
		}
		if live == 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` cannot hold empty struct `"+c.cfg.Types.TypeString(t, nil)+"`"))
			return false
		}
		return true
	}
	*sink = append(*sink, diag.New(diag.E1302, at, "`gpu var` cannot hold type `"+c.cfg.Types.TypeString(t, nil)+"` (use f32, i32, u32, bool, F16, Vec*, Mat*, fixed arrays, or plain structs)"))
	return false
}
