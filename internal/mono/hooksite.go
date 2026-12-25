// Why: a hook's report and an error trace name the line the code is on now,
// while the lowered body they come from may be older than the last edit that
// moved it.
//
// What: siteHook and placeSite.
//
// How: a cached body's spans follow its file (internal/iface anchor.go), its
// constants do not. lower leaves the Site of a hook call empty
// (internal/lower trace.go); placeSite makes it from the call's span when an
// instance is built, which every build does, as codegen makes a panic's.

package mono

import (
	"mk/internal/mir"
	"mk/internal/types"
)

// siteHook reports whether item is a std.rt hook whose first argument is the
// &Site of its call.
func (bl *builder) siteHook(item types.ItemID) bool {
	return traceHooks[bl.env.Items().Get(item).Key.String()]
}

// placeSite writes the position of the hook call t into its first argument.
// A span of no file leaves the Site empty.
func (bl *builder) placeSite(t *mir.Terminator) {
	b, ct := bl.b, bl.env.Consts()
	sp := b.Spans[t.Span]
	if !sp.File.IsValid() || t.Args.Len == 0 {
		return
	}
	arg := &b.Args[t.Args.Start].Operand
	if arg.Kind != mir.OpConst {
		return
	}
	ref := ct.Get(arg.Const)
	if len(ref.Relocs) != 1 || ref.Relocs[0].Kind != types.RelocData {
		return
	}
	path, at := bl.env.SitePos(sp)
	file := ct.Get(bl.strConst(path))
	site := types.ConstValue{Type: ct.Get(ref.Relocs[0].Data).Type, Align: 8, Bytes: make([]byte, 24),
		Relocs: append([]types.Reloc(nil), file.Relocs...)}
	copy(site.Bytes, file.Bytes)
	types.StoreUint(site.Bytes[16:], 4, uint64(at.Line))
	types.StoreUint(site.Bytes[20:], 4, uint64(at.Col))
	// ref's own bytes are the one pointer the relocation fills.
	to := types.ConstValue{Type: ref.Type, Align: ref.Align, Bytes: ref.Bytes,
		Relocs: []types.Reloc{{Offset: 0, Kind: types.RelocData, Data: ct.Intern(site)}}}
	arg.Const = ct.Intern(to)
}
