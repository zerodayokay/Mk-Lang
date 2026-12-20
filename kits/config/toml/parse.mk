// Why: dotted keys, arrays of tables and implicit tables introduce names
// in different scopes. A later header can turn an implicit table into an
// explicit one, but must never overwrite a value or extend an inline table.
//
// What: Parse and the bounded document builder.
//
// How: map a parent index and decoded key to a node index. Link siblings
// in input order and track each table's origin. Only nested values recurse,
// with a hard depth ceiling as well as the caller's node and byte limits.

import std.derive

plain view struct Member {
    parent: int
    name: str
}

gen derive.Eq(Member)
gen derive.Hash(Member)

view struct Builder {
    limits: Limits
    nodes: List[Node]
    names: Map[Member, int]
}

/// Parse one UTF-8 TOML 1.0 document. Returns the root table, copying keys
/// and decoded strings into a. Failure returns no partial tree. The caller
/// can discard the arena on error. Work and storage are linear in the input
/// plus nodes with expected constant-time lookup during construction.
export Parse(a: &Arena, source: str, limits: Limits): Error!Value from a {
    try limits.Validate()
    if source.Len() > limits.bytes {
        fail Reject(Problem.TooLarge, Position.After(source.AsBytes()[..limits.bytes]))
    }
    var cur := Cursor(s: source, line: 1, ..zero)
    var tree := Builder(limits, nodes: List[Node].New(a), names: Map[Member, int].New(a))
    try tree.nodes.Push(Table("", cur.Pos(), Form.Header))
    var parent := 0
    try cur.Skip()
    for !cur.End() {
        if cur.Take(b'[') {
            parent = try cur.Header(a, mut tree)
        } else {
            try cur.Assignment(a, mut tree, parent)
        }
        cur.Space()
        try cur.Comment()
        if !cur.End() && !try cur.Newline() {
            fail Reject(Problem.Syntax, cur.Pos())
        }
        try cur.Skip()
    }
    Builder(nodes, ..) := tree
    return Value(nodes: nodes.Done()[..], id: 0)
}

/// Position immediately after a byte prefix. Useful for reporting a limit
/// at the first byte outside a read buffer, even inside a UTF-8 sequence.
export Position.After(prefix: []u8): Position {
    var line := 1
    var start := 0
    for i in 0..prefix.Len() {
        if prefix[i] == 10 {
            line += 1
            start = i + 1
        }
    }
    return Position(line, column: prefix.Len() - start + 1, offset: prefix.Len())
}

Table(key: str, pos: Position, form: Form): Node from key {
    return Node(key, key_pos: pos, pos, kind: Kind.Table, form, text: "", ..zero)
}

Builder.Find(&self, parent: int, key: str): ?int {
    member := Member(parent, name: key)
    if found := self.names.Get(&member) { return some(*found) }
    return none
}

Builder.Add(mut self, parent: int, entry: Node into self): Error!int {
    var node := entry
    node.depth = self.nodes.Items()[parent].depth + 1
    if node.depth > self.limits.depth { fail Reject(Problem.TooDeep, node.pos) }
    id := self.nodes.Len()
    if id > self.limits.nodes { fail Reject(Problem.TooMany, node.pos) }
    if self.nodes.Items()[parent].kind == Kind.Table {
        member := Member(parent, name: node.key)
        if self.names.Has(&member) { fail Reject(Problem.Duplicate, node.key_pos) }
        try self.names.Set(member, id)
    }
    try self.nodes.Push(node)
    nodes := self.nodes.ItemsMut()
    prev := nodes[parent].last
    if prev != 0 {
        nodes[prev].next = id
    } else {
        nodes[parent].first = id
    }
    nodes[parent].last = id
    nodes[parent].count += 1
    return id
}

// Descend through one non-final path component. A header can reach the
// most recent array member. Dotted assignments cannot reopen named tables.
Builder.Descend(
    mut self, parent: int, key: str into self, pos: Position, header: bool,
): Error!int {
    if id := self.Find(parent, key) {
        form := self.nodes.Items()[id].form
        if header && form == Form.Series { return self.nodes.Items()[id].last }
        if form == Form.Implicit || form == Form.Dotted || (header && form == Form.Header) {
            if !header && form == Form.Implicit { self.nodes.ItemsMut()[id].form = Form.Dotted }
            return id
        }
        fail Reject(Problem.Conflict, pos)
    }
    return try self.Add(parent, Table(key, pos, if header { Form.Implicit } else { Form.Dotted }))
}

Builder.Declare(
    mut self, parent: int, key: str into self, pos: Position, series: bool,
): Error!int {
    if series {
        var id := 0
        if found := self.Find(parent, key) {
            if self.nodes.Items()[found].form != Form.Series { fail Reject(Problem.Conflict, pos) }
            id = found
        } else {
            var array := Table(key, pos, Form.Series)
            array.kind = Kind.Array
            id = try self.Add(parent, array)
        }
        return try self.Add(id, Table("", pos, Form.Header))
    }
    if id := self.Find(parent, key) {
        if self.nodes.Items()[id].form != Form.Implicit { fail Reject(Problem.Duplicate, pos) }
        self.nodes.ItemsMut()[id].form = Form.Header
        self.nodes.ItemsMut()[id].pos = pos
        return id
    }
    return try self.Add(parent, Table(key, pos, Form.Header))
}

Cursor.Header(mut self, a: &Arena into tree, tree: mut Builder): Error!int {
    series := self.Take(b'[')
    var parent := 0
    for {
        self.Space()
        pos := self.Pos()
        key := try self.Key(a)
        self.Space()
        if self.Take(b'.') {
            parent = try tree.Descend(parent, key, pos, true)
            continue
        }
        try self.Expect(b']')
        if series { try self.Expect(b']') }
        return try tree.Declare(parent, key, pos, series)
    }
}

Cursor.Assignment(mut self, a: &Arena into tree, tree: mut Builder, table: int): Error!void {
    var parent := table
    for {
        self.Space()
        key_pos := self.Pos()
        key := try self.Key(a)
        self.Space()
        if self.Take(b'.') {
            parent = try tree.Descend(parent, key, key_pos, false)
            continue
        }
        try self.Expect(b'=')
        self.Space()
        try self.Value(a, mut tree, parent, key, key_pos)
        return
    }
}

Cursor.Value(
    mut self, a: &Arena into tree, tree: mut Builder, parent: int,
    key: str into tree, a, key_pos: Position,
): Error!void {
    pos := self.Pos()
    var node := Table(key, pos, Form.Plain)
    node.key_pos = key_pos
    if self.Take(b'[') {
        node.kind = Kind.Array
        id := try tree.Add(parent, node)
        try self.Skip()
        for !self.Take(b']') {
            try self.Value(a, mut tree, id, "", self.Pos())
            try self.Skip()
            if self.Take(b']') { break }
            try self.Expect(b',')
            try self.Skip()
        }
        return
    }
    if self.Take(b'{') {
        node.form = Form.Inline
        id := try tree.Add(parent, node)
        self.Space()
        if self.Take(b'}') { return }
        for {
            try self.Assignment(a, mut tree, id)
            self.Space()
            if self.Take(b'}') { return }
            try self.Expect(b',')
        }
    }
    if self.Head() == 34 || self.Head() == 39 {
        node.kind = Kind.String
        node.text = try self.Quoted(a, true)
    } else {
        node = try self.Scalar(a)
        node.key = key
        node.key_pos = key_pos
        node.pos = pos
    }
    _ = try tree.Add(parent, node)
}
