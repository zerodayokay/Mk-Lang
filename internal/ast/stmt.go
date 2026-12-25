// Why: statements and patterns share their structure (binding, matching and
// destructuring all take patterns), so their node types live together.
//
// What: the statement and pattern productions of doc/grammar.md: Block,
// Stmt, Bind, RecordPat, PatField, Assign, If, Cond, For, ForHead,
// ForSource, Match, Arm, Pattern, Alt, PatFields, Return, Fail, Defer,
// Scope, Unsafe, the labeled For, break and continue.
//
// How: plain node structs. IfStmt and MatchStmt are also Exprs in a value
// position; a negative integer literal pattern sets Neg; a record pattern's
// trailing ", .." sets Rest.

package ast

// Block is "{" { Stmt Term } "}", or a bare single-statement jump block when
// Bare is true (for `else [err] return|fail|break|continue`). A block may also
// stand alone as a statement.
type Block struct {
	Base
	Stmts []Stmt
	Bare  bool // true when synthesized for an unbraced else control-transfer statement
	// Try is true for "try" "{" … "}": every statement is an ExprStmt, an
	// AssignStmt or a DiscardStmt whose expression is an Implicit `try`.
	// The block opens no scope: it means its lines, each with a `try`.
	Try bool
}

// BindStmt is [ "var" ] Name ( ":=" Expr | ":" Type [ "=" Expr ] ).
type BindStmt struct {
	Base
	Var   bool
	Name  *Ident
	Type  Type // nil for x := e
	Value Expr // nil for x: T
}

// DestructureStmt is [ "var" ] RecordPat ":=" Expr. The parser reads the
// left side as a call, record literal or array literal and reinterprets it
// when ":=" follows
// (the grammar's cover grammar); Reinterpreted records that it did so.
type DestructureStmt struct {
	Base
	Var           bool
	Pat           *RecordPat
	Value         Expr
	Reinterpreted bool
}

// DiscardStmt is "_" "=" Expr.
type DiscardStmt struct {
	Base
	Value Expr
}

// AssignStmt is Expr AssignOp Expr; Op is TokAssign or a compound
// assignment.
type AssignStmt struct {
	Base
	Target Expr
	Op     TokenKind
	Value  Expr
}

// IfStmt is "if" Cond Block [ "else" ( If | Block ) ]. It is also an Expr,
// a primary that may stand in any Expr field; check decides whether a
// last-line IfStmt of a value arm is a value.
type IfStmt struct {
	Base
	// Cond is an Expr, a *BindCond, an *IsCond or a *CondList.
	Cond Node
	Then *Block
	// Else is nil, an *IfStmt or a *Block.
	Else Node
}

// BindCond is [ "var" ] ( Name | RecordPat ) ":=" Expr: binds the payload of
// an optional (if x := e, for x := e, if var x := e, for S(a, ..) := e). The
// Expr may be a UnaryExpr with Op TokMut (if x := mut e) when Name is set.
type BindCond struct {
	Base
	Var   bool
	Name  *Ident     // non-nil for single-name bindings
	Pat   *RecordPat // non-nil for destructuring bindings (Name is nil)
	Value Expr
}

// IsCond is Name "is" Type: if T is u8. The resolver rejects it when Name is
// not a type parameter.
type IsCond struct {
	Base
	Name *Ident
	Type Type
}

// CondList is Part "," Part { "," Part }, the condition of an if whose
// parts must all hold: they run left to right and stop at the first that
// fails, and a part sees the names the earlier ones bind.
type CondList struct {
	Base
	// Parts holds two or more of Expr (an IsExpr included) and *BindCond.
	Parts []Node
}

// ForStmt is [ Name ":" ] "for" [ ForHead ] Block.
type ForStmt struct {
	Base
	Label *Ident // nil when unlabeled
	// Head is nil (forever), an *InHead, or a Cond: an Expr (while), a
	// *BindCond (for x := e) or an *IsCond.
	Head Node
	Body *Block
}

// InHead is ( Name { "," Name } | [ Name "," ] RecordPat ) "in" ForSource.
// With fields(&a, &b), Key is the field name, Value is the 1st field value,
// and Values holds the 2nd+ field values (nil for two-binder loops).
// for x in e: Key x. for i, x in e: Key i, Value x. for (a, b) in e: Pat,
// Key nil. for i, (a, b) in e: Key i, Pat (a destructuring loop
// variable). Pat.Path is always nil.
type InHead struct {
	Base
	Key    *Ident     // the first name, nil when the loop variable is only Pat
	Value  *Ident     // the second name, nil when absent: for i, x in xs
	Values []*Ident   // 3rd+ loop names for lockstep fields(&a, &b)
	Pat    *RecordPat // the destructured element, nil when not destructured
	// Source is a *RangeSource, a *RefSource or a *FieldsSource.
	Source Node
}

// AllValues returns all value binders after Key in declaration order (nil when none).
func (h *InHead) AllValues() []*Ident {
	if h == nil || h.Value == nil {
		return nil
	}
	if len(h.Values) == 0 {
		return []*Ident{h.Value}
	}
	out := make([]*Ident, 1+len(h.Values))
	out[0] = h.Value
	copy(out[1:], h.Values)
	return out
}

// RangeSource is Expr ".." Expr.
type RangeSource struct {
	Base
	Lo Expr
	Hi Expr
}

// RefMode is how a for loop reads its source: by value, & or mut.
type RefMode uint8

const (
	// ByCopy is for x in xs.
	ByCopy RefMode = iota
	// ByRef is for x in &xs.
	ByRef
	// ByMutRef is for x in mut xs.
	ByMutRef
)

// RefSource is [ "mut" | "&" ] Expr.
type RefSource struct {
	Base
	Mode RefMode
	X    Expr
}

// FieldsSource is "fields" "(" Expr { "," Expr } ")".
// Single-argument loops keep Rest nil; lockstep loops populate Rest.
type FieldsSource struct {
	Base
	X    Expr
	Rest []Expr
}

// AllArgs returns all argument expressions of fields(...) in order.
func (s *FieldsSource) AllArgs() []Expr {
	if s == nil || s.X == nil {
		return nil
	}
	if len(s.Rest) == 0 {
		return []Expr{s.X}
	}
	out := make([]Expr, 1+len(s.Rest))
	out[0] = s.X
	copy(out[1:], s.Rest)
	return out
}

// MatchStmt is "match" Expr { "," Expr } "{" { Arm Term } "}". Like IfStmt, it
// is also an Expr, in any Expr field. Single-scrutinee parses populate X;
// multi-scrutinee parses populate Scrutinees.
type MatchStmt struct {
	Base
	X          Expr
	Scrutinees []Expr
	Arms       []*Arm
}

// AllScrutinees returns Scrutinees when non-empty, else a single-element slice
// containing X when X != nil, else nil.
func (m *MatchStmt) AllScrutinees() []Expr {
	if len(m.Scrutinees) > 0 {
		return m.Scrutinees
	}
	if m.X != nil {
		return []Expr{m.X}
	}
	return nil
}

// Arm is Pattern { "," Pattern } [ "if" Expr ] Block. Single-pattern arms
// populate Pat; multi-pattern arms populate Pats; Guard is nil when absent.
type Arm struct {
	Base
	Pat   Pattern
	Pats  []Pattern
	Guard Expr // nil when absent
	Body  *Block
}

// AllPats returns Pats when non-empty, else a single-element slice containing
// Pat when Pat != nil, else nil.
func (a *Arm) AllPats() []Pattern {
	if len(a.Pats) > 0 {
		return a.Pats
	}
	if a.Pat != nil {
		return []Pattern{a.Pat}
	}
	return nil
}

// ReturnStmt is "return" [ Expr ].
type ReturnStmt struct {
	Base
	Value Expr // nil when absent
}

// FailStmt is "fail" Expr.
type FailStmt struct {
	Base
	Value Expr
}

// BreakStmt is "break" [ Name ].
type BreakStmt struct {
	Base
	Label *Ident
}

// ContinueStmt is "continue" [ Name ].
type ContinueStmt struct {
	Base
	Label *Ident
}

// DeferStmt is ( "defer" | "onerr" ) ( Block | Expr ). Exactly one of Body and
// X is set.
type DeferStmt struct {
	Base
	Onerr bool
	Body  *Block
	X     Expr
}

// ScopeStmt is [ "try" ] "scope" Name ":=" Expr Block.
type ScopeStmt struct {
	Base
	Try   bool
	Name  *Ident
	Value Expr
	Body  *Block
}

// UnsafeStmt is "unsafe" String Block.
type UnsafeStmt struct {
	Base
	Reason *BasicLit
	Body   *Block
}

// ExprStmt is an expression used as a statement.
type ExprStmt struct {
	Base
	X Expr
}

// RecordPat is [ Path ] "(" PatField { "," PatField } [ "," ".." ] ")", or,
// with Elems, the array pattern "[" Name { "," Name } "]": field i then binds
// element i of a fixed array, by position, and has no Pat.
type RecordPat struct {
	Base
	Path   *Path // nil for (a, b) := e and [a, b] := e
	Fields []*PatField
	Rest   bool // true when ", .." ends the fields
	Elems  bool // true for [a, b] := e
}

// PatField is Name [ ":" Pattern ].
type PatField struct {
	Base
	Name *Ident
	Pat  Pattern // nil when absent: the field binds a local of its name
}

// AltPattern is Alt "|" Alt { "|" Alt }. A single Alt is returned as itself.
type AltPattern struct {
	Base
	Alts []Pattern
}

// VariantPattern is "." Name [ "(" PatFields [ ".." ] ")" ].
type VariantPattern struct {
	Base
	Name      *Ident
	HasFields bool
	Fields    []*PatField
	Rest      bool // true when ".." ends the field list
}

// PathPattern is Path [ "(" PatFields [ ".." ] ")" ]: a named struct, variant or error.
type PathPattern struct {
	Base
	Path      *Path
	HasFields bool
	Fields    []*PatField
	Rest      bool // true when ".." ends the field list
}

// LiteralPattern is Literal | "-" Int. A float literal parses and is E0308.
type LiteralPattern struct {
	Base
	Neg bool
	Lit *BasicLit
}

// WildcardPattern is "_".
type WildcardPattern struct {
	Base
}

// SomePattern is "some" "(" Pattern ")".
type SomePattern struct {
	Base
	Pat Pattern
}

// NonePattern is "none".
type NonePattern struct {
	Base
}

// OkPattern is "ok" "(" Pattern ")".
type OkPattern struct {
	Base
	Pat Pattern
}

// ErrPattern is "err" "(" Pattern ")".
type ErrPattern struct {
	Base
	Pat Pattern
}

// NamePattern is Name: a binding or a payload-free case; the resolver decides.
type NamePattern struct {
	Base
	Name *Ident
}
