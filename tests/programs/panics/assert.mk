// Source: a failed Assert: both sides in dev, the site alone in release (types.PanicAssert).
export Main(sys: &System) {
    Assert(sys.args.Len() == 2)
}
