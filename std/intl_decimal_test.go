// Why: an increment divides a whole decimal coefficient, including digits
// beyond machine precision. Signs, directed ties and carry all matter.
// What: TestIntlDecimalSteps compares every ECMA-402 increment and mode.
// How: choose two adjacent multiples in math/big and interpolate between
// them. A private Kit test checks the resulting strings and signed zeros.

package std

import (
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const intlSteps = `// Why: check decimal displays against exact independent endpoints.
// What: an embedded table with all rounding modes in declaration order.
// How: parse the input once per line and compare sign and padded digits.

import std.build

const StepData: []u8 = build.File("number/steps.txt")

test "DecVal exact step model" (sys: &System) {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()
    var out := sys.Stdout()
    modes := [RoundingMode.Ceil, RoundingMode.Floor, RoundingMode.Expand,
        RoundingMode.Trunc, RoundingMode.HalfCeil, RoundingMode.HalfFloor,
        RoundingMode.HalfExpand, RoundingMode.HalfTrunc, RoundingMode.HalfEven]
    data := try str.From(StepData)
    var seen := 0
    for line in data.Lines() {
        seen += 1
        arena.Reset()
        var cells := line.Split(" ")
        n := try DecVal.ParseExact(cells.Next().Must())
        scale := Cast[int](cells.Next().Must().ParseInt().Must())
        step := Cast[int](cells.Next().Must().ParseInt().Must())
        var i := 0
        for mode in modes {
            val := n.RoundFrac(scale, scale, step, mode)
            want := cells.Next().Must()
            digits := try val.RawDecimalStr(&arena, 1)
            sign := if val.neg { "-" } else { "" }
            negative := want.AsBytes()[0] == b'-'
            magnitude := if negative { want[1..] } else { want }
            if val.neg != negative || magnitude != digits {
                try Print(mut out, "row {line} mode {i} got {sign}{digits}\n", (line, i, sign, digits))
                Assert(false)
            }
            i += 1
        }
    }
    Assert(seen == 4320)
}
`

func TestIntlDecimalSteps(t *testing.T) {
	var table strings.Builder
	rows := 0
	for _, scale := range []int{0, 2, 19, 100} {
		unit := new(big.Int).Exp(big.NewInt(10), big.NewInt(int64(scale)), nil)
		for _, step := range []int64{1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 2500, 5000} {
			delta := new(big.Rat).SetFrac(big.NewInt(step), unit)
			for _, coefficient := range []string{"0", "1", "2", "999999999999999999", "10000000000000000001", strings.Repeat("9", 64)} {
				q, _ := new(big.Int).SetString(coefficient, 10)
				left := new(big.Rat).Mul(new(big.Rat).SetInt(q), delta)
				right := new(big.Rat).Add(left, delta)
				for _, percent := range []int64{0, 1, 49, 50, 51, 99} {
					between := new(big.Rat).Mul(delta, big.NewRat(percent, 100))
					x := new(big.Rat).Add(left, between)
					for _, sign := range []string{"", "-"} {
						neg, tie, above := sign == "-", percent == 50, percent > 50
						fmt.Fprintf(&table, "%s%s %d %d", sign, x.FloatString(scale+2), scale, step)
						for _, up := range []bool{
							!neg, neg, true, false,
							above || tie && !neg, above || tie && neg,
							above || tie, above, above || tie && q.Bit(0) != 0,
						} {
							endpoint := left
							if percent != 0 && up {
								endpoint = right
							}
							fmt.Fprintf(&table, " %s%s", sign, endpoint.FloatString(scale))
						}
						table.WriteByte('\n')
						rows++
					}
				}
			}
		}
	}
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	kit := filepath.Join(t.TempDir(), "intl")
	fsrCopyDir(t, filepath.Join(repo, "kits", "intl"), kit)
	for name, content := range map[string]string{"tests_steps.mk": intlSteps, "steps.txt": table.String()} {
		if err := os.WriteFile(filepath.Join(kit, "number", name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	out, code := mkCmd(t, kit, filepath.Join(repo, "std"), "test", "--strict", "-j", "2",
		"--run", "DecVal exact step model")
	if code != 0 {
		t.Fatalf("step model exited %d\n%s", code, out)
	}
	t.Logf("%d inputs, %d signed results", rows, rows*9)
}
