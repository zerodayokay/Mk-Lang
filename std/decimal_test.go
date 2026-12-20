// Why: intermediate overflow or one wrong rounding decision changes a balance.
// What: TestDecimalRational checks the public decimal operations in both profiles.
// How: feed a native Mk program exact pairs and compare each individual result
// with math/big.Rat, bounding only the final scaled coefficient.

package std

import (
	"fmt"
	"math"
	"math/big"
	"math/rand/v2"
	"strings"
	"testing"
)

const decimalDriver = `import std.decimal

Calculate(
    x: decimal.Decimal,
    y: decimal.Decimal,
    op: int,
    scale: int,
): decimal.Overflow|decimal.InvalidScale|decimal.Inexact!decimal.Decimal {
    return match op {
        0 { try x.Add(y) }
        1 { try x.Sub(y) }
        2 { try x.Mul(y) }
        3 { try x.Rescale(scale, decimal.Rounding.Exact) }
        4 { try x.Rescale(scale, decimal.Rounding.TowardZero) }
        5 { try x.Rescale(scale, decimal.Rounding.HalfEven) }
        _ { try x.Rescale(scale, decimal.Rounding.HalfAway) }
    }
}

export Main(sys: &System): ReadError|WriteError|Utf8Error|OutOfMemory!void {
    var input := sys.Stdin()
    buf := try sys.arena.Slice[u8](1 << 20)
    n := try input.ReadAll(buf)
    data := try str.From(buf[..n])
    var out := sys.Stdout()
    for line in data.Lines() {
        var parts := line.Split(" ")
        x := decimal.Parse(parts.Next().Must()).Must()
        y := decimal.Parse(parts.Next().Must()).Must()
        scale := Cast[int](parts.Next().Must().ParseInt().Must())
        try Print(mut out, "{x} {c} {s} {y} {cmp} {eq} {less}", (
            x,
            c: x.Coefficient(),
            s: x.Scale(),
            y,
            cmp: x.Cmp(y),
            eq: x.Eq(&y),
            less: x.Less(&y),
        ))
        for op in 0..7 {
            v := Calculate(x, y, op, scale) else e {
                match e {
                    decimal.Overflow { try Print(mut out, " overflow") }
                    decimal.InvalidScale(scale: bad) { try Print(mut out, " scale{bad}", (bad)) }
                    decimal.Inexact { try Print(mut out, " inexact") }
                }
                continue
            }
            var text: [21]u8 = Zero()
            s := v.FormatInto(mut text)
            try Print(mut out, " {s}", (s))
            again := decimal.Parse(s).Must()
            Assert(v.Scale() == again.Scale() && v.Coefficient() == again.Coefficient())
        }
        try Print(mut out, "\n")
    }
}
`

func decimalUnit(scale int) *big.Int {
	return new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(scale)), nil)
}

// Rat.FloatString rounds ties away from zero. In lowest terms, exactly
// the rationals with denominator 2 are ties. Round a tie to the even
// neighbor instead when the truncated coefficient is already even.
func decimalResult(v *big.Rat, scale int, mode string) string {
	if scale < 0 || scale > 18 {
		return fmt.Sprintf("scale%d", scale)
	}
	unit := decimalUnit(scale)
	scaled := new(big.Rat).Mul(v, new(big.Rat).SetInt(unit))
	q := new(big.Int).Quo(scaled.Num(), scaled.Denom())
	switch mode {
	case "exact":
		if !scaled.IsInt() {
			return "inexact"
		}
	case "trunc":
	case "even", "away":
		if mode == "away" || scaled.Denom().Cmp(big.NewInt(2)) != 0 || q.Bit(0) != 0 {
			q.SetString(scaled.FloatString(0), 10)
		}
	default:
		panic("unexpected rounding mode")
	}
	if !q.IsInt64() {
		return "overflow"
	}
	return new(big.Rat).SetFrac(q, unit).FloatString(scale)
}

func TestDecimalRational(t *testing.T) {
	var input, expected strings.Builder
	rows := 0
	add := func(a int64, sa int, b int64, sb, target int) {
		x := new(big.Rat).SetFrac(big.NewInt(a), decimalUnit(sa))
		y := new(big.Rat).SetFrac(big.NewInt(b), decimalUnit(sb))
		s, u := x.FloatString(sa), y.FloatString(sb)
		fmt.Fprintln(&input, s, u, target)
		fmt.Fprintln(&expected, s, a, sa, u, x.Cmp(y), x.Cmp(y) == 0, x.Cmp(y) < 0,
			decimalResult(new(big.Rat).Add(x, y), max(sa, sb), "exact"),
			decimalResult(new(big.Rat).Sub(x, y), max(sa, sb), "exact"),
			decimalResult(new(big.Rat).Mul(x, y), sa+sb, "exact"),
			decimalResult(x, target, "exact"), decimalResult(x, target, "trunc"),
			decimalResult(x, target, "even"), decimalResult(x, target, "away"))
		rows++
	}
	ends := []int64{math.MinInt64, math.MinInt64 + 1, -25, -15, -5, -1, 0, 1, 5, 15, 25, math.MaxInt64 - 1, math.MaxInt64}
	for scale := 0; scale <= 18; scale++ {
		for _, x := range ends {
			for _, y := range ends {
				add(x, scale, y, 18-scale, scale-1)
			}
			add(x, scale, x, scale, scale+1)
			add(x, scale, 1, 0, 0)
		}
		// The coarser operand alone would overflow at the finer scale.
		// Vary the remainder and the direction of subtraction at each end.
		if scale > 0 {
			unit := decimalUnit(scale).Int64()
			q := math.MaxInt64/unit + 1
			for _, r := range []int64{1, unit - math.MaxInt64%unit, unit - 1, math.MaxInt64} {
				add(q, 0, -r, scale, scale)
				add(-q, 0, r, scale, scale)
				add(r, scale, q, 0, scale-1)
				add(-r, scale, -q, 0, scale-1)
			}
		}
	}
	rng := rand.New(rand.NewPCG(0xdec1, 0x5ca1e))
	for i := range 4096 {
		a, b := int64(rng.Uint64()), int64(rng.Uint64())
		if i%2 == 0 {
			// More successful products and scale increases than with full-width pairs.
			a, b = a%1_000_000_000, b%1_000_000_000
		}
		add(a, rng.IntN(19), b, rng.IntN(19), rng.IntN(19))
	}
	if input.Len() >= 1<<20 {
		t.Fatal("decimal driver input exceeds its read buffer")
	}
	want := strings.Split(expected.String(), "\n")
	cases := strings.Split(input.String(), "\n")
	for _, mode := range []struct {
		name  string
		flags []string
	}{{"dev", nil}, {"release", []string{"--release"}}} {
		t.Run(mode.name, func(t *testing.T) {
			run := runNative(t, buildNative(t, nil, decimalDriver, mode.flags...), input.String())
			if run.code != 0 {
				t.Fatalf("exit %d\n%s", run.code, run.stderr)
			}
			got := strings.Split(run.stdout, "\n")
			if len(got) != len(want) {
				t.Fatalf("got %d decimal rows, want %d", len(got)-1, rows)
			}
			for i, line := range want {
				if got[i] != line {
					t.Fatalf("row %d input %s\ngot  %s\nwant %s", i+1, cases[i], got[i], line)
				}
			}
			t.Logf("%d rows, %d arithmetic and rounding results, plus parse, format and order", rows, 7*rows)
		})
	}
}
