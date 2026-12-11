// verdict: reject E0611
// needs: types
// note: copying the index does not extend its validity

struct Cursor {
    pos: int
}

Position(c: &Cursor): int valid_until c.Advance {
    return c.pos
}

Next(c: mut Cursor) invalidates c.Advance {
    c.pos += 1
}

Read(c: mut Cursor): int {
    saved := Position(&*c)
    Next(c)
    return saved // <- E0611
}
