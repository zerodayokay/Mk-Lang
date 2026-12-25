// Why: One run should report every independent syntax error, not only the
// first.
//
// What: A recursive-descent parser for Lox (Crafting Interpreters, chapters 6
// to 10) that builds an arena AST.
//
// How: Errors are collected in panic mode, and the parser resynchronises at the
// next statement.

/// Where a syntax error was found, for its message.
export enum Where {
    AtToken
    AtEnd
    InToken
}

/// A syntax error: its line, the token it was found at and its message.
export struct SyntaxError {
    export line: int
    export at: Where
    export lexeme: str
    export message: str
}

/// The deepest nesting of expressions and blocks the parser accepts, so that recursion
/// stays far inside the stack.
const MaxDepth: int = 200

/// The most arguments or parameters a call takes.
export const MaxArgs: int = 255

/// The result of a parse: the tree, the top-level statements and the errors.
export struct Parsed {
    export ast: Ast
    export top: Span
    export errors: List[SyntaxError]
}

struct Parser {
    lexer: Lexer
    current: Token
    previous: Token
    ast: Ast
    scratch: List[int]
    errors: List[SyntaxError]
    panicking: bool
    depth: int
}

/// Parses `src`, whose first line is numbered `line`, into a tree in `a`.
/// Syntax errors are in the result; only memory can fail. O(n) in the source.
export Parse(a: &Arena, src: str into a, line: int): OutOfMemory!Parsed from a, src {
    var p := Parser(
        lexer: Lexer.New(src, line),
        current: Token(kind: .Eof, text: "", line),
        previous: Token(kind: .Eof, text: "", line),
        ast: Ast.New(a),
        scratch: List[int].New(a),
        errors: List[SyntaxError].New(a),
        panicking: false,
        depth: 0,
    )
    try p.Advance()
    mark := p.scratch.Len()
    for !p.Check(.Eof) {
        s := try p.Declaration()
        try p.scratch.Push(s)
    }
    top := try p.Collect(mark)
    Parser(lexer, current, previous, ast, scratch, errors, panicking, depth) := p
    _ = lexer
    _ = current
    _ = previous
    _ = scratch
    _ = panicking
    _ = depth
    return Parsed(ast, top, errors)
}

Parser.Check(&self, kind: Kind): bool {
    return self.current.kind == kind
}

Parser.Advance(mut self): OutOfMemory!void {
    self.previous = self.current
    for {
        self.current = self.lexer.Next()
        if self.current.kind != .Error { return }
        try self.ErrorAt(self.current, self.current.text)
    }
}

Parser.Match(mut self, kind: Kind): OutOfMemory!bool {
    if !self.Check(kind) { return false }
    try self.Advance()
    return true
}

Parser.Consume(mut self, kind: Kind, message: str into self): OutOfMemory!void {
    if self.Check(kind) {
        try self.Advance()
        return
    }
    try self.ErrorAt(self.current, message)
}

Parser.ErrorAt(mut self, t: Token into self, message: str into self): OutOfMemory!void {
    if self.panicking { return }
    self.panicking = true
    at := match t.kind {
        .Eof { Where.AtEnd }
        .Error { .InToken }
        _ { .AtToken }
    }
    try self.errors.Push(SyntaxError(line: t.line, at, lexeme: t.text, message))
}

/// Moves the run of `scratch` from `mark` into `refs` and returns it as a span.
Parser.Collect(mut self, mark: int): OutOfMemory!Span {
    start := self.ast.refs.Len()
    for i in mark..self.scratch.Len() {
        try self.ast.refs.Push(self.scratch[i])
    }
    for self.scratch.Len() > mark {
        _ = self.scratch.Pop()
    }
    return Span(start, len: self.ast.refs.Len() - start)
}

Parser.Expr(mut self, line: int, e: Expr into self): OutOfMemory!int {
    try self.ast.exprs.Push(ExprNode(line, expr: e))
    return self.ast.exprs.Len() - 1
}

Parser.Stmt(mut self, line: int, s: Stmt into self): OutOfMemory!int {
    try self.ast.stmts.Push(StmtNode(line, stmt: s))
    return self.ast.stmts.Len() - 1
}

Parser.Enter(mut self): OutOfMemory!bool {
    self.depth += 1
    if self.depth > MaxDepth {
        try self.ErrorAt(self.current, "Too much nesting.")
        return false
    }
    return true
}

Parser.Synchronize(mut self): OutOfMemory!void {
    self.panicking = false
    for !self.Check(.Eof) {
        if self.previous.kind == .Semicolon { return }
        if self.current.kind is .Fun | .Var | .For | .If | .While | .Print | .Return { return }
        try self.Advance()
    }
}

Parser.Declaration(mut self): OutOfMemory!int {
    var s := 0
    if try self.Match(.Fun) {
        s = try self.FunDeclaration()
    } else if try self.Match(.Var) {
        s = try self.VarDeclaration()
    } else {
        s = try self.Statement()
    }
    if self.panicking {
        try self.Synchronize()
    }
    return s
}

Parser.FunDeclaration(mut self): OutOfMemory!int {
    line := self.previous.line
    try self.Consume(.Identifier, "Expect function name.")
    name := self.previous.text
    try self.Consume(.LeftParen, "Expect '(' after function name.")
    start := self.ast.names.Len()
    if !self.Check(.RightParen) {
        for {
            if self.ast.names.Len() - start == MaxArgs {
                try self.ErrorAt(self.current, "Can't have more than 255 parameters.")
            }
            try self.Consume(.Identifier, "Expect parameter name.")
            try self.ast.names.Push(self.previous.text)
            if !try self.Match(.Comma) { break }
        }
    }
    params := Span(start, len: self.ast.names.Len() - start)
    try self.Consume(.RightParen, "Expect ')' after parameters.")
    try self.Consume(.LeftBrace, "Expect '{' before function body.")
    body := try self.BlockBody()
    try self.ast.funs.Push(FunDecl(name, line, params, body))
    return try self.Stmt(line, .Function(decl: self.ast.funs.Len() - 1))
}

Parser.VarDeclaration(mut self): OutOfMemory!int {
    line := self.previous.line
    try self.Consume(.Identifier, "Expect variable name.")
    name := self.previous.text
    var init: ?int = none
    if try self.Match(.Equal) {
        init = some(try self.Expression())
    }
    try self.Consume(.Semicolon, "Expect ';' after variable declaration.")
    return try self.Stmt(line, .Var(name, init))
}

Parser.Statement(mut self): OutOfMemory!int {
    line := self.current.line
    if try self.Match(.Print) {
        e := try self.Expression()
        try self.Consume(.Semicolon, "Expect ';' after value.")
        return try self.Stmt(line, .Print(expr: e))
    }
    if try self.Match(.If) { return try self.IfStatement(line) }
    if try self.Match(.While) {
        try self.Consume(.LeftParen, "Expect '(' after 'while'.")
        cond := try self.Expression()
        try self.Consume(.RightParen, "Expect ')' after condition.")
        body := try self.Statement()
        return try self.Stmt(line, .While(cond, body))
    }
    if try self.Match(.For) { return try self.ForStatement(line) }
    if try self.Match(.Return) {
        var value: ?int = none
        if !self.Check(.Semicolon) {
            value = some(try self.Expression())
        }
        try self.Consume(.Semicolon, "Expect ';' after return value.")
        return try self.Stmt(line, .Return(value))
    }
    if try self.Match(.LeftBrace) {
        body := try self.BlockBody()
        return try self.Stmt(line, .Block(body))
    }
    e := try self.Expression()
    try self.Consume(.Semicolon, "Expect ';' after expression.")
    return try self.Stmt(line, .Expression(expr: e))
}

Parser.IfStatement(mut self, line: int): OutOfMemory!int {
    try self.Consume(.LeftParen, "Expect '(' after 'if'.")
    cond := try self.Expression()
    try self.Consume(.RightParen, "Expect ')' after condition.")
    then := try self.Statement()
    var otherwise: ?int = none
    if try self.Match(.Else) {
        otherwise = some(try self.Statement())
    }
    return try self.Stmt(line, .If(cond, then, otherwise))
}

/// `for (init; cond; step) body` becomes `{ init; while (cond) { body; step; } }`.
Parser.ForStatement(mut self, line: int): OutOfMemory!int {
    try self.Consume(.LeftParen, "Expect '(' after 'for'.")
    var init: ?int = none
    if try self.Match(.Semicolon) {
        init = none
    } else if try self.Match(.Var) {
        init = some(try self.VarDeclaration())
    } else {
        e := try self.Expression()
        try self.Consume(.Semicolon, "Expect ';' after expression.")
        init = some(try self.Stmt(line, .Expression(expr: e)))
    }
    var cond := 0
    if self.Check(.Semicolon) {
        cond = try self.Expr(line, .True)
    } else {
        cond = try self.Expression()
    }
    try self.Consume(.Semicolon, "Expect ';' after loop condition.")
    var step: ?int = none
    if !self.Check(.RightParen) {
        e := try self.Expression()
        step = some(try self.Stmt(line, .Expression(expr: e)))
    }
    try self.Consume(.RightParen, "Expect ')' after for clauses.")
    var body := try self.Statement()
    if s := step {
        mark := self.scratch.Len()
        try self.scratch.Push(body)
        try self.scratch.Push(s)
        span := try self.Collect(mark)
        body = try self.Stmt(line, .Block(body: span))
    }
    loop := try self.Stmt(line, .While(cond, body))
    i := init else return loop
    mark := self.scratch.Len()
    try self.scratch.Push(i)
    try self.scratch.Push(loop)
    span := try self.Collect(mark)
    return try self.Stmt(line, .Block(body: span))
}

Parser.BlockBody(mut self): OutOfMemory!Span {
    mark := self.scratch.Len()
    if !try self.Enter() { return try self.Collect(mark) }
    for !self.Check(.RightBrace) && !self.Check(.Eof) {
        s := try self.Declaration()
        try self.scratch.Push(s)
    }
    try self.Consume(.RightBrace, "Expect '}' after block.")
    self.depth -= 1
    return try self.Collect(mark)
}

Parser.Expression(mut self): OutOfMemory!int {
    if !try self.Enter() { return try self.Expr(self.current.line, .Nil) }
    e := try self.Assignment()
    self.depth -= 1
    return e
}

Parser.Assignment(mut self): OutOfMemory!int {
    line := self.current.line
    target := try self.Or()
    if !try self.Match(.Equal) { return target }
    equals := self.previous
    value := try self.Assignment()
    match self.ast.exprs[target].expr {
        .Variable(name) {
            return try self.Expr(line, .Assign(name, value))
        }
        .Index(target: t, index) {
            return try self.Expr(line, .SetIndex(target: t, index, value))
        }
        _ {}
    }
    try self.ErrorAt(equals, "Invalid assignment target.")
    return target
}

Parser.Or(mut self): OutOfMemory!int {
    var left := try self.And()
    for self.Check(.Or) {
        line := self.current.line
        try self.Advance()
        right := try self.And()
        left = try self.Expr(line, .Logical(op: .Or, left, right))
    }
    return left
}

Parser.And(mut self): OutOfMemory!int {
    var left := try self.Binary(0)
    for self.Check(.And) {
        line := self.current.line
        try self.Advance()
        right := try self.Binary(0)
        left = try self.Expr(line, .Logical(op: .And, left, right))
    }
    return left
}

/// The precedence level of a binary operator: 0 equality, 1 comparison, 2 term, 3 factor;
/// -1 for a token that is no binary operator.
OpLevel(kind: Kind): int {
    return match kind {
        .EqualEqual | .BangEqual { 0 }
        .Greater | .GreaterEqual | .Less | .LessEqual { 1 }
        .Plus | .Minus { 2 }
        .Star | .Slash | .Percent { 3 }
        _ { -1 }
    }
}

/// The binary operators of `level` and above, all left-associative.
Parser.Binary(mut self, level: int): OutOfMemory!int {
    if level > 3 { return try self.Unary() }
    var left := try self.Binary(level + 1)
    for OpLevel(self.current.kind) == level {
        op := self.current.kind
        line := self.current.line
        try self.Advance()
        right := try self.Binary(level + 1)
        left = try self.Expr(line, .Binary(op, left, right))
    }
    return left
}

Parser.Unary(mut self): OutOfMemory!int {
    if !self.Check(.Bang) && !self.Check(.Minus) { return try self.Call() }
    op := self.current.kind
    line := self.current.line
    try self.Advance()
    if !try self.Enter() { return try self.Expr(line, .Nil) }
    right := try self.Unary()
    self.depth -= 1
    return try self.Expr(line, .Unary(op, right))
}

Parser.Call(mut self): OutOfMemory!int {
    var e := try self.Primary()
    for {
        line := self.current.line
        if try self.Match(.LeftParen) {
            args := try self.Arguments(.RightParen, "Expect ')' after arguments.")
            e = try self.Expr(line, .Call(callee: e, args))
        } else if try self.Match(.LeftBracket) {
            index := try self.Expression()
            try self.Consume(.RightBracket, "Expect ']' after index.")
            e = try self.Expr(line, .Index(target: e, index))
        } else {
            return e
        }
    }
}

Parser.Arguments(mut self, close: Kind, message: str into self): OutOfMemory!Span {
    mark := self.scratch.Len()
    if !self.Check(close) {
        for {
            if self.scratch.Len() - mark == MaxArgs {
                try self.ErrorAt(self.current, "Can't have more than 255 arguments.")
            }
            arg := try self.Expression()
            try self.scratch.Push(arg)
            if !try self.Match(.Comma) { break }
        }
    }
    try self.Consume(close, message)
    return try self.Collect(mark)
}

Parser.Primary(mut self): OutOfMemory!int {
    t := self.current
    line := t.line
    match t.kind {
        .False {
            try self.Advance()
            return try self.Expr(line, .False)
        }
        .True {
            try self.Advance()
            return try self.Expr(line, .True)
        }
        .Nil {
            try self.Advance()
            return try self.Expr(line, .Nil)
        }
        .Number {
            try self.Advance()
            // The lexer admits only digits with an optional fraction, which ParseFloat accepts.
            value := t.text.ParseFloat() else { 0.0 }
            return try self.Expr(line, .Number(value))
        }
        .String {
            try self.Advance()
            return try self.Expr(line, .Str(text: t.text[1..t.text.Len() - 1]))
        }
        .Identifier {
            try self.Advance()
            return try self.Expr(line, .Variable(name: t.text))
        }
        .LeftParen {
            try self.Advance()
            e := try self.Expression()
            try self.Consume(.RightParen, "Expect ')' after expression.")
            return e
        }
        .LeftBracket {
            try self.Advance()
            items := try self.Arguments(.RightBracket, "Expect ']' after list elements.")
            return try self.Expr(line, .Array(items))
        }
        _ {}
    }
    try self.ErrorAt(t, "Expect expression.")
    return try self.Expr(line, .Nil)
}
