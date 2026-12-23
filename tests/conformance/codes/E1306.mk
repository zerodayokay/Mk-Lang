// verdict: reject E1306
import std.gpu

shader compute(64, 1, 1) OversizedType( // <- E1306
    buf: gpu.Storage[0, 0, [1073741824]u32],
) {
    _ = buf[0][0]
}
