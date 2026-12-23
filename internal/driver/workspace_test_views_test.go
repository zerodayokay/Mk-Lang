// Why: a test must not see a later member's compile-time view changes.
// What: workspace test ordering for created, changed and removed views.
// How: hold the earlier reader before it compiles, then run its real test
// child and verify the later member still writes its view after the reader.

package driver

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"

	"mk/internal/childproc"
	"mk/internal/source"
)

func TestWorkspaceMemberJobs_TestReadsBeforeLaterViewChange(t *testing.T) {
	tools := needTools(t)
	// The first process group installs a signal handler for the life of the
	// test binary. Start it outside synctest so no bubble owns its channels,
	// even when this test is the first one in its shard to run a group.
	probe, err := childproc.StartGroup(exec.Command(tools.Clang, "--version"))
	if err != nil {
		t.Fatal(err)
	}
	if err := probe.Wait(); err != nil {
		t.Fatal(err)
	}
	target := HostTarget()
	t.Setenv("LIB", "")
	t.Chdir(t.TempDir())
	for _, change := range []string{"create", "replace", "remove", "C import"} {
		t.Run(change, func(t *testing.T) {
			for _, jobs := range []int{1, 8} {
				t.Run(fmt.Sprintf("j%d", jobs), func(t *testing.T) {
					root, view, final := workspaceTestViewFixture(t, change, target.Name)
					cfg := Config{Jobs: jobs, LLVMDir: tools.Dir, Target: target, GenView: change != "C import", NoCache: true}
					roots := []string{filepath.Join(root, "reader"), filepath.Join(root, "producer")}
					synctest.Test(t, func(t *testing.T) {
						held, release, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
						go func() {
							source.Guard("run workspace tests", source.Span{}, func() {
								defer close(done)
								RunWorkspaceMembers(cfg, roots, false, func(i int, member Config, turn WorkspacePlacement) {
									if i == 0 {
										close(held)
										<-release
									}
									s, err := NewSession(member)
									if err != nil {
										t.Error(err)
										return
									}
									r, rep, err := turn.Test(s, TestOptions{})
									if err != nil || len(r.Report.Diags) != 0 || rep == nil {
										t.Errorf("%s: test setup failed: %v\n%s", filepath.Base(member.Root), err, r.Report.Text(r.Sources))
									} else if i == 0 && (rep.Passed != 1 || rep.Failed != 0) {
										t.Errorf("earlier reader saw the later view change: %+v", rep.Tests)
									}
								}, func(i int, fault string) {
									if fault != "" {
										t.Errorf("member %d: %s", i, fault)
									}
								})
							})
						}()
						<-held
						synctest.Wait()
						close(release)
						<-done
					})
					data, err := os.ReadFile(view)
					if final == "" {
						if !os.IsNotExist(err) {
							t.Errorf("later member did not remove %s: %v", view, err)
						}
					} else if err != nil || !strings.Contains(string(data), final) {
						t.Errorf("later member did not write %s containing %q: %v", view, final, err)
					}
				})
			}
		})
	}
}

func workspaceTestViewFixture(t *testing.T, change, target string) (root, view, final string) {
	t.Helper()
	root = t.TempDir()
	files := map[string]string{
		"pkg.mk": `const Package = pkg.Package(
    name: "workspace",
    members: ["reader", "producer"],
)
`,
		"reader/pkg.mk":   "const Package = pkg.Package(name: \"reader\")\n",
		"producer/pkg.mk": "const Package = pkg.Package(name: \"producer\")\n",
	}
	rel := "producer/a/gen/" + target + "/gen.mk"
	before, final := "", "After"
	switch change {
	case "create", "replace":
		files["producer/a/a.mk"] = "import g\n\ngen g.Make()\n"
		files["producer/g/g.mk"] = `export Make(g: mut Gen) {
    g.Emit(quote {
        export const After: int = 42
    })
}
`
	case "remove":
		files["producer/a/a.mk"] = "export const WithoutGen: int = 42\n"
		final = ""
	case "C import":
		files["producer/pkg.mk"] = `const Package = pkg.Package(
    name: "producer",
    c_imports: [pkg.CImport(name: "api", headers: ["api.h"])],
)
`
		files["producer/api.h"] = "int Api(void);\n"
		rel, final = "producer/gen/"+target+"/c/api.mk", "Api"
	}
	if change == "replace" || change == "remove" {
		before = "Before"
		files[rel] = string(genViewBytes("export const Before: int = 11\n", target))
	}
	view = filepath.Join(root, filepath.FromSlash(rel))
	assert := `Assert(text == "")`
	if before != "" {
		assert = fmt.Sprintf("Assert(text.StartsWith(%q))", "export const "+before+":")
	}
	files["reader/t.mk"] = fmt.Sprintf(`import std.fs

test "see the view before the later compile" (sys: &System) {
    text := fs.ReadText(sys.arena, sys.io, %q) else { "" }
    %s
}
`, filepath.ToSlash(view), assert)
	writeFiles(t, root, files)
	return root, view, final
}
