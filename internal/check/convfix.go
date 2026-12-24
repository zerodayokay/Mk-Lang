// Why: a lossy conversion and an index on a `str` are both a choice the
// compiler cannot make: check the value or cut it, read a byte or a
// character. The error has to show each choice with the operands at hand and
// what it does to the value.
//
// What: lossy (E0303 for `T(x)`) with castEffect, truncEffect, outside and
// constInt, intBounds (an integer type's least and greatest value), and
// strIndexHint (the try lines of E0308 for `s[i]`).
//
// How: ranges are computed from the two types' widths and signs, so the
// text names only the values that can go wrong for the pair. The choices are
// alternatives, never a fix: they mean different things. An operand is
// quoted only when it is short, and only in a form that compiles.

package check

import (
	"math/big"
	"strconv"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/types"
)

// lossy is E0303 for the conversion e, `T(arg)`, naming only the conversions
// that take the pair: Cast for any castable pair, Trunc for two integers.
// Each is a try line that says what it does to a value that does not fit. A
// constant that does not fit is named with the type's range, and gets no
// Cast, which would always panic.
func (u *unit) lossy(e *ast.CallExpr, arg ast.Expr, from, to types.TypeID) {
	cast := u.castable(from) && u.castable(to)
	trunc := u.isInt(from) && u.isInt(to)
	msg := "`" + u.str(to) + "(" + u.str(from) + ")` can lose information"
	call := func(fn string) string {
		t, ok := u.shortText(e.Fun)
		if !ok {
			t = u.str(to)
		}
		x, ok := u.shortText(arg)
		if !ok {
			return "`" + fn + "[" + t + "]` of the value"
		}
		return "`" + fn + "[" + t + "](" + x + ")`"
	}
	if trunc {
		lo, hi := u.intBounds(to)
		if v, ok := u.constInt(arg); ok && (v.Cmp(lo) < 0 || v.Cmp(hi) > 0) {
			d := u.err(diag.E0303, e.Span(), msg+": "+v.String()+" does not fit `"+u.str(to)+"`, which holds "+lo.String()+" to "+hi.String())
			d.Text("from", u.str(from)).Text("to", u.str(to))
			bits, _ := u.intInfo(to)
			low := new(big.Int).And(v, new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), bits), big.NewInt(1)))
			if low.Cmp(hi) > 0 {
				low.Sub(low, new(big.Int).Lsh(big.NewInt(1), bits))
			}
			d.Alt("use a type that holds " + v.String() + ", or " + call("Trunc") + ", which gives " + low.String())
			return
		}
	}
	use := ""
	switch {
	case cast && trunc:
		use = ": use `Cast` or `Trunc`"
	case cast:
		use = ": use `Cast`"
	case trunc:
		use = ": use `Trunc`"
	}
	d := u.err(diag.E0303, e.Span(), msg+use).Text("from", u.str(from)).Text("to", u.str(to))
	if cast {
		d.Alt(call("Cast") + ", which " + u.castEffect(from, to))
	}
	if trunc {
		d.Alt(call("Trunc") + ", which " + u.truncEffect(from, to))
	}
}

// castEffect is what `Cast` from from to to does to a value `T(x)` could
// change.
func (u *unit) castEffect(from, to types.TypeID) string {
	switch {
	case u.isInt(from) && u.isInt(to):
		flo, fhi := u.intBounds(from)
		return u.outside(flo, fhi, to)
	case u.isInt(from) && u.isFloat(to):
		return "rounds to the nearest value"
	case u.isFloat(from) && u.isFloat(to):
		return "rounds to the nearest value and panics when that overflows"
	case u.isFloat(from) && u.isInt(to):
		return "drops the fraction and " + u.outside(nil, nil, to) + " or on NaN"
	case from == types.Char && u.isInt(to):
		return u.outside(new(big.Int), big.NewInt(0x10FFFF), to)
	case u.isInt(from) && to == types.Char:
		return "panics on a value that is no Unicode scalar"
	case u.reprEnum(to) != types.NoType:
		return "panics on a value that names no variant"
	}
	return "panics on a value that does not fit"
}

// outside says which values of lo to hi make a checked conversion to
// integer type to panic. A nil bound is unlimited.
func (u *unit) outside(lo, hi *big.Int, to types.TypeID) string {
	tlo, thi := u.intBounds(to)
	below, above := lo == nil || lo.Cmp(tlo) < 0, hi == nil || hi.Cmp(thi) > 0
	switch {
	case below && above:
		return "panics outside " + tlo.String() + " to " + thi.String()
	case below && tlo.Sign() == 0:
		return "panics on a negative value"
	case below:
		return "panics below " + tlo.String()
	}
	return "panics above " + thi.String()
}

// truncEffect is what `Trunc` from integer from to integer to does to a
// value that does not fit. A target at least as wide loses only the sign.
func (u *unit) truncEffect(from, to types.TypeID) string {
	fb, fs := u.intInfo(from)
	tb, _ := u.intInfo(to)
	if tb < fb {
		return "keeps the low " + strconv.Itoa(int(tb)) + " bits"
	}
	if fs {
		_, hi := u.intBounds(to)
		return "wraps a negative value: -1 becomes " + hi.String()
	}
	return "keeps the bits and reads the top one as the sign"
}

// intBounds is the least and greatest value of integer type t.
func (u *unit) intBounds(t types.TypeID) (lo, hi *big.Int) {
	bits, signed := u.intInfo(t)
	one := big.NewInt(1)
	if !signed {
		return new(big.Int), new(big.Int).Sub(new(big.Int).Lsh(one, bits), one)
	}
	half := new(big.Int).Lsh(one, bits-1)
	return new(big.Int).Neg(half), new(big.Int).Sub(half, one)
}

// constInt is the value of e when it is integer operators over literals and
// named consts whose values check has.
func (u *unit) constInt(e ast.Expr) (*big.Int, bool) {
	if !u.m.constShaped(u.fx, e) {
		return nil, false
	}
	v, ok, _ := u.constFolder().fold(e)
	if !ok || v.isBool || v.n == nil {
		return nil, false
	}
	return v.n, true
}

// strIndexHint completes E0308 for `base[idx]` on a `str`: reading one byte,
// the characters, and the bytes as a slice. it is the index's type.
func (u *unit) strIndexHint(d *diag.Diagnostic, base, idx ast.Expr, it types.TypeID) {
	b, ok := u.shortText(base)
	if !ok {
		d.Alt("`.Byte(i)` for the byte at `i`, bounds-checked")
		d.Alt("`.Scalars()` to loop over its characters, `.AsBytes()` for a view of its bytes")
		return
	}
	at, where := "i", "at index `i`"
	if i, ok := u.shortText(idx); ok && u.isInt(it) {
		at, where = i, "there"
		if fits, _ := u.lossless(it, types.Int); it != types.Int && fits {
			at = "int(" + i + ")" // Byte takes an int, and no index adapts
		} else if !fits {
			at = "Cast[int](" + i + ")"
		}
	}
	d.Alt("`" + b + ".Byte(" + at + ")` for the byte " + where + ", bounds-checked")
	d.Alt("`" + b + ".Scalars()` to loop over its characters, `" + b + ".AsBytes()` for a view of its bytes")
}
