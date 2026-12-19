// Why: global options, batch words and the two pane paths share a grammar.
// What: the generated parser's defaults and fm's error locations.
// How: call the same entry that accepts command lines and batch lines.

test "fm options preserve commands, paths, defaults and the end marker" (sys: &System) {
    a := sys.arena
    panes_input := ["-left", "ls"]
    panes := try ParseArgs(a, panes_input[..])
    Assert(panes.Command() == "" && panes.words.Len() == 2 && panes.words[0] == "-left")
    Assert(panes.width == 80 && panes.depth.IsNone() && panes.zone == "local")
    ls_input := ["--zone", "utc", "ls", "--times", "--depth=0", "--", "--name"]
    ls := try ParseArgs(a, ls_input[..])
    Assert(ls.Command() == "ls" && ls.times && ls.depth.Must() == 0 && ls.zone == "utc")
    Assert(ls.words.Len() == 1 && ls.words[0] == "--name")
    pager_args_input := ["view", "--width", "30", "foo", "--width=2147483647"]
    pager_args := try ParseArgs(a, pager_args_input[..])
    Assert(pager_args.width == 2147483647 && pager_args.words[0] == "foo")
    empty_input := ["--help=false", "--times=false"]
    empty := try ParseArgs(a, empty_input[..])
    Assert(!empty.help && !empty.times)
}

test "fm options quote the original option on input errors" (sys: &System) {
    for value in ["-1", "2147483648", "large", "9223372036854775808"] {
        args := ["view", "--width", value, "foo"]
        match ParseArgs(sys.arena, args[..]) {
            err(BadArg(index)) { Assert(index == 1) }
            _ { Panic("expected a bad width") }
        }
    }
    match ParseArgs(sys.arena, &["ls", "--skip"]) {
        err(MissingValue(index)) { Assert(index == 1) }
        _ { Panic("expected a missing name") }
    }
    match ParseArgs(sys.arena, &["--options", "--completions"]) {
        err(BadArg(index)) { Assert(index == 1) }
        _ { Panic("expected conflicting output choices") }
    }
}
