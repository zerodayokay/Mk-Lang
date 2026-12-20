# Technical debt

Medium and Low findings go here instead of blocking a merge. [Review findings, scope and technical debt](CONTRIBUTING.md#review-findings-scope-and-technical-debt) in CONTRIBUTING says why. Each item says what is wrong, where to see it and when it was found.

Debt is paid in batches of its own, grouped by area, between milestones. Delete an item in the commit that fixes it. An item that turns out to be Critical or High leaves this list and becomes a task.

## Medium

- **kvd demo transcript (2026-12-19).** `Dogfoods/kvd/cases/demo-many.err` assumes no client exceeds the 250 ms slow-request threshold in `src/server/state.mk`. A legitimate warning from `src/server/conn.mk` changes stderr and every cross-mode comparison. Give the demo fixture a deterministic logging policy while preserving slow-request warnings in the server.
- **Value module tests (2026-12-19).** The exhaustive `std.ascii` byte and pair checks run through `mk test` but have no routine Go runner. Check the other new value modules and count executed Mk blocks when adding the runner (#120).
- **C objects (saved temporaries).** With `-save-temps` and source-based coverage (`-fprofile-instr-generate -fcoverage-mapping`), the private unit work path is recorded in the coverage mapping. As a result:
  - objects and link keys differ between two builds of the same package;
  - static-function profile names carry the absolute source path (`__profc_V_\...\x.c_sfn`).

  `-fprofile-generate` is unaffected. Found 2026-12-03.
- **C objects (saved temporaries).** Concurrent builds that publish cwd-mode intermediates race. A rename onto a file another build just replaced fails with "Access is denied", reported as "did not compile". Two builds can also leave a mixed set (`x.i` from one, `x.s` from the other). Found 2026-12-03.
- **C objects (pre-existing).**
  - Objects built with `-gsplit-dwarf`, `-grecord-command-line` or `--coverage` differ between builds, because the work directory leaks into them.
  - The executable's `DW_AT_dwo_name` points into the deleted work directory.

  Found 2026-12-03.
- **Docs.** `doc/reference.md` says that with `-save-temps=obj` the files stay beside the object in the build directory. They are written into the build's temporary work directory and deleted with it. Found 2026-12-03.
- **Diagnostics.** With a `requires` contract or a fn-type result, E0604's suggestion offers the implied `*x into p` with no fix, where the base offered `x: &T into p`. Found 2026-12-03.
- **LSP.** In a file that starts with a UTF-8 byte-order mark, published diagnostics and quick-fix edits are shifted. Unmerged work: branch `slice/3d-bom`, not verified. Found 2026-12-03.
- **LSP.** The vendored-or-live decision for a path dependency can disagree with the compiler's resolution: open checked roots, membership edits, `vendor/index.txt`. Planned redo: the editor reads the compiler's resolution instead of deriving its own. Earlier work is on `slice/3c-vendor` and `slice/3c-vendor2`. Found 2026-12-02.
- **mk test.** The plain `mk test --std` runner does not judge the `[exit N: text]` suffix of blocks that expect an exit. The Go harnesses re-check raw status and output instead. Unmerged work: `open/3d-redstd-RS3`. Found 2026-12-03.
- **std.window tests.** The clipboard retry rows and `TestWindow_ClipboardContention` hold the clipboard with `OpenClipboard(NULL)`. They fail when another process opens the clipboard the same way. This affects tests only. Found 2026-12-03.
- **std.gpu tests.** The MXCSR row no longer fails when GPU teardown leaves the window live. Other `std.gpu` and `std.window` rows still catch it. Found 2026-12-03.
- **Checker (const generics).** A failed const passed as an explicit const generic argument, as in `Make[N]()` where `N` reads a failed const, adds `E0711 cannot infer` next to the const's own diagnostic. When the const failed in the borrow pass, the E0711 replaces the E0501, so the real error is never shown. `explicitArgs` (`internal/check/expr_call.go`) reads const slots without `typeConstArg` and marks neither `badExplicit` nor `poisoned`. Found 2026-12-03.
- **Checker (declaration-level type poison).** When a declaration type carries a poisoned const argument, `checkModule` (`internal/driver/stages.go`) gates lowering and borrow checking module-wide (`!cm.TypePoisonAt.IsValid()`), dropping independent borrow diagnostics in other bodies of the same module. Found 2026-12-03.
- **Workspace parallel check (`--all-targets`).** `workspaceBuildIO` (`internal/driver/workspace_inputs.go`) records early C view writes for `cfg.Target` and `cTargets` (`x86_64-windows`, `x86_64-linux`), omitting other targets selected via `pkg.Select` under `mk check --all-targets`. Found 2026-12-03.
- **Evaluator (segment read independence).** `Machine.fnValue` (`internal/eval/constval.go`) caches closed generic `FnRef` values in `Machine`-wide `m.fns` and returns early on hits without replaying `CheckSharedBeforeFail` reads into the nested segment's read set. Found 2026-12-03.
- **Borrow checker (inferred summary raw seed).** `rawSeed` (`internal/borrow/transfer.go`) gates on `holdsRaw`, so a module-private no-clause constructor returning a `mut view` storing a raw address in a `uint` field via `raw.Addr(raw.Of(&GM))` without a `*T` field bypasses `rawSeed`. Found 2026-12-03.

## Low

- **Type mismatch diagnostics (2026-12-19).** Passing a `geometry.Vec3` to `geometry.raster.Mat4.Direction` correctly raises E0301 but prints `expected Vec3, found Vec3`. Qualify the module names when the short type names collide. Reproduce with `TestGeometryKitClient/mixed` in `std/kit_geometry_test.go`.
- The effect checker reports `E0610` for `noalloc` on telemetry updates through `std.atomic.Spin.Lock`. The first unresolved body is `Atomic.Cas` in `std/core/core_spin.mk`. A contended lock can also reach the platform yield hook. Prove both paths, including custom freestanding hooks, before promising a static effect. The telemetry budget tests measure requests to the supplied allocator.
- **Pack style (2026-12-19).** The canonical pass still finds mechanical changes in 18 existing files under `Dogfoods/pack/src`. Apply those separately and compare the application transcripts (#123).
- **Procman canonical forms (2026-12-19).** The canonical pass reports prior forms in ten files including the process report and status client. Keep these mechanical rewrites separate from configuration and platform reporting. Check identical outputs after a second pass (#123).
- **Orderbook style (2026-12-19).** The canonical fixer still proposes changes in 18 orderbook files, including unrelated parser paths. Apply them after the price and selection changes and compare all orderbook cases (#113).
- **MIR widening test (2026-12-19).** Explain the error-set and payload invariant directly in the comment in `internal/mir/regress_test.go` (#123).
- **Chat canonical forms (2026-12-19).** The formatter and canonical pass find older forms in chat, including an unnecessary jump in `Room.Leave`. Apply the mechanical edits together after the membership and queue changes (#123).
- **C objects.** `cobjSaveTemps` treats the operand of an unlisted separate-argument option as a driver option: `-Xlinker --save-temps` takes the saved-temps path. The object is unchanged. Found 2026-12-03.
- **Types.** A fn type's display string omits its flow clauses, so E0707 and E0312 can print identical signatures for different callbacks. Unmerged work: `slice/3d-tkey`, with open review findings. Found 2026-12-03.
- **Backends.** Small backend debts, found 2026-12-02:
  - backend test ordering;
  - one shared relocation classifier for the LLVM and native backends;
  - the runtime ABI check.
- **Dogfood.** In the cron run-interrupt case, the order of stderr lines races. Found 2026-12-03.
- **Conformance.** The `memory/X18` row's rewrite note does not hold for the copy form. The E0604 suggestion rule is pinned only for the plain `&T` and `&self` shapes. Found 2026-12-03.
- **Checker (const generics).** The method form `h.Get[N]()` reports E0711 even when `N` is a valid foldable const. Found 2026-12-03.
- **Diagnostics.** A const that divides by zero, used in a declaration type or a fn literal, reports E0901 twice, at the use and at the initializer. Found 2026-12-03.
- **Runtime panic tests and docs.** The nested-panic test harness matches only substring presence in the exit tag and lacks a test with a real panicking `MkPanicHook`; `doc/reference.md` mentions a backtrace that nested panic paths omit; one comment line exceeds 100 chars and the hello binary size grew by 512 bytes. Found 2026-12-03.
- **LSP (non-Windows std manifest memo).** `stdManifests` (`internal/lsp/stdroot.go`) keys non-Windows `pkg.mk` memos only on path and `ModTime` without a racy-window or transient read-error guard; `doc/compiler.md` Windows summary omits explicit mention of `stdroot.go` manifest rereading. Found 2026-12-03.
- **Workspace selection and fuzzing.** `SelectWorkspaceMembers` (`internal/driver/workspace_selection.go`) does not forward `Config.StdDir` into discovery configs; `mk test --fuzz` across workspace members (`cmd/mk/main.go`) is not serialized like `--cover-out`. Found 2026-12-03.
- **Compiler diagnostics and docs (`SharedBeforeFail`).** `doc/compiler.md` stage-8 summary table omits `E0411` (documented in prose below); `internal/driver/bound_sharedfail_test.go` header omits `TestBoundSharedBeforeFail_ImportedImpl`. Found 2026-12-03.
- **Soundness mutant table notes.** `tests/soundness/mutants.txt` cites "function boundaries" instead of `R9`/`R11` for `M-D756-result-inferred`, and `M-D756-mutview` could gain an exported `MakeV(): V` twin to hit `resultGlobal` directly. Found 2026-12-03.
- **Checker (dead-branch alias const).** A dead branch referencing an alias over a same-module function const (`if false { var b: Wrap[B[C]] = ... }`) now consistently reports `E0908` (matching `[C]int`); worth pinning explicitly in a check test. Found 2026-12-03.
- **Parallel-gate test flakes (`std` / `stdtest`).** Under heavy parallel `-short ./...` load on Windows, `std.term` release PTY (`std/term/tests_pty.mk:948,961`), `TestGpu_DeviceAdapters/d3d12` (`std/gpu/tests_device_checks.mk:293`), and `TestHttp_FetchFindings/dev/G-H2_a_sixth_interim_reply` occasionally flake (each passes reliably when run alone). Found 2026-12-03.
