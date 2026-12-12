// Why: a release needs to flag newly added, unclassified library roots.
// What: inventory consistency, selection and safety checks.
// How: walk the actual std and Dogfoods trees, skipping only fixture trees,
// then verify that overlapping selections are stable and do not duplicate runs.

package main

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestChunkInventory(t *testing.T) {
	root := filepath.Join("..", "..")
	dirs, err := os.ReadDir(filepath.Join(root, "std"))
	if err != nil {
		t.Fatal(err)
	}
	found := map[string]string{}
	for _, group := range subsystems {
		if group.name == "" || len(strings.Fields(group.programs)) == 0 {
			t.Fatal(group)
		}
		for _, dir := range strings.Fields(group.roots) {
			if old, ok := found[dir]; ok {
				t.Errorf("%s in %s and %s", dir, old, group.name)
			}
			found[dir] = group.name
		}
	}
	for _, d := range dirs {
		if !d.IsDir() || d.Name() == "corpus" || d.Name() == "testdata" {
			continue
		}
		if _, ok := found[d.Name()]; !ok {
			t.Errorf("unclassified std/%s", d.Name())
		}
		delete(found, d.Name())
	}
	if len(found) > 0 {
		t.Errorf("unknown std roots: %v", found)
	}
	names, err := chunkPrograms(chunkNames())
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range names {
		for _, file := range []string{"pkg.mk", "README.md", "cases"} {
			if _, err := os.Stat(filepath.Join(root, "Dogfoods", name, file)); err != nil {
				t.Error(err)
			}
		}
	}
	manifests, err := filepath.Glob(filepath.Join(root, "Dogfoods", "*", "pkg.mk"))
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range manifests {
		if !slices.Contains(names, filepath.Base(filepath.Dir(path))) {
			t.Errorf("no subsystem exercises %s", path)
		}
	}
}

func TestChunkSelector(t *testing.T) {
	names, err := chunkPrograms("memory,graphics,memory")
	if err != nil || !slices.IsSorted(names) || !slices.Contains(names, "imgproc") || !slices.Contains(names, "scene") || len(slices.Compact(slices.Clone(names))) != len(names) {
		t.Fatal(names, err)
	}
	for _, bad := range []string{"", "texts", "memory,", ",memory"} {
		if _, err := chunkPrograms(bad); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
	var log strings.Builder
	if run([]string{"list", "-chunk", "memory", "-only", "lox"}, &log, &log) != 2 {
		t.Error(log.String())
	}
}
