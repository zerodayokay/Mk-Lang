// mapentry, Zig, idiomatic standard library.
// Why: getOrPut provides one slot for both the first visit and later ones.
// What: mapentry, Zig, AutoHashMap(u64, u64) and its fixed default hash.
// How: grow from empty in a page-backed arena per round, initialize the
// slot on a miss and sum the tokens in visit order with unsigned wraparound.
const std = @import("std");

fn mix(x: u64) u64 {
    var z = x;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn round(keys: usize, passes: usize, seed: u64) !u64 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var ids = std.AutoHashMap(u64, u64).init(arena.allocator());
    var sum: u64 = 0;
    var pos: u64 = 0;
    for (0..passes) |_| {
        var st = seed;
        for (0..keys) |_| {
            st +%= 0x9e3779b97f4a7c15;
            const k = mix(st);
            pos +%= 1;
            const slot = try ids.getOrPut(k);
            if (!slot.found_existing) slot.value_ptr.* = mix(k ^ pos);
            sum +%= pos *% slot.value_ptr.*;
        }
    }
    return sum +% ids.count();
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const keys = try std.fmt.parseInt(usize, args[1], 10);
    const passes = try std.fmt.parseInt(usize, args[2], 10);
    const rounds = try std.fmt.parseInt(u64, args[3], 10);
    const seed = try std.fmt.parseInt(u64, args[4], 10);
    var total: u64 = 0;
    var i: u64 = 0;
    while (i < rounds) : (i += 1) total +%= try round(keys, passes, seed +% i);
    var buf: [64]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &buf);
    try w.interface.print("{d}\n", .{total});
    try w.interface.flush();
}
