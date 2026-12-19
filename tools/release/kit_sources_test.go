// Why: first-party Kits must work on machines with only the released files.
// What: TestBundledKitSources checks the real distribution and its index.
// How: enumerate source manifests independently of kitsEntries, compare
// every Mk file byte for byte and require the public guide to list the Kit.

package main

import (
	"bytes"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestBundledKitSources(t *testing.T) {
	repo := filepath.Join("..", "..")
	root := filepath.Join(repo, "kits")
	entries, err := kitsEntries(root)
	if err != nil {
		t.Fatal(err)
	}
	bundle := map[string][]byte{}
	for _, e := range entries {
		if _, found := bundle[e.Name]; found {
			t.Fatalf("duplicate entry %s", e.Name)
		}
		bundle[e.Name] = e.Data
	}
	docs, err := os.ReadFile(filepath.Join(repo, "doc", "kits.md"))
	if err != nil {
		t.Fatal(err)
	}
	index, err := os.ReadFile(filepath.Join(repo, "doc", "README.md"))
	if err != nil {
		t.Fatal(err)
	}
	manifests, err := filepath.Glob(filepath.Join(root, "*", "pkg.mk"))
	if err != nil || len(manifests) == 0 {
		t.Fatalf("no Kit manifests (%v)", err)
	}
	for _, manifest := range manifests {
		dir := filepath.Dir(manifest)
		name := filepath.Base(dir)
		t.Run(name, func(t *testing.T) {
			path := "kits/" + name + "/README.md"
			if !bytes.Contains(docs, []byte("](../"+path+")")) || !bytes.Contains(docs, []byte("`mk install --kit "+name+"`")) {
				t.Errorf("missing install instructions in doc/kits.md for %s", name)
			}
			if !bytes.Contains(index, []byte("](../"+path+")")) {
				t.Errorf("missing link to %s in doc/README.md", path)
			}
			if len(bundle[path]) == 0 {
				t.Errorf("missing %s", path)
			}
			count := 0
			err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
				if err != nil {
					return err
				}
				if d.IsDir() {
					switch d.Name() {
					case "gen", ".git", ".mk-cache":
						return filepath.SkipDir
					}
					return nil
				}
				if !strings.HasSuffix(p, ".mk") {
					return nil
				}
				rel, err := filepath.Rel(repo, p)
				if err != nil {
					return err
				}
				src, err := os.ReadFile(p)
				if err != nil {
					return err
				}
				key := filepath.ToSlash(rel)
				if got, ok := bundle[key]; !ok || !bytes.Equal(src, got) {
					t.Errorf("missing or modified %s", key)
				}
				if d.Name() != "pkg.mk" {
					count++
				}
				return nil
			})
			if err != nil {
				t.Fatal(err)
			}
			if count == 0 {
				t.Fatal("no Kit sources")
			}
			t.Logf("%d Mk source files", count)
		})
	}
}
