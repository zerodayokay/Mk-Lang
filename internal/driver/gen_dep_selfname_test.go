// Why: a dependency package's root module has a hashed canonical id as its
// module path, so its generators' quotes must bind the package's manifest name
// (cold and warm) rather than the hashed canonical id.
//
// What: TestDepRootGeneratorSelfNameColdAndWarm,
// TestDepRootGeneratorSelfNameAliasedAndCollection, and
// TestDepRootGeneratorSelfNameImportShadow.
//
// How: builds multi-package trees (path, aliased path, and collection
// dependencies) whose root modules export generators quoting their manifest
// name, checking cold, warm, consumer-edited warm (cache hit on the dependency
// while the consumer re-runs gen), and CacheVerify modes.

package driver

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

const depSelfGenLibSrc = `export interface Tag {
    Tag(&self): i32
}

export struct Box {
    export v: i32
}

export Answer(): i32 {
    return 42
}

export MakeVal(g: mut Gen, t: Type) {
    g.Emit(quote {
        impl mylib.Tag for $(t.Name()) {
            Tag(&self): i32 {
                return mylib.Answer()
            }
        }

        export MakeBox(): mylib.Box {
            return mylib.Box(v: mylib.Answer())
        }
    })
}
`

const depSelfGenSubSrc = `export Helper(): i32 {
    return 7
}

export MakeSub(g: mut Gen) {
    g.Emit(quote {
        export SubAnswer(): i32 {
            return sub.Helper()
        }
    })
}
`

func hasCachedPrefix(mods []string, prefix string) bool {
	return slices.ContainsFunc(mods, func(m string) bool {
		return strings.HasPrefix(m, prefix)
	})
}

func TestDepRootGeneratorSelfNameColdAndWarm(t *testing.T) {
	t.Parallel()
	root := writeTree(t, map[string]string{
		"lib/pkg.mk":     depManifest("mylib"),
		"lib/lib.mk":     depSelfGenLibSrc,
		"lib/sub/sub.mk": depSelfGenSubSrc,
		"app/pkg.mk":     depManifest("app", pathDep("mylib", "../lib")),
		"app/app.mk": `import mylib
import mylib.sub

export struct Item {}

gen mylib.MakeVal(Item)
gen sub.MakeSub()

export Use(it: &Item): i32 {
    b := MakeBox()
    return it.Tag() + b.v + SubAnswer()
}
`,
	})
	appDir := filepath.Join(root, "app")
	cacheDir := t.TempDir()
	cfg := Config{Root: appDir, CacheDir: cacheDir}

	cold := frontCheck(t, cfg)
	clean(t, cold)

	warm := frontCheck(t, cfg)
	clean(t, warm)
	if !hasCachedPrefix(warm.Trace.ModulesFromCache, "mylib_") {
		t.Fatalf("dependency root module did not hit cache: %q", warm.Trace.ModulesFromCache)
	}
	if string(jsonOf(t, warm)) != string(jsonOf(t, cold)) {
		t.Errorf("warm --json %s, cold %s", jsonOf(t, warm), jsonOf(t, cold))
	}

	// Edit consumer so main misses and re-runs gen against cache-loaded mylib.
	appFile := filepath.Join(appDir, "app.mk")
	orig, err := os.ReadFile(appFile)
	if err != nil {
		t.Fatal(err)
	}
	edited := string(orig) + "\nexport Extra(): i32 {\n    return MakeBox().v\n}\n"
	if err := os.WriteFile(appFile, []byte(edited), 0o644); err != nil {
		t.Fatal(err)
	}
	rerun := frontCheck(t, cfg)
	clean(t, rerun)
	if !hasCachedPrefix(rerun.Trace.ModulesFromCache, "mylib_") {
		t.Fatalf("dependency root module did not hit cache on consumer edit: %q", rerun.Trace.ModulesFromCache)
	}
	if slices.Contains(rerun.Trace.ModulesFromCache, "main") {
		t.Fatalf("edited consumer unexpectedly hit cache: %q", rerun.Trace.ModulesFromCache)
	}

	verifyCfg := Config{Root: appDir, CacheDir: cacheDir, CacheVerify: true}
	verified := frontCheck(t, verifyCfg)
	clean(t, verified)
}

func TestDepRootGeneratorSelfNameAliasedAndCollection(t *testing.T) {
	t.Parallel()
	t.Run("aliased_dep", func(t *testing.T) {
		t.Parallel()
		root := writeTree(t, map[string]string{
			"lib/pkg.mk": depManifest("mylib"),
			"lib/lib.mk": depSelfGenLibSrc,
			"app/pkg.mk": depManifest("app", pathDep("custom_alias", "../lib")),
			"app/app.mk": `import custom_alias

export struct Item {}

gen custom_alias.MakeVal(Item)

export Use(it: &Item): i32 {
    return it.Tag() + MakeBox().v
}
`,
		})
		appDir := filepath.Join(root, "app")
		cfg := Config{Root: appDir, CacheDir: t.TempDir()}
		clean(t, frontCheck(t, cfg))

		// Edit consumer to force re-running gen against cache-loaded dependency.
		appFile := filepath.Join(appDir, "app.mk")
		orig, err := os.ReadFile(appFile)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(appFile, append(orig, []byte("\nexport Again(): i32 {\n    return MakeBox().v\n}\n")...), 0o644); err != nil {
			t.Fatal(err)
		}
		warm := frontCheck(t, cfg)
		clean(t, warm)
		if !hasCachedPrefix(warm.Trace.ModulesFromCache, "mylib_") {
			t.Fatalf("aliased dependency did not hit cache: %q", warm.Trace.ModulesFromCache)
		}
	})

	t.Run("collection_dep", func(t *testing.T) {
		t.Parallel()
		root := writeTree(t, map[string]string{
			"col/api/pkg.mk": depManifest("mylib"),
			"col/api/lib.mk": depSelfGenLibSrc,
			"app/pkg.mk": `const Package = pkg.Package(
    name: "app",
    collections: [pkg.Collection(name: "team", path: "../col")],
    deps: [pkg.Dep(name: "other_name", collection: "team", path: "api")],
)
`,
			"app/app.mk": `import other_name

export struct Item {}

gen other_name.MakeVal(Item)

export Use(it: &Item): i32 {
    return it.Tag() + MakeBox().v
}
`,
		})
		appDir := filepath.Join(root, "app")
		cfg := Config{Root: appDir, CacheDir: t.TempDir()}
		clean(t, frontCheck(t, cfg))

		appFile := filepath.Join(appDir, "app.mk")
		orig, err := os.ReadFile(appFile)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(appFile, append(orig, []byte("\nexport Again(): i32 {\n    return MakeBox().v\n}\n")...), 0o644); err != nil {
			t.Fatal(err)
		}
		warm := frontCheck(t, cfg)
		clean(t, warm)
		if !hasCachedPrefix(warm.Trace.ModulesFromCache, "mylib_") {
			t.Fatalf("collection dependency did not hit cache: %q", warm.Trace.ModulesFromCache)
		}
	})
}

func TestDepRootGeneratorSelfNameImportShadow(t *testing.T) {
	t.Parallel()
	root := writeTree(t, map[string]string{
		"other/pkg.mk": depManifest("other"),
		"other/other.mk": `export FromOther(): i32 {
    return 99
}
`,
		"lib/pkg.mk": depManifest("mylib", pathDep("other", "../other")),
		"lib/lib.mk": `import mylib = other

export Answer(): i32 {
    return 42
}

export MakeVal(g: mut Gen) {
    g.Emit(quote {
        export Val(): i32 {
            return mylib.FromOther()
        }
    })
}
`,
		"app/pkg.mk": depManifest("app", pathDep("mylib", "../lib")),
		"app/app.mk": `import mylib

gen mylib.MakeVal()

export Use(): i32 {
    return Val()
}
`,
	})
	appDir := filepath.Join(root, "app")
	cfg := Config{Root: appDir, CacheDir: t.TempDir()}
	clean(t, frontCheck(t, cfg))

	appFile := filepath.Join(appDir, "app.mk")
	orig, err := os.ReadFile(appFile)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(appFile, append(orig, []byte("\nexport Extra(): i32 {\n    return Val()\n}\n")...), 0o644); err != nil {
		t.Fatal(err)
	}
	warm := frontCheck(t, cfg)
	clean(t, warm)
	if !hasCachedPrefix(warm.Trace.ModulesFromCache, "mylib_") {
		t.Fatalf("shadowed dependency did not hit cache: %q", warm.Trace.ModulesFromCache)
	}
}
