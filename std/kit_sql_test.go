// Why: generated decoders must enforce result lifetimes and field types
// in real callers, including callers using vendored source packages.
//
// What: TestSqlKitClient and TestSqlDriverProjection.
//
// How: relocate the driver-free example and compile invalid schemas and
// borrows there. Run the real SQLite adapter against the selected Kit.

package std

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestSqlKitClient(t *testing.T) {
	check := vendoredKitClient(t, "sql", "SQL", 4)
	for name, field := range map[string]string{
		"private":  "memo: str",
		"unsigned": "export id: u64",
		"nested":   "export customer: ?[]str",
		"mutable":  "export bytes: mut []u8",
	} {
		t.Run(name, func(t *testing.T) {
			check(t, "import sql\n\nstruct Bad {\n    "+field+"\n}\n\ngen sql.Row(Bad)\n", "E0903")
		})
	}
	t.Run("reset", func(t *testing.T) {
		check(t, `import sql

struct BadInvoice {
    export id: str
    export cents: i64
    export memo: ?str
}

gen sql.Row(BadInvoice)

Run(a: &Arena,h: &Heap): sql.ReadError!str from a {
    var tmp := try Arena.New(h)
    defer tmp.Free()
    cols := ["id", "cents", "memo"]
    data := [sql.Cell.Text(v: try tmp.Dup("a")), sql.Cell.Int(v: 9), sql.Cell.Null]
    v := try BadInvoice.Decode(sql.Record(columns: &cols, cells: &data))
    tmp.Reset()
    return try a.Dup(v.id)
}
`, "E0501")
	})
	t.Run("return", func(t *testing.T) {
		check(t, `import sql

struct BadInvoice {
    export id: str
    export cents: i64
    export memo: ?str
}

gen sql.Row(BadInvoice)

Escape(): sql.Mismatch!BadInvoice {
    cols := ["id", "cents", "memo"]
    data := [sql.Cell.Text(v: "p"), sql.Cell.Int(v: 9), sql.Cell.Null]
    return try BadInvoice.Decode(sql.Record(columns: &cols, cells: &data))
}
`, "E0603")
	})
}

func TestSqlDriverProjection(t *testing.T) {
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	dir := copyKitClient(t, "sql_drivers")
	env := []string{"MK_KITS=" + filepath.Join(repo, "kits"), "MK_CACHE=" + sharedSqliteCache(t)}
	log, status := mkCmdEnv(t, dir, filepath.Join(repo, "std"), env, "test", "--offline", "--locked", "--strict", "-j", "2", "--run", "SQL adapters", ".")
	if status != 0 || !strings.Contains(log, "2 passed, 0 failed") {
		t.Fatalf("SQL adapters exit %d\n%s", status, log)
	}
}
