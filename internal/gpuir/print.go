// Why: deterministic GPUIR dumps (`--emit-gpu`) and stable content hashing
// (`KindGPU` cache keys) need one canonical textual representation of a Module.
//
// What: Module.String() and Module.Hash() rendering every type, capability,
// binding, immediate, workgroup variable, stage I/O, function, statement, and
// expression deterministically.
//
// How: writes a concise, stable S-expr-like textual dump with no map iteration
// order dependence, then hashes it with source.NewHasher("mk.gpuir.v1").

package gpuir

import (
	"fmt"
	"math"
	"strings"

	"mk/internal/source"
)

// String returns a deterministic human-readable dump of the GPUIR module.
func (m *Module) String() string {
	var b strings.Builder
	fmt.Fprintf(&b, "gpuir module %q entry %q stage %s\n", m.Name, m.Entry, m.Stage)
	fmt.Fprintf(&b, "caps: wg=(%d,%d,%d) wg_bytes=%d imm=%d draw=%v rq=%v infnan=%v f16=(%v,%v,%v) stex=%v tex3d=%v sg=0x%x\n",
		m.Caps.WorkgroupSize[0], m.Caps.WorkgroupSize[1], m.Caps.WorkgroupSize[2],
		m.Caps.WorkgroupBytes, m.Caps.ImmediateSize,
		m.Caps.UsesDrawParams, m.Caps.UsesRayQuery, m.Caps.UsesInfNan,
		m.Caps.UsesF16Arith, m.Caps.UsesF16Storage, m.Caps.UsesF16Uniform,
		m.Caps.UsesStorageTex, m.Caps.UsesTex3D, m.Caps.SubgroupOps)
	for i, ty := range m.Types.List {
		if ty.Kind == TyStruct {
			fmt.Fprintf(&b, "type t%d = struct %s (size=%d, align=%d) {", i, ty.Name, ty.Size, ty.Align)
			for fi, f := range ty.Fields {
				if fi > 0 {
					b.WriteString(", ")
				}
				fmt.Fprintf(&b, "%s@%d:%s", f.Name, f.Offset, m.Types.TypeName(f.Type))
			}
			b.WriteString("}\n")
		}
	}
	for _, bind := range m.Bindings {
		fmt.Fprintf(&b, "bind b%d (%d,%d) kind=%d ro=%v elem=%s stride=%d min=%d dim=%d smp=%d fmt=%d name=%s\n",
			bind.ID, bind.Group, bind.Slot, bind.Kind, bind.ReadOnly,
			m.Types.TypeName(bind.ElemType), bind.Stride, bind.MinSize,
			bind.Dim, bind.SampleKind, bind.StorageFmt, bind.Name)
	}
	if m.Immediate != nil {
		fmt.Fprintf(&b, "immediate %s: %s (size=%d)\n", m.Immediate.Name, m.Types.TypeName(m.Immediate.Type), m.Immediate.Size)
	}
	for _, w := range m.Workgroups {
		fmt.Fprintf(&b, "workgroup w%d %s: %s (size=%d)\n", w.ID, w.Name, m.Types.TypeName(w.Type), w.Size)
	}
	for _, p := range m.Privates {
		fmt.Fprintf(&b, "private p%d %s: %s = ", p.ID, p.Name, m.Types.TypeName(p.Type))
		m.writeExpr(&b, p.Init)
		b.WriteByte('\n')
	}
	for _, in := range m.Inputs {
		fmt.Fprintf(&b, "in i%d %s: %s builtin=%d loc=%d slot=%d off=%d vfmt=%d interp=%d\n",
			in.ID, in.Name, m.Types.TypeName(in.Type), in.Builtin, in.Location, in.Slot, in.Offset, in.VertexFormat, in.Interp)
	}
	for _, out := range m.Outputs {
		fmt.Fprintf(&b, "out o%d %s: %s builtin=%d loc=%d interp=%d\n",
			out.ID, out.Name, m.Types.TypeName(out.Type), out.Builtin, out.Location, out.Interp)
	}
	for fi, fn := range m.Funcs {
		fmt.Fprintf(&b, "fn f%d %s(", fi, fn.Name)
		for pi, p := range fn.Params {
			if pi > 0 {
				b.WriteString(", ")
			}
			fmt.Fprintf(&b, "l%d:%s", p, m.Types.TypeName(fn.Locals[p].Type))
		}
		fmt.Fprintf(&b, ") -> %s {\n", m.Types.TypeName(fn.RetType))
		for li, l := range fn.Locals {
			if l.IsParam {
				continue
			}
			fmt.Fprintf(&b, "  local l%d %s: %s\n", li, l.Name, m.Types.TypeName(l.Type))
		}
		for _, st := range fn.Body {
			m.writeStmt(&b, st, 1)
		}
		b.WriteString("}\n")
	}
	return b.String()
}

// Hash computes a deterministic 32-byte content hash of the Module.
func (m *Module) Hash() [32]byte {
	h := source.NewHasher("mk.gpuir.v1")
	h.String(m.String())
	return h.Sum()
}

func indent(b *strings.Builder, depth int) {
	for i := 0; i < depth; i++ {
		b.WriteString("  ")
	}
}

func (m *Module) writeStmt(b *strings.Builder, st Stmt, d int) {
	indent(b, d)
	switch st.Kind {
	case StAssign:
		if st.LHS.IsPrivate {
			fmt.Fprintf(b, "p%d", st.LHS.PrivateID)
		} else {
			fmt.Fprintf(b, "l%d", st.LHS.Local)
		}
		for _, s := range st.LHS.Steps {
			if s.IsIndex {
				b.WriteByte('[')
				m.writeExpr(b, s.Index)
				b.WriteByte(']')
			} else {
				fmt.Fprintf(b, ".%d", s.Field)
			}
		}
		b.WriteString(" = ")
		m.writeExpr(b, st.RHS)
		b.WriteByte('\n')
	case StStore:
		fmt.Fprintf(b, "store b%d[", st.Target)
		m.writeExpr(b, st.Index)
		b.WriteString("] = ")
		m.writeExpr(b, st.Value)
		b.WriteByte('\n')
	case StWorkgroupStore:
		fmt.Fprintf(b, "wg_store w%d", st.Target)
		if st.Index != nil {
			b.WriteByte('[')
			m.writeExpr(b, st.Index)
			b.WriteByte(']')
		}
		if st.Index2 != nil {
			b.WriteByte('[')
			m.writeExpr(b, st.Index2)
			b.WriteByte(']')
		}
		b.WriteString(" = ")
		m.writeExpr(b, st.Value)
		b.WriteByte('\n')
	case StAtomic:
		if st.HasDest {
			fmt.Fprintf(b, "l%d = ", st.Dest)
		}
		fmt.Fprintf(b, "atomic(space=%d,op=%d,t=%d", st.Space, st.AtomicOp, st.Target)
		if st.Index != nil {
			b.WriteString(",idx=")
			m.writeExpr(b, st.Index)
		}
		if st.Index2 != nil {
			b.WriteString(",idx2=")
			m.writeExpr(b, st.Index2)
		}
		if st.Cmp != nil {
			b.WriteString(",cmp=")
			m.writeExpr(b, st.Cmp)
		}
		b.WriteString(",val=")
		m.writeExpr(b, st.Value)
		b.WriteString(")\n")
	case StTexStore:
		fmt.Fprintf(b, "tex_store b%d coord=", st.Target)
		m.writeExpr(b, st.Index)
		if st.Layer != nil {
			b.WriteString(" layer=")
			m.writeExpr(b, st.Layer)
		}
		b.WriteString(" val=")
		m.writeExpr(b, st.Value)
		b.WriteByte('\n')
	case StBarrier:
		fmt.Fprintf(b, "barrier(%d)\n", st.Barrier)
	case StRayQueryInit:
		fmt.Fprintf(b, "rq_init l%d accel=b%d flags=", st.RQVar, st.AccelID)
		m.writeExpr(b, st.RQFlags)
		b.WriteString(" mask=")
		m.writeExpr(b, st.RQMask)
		b.WriteString(" orig=")
		m.writeExpr(b, st.RQOrig)
		b.WriteString(" tmin=")
		m.writeExpr(b, st.RQTMin)
		b.WriteString(" dir=")
		m.writeExpr(b, st.RQDir)
		b.WriteString(" tmax=")
		m.writeExpr(b, st.RQTMax)
		b.WriteByte('\n')
	case StRayQueryProceed:
		fmt.Fprintf(b, "l%d = rq_proceed(l%d)\n", st.Dest, st.RQVar)
	case StRayQueryConfirm:
		fmt.Fprintf(b, "rq_confirm(l%d)\n", st.RQVar)
	case StRayQueryTerminate:
		fmt.Fprintf(b, "rq_terminate(l%d)\n", st.RQVar)
	case StCall:
		if st.HasDest {
			fmt.Fprintf(b, "l%d = ", st.Dest)
		}
		fmt.Fprintf(b, "call f%d(", st.Target)
		for i, a := range st.Args {
			if i > 0 {
				b.WriteString(", ")
			}
			m.writeExpr(b, a)
		}
		b.WriteString(")\n")
	case StStageOut:
		fmt.Fprintf(b, "stage_out o%d = ", st.Target)
		m.writeExpr(b, st.Value)
		b.WriteByte('\n')
	case StIf:
		b.WriteString("if ")
		m.writeExpr(b, st.Cond)
		b.WriteString(" {\n")
		for _, s := range st.Then {
			m.writeStmt(b, s, d+1)
		}
		if len(st.Else) > 0 {
			indent(b, d)
			b.WriteString("} else {\n")
			for _, s := range st.Else {
				m.writeStmt(b, s, d+1)
			}
		}
		indent(b, d)
		b.WriteString("}\n")
	case StSwitch:
		b.WriteString("switch ")
		m.writeExpr(b, st.Cond)
		b.WriteString(" {\n")
		for _, c := range st.Cases {
			indent(b, d+1)
			fmt.Fprintf(b, "case %d:\n", c.Value)
			for _, s := range c.Body {
				m.writeStmt(b, s, d+2)
			}
		}
		if len(st.Default) > 0 {
			indent(b, d+1)
			b.WriteString("default:\n")
			for _, s := range st.Default {
				m.writeStmt(b, s, d+2)
			}
		}
		indent(b, d)
		b.WriteString("}\n")
	case StLoop:
		if st.DontUnroll {
			b.WriteString("loop [dont_unroll] {\n")
		} else {
			b.WriteString("loop {\n")
		}
		for _, s := range st.Body {
			m.writeStmt(b, s, d+1)
		}
		indent(b, d)
		b.WriteString("}\n")
	case StBreak:
		b.WriteString("break\n")
	case StContinue:
		b.WriteString("continue\n")
	case StReturn:
		if st.HasVal {
			b.WriteString("return ")
			m.writeExpr(b, st.Value)
			b.WriteByte('\n')
		} else {
			b.WriteString("return\n")
		}
	case StDiscard:
		b.WriteString("discard\n")
	}
}

func (m *Module) writeExpr(b *strings.Builder, e *Expr) {
	if e == nil {
		b.WriteString("<nil>")
		return
	}
	if e.Precise {
		b.WriteString("precise(")
		defer b.WriteByte(')')
	}
	switch e.Kind {
	case ExZero:
		fmt.Fprintf(b, "zero<%s>", m.Types.TypeName(e.Type))
	case ExConst:
		switch m.Types.List[e.Type].Kind {
		case TyBool:
			fmt.Fprintf(b, "%v", e.Bits != 0)
		case TyI32:
			fmt.Fprintf(b, "%di32", int32(e.Bits))
		case TyU32:
			fmt.Fprintf(b, "%du32", uint32(e.Bits))
		case TyF32:
			fmt.Fprintf(b, "%g(0x%08x)", math.Float32frombits(uint32(e.Bits)), uint32(e.Bits))
		case TyF16:
			fmt.Fprintf(b, "f16(0x%04x)", uint16(e.Bits))
		default:
			fmt.Fprintf(b, "const(%d)", e.Bits)
		}
	case ExLocal:
		fmt.Fprintf(b, "l%d", e.Local)
	case ExPrivate:
		fmt.Fprintf(b, "p%d", e.Target)
	case ExStageIn:
		fmt.Fprintf(b, "in(i%d)", e.Target)
	case ExUniformLoad:
		fmt.Fprintf(b, "ubo(b%d)", e.Target)
	case ExImmediateLoad:
		b.WriteString("imm()")
	case ExStorageLoad:
		fmt.Fprintf(b, "load(b%d,", e.Target)
		m.writeExpr(b, e.A)
		b.WriteByte(')')
	case ExStorageLen:
		fmt.Fprintf(b, "len(b%d)", e.Target)
	case ExWorkgroupLoad:
		fmt.Fprintf(b, "wg(w%d", e.Target)
		if e.A != nil {
			b.WriteByte('[')
			m.writeExpr(b, e.A)
			b.WriteByte(']')
		}
		if e.B != nil {
			b.WriteByte('[')
			m.writeExpr(b, e.B)
			b.WriteByte(']')
		}
		b.WriteByte(')')
	case ExField:
		m.writeExpr(b, e.A)
		fmt.Fprintf(b, ".%d", e.Field)
	case ExIndex:
		m.writeExpr(b, e.A)
		b.WriteByte('[')
		m.writeExpr(b, e.B)
		b.WriteByte(']')
	case ExConstruct:
		fmt.Fprintf(b, "%s(", m.Types.TypeName(e.Type))
		for i, a := range e.Args {
			if i > 0 {
				b.WriteString(", ")
			}
			m.writeExpr(b, a)
		}
		b.WriteByte(')')
	case ExSwizzle:
		m.writeExpr(b, e.A)
		fmt.Fprintf(b, ".swz%v", e.Swizzle)
	case ExUnary:
		fmt.Fprintf(b, "un%d(", e.UnOp)
		m.writeExpr(b, e.A)
		b.WriteByte(')')
	case ExBinary:
		fmt.Fprintf(b, "bin%d(", e.BinOp)
		m.writeExpr(b, e.A)
		b.WriteString(", ")
		m.writeExpr(b, e.B)
		b.WriteByte(')')
	case ExCast:
		fmt.Fprintf(b, "cast%d<%s>(", e.CastOp, m.Types.TypeName(e.Type))
		m.writeExpr(b, e.A)
		b.WriteByte(')')
	case ExSelect:
		b.WriteString("select(")
		m.writeExpr(b, e.A)
		b.WriteString(", ")
		m.writeExpr(b, e.B)
		b.WriteString(", ")
		m.writeExpr(b, e.C)
		b.WriteByte(')')
	case ExMath:
		fmt.Fprintf(b, "math%d(", e.MathOp)
		for i, a := range e.Args {
			if i > 0 {
				b.WriteString(", ")
			}
			m.writeExpr(b, a)
		}
		b.WriteByte(')')
	case ExTexOp:
		fmt.Fprintf(b, "tex%d(b%d,s%d", e.TexOp, e.Target, e.Sampler)
		for _, a := range e.Args {
			b.WriteString(", ")
			m.writeExpr(b, a)
		}
		b.WriteByte(')')
	case ExWaveOp:
		fmt.Fprintf(b, "wave%d(", e.WaveOp)
		for i, a := range e.Args {
			if i > 0 {
				b.WriteString(", ")
			}
			m.writeExpr(b, a)
		}
		b.WriteByte(')')
	case ExRayQueryGet:
		fmt.Fprintf(b, "rq_get%d(l%d)", e.RQOp, e.Local)
	case ExCall:
		fmt.Fprintf(b, "f%d(", e.Target)
		for i, a := range e.Args {
			if i > 0 {
				b.WriteString(", ")
			}
			m.writeExpr(b, a)
		}
		b.WriteByte(')')
	}
}
