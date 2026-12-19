// Why: the register must work both with the SQLite Kit and with an
// application that supplies sqlite3.c and its own C import.
//
// What: TestSqliteOfflineRegister runs the same migration and recovery
// cases through both builds. TestSqliteReaderLoans checks invalid uses.
//
// How: make a temporary source-only copy, change the manifest and import
// in the supplied variant and compile both against the same sql Kit.

package std

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// copyKitClient keeps generated source views, caches and logs out of a
// caller's package. These clients are single-module Mk programs.
func copyKitClient(t *testing.T, name string) string {
	t.Helper()
	src := filepath.Join("..", "tests", "programs", name)
	files, err := filepath.Glob(filepath.Join(src, "*.mk"))
	if err != nil || len(files) < 2 {
		t.Fatalf("client in %s: %v (%d files)", src, err, len(files))
	}
	dst := t.TempDir()
	for _, p := range files {
		b, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dst, filepath.Base(p)), b, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return dst
}

func supplySqlite(t *testing.T, dir string) {
	t.Helper()
	src := sqliteAmalgamation(t)
	for _, name := range []string{"sqlite3.c", "sqlite3.h"} {
		b, err := os.ReadFile(filepath.Join(src, name))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, name), b, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	files, err := filepath.Glob(filepath.Join(dir, "*.mk"))
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range files {
		b, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		s := strings.ReplaceAll(strings.ReplaceAll(string(b), "\r\n", "\n"), "import sqlite\n", "import sqlite = std.db.sqlite\n")
		if filepath.Base(p) == "pkg.mk" {
			s = strings.Replace(sqlitePkg(true, "[]"), "deps: []", `deps: [pkg.Dep(name: "sql", kit: "sql")]`, 1)
			s = strings.Replace(s, "flags: [", `flags: ["-DSQLITE_ENABLE_FTS5", `, 1)
		}
		if err := os.WriteFile(p, []byte(s), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestSqliteOfflineRegister(t *testing.T) {
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	for _, kind := range []string{"bundled", "supplied"} {
		t.Run(kind, func(t *testing.T) {
			dir := copyKitClient(t, "sqlite_offline")
			if kind == "supplied" {
				supplySqlite(t, dir)
			}
			env := []string{"MK_KITS=" + filepath.Join(repo, "kits"), "MK_CACHE=" + sharedSqliteCache(t)}
			log, exit := mkCmdEnv(t, dir, filepath.Join(repo, "std"), env, "test", "--strict", "--offline", "--locked", "--show-output", "-j", "2", "--run", "SQLite offline", ".")
			if exit != 0 || !strings.Contains(log, "5 passed, 0 failed") {
				t.Fatalf("register exit %d\n%s", exit, log)
			}
			t.Log(log)
		})
	}
}

func TestSqliteReaderLoans(t *testing.T) {
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	manifest := `const Package = pkg.Package(name: "loans", mk: "0.14", deps: [pkg.Dep(name: "sqlite", kit: "sqlite")])
`
	if err := os.WriteFile(filepath.Join(dir, "pkg.mk"), []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}
	env := []string{"MK_KITS=" + filepath.Join(repo, "kits"), "MK_CACHE=" + sharedSqliteCache(t)}
	const valid = `import sqlite

export Count(pool: &sqlite.WalPool, a: &Arena, io: Io): sqlite.Error!i64 {
    lease := try pool.Reader(io)
    onerr lease.Release()
    var stmt := try lease.Db().Prepare(a, io, "SELECT 1")
    onerr stmt.Close()
    _ = try stmt.Step(io)
    n := stmt.Int(0)
    stmt.Close()
    lease.Release()
    return n
}
`
	reset := strings.Replace(valid, "a: &Arena", "a: mut Arena", 1)
	reset = strings.Replace(reset, "Prepare(a,", "Prepare(&a,", 1)
	for _, tc := range []struct{ name, src, code string }{
		{"valid", valid, ""},
		{"early", strings.Replace(valid, "    n := stmt.Int(0)\n    stmt.Close()\n    lease.Release()", "    lease.Release()\n    n := stmt.Int(0)\n    stmt.Close()", 1), "E0503"},
		{"reset", strings.Replace(reset, "    n := stmt.Int(0)", "    a.Reset()\n    n := stmt.Int(0)", 1), "E0501"},
		{"missing", strings.Replace(valid, "    lease.Release()\n", "", 1), "E0402"},
		{"twice", strings.Replace(valid, "    lease.Release()\n", "    lease.Release()\n    lease.Release()\n", 1), "E0401"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.WriteFile(filepath.Join(dir, "trial.mk"), []byte(tc.src), 0o600); err != nil {
				t.Fatal(err)
			}
			log, exit := mkCmdEnv(t, dir, filepath.Join(repo, "std"), env, "check", "--offline", "--locked", "-j", "2", ".")
			if (exit == 0) != (tc.code == "") || !strings.Contains(log, tc.code) {
				t.Fatalf("want %q, exit %d\n%s", tc.code, exit, log)
			}
		})
	}
}
