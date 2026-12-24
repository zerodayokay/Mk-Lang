// Why: a conversion yields its operand's value at another type. When that
// value can hold a reference, the result holds the same loans; a conversion
// that dropped them would let the borrowed place be written, moved or freed
// while the result still points at it.
//
// What: castKeeps, whether a cast's result holds what its operand holds.
//
// How: only the casts named here as yielding a scalar drop the loans. Every
// other cast, one added to mir later included, keeps them.

package borrow

import "mk/internal/mir"

// castKeeps reports whether the result of cast k holds the loans its operand
// holds. T(x), Cast[T](x) and Trunc[T](x) yield a number, a char, an enum with
// no payload or a raw pointer, and none of those is a carrier: check gives
// them no type parameter either way (E0703), so a generic body has no such
// cast of a value that may hold a loan. Widening an error set (of an error or
// of a whole result E!T, whose T stays as it is) and narrowing T to X keep the
// value.
func castKeeps(k mir.CastKind) bool {
	switch k {
	case mir.CastLossless, mir.CastChecked, mir.CastTrunc:
		return false
	}
	return true
}
