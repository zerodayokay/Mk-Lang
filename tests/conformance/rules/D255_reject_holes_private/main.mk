// verdict: reject E0204
// rule: D-255
// note: a hole's path is visible where the expression it spells is
import lib

Show(w: mut Writer): WriteError!void {
    c := lib.New()
    try lib.Show(mut *w, &c)
    try Print(mut *w, "{c.name} {lib.Limit}\n")
    try Print(w, "{lib.Low}\n")     // <- E0204
}
