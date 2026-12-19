// Why: the records a handler and a client see are plain data, shared by
// every part of std.http.
//
// What: Header, Request, Reply and Route, repeated header values and
// Request's lookups Header, Param and ParamInt.
//
// How: every str and slice in a Request or Reply is a view of the arena it
// was read into, so the records own nothing.

import std.ascii

/// The HTTP version a request came over or a reply was read over. Open:
/// later versions are added.
export open enum HttpVersion {
    Http10
    Http11
    Http2
    Http3
}

/// One header field: its name and value, as they were read or as they are
/// to be written.
export struct Header {
    /// The field name, such as "Content-Type".
    export name: str
    /// The field value.
    export value: str
}

/// A request as the server read it: the method, the target split into path
/// and query, the header fields in the order received, the path parameters
/// Dispatch matched, and the body. path and query are the bytes received,
/// never decoded or cleaned. Its strings and slices are valid for the
/// duration of the handler.
export struct Request {
    /// The method, such as "GET".
    export method: str
    /// The target's path, as received.
    export path: str
    /// The target's query, as received.
    export query: str
    /// The header fields in the order received.
    export headers: []Header
    /// The path parameters Dispatch matched: each pattern name with the text it
    /// matched.
    export params: []Header
    /// The body.
    export body: []u8
}

/// A whole reply, as Fetch and Client.Fetch return it: the status code, the
/// header fields in the order received, and the body. Every string and
/// slice is a view of the arena it was read into.
export struct Reply {
    /// The status code, such as 200.
    export status: int
    /// The header fields in the order received.
    export headers: []Header
    /// The body.
    export body: []u8
}

/// One row of a Dispatch table: a method, a path pattern, and the handler
/// that answers it. A pattern is literal segments, `{name}` segments that
/// match one segment, and a last `{name...}` segment that matches the rest
/// of the path. The handler gets the context C that Dispatch is given.
/// Declare the table as a `const []Route[C]`, so every task can read it.
export struct Route[C] {
    /// The method the row answers, such as "GET".
    export method: str
    /// The path pattern: literal segments, `{name}` segments and a last
    /// `{name...}` segment.
    export pattern: str
    /// The function that answers a request that matches, given the context
    /// Dispatch is given.
    export handler: fn(c: &C, a: &Arena, io: Io, req: &Request, res: mut Response): Error!void
}

/// The value of the first header field named name, or none when there is
/// none. Names compare without regard to ASCII case. O(fields times name
/// length); allocates nothing.
export Request.Header(&self, name: str): ?str from self {
    return Lookup(self.headers, name)
}

/// The value of the path parameter name, which Dispatch filled from the
/// route's pattern, or none when the route has no such parameter. Names
/// compare exactly. O(parameters); allocates nothing.
export Request.Param(&self, name: str): ?str from self {
    for p in self.params {
        if p.name == name {
            return some(p.value)
        }
    }
    return none
}

/// The path parameter name read as a decimal i64, or none when it is
/// absent or not a number. O(parameters plus the value's length); allocates
/// nothing.
export Request.ParamInt(&self, name: str): ?i64 {
    p := self.Param(name) else return none
    v := p.ParseInt() else return none
    return some(v)
}

/// An ordered view of the values of one header name. Construct with Values.
/// The source headers and search name must outlive the iterator.
export view struct HeaderValues {
    headers: []Header
    name: str
    pos: int
}

/// Visit every field named name in headers, ignoring ASCII case. Accepts
/// request, reply or exchange headers. Leaves individual lines intact,
/// including empty values. O(1) to construct. No copying or allocation.
export nosuspend noalloc Values(headers: []Header, name: str): HeaderValues from headers, name {
    return HeaderValues(headers, name, pos: 0)
}

/// The next matching value, or none once exhausted. Returned strings
/// borrow the original storage and survive further calls to Next. A full
/// traversal examines each field once and allocates nothing. Each name
/// comparison costs at most the length of the search name.
export nosuspend noalloc HeaderValues.Next(mut self): ?str from self.headers {
    for self.pos < self.headers.Len() {
        h := self.headers[self.pos]
        self.pos += 1
        if EqFold(h.name, self.name) { return some(h.value) }
    }
    return none
}

// Lookup is the first value whose name equals name ignoring ASCII case.
Lookup(hs: []Header, name: str): ?str from hs {
    for h in hs {
        if EqFold(h.name, name) {
            return some(h.value)
        }
    }
    return none
}

// EqFold compares a and b with ASCII letters folded to lower case.
EqFold(a: str, b: str): bool {
    return ascii.EqualFold(a.AsBytes(), b.AsBytes())
}
