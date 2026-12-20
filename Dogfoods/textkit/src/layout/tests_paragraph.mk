// Why: per-line bidirectional reset must preserve the original levels.
// What: carriage return pairs, trailing whitespace and offset accounting.
// How: compare the ranges and levels, including the order of visual runs.

import std.text

test "layout keeps a CRLF pair and resets whitespace on the wrapped line" (sys: &System) {
    var rendered := Text.New(sys.arena)
    var w := rendered.Writer()
    try Paragraph(sys.arena, mut w, "\r\n", 17, text.Direction.Auto, 1)
    try Paragraph(sys.arena, mut w, "ا 12\n", 19, text.Direction.Auto, 1)
    expected := """
        paragraph 17..19 base=0
          line 17..19 columns=0 mandatory=true
            run 17..19 first=0 level=0 mirrors=0
        paragraph 19..25 base=1
          line 19..22 columns=2 mandatory=false
            run 19..22 first=1 level=1 mirrors=0
          line 22..25 columns=2 mandatory=true
            run 24..25 first=1 level=1 mirrors=0
            run 22..24 first=2 level=2 mirrors=0
        """
    Assert(rendered.Str() == expected)
}
