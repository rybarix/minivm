const std = @import("std");
const t = std.testing;

const heap_mod = @import("./heap.zig");
const Heap = heap_mod.Heap;
const HeapError = heap_mod.HeapError;
const Ref = heap_mod.Ref;
const header_len = heap_mod.header_len;

/// A ref at a raw offset, to probe refs `alloc` would never return.
fn refAt(offset: u32) Ref {
    return Ref.toRef(offset);
}

test "heap blocks sit back to back with their headers" {
    var memory: [64]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try heap.alloc(.array, 3); // rounded up to a whole block
    const b = try heap.alloc(.values, 16);

    try t.expectEqual(header_len, a.offset()); // never 0: the header comes first
    try t.expectEqual(16, (try heap.header(a)).len); // 8 header + 3, rounded to 8
    try t.expectEqual(.array, (try heap.header(a)).kind);
    try t.expectEqual(a.offset() + 16, b.offset()); // the next block starts right after
    try t.expectEqual(24, (try heap.header(b)).len);
    try t.expectEqual(16, (try heap.payload(b)).len);
    try t.expectEqual(40, heap.top);
}

test "heap out of memory" {
    var memory: [32]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    _ = try heap.alloc(.values, 16); // 24 bytes, 8 left
    try t.expectError(HeapError.HeapExhausted, heap.alloc(.values, 1)); // needs 16
    try t.expectEqual(24, heap.top); // a failed alloc changes nothing
    _ = try heap.alloc(.values, 0); // a bare header still fits exactly
    try t.expectEqual(32, heap.top);

    // The largest request can't overflow the size computation.
    try t.expectError(HeapError.HeapExhausted, heap.alloc(.values, std.math.maxInt(u32)));
}

test "heap capacity fits u32 offsets" {
    // Only a 64-bit usize can describe more memory than u32 offsets reach.
    if (@sizeOf(usize) > 4) {
        // Never read: init only looks at the length.
        var one: [8]u8 align(heap_mod.alignment) = undefined;
        const huge = @as([*]align(heap_mod.alignment) u8, &one)[0 .. @as(usize, std.math.maxInt(u32)) + 100];
        try t.expectEqual(std.math.maxInt(u32) - 7, Heap.init(huge).capacity); // rounded down to 8
    }

    var odd: [21]u8 align(heap_mod.alignment) = undefined;
    try t.expectEqual(16, Heap.init(&odd).capacity);
}

test "heap rejects refs that don't point at a block" {
    var memory: [64]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    const a = try heap.alloc(.values, 8);

    try t.expectError(HeapError.IllegalRef, heap.header(refAt(0))); // before any header
    try t.expectError(HeapError.IllegalRef, heap.header(refAt(a.offset() + 1))); // misaligned
    try t.expectError(HeapError.IllegalRef, heap.header(refAt(heap.top + 8))); // past the used heap

    // A ref into the middle of a block reads that block's payload as a
    // header; a length running past the used heap is caught.
    std.mem.writeInt(u32, (try heap.payload(a))[0..4], 1000, .little);
    try t.expectError(HeapError.IllegalRef, heap.payload(refAt(a.offset() + 8)));
}

/// Writes a fake header (len, kind byte, color byte, reserved) at the
/// start of `ref`'s payload, so `ref + header_len` reads it as a header.
fn forgeHeader(heap: *Heap, ref: Ref, len: u32, kind: u8, color: u8, reserved: u16) !void {
    const bytes = try heap.payload(ref);
    std.mem.writeInt(u32, bytes[0..4], len, .little);
    bytes[4] = kind;
    bytes[5] = color;
    std.mem.writeInt(u16, bytes[6..8], reserved, .little);
}

test "heap rejects forged headers it can detect" {
    // A ref into the middle of a block reads guest-writable payload as a
    // header. Header bytes that no real header can have must be rejected,
    // never loaded as an enum or bool (UB in ReleaseFast).
    const TestCase = struct { name: []const u8, len: u32, kind: u8, color: u8, reserved: u16 = 0 };
    const cases = [_]TestCase{
        .{ .name = "unknown kind", .len = 16, .kind = 0xee, .color = 0 },
        .{ .name = "unknown color", .len = 16, .kind = 1, .color = 3 },
        .{ .name = "length not a multiple of 8", .len = 12, .kind = 1, .color = 0 },
        .{ .name = "reserved is not 0", .len = 16, .kind = 1, .color = 0, .reserved = 1 },
    };

    for (cases) |case| {
        var memory: [64]u8 align(heap_mod.alignment) = undefined;
        var heap = Heap.init(&memory);
        const a = try heap.alloc(.values, 24);

        try forgeHeader(&heap, a, case.len, case.kind, case.color, case.reserved);
        t.expectError(HeapError.IllegalRef, heap.payload(refAt(a.offset() + 8))) catch |e| {
            std.debug.print("case: {s}\n", .{case.name});
            return e;
        };
    }
}

test "heap payload is zeroed, padding included" {
    // Hosts reuse buffers: nothing from earlier use may show through.
    var memory: [64]u8 align(heap_mod.alignment) = @splat(0x41);
    var heap = Heap.init(&memory);

    const a = try heap.alloc(.array, 3); // 3 requested, 8 in the block
    for (try heap.payload(a)) |byte| try t.expectEqual(0, byte);
}

test "heap reads a final zero-length block" {
    // Its payload starts exactly at top.
    var memory: [32]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    _ = try heap.alloc(.values, 8);
    const last = try heap.alloc(.values, 0);
    try t.expectEqual(heap.top, last.offset());
    try t.expectEqual(header_len, (try heap.header(last)).len);
    try t.expectEqual(0, (try heap.payload(last)).len);
}

test "heap alloc reuses the first free block that fits and splits it" {
    var memory: [128]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try heap.alloc(.values, 40); // 48 bytes at 0
    _ = try heap.alloc(.values, 8); // 16 bytes at 48
    _ = try heap.alloc(.values, 56); // 64 bytes at 64: the heap is full
    @memset(try heap.payload(a), 0x41);
    (try heap.header(a)).kind = .free; // what sweep does to a dead block

    // Bumping can't help (top == capacity), so the free block is split.
    const b = try heap.alloc(.values, 8);
    try t.expectEqual(a.offset(), b.offset());
    try t.expectEqual(16, (try heap.header(b)).len);
    for (try heap.payload(b)) |byte| try t.expectEqual(0, byte); // no leftovers
    const rest = refAt(16 + header_len);
    try t.expectEqual(.free, (try heap.header(rest)).kind);
    try t.expectEqual(32, (try heap.header(rest)).len);

    // The rest fits a 32-byte block exactly; then nothing is left.
    const c = try heap.alloc(.values, 24);
    try t.expectEqual(rest.offset(), c.offset());
    try t.expectEqual(32, (try heap.header(c)).len);
    try t.expectError(HeapError.HeapExhausted, heap.alloc(.values, 0));
    try t.expectEqual(128, heap.top);
}

test "heap alloc skips free blocks that are too small" {
    var memory: [64]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try heap.alloc(.values, 8); // 16 bytes
    _ = try heap.alloc(.values, 40); // 48 bytes: full
    (try heap.header(a)).kind = .free;

    try t.expectError(HeapError.HeapExhausted, heap.alloc(.values, 16)); // needs 24
    try t.expectEqual(.free, (try heap.header(a)).kind); // untouched
    _ = try heap.alloc(.values, 8); // exactly 16 still fits
}
