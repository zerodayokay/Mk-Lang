// verdict: reject E0204
// rule: D-255
// note: a hole's path follows the visibility of its fields, though the value formats
import lib

Show(w: mut Writer): WriteError!void {
    c := lib.New()
    try Print(w, "{c.name} {c.port}\n") // <- E0204
}
