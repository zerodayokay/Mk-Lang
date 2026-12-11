// Why: an indirect caller needs the same guarantees as a direct caller.
// What: Effects is the declared effect contract on functions and callback types.
// How: each prohibition has one bit. The positive collects marker identifies
// a project collection boundary and is never a callback guarantee.

package types

import "strings"

// Validity names a temporal dependency or event of a parameter.
// Param is one-based, including a receiver.
type Validity struct {
	Param       ParamIndex
	Event       string
	Invalidates bool
}

type Effects uint8

const (
	NoSuspend Effects = 1 << iota
	NoAlloc
	NoBlock
	NoPanic
	NoCallback
	NoCollect
	Collects
	Promises = Collects - 1
)

var effectNames = [...]string{"nosuspend", "noalloc", "noblock", "nopanic", "nocallback", "nocollect", "collects"}

func ParseEffects(names []string) Effects {
	var mask Effects
	for _, name := range names {
		for i, n := range effectNames {
			if n == name {
				mask |= 1 << i
				break
			}
		}
	}
	return mask
}

func (e Effects) String() string {
	var out []string
	for i, name := range effectNames {
		if e&(1<<i) != 0 {
			out = append(out, name)
		}
	}
	return strings.Join(out, " ")
}
func (e Effects) Prefix() string {
	if e == 0 {
		return ""
	}
	return e.String() + " "
}
