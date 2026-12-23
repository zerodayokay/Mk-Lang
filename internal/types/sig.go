// Why: a function's signature is the contract every caller, the loan pass
// and the interface read, and its flows (from, into, ends, stores) must be
// data so that no caller needs the body.
//
// What: ParamIndex, Receiver, Param, Source, FieldSources, Store, Flows,
// Contract, Bound, GenericParam and Signature (Param, ParamByName,
// ReturnType, FnType).
//
// How: parameters are numbered from 1, equal to their MIR locals. Flows are
// final after stage 5, declared or automatic, and the interface stores them.
// A contract's predicate is the MIR body of an item of its own.

package types

import (
	"slices"

	"mk/internal/source"
)

// ParamIndex names a parameter by position, 1-based, receiver first: the
// receiver (or the first parameter) is ParamIndex(1). It is the same number
// as the parameter's MIR local. The zero ParamIndex is none.
type ParamIndex uint32

// NoParam is the zero ParamIndex.
const NoParam ParamIndex = 0

// Receiver is how a method receives self: the only spellings are
// self, &self and mut self.
type Receiver uint8

const (
	// NoReceiver: a function, not a method.
	NoReceiver Receiver = iota
	// ByValue is self.
	ByValue
	// ByShared is &self.
	ByShared
	// ByMut is mut self.
	ByMut
)

// Param is one parameter of a signature. For a receiver, Name is SymSelf and
// Type is the full type: Self for self, &Self for &self, mut Self for mut self
// (gap 15).
type Param struct {
	Name source.Symbol
	Type TypeID
	// Const is true for const parameters; the argument arrives as a ConstArg.
	Const bool
	// Var is true for var parameters, which the body may assign.
	Var bool
	// Into is the parameter the value is stored into (x: T into p), NoParam
	// when absent. It is always written, never inferred.
	Into ParamIndex
	// IntoTargets lists all into destinations (including field paths or
	// multiple targets) when multi-target or pathed into is written; empty when
	// Into alone is used.
	IntoTargets []IntoTarget
	Span        source.Span
}

// IntoTarget is one destination of a parameter's `into` clause: parameter
// Param, or a field path within it (x: T into c.field).
type IntoTarget struct {
	Param ParamIndex
	Path  []FieldStep
}

// Equal reports whether t and o name the same parameter and field path.
func (t IntoTarget) Equal(o IntoTarget) bool {
	return t.Param == o.Param && slices.Equal(t.Path, o.Path)
}

func cloneIntoTargets(ts []IntoTarget) []IntoTarget {
	if len(ts) == 0 {
		return nil
	}
	out := make([]IntoTarget, len(ts))
	for i, t := range ts {
		out[i] = IntoTarget{Param: t.Param, Path: slices.Clone(t.Path)}
	}
	return out
}

func allIntoTargets(into ParamIndex, targets []IntoTarget) []IntoTarget {
	if len(targets) > 0 {
		return targets
	}
	if into != NoParam {
		return []IntoTarget{{Param: into}}
	}
	return nil
}

// AllIntoTargets returns the parameter's into targets: IntoTargets when
// non-empty, else a single target for Into when Into != NoParam, else nil.
func (p Param) AllIntoTargets() []IntoTarget { return allIntoTargets(p.Into, p.IntoTargets) }

// HasInto reports whether the parameter has any into target.
func (p Param) HasInto() bool { return p.Into != NoParam || len(p.IntoTargets) > 0 }

// FieldStep is one field step of from p.f.g: the field's index in the
// declaring struct's Fields, and the type after the step.
type FieldStep struct {
	Field uint32
	Type  TypeID
}

// Source is one result flow. from p is Held with an empty path: the
// result holds H(p) and p stays borrowed. from p.f is Behind with path f: the
// result holds B(p) and p is free. A private field named in a path is part of
// the public signature.
type Source struct {
	Param  ParamIndex
	Behind bool
	Path   []FieldStep
}

// FieldSources is one named field of a per-field clause `from (f: a, g:
// b.x)`: Field is the field's index in the declared struct's or record's
// Fields (through ?T and E!T, before substitution; a record's canonical
// order), Sources its sources, each as a flat clause's Source.
type FieldSources struct {
	Field   uint32
	Sources []Source
}

// Store is *From into Into[.IntoPath]: From's contents are written into
// everything writable from Into (or Into.IntoPath when non-empty). From may
// equal Into (*self into self).
type Store struct {
	From     ParamIndex
	Into     ParamIndex
	IntoPath []FieldStep
}

// Equal reports whether s and o represent the same store clause.
func (s Store) Equal(o Store) bool {
	return s.From == o.From && s.Into == o.Into && slices.Equal(s.IntoPath, o.IntoPath)
}

// Flows are a signature's flows as data. Sources are final after stage 5:
// declared, or the automatic answer, which the interface stores; Declared
// says which (E0601 needs to know).
type Flows struct {
	Sources []Source
	// Fields is a per-field clause: the named fields only, sorted by
	// Field, one entry each; nil for a flat clause or none. Sources then
	// holds the union of the clause's sources, so a reader that names no
	// field reads the union, and a field the clause leaves out holds
	// Sources.
	Fields   []FieldSources
	Declared bool
	Stores   []Store
	// Ends lists the parameters whose loans the call ends (ends p).
	Ends []ParamIndex
	// Ambiguous is set by check when the automatic answer is ambiguous
	// (E0601): callers and iface see that the boundary check of the body
	// was skipped.
	Ambiguous bool
	// ClauseError is set by check when a declared clause got E0607; borrow
	// skips the body's boundary check, as for Ambiguous.
	ClauseError bool
}

// ContractKind tells requires from ensures.
type ContractKind uint8

const (
	Requires ContractKind = iota
	Ensures
)

// Contract is one requires or ensures clause: its predicate is the MIR body
// of the item Body (a KindFunc item owned by the function, ContractKey). Its
// signature has one parameter &P per function parameter the predicate names,
// in the function's parameter order, then, for ensures, result: &R, the ok
// value; it returns bool in local 0. An invariant item takes self: &Self.
type Contract struct {
	Kind ContractKind
	Body ItemID
	Span source.Span
	// Text is the clause's predicate as check spells it in stage 5, so E0706's
	// clause fact and the restated-clause comparison need no AST of the callee,
	// which a module loaded from the cache does not have; iface encodes it.
	// Data only: nothing in the contract parses or compares it.
	Text string
}

// BoundKind tags a Bound.
type BoundKind uint8

const (
	// BoundInterface is an interface applied to Args.
	BoundInterface BoundKind = iota
	BoundPlain
	BoundSend
	BoundShare
	// BoundFields is Fields[I] over interface Item with Args.
	BoundFields
	// BoundFreeze is Freeze: no interior mutability (!Shape.LoanInterior && Shape.Freeze).
	BoundFreeze
	// BoundZero is Zero: all-zero bit pattern is a valid value of the type.
	BoundZero
)

// Bound is one bound of a type parameter, or what an impl implements.
type Bound struct {
	Kind BoundKind
	Item ItemID
	Args []GenericArg
	// Inner is read only when Kind is BoundFields: the kind of the bound
	// every field must meet. Its zero value, BoundInterface, means Item and
	// Args name that interface (Fields[Eq]); BoundPlain, BoundSend, BoundShare,
	// BoundFreeze and BoundZero are Fields[Plain], Fields[Send], Fields[Share],
	// Fields[Freeze] and Fields[Zero], with Item NoItem and no Args. It is
	// never BoundFields.
	Inner BoundKind
}

// GenericParam is one generic parameter: a type parameter with bounds, or a
// const parameter with its type.
type GenericParam struct {
	Const  bool
	Name   source.Symbol
	Bounds []Bound
	Type   TypeID
	Span   source.Span
}

// ShaderStage is the GPU execution stage of a shader entry point.
type ShaderStage uint8

const (
	ShaderNone ShaderStage = iota
	ShaderCompute
	ShaderVertex
	ShaderFragment
)

// String returns the source spelling of s, or "" for ShaderNone.
func (s ShaderStage) String() string {
	switch s {
	case ShaderCompute:
		return "compute"
	case ShaderVertex:
		return "vertex"
	case ShaderFragment:
		return "fragment"
	default:
		return ""
	}
}

// ShaderInfo holds the checked GPU entry-point metadata of a shader function.
type ShaderInfo struct {
	Stage ShaderStage
	// Workgroup holds the X, Y, Z local workgroup dimensions for ShaderCompute
	// (each a CAValue or CAParam). Zero for vertex and fragment shaders.
	Workgroup [3]ConstArg
}

// Signature is a checked function signature: the contract every caller, the
// loan pass and the interface read. Generics hold the owning type's
// parameters first, then the function's own.
type Signature struct {
	Effects  Effects
	Validity []Validity
	Item     ItemID
	Name     source.Symbol
	Receiver Receiver
	Generics []GenericParam
	// OwnGenerics is how many of Generics, at the end, are the function's own.
	OwnGenerics uint32
	// Params include the receiver as Params[0] when Receiver != NoReceiver.
	Params []Param
	// Result is the T of E!T, or Void.
	Result TypeID
	// Errors is EmptyErrors when the function cannot fail.
	Errors ErrorSetID
	Flows  Flows
	// Boundary is the optional private algebraic lifetime contract for
	// private-to-private verification; nil when absent and excluded from
	// FnType and public API hashes.
	Boundary  *BoundarySummary
	Contracts []Contract
	// Variadic is true for a bodiless extern ending in "...".
	Variadic bool
	Exported bool
	// Extern is true for extern and export extern functions: C names, C ABI.
	Extern bool
	// GPU is true for a `gpu` helper function or method (callable on CPU and GPU).
	GPU bool
	// Shader is non-nil for a `shader compute/vertex/fragment` entry point.
	Shader *ShaderInfo
	Span   source.Span
	// CPU is the cpu clause's feature set: CPUClosure of its names for the
	// build target's architecture, sorted; nil when absent. It is a public
	// fact: callers need it for the unsafe-call rule (E1101), so iface encodes
	// it.
	CPU []string
	// SharedBeforeFail is the indexes in Generics, sorted, of the type
	// parameters at which an instance may hand its caller back bytes the
	// instance already changed through a cell: the body borrows shared a
	// by-value parameter whose type holds the parameter inline and can fail
	// afterward, instantiates a function with such a parameter at a type that
	// holds it inline, or makes a fallible interface call that takes back on
	// its error edge a by-value value whose type holds it. It is nil for a
	// function that does none of these, as most do. Stage 7 computes it
	// (borrow, bottom-up by SCC); a call or fn value of an instance whose
	// argument for one of these parameters holds a cell of a value that is
	// not plain is E0411 (doc/memory.md R2). It is a public fact in mk.sig,
	// so a body edit that changes it rechecks the callers in other modules.
	SharedBeforeFail []uint32
	// Spelled is how the declaration writes the types where it names an
	// alias, which a TypeID cannot hold: Spelled[i] for Params[i] and
	// Spelled[len(Params)] for the result (ReturnType of Result and
	// Errors), each "" where TypeString's spelling is the declaration's.
	// It is nil when no alias is written, as in most signatures. Display
	// only (mk query sig, mk doc): no rule reads it, and mk.sig's hash
	// leaves it out.
	Spelled []string
}

// IsGPU reports whether s is a `gpu` helper or a `shader` entry point.
func (s *Signature) IsGPU() bool { return s != nil && (s.GPU || s.Shader != nil) }

// IsShader reports whether s is a `shader` entry point.
func (s *Signature) IsShader() bool { return s != nil && s.Shader != nil }

// Param returns the parameter at index p (1-based); NoParam or out of range
// is an ICE.
func (s *Signature) Param(p ParamIndex) *Param {
	if p == NoParam || int(p) > len(s.Params) {
		source.ICEf(s.Span, "Signature.Param: index %d of %d", p, len(s.Params))
	}
	return &s.Params[p-1]
}

// ParamByName returns the index of the parameter named n, or NoParam.
func (s *Signature) ParamByName(n source.Symbol) ParamIndex {
	for i := range s.Params {
		if s.Params[i].Name == n {
			return ParamIndex(i + 1)
		}
	}
	return NoParam
}

// ReturnType is the type of the function's MIR local 0: Errors!Result when
// the function can fail, else Result.
func (s *Signature) ReturnType(t *Table) TypeID { return t.ReturnType(s.Result, s.Errors) }

// FnType is the fn type of a non-generic function value of this signature:
// names dropped, flows positional.
func (s *Signature) FnType(t *Table) TypeID {
	ps := make([]FnParam, len(s.Params))
	for i, p := range s.Params {
		ps[i] = FnParam{Type: p.Type, Into: p.Into, IntoTargets: cloneIntoTargets(p.IntoTargets)}
	}
	return t.Fn(FnType{Effects: s.Effects & Promises, Params: ps, Result: s.Result, Errors: s.Errors,
		Sources: s.Flows.Sources, Fields: s.Flows.Fields, Stores: s.Flows.Stores, Ends: s.Flows.Ends})
}
