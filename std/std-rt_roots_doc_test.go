// Why: RootScope.Visit is callable only inside unsafe (E1101) and
// Root.Get's result does not borrow its Root; the runtime page and the
// reference's module table must say so, or a reader calls Visit from safe
// code or expects a reference read from a root to end at Pop.
//
// What: TestRt_RootScopeDocs.
//
// How: reads doc/std/runtime.md and doc/reference.md and checks the
// runtime page's unsafe sentence and task table row, the reference's
// std.runtime row and both documents' Root.Get signature.

package std

import (
	"os"
	"strings"
	"testing"
)

func TestRt_RootScopeDocs(t *testing.T) {
	read := func(path string) string {
		b, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return strings.ReplaceAll(string(b), "\r\n", "\n")
	}
	page := read("../doc/std/runtime.md")
	ref := read("../doc/reference.md")
	line := func(doc, prefix string) string {
		for _, l := range strings.Split(doc, "\n") {
			if strings.HasPrefix(l, prefix) {
				return l
			}
		}
		t.Fatalf("no line starting %q", prefix)
		return ""
	}
	safe := line(page, "Everything here is safe except")
	if !strings.Contains(safe, "`RootScope.Visit`") || !strings.Contains(safe, "E1101") {
		t.Errorf("runtime.md: the unsafe sentence does not name RootScope.Visit:\n%s", safe)
	}
	row := line(page, "| Maintain an exact shadow-stack of moving-GC roots |")
	if !strings.Contains(row, "`Visit` (unsafe)") {
		t.Errorf("runtime.md: the RootScope row does not mark Visit unsafe:\n%s", row)
	}
	mod := line(ref, "| `std.runtime` |")
	if _, after, ok := strings.Cut(mod, "`RootScope.Visit`"); !ok || !strings.Contains(after, "only inside an unsafe block") {
		t.Errorf("reference.md: the std.runtime row does not name RootScope.Visit as unsafe-only:\n%s", mod)
	}
	for name, doc := range map[string]string{"runtime.md": page, "reference.md": ref} {
		if strings.Contains(doc, "Root[T].Get(&self): T from self") {
			t.Errorf("%s: Root.Get is shown as borrowing its Root", name)
		}
		// The module page wraps the size and alignment constraint onto
		// its own line. The reference puts the declaration on one line.
		const get = "Root[T].Get(&self): T requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8"
		if !strings.Contains(strings.Join(strings.Fields(doc), " "), get) {
			t.Errorf("%s: missing signature %q", name, get)
		}
	}
}
