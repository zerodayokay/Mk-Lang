// verdict: reject E0203
// rule: D-255
// note: the field a hole's path names must exist
struct Row {
    name: str
}

Show(w: mut Writer, r: &Row): WriteError!void {
    try Print(w, "{r.nme}\n") // <- E0203
}
