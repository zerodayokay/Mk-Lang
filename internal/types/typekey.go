// Why: compile-time evaluation and code generation must agree on a
// concrete type's identity even across separately interned tables.
//
// What: TypeKey and the program-local TypeKeyRegistry.
//
// How: hash canonical type data for stable keys, and keep the types
// registered for collision checking in a separate set per program.

package types

import (
	"encoding/binary"
	"slices"
	"sync"

	"mk/internal/source"
)

// TypeKey is the type key of t, an instance type (no generic parameter,
// Self or inference variable at any depth): the first 8 bytes, read
// little-endian, of the SHA-256 hash (source.Hasher, domain "mk.typekey.v1")
// of t's canonical encoding. The encoding writes each type as its kind
// (TypeKind as a uvarint) and then:
//
//   - KInt, KIntPtr, KFloat: Bits (uvarint), Signed (bool);
//   - KBool, KChar, KVoid, KNever, KStr: nothing;
//   - KRef, KMut, KSlice, KMutSlice, KRawPtr, KOptional: the element;
//   - KArray: the element, then the length as a const argument;
//   - KErrorUnion: the error set, then the ok type; KErrorSet: the set;
//   - KRecord: the field count, then each field's name (string) and type;
//   - KFn: the parameter count, each parameter's type, Into (uvarint) and
//     into targets (count; each Param and its path), the result, the error
//     set, the flat sources (count; each Param, Behind, and its path: count,
//     each step's Field and Type), the per-field clause (count; each Field
//     and its sources, written as the flat ones), the stores (count; each
//     From, Into and its path) and the ends (count; each);
//   - KNamed: the item's stable key (Key.String, module-qualified),
//     then the generic argument count and each argument.
//
// An error set is its member count and each member's item key; a generic
// argument is IsConst (bool) and then its type or its const argument; a
// const argument is its kind and then, for CAValue, the value (its type,
// Align, Bytes, and its relocations: count; each Offset, Kind, then the
// target value for RelocData or the function's item key and generic
// arguments for RelocFn), for CASizeOf the type. Names and keys are written
// as strings, never as IDs, so the key does not depend on table order.
// Distinct types encode differently, so two types share a key only through
// a SHA-256 collision in 64 bits, which code generation checks for per program.
func TypeKey(tt *Table, t TypeID) uint64 {
	h := source.NewHasher("mk.typekey.v1")
	(&typeKeyEnc{tt: tt, h: h}).typ(t)
	s := h.Sum()
	return binary.LittleEndian.Uint64(s[:8])
}

// typeKeyEnc writes the canonical encoding of TypeKey.
type typeKeyEnc struct {
	tt *Table
	h  *source.Hasher
}

func (e *typeKeyEnc) typ(id TypeID) {
	t := e.tt.Get(id)
	e.h.Uvarint(uint64(t.Kind))
	switch t.Kind {
	case KInt, KIntPtr, KFloat:
		e.h.Uvarint(uint64(t.Bits))
		e.h.Bool(t.Signed)
	case KBool, KChar, KVoid, KNever, KStr:
	case KRef, KMut, KSlice, KMutSlice, KRawPtr, KOptional:
		e.typ(t.Elem)
	case KArray:
		e.typ(t.Elem)
		e.constArg(t.Len)
	case KErrorUnion:
		e.errors(t.Errors)
		e.typ(t.Elem)
	case KErrorSet:
		e.errors(t.Errors)
	case KRecord:
		e.h.Uvarint(uint64(len(t.Fields)))
		for _, f := range t.Fields {
			e.h.String(e.tt.Interner().Str(f.Name))
			e.typ(f.Type)
		}
	case KFn:
		e.fn(t.Fn)
	case KNamed:
		e.h.String(e.tt.Items().Get(t.Item).Key.String())
		e.args(t.Args)
	default:
		source.ICEf(source.Span{}, "types: type key of %s, which is not an instance type", e.tt.TypeString(id, nil))
	}
}

func (e *typeKeyEnc) fieldSteps(steps []FieldStep) {
	e.h.Uvarint(uint64(len(steps)))
	for _, st := range steps {
		e.h.Uvarint(uint64(st.Field))
		e.typ(st.Type)
	}
}

func (e *typeKeyEnc) fn(f *FnType) {
	e.h.Uvarint(uint64(len(f.Params)) | uint64(f.Effects)<<32)
	for _, p := range f.Params {
		e.typ(p.Type)
		e.h.Uvarint(uint64(p.Into))
		e.h.Uvarint(uint64(len(p.IntoTargets)))
		for _, tgt := range p.IntoTargets {
			e.h.Uvarint(uint64(tgt.Param))
			e.fieldSteps(tgt.Path)
		}
	}
	e.typ(f.Result)
	e.errors(f.Errors)
	e.sources(f.Sources)
	e.h.Uvarint(uint64(len(f.Fields)))
	for _, fs := range f.Fields {
		e.h.Uvarint(uint64(fs.Field))
		e.sources(fs.Sources)
	}
	e.h.Uvarint(uint64(len(f.Stores)))
	for _, s := range f.Stores {
		e.h.Uvarint(uint64(s.From))
		e.h.Uvarint(uint64(s.Into))
		e.fieldSteps(s.IntoPath)
	}
	e.h.Uvarint(uint64(len(f.Ends)))
	for _, p := range f.Ends {
		e.h.Uvarint(uint64(p))
	}
}

func (e *typeKeyEnc) sources(ss []Source) {
	e.h.Uvarint(uint64(len(ss)))
	for _, s := range ss {
		e.h.Uvarint(uint64(s.Param))
		e.h.Bool(s.Behind)
		e.fieldSteps(s.Path)
	}
}

func (e *typeKeyEnc) errors(set ErrorSetID) {
	ms := e.tt.Members(set)
	e.h.Uvarint(uint64(len(ms)))
	for _, m := range ms {
		if m.IsParam {
			source.ICEf(source.Span{}, "types: type key of an error set with a generic member")
		}
		e.h.String(e.tt.Items().Get(m.Item).Key.String())
	}
}

func (e *typeKeyEnc) args(as []GenericArg) {
	e.h.Uvarint(uint64(len(as)))
	for _, a := range as {
		e.h.Bool(a.IsConst)
		if a.IsConst {
			e.constArg(a.Const)
		} else {
			e.typ(a.Type)
		}
	}
}

func (e *typeKeyEnc) constArg(c ConstArg) {
	e.h.Uvarint(uint64(c.Kind))
	switch c.Kind {
	case CAValue:
		e.constValue(c.Value)
	case CASizeOf:
		e.typ(c.Type)
	default:
		source.ICEf(source.Span{}, "types: type key of a const argument of kind %d", c.Kind)
	}
}

func (e *typeKeyEnc) constValue(id ConstID) {
	v := e.tt.Consts().Get(id)
	e.typ(v.Type)
	e.h.Uvarint(uint64(v.Align))
	e.h.Bytes(v.Bytes)
	e.h.Uvarint(uint64(len(v.Relocs)))
	for _, r := range v.Relocs {
		e.h.Uvarint(uint64(r.Offset))
		e.h.Uvarint(uint64(r.Kind))
		if r.Kind == RelocFn {
			e.h.String(e.tt.Items().Get(r.Fn.Item).Key.String())
			e.args(r.Fn.Args)
		} else {
			e.constValue(r.Data)
		}
	}
}

// TypeKeyRegistry records the types whose keys a program materializes
// ahead of code generation. Its zero value is ready to use and it is safe
// for concurrent use. A TypeKeyRegistry must not be copied after first use.
type TypeKeyRegistry struct {
	mu    sync.Mutex
	types map[TypeID]struct{}
}

// RegisterTypeKey records t once for this program.
func (r *TypeKeyRegistry) RegisterTypeKey(t TypeID) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.types == nil {
		r.types = make(map[TypeID]struct{})
	}
	r.types[t] = struct{}{}
}

// RegisteredTypeKeys returns a detached snapshot sorted by TypeID.
func (r *TypeKeyRegistry) RegisteredTypeKeys() []TypeID {
	r.mu.Lock()
	keys := make([]TypeID, 0, len(r.types))
	for t := range r.types {
		keys = append(keys, t)
	}
	r.mu.Unlock()
	slices.Sort(keys)
	return keys
}
