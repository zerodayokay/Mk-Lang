[![Mk · Systems code agents can verify](website/src/public/banner.png)](https://zerodayokay.github.io/Mk-Lang/)

<p align="center">
  <a href="https://zerodayokay.github.io/Mk-Lang/"><b>Documentation</b></a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/installation">Install Mk</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/quick-start">Quick start</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/reference/">Language reference</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/reference/std/">Standard library</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/agent-workflow">Agent workflow</a>
</p>

**Mk is a systems programming language for people and AI agents.** It compiles to native code, checks ownership and borrowing, and needs no garbage collector. The same `mk` command builds your program, answers questions about it and replays a failing test.

## A race you can replay

Two tasks send a message each. A test expects the first task to win. It passes once. Is it right?

[Save the example as `race.mk`](https://zerodayokay.github.io/Mk-Lang/guide/replay#run-the-test-once) and ask Mk to explore other ways to schedule the tasks.

```sh
mk test --explore-schedules 16 --explore-depth 4 race.mk
```

The second run fails. Mk reports three scheduling choices. Give those choices to a teammate, a coding agent or your future self.

```sh
mk test --replay-schedule '0,0,1' race.mk
```

Same inputs, same simulated world, same failing assertion. [Fix the ordering assumption and rerun all six schedules.](https://zerodayokay.github.io/Mk-Lang/guide/replay)

## What can the compiler tell you?

| Question | Where to look |
| --- | --- |
| Which input does a returned reference borrow? | [Read the signature and follow the borrow](https://zerodayokay.github.io/Mk-Lang/guide/memory) |
| Did this edit introduce an allocation or a suspension? | [Require an effect check in a script](https://zerodayokay.github.io/Mk-Lang/guide/agent-workflow) |
| Where did this method come from? | [Inspect code generated at compile time](https://zerodayokay.github.io/Mk-Lang/guide/compile-time) |
| What did the checker reuse after an edit? | [Inspect the compiler cache](https://zerodayokay.github.io/Mk-Lang/guide/agent-workflow#trace-a-build-decision) |

## Getting started

<a id="install"></a>
<a id="building-from-source"></a>
<a id="platforms"></a>

[Install a release or build from source](https://zerodayokay.github.io/Mk-Lang/guide/installation) and [check supported platforms](https://zerodayokay.github.io/Mk-Lang/guide/installation#platforms). The release bundle includes the toolchain.

### Hello world

Save this as `hello.mk` and run `mk run hello.mk`.

```mk
export Main(sys: &System): WriteError!void {
    try sys.Print("hello, world\n")
}
```

## Documentation

The [Mk documentation site](https://zerodayokay.github.io/Mk-Lang/) brings together the guide, language rules, library APIs, examples and compiler commands. Each guide and reference page has a Markdown edition you can copy into an agent session.

- [Learn Mk](https://zerodayokay.github.io/Mk-Lang/guide/) or [read complete programs](https://zerodayokay.github.io/Mk-Lang/examples/programs).
- <a id="editor-support"></a>[Set up the language server and your editor](https://zerodayokay.github.io/Mk-Lang/tools/editors).
- [Give an agent the Markdown index](https://zerodayokay.github.io/Mk-Lang/llms.txt) or [start with the essentials](https://zerodayokay.github.io/Mk-Lang/guide/agents).

## Contributing

[Build and test the compiler](CONTRIBUTING.md) · [Report a security issue](SECURITY.md) · [MIT license](LICENSE)
