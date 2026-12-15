// verdict: reject E1101
// note: CodeRegion and SharedRegion.FromHandle remain unsafe-only doors in std.vm (E1101 outside unsafe)
import std.vm

MakeCode(): vm.Error!vm.CodeRegion {
    return try vm.CodeRegion.New(4096) // <- E1101
}
