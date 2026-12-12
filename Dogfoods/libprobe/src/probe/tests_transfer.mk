// Why: a plug-in can exchange a binary record through an unaligned window.
// What: offset and tail coverage for a one-page shared region.
// How: the probe owns the page throughout. Check every destination byte and
// the untouched edges for all eight alignments of both endpoints.

import std.vm

test "plug-in records survive shared page transfer across every alignment" {
    unsafe "the test owns one page, uses only bounded views and releases it after all copies" {
        region := try vm.SharedRegion.New(vm.PageSize())
        defer region.Release()
        page := region.View()
        var source: [96]u8 = [0; 96]
        for i in 0..source.Len() {
            source[i] = Trunc[u8](i * 13 + 7)
        }
        for offset in 0..8 {
            for start in 0..8 {
                for n in [0, 1, 7, 8, 9, 15, 16, 17, 63, 79] {
                    var dst: [96]u8 = [197; 96]
                    at := page.Len() - offset - n
                    window := page.Slice(at, n)
                    window.CopyOut(0, source[start..start + n])
                    pos := 8 - start
                    page.CopyIn(at, mut dst[pos..pos + n])
                    Assert(dst[pos - 1] == 197 && dst[pos + n] == 197)
                    for k in 0..n {
                        Assert(dst[pos + k] == source[start + k])
                    }
                }
            }
        }
    }
}
