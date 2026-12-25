// Why: `sys.Print("{line}", (line: r.line))` hands its record to a function,
// so the names of the fields are in the call's type and in its text. They can
// differ between two spellings of one program there too.
//
// What: forward, the step of formatRecords for such a call.
//
// How: a function of Print's shape can do nothing with the record but pass it
// on with the text (E0705), unless the record's type has a second bound over
// its fields, so all it can tell is what each hole prints. Each hole is
// written with the value it names in place of the name, followed as the format
// follows it: a field of the record, then fields of structs, through shared
// references. A path that cannot be followed leaves the call as it is.

package driver

import (
	"fmt"
	"strconv"
	"strings"

	"mk/internal/fmtspec"
	"mk/internal/mir"
	"mk/internal/types"
)

// forward writes the call that ends block b, whose last argument is the record
// def makes of ops, with the values of its holes. It returns these.
func (n *bodyLines) forward(b int, def *mir.Statement, ops []mir.Operand) ([]string, bool) {
	t := &n.b.Blocks[b].Term
	if t.Kind != mir.TermCall && t.Kind != mir.TermTailCall || t.Callee.Kind != mir.CallDirect || t.Args.Len < 2 || n.p.Items == nil {
		return nil, false
	}
	g, ok := recordParam(n.p.Items, n.p.Types, t.Callee.Fn.Item, func(id types.ItemID) bool {
		return n.p.Items.Get(id).Key.String() == "std.core.Format"
	})
	if !ok {
		return nil, false
	}
	overFields := 0
	for _, bd := range g.Bounds {
		if bd.Kind == types.BoundFields {
			overFields++
		}
	}
	args := n.b.Args[t.Args.Start:t.Args.End()]
	f, rec := args[len(args)-2].Operand, args[len(args)-1].Operand
	if overFields != 1 || f.Kind != mir.OpConst || rec.Kind != mir.OpCopy && rec.Kind != mir.OpMove || rec.Place.Local != def.Place.Local || rec.Place.Proj.Len != 0 {
		return nil, false
	}
	quoted := n.p.Types.ConstString(f.Const)
	text, err := strconv.Unquote(quoted)
	if err != nil {
		return nil, false
	}
	holes, pieces, problem := fmtspec.Scan([]byte(text))
	if problem != "" {
		return nil, false
	}
	var out strings.Builder
	var vals []string
	seen := map[string]bool{}
	for _, pc := range pieces {
		out.WriteString(strconv.Quote(string(pc.Lit)))
		if pc.Hole < 0 {
			continue
		}
		v, ok := n.holeValue(holes[pc.Hole].Path, n.p.Types.Get(def.Rvalue.Type).Fields, ops)
		if !ok {
			return nil, false
		}
		if !seen[v] {
			seen[v], vals = true, append(vals, v)
		}
		fmt.Fprintf(&out, "{%s %+v}", v, holes[pc.Hole].Spec)
	}
	k := len(n.b.Blocks[b].Stmts)
	line := n.blocks[b][k]
	// The type arguments stand before the arguments, and the text among them.
	line = strings.Replace(line, n.p.Types.TypeString(def.Rvalue.Type, nil), "record", 1)
	at := strings.LastIndex(line, "const str "+quoted+", ")
	if at < 0 {
		return nil, false
	}
	n.blocks[b][k] = line[:at] + "text " + out.String() + line[at+len("const str "+quoted):]
	return vals, true
}

// holeValue is the value a hole's path names in a record of fields made of ops.
func (n *bodyLines) holeValue(path []string, fields []types.RecordField, ops []mir.Operand) (string, bool) {
	in := n.p.Types.Interner()
	whole := strings.Join(path, ".")
	for i, f := range fields {
		switch in.Str(f.Name) {
		case whole:
			return n.p.OperandString(n.b, ops[i]), true
		case path[0]:
			if ops[i].Kind != mir.OpCopy {
				return "", false
			}
			at, t := n.p.PlaceString(n.b, ops[i].Place), f.Type
			for _, name := range path[1:] {
				if ty := n.p.Types.Get(t); ty.Kind == types.KRef {
					at, t = "(*"+at+")", ty.Elem
				}
				k := -1
				if ty := n.p.Types.Get(t); ty.Kind == types.KNamed {
					if sd, ok := n.p.Items.Get(ty.Item).Decl.(*types.StructDecl); ok {
						for j := range sd.Fields {
							if in.Str(sd.Fields[j].Name) == name {
								k, t = j, sd.Fields[j].Type
							}
						}
					}
				}
				if k < 0 {
					return "", false
				}
				at += "." + strconv.Itoa(k)
			}
			return "copy " + at, true
		}
	}
	return "", false
}
