const std = @import("std");
const t = std.testing;

const heap_mod = @import("./heap.zig");
const array = @import("./array.zig");
const gc = @import("./gc.zig");
const Value = @import("./value.zig").Value;
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const Color = heap_mod.Color;
const Worklist = gc.Worklist;

fn arr(ref: Ref) Value {
    return .{ .array = ref };
}

fn colorOf(heap: *const Heap, ref: Ref) !Color {
    return (try heap.header(ref)).color;
}

/// Colors of an array object and of its storage block (it must have one).
fn expectArray(heap: *const Heap, ref: Ref, want: Color) !void {
    try t.expectEqual(want, try colorOf(heap, ref));
    try t.expectEqual(want, try colorOf(heap, (try array.storageOf(heap, ref)).?));
}

const ColorCounts = struct { white: u32 = 0, gray: u32 = 0, black: u32 = 0 };

/// Counts blocks by color, walking the heap from start to end.
fn countColors(heap: *const Heap) !ColorCounts {
    var c: ColorCounts = .{};
    var start: u32 = 0;
    while (start < heap.top) {
        const h = try heap.header(Ref.toRef(start + heap_mod.header_len));
        switch (h.color) {
            .white => c.white += 1,
            .gray => c.gray += 1,
            .black => c.black += 1,
            _ => return error.TestUnexpectedResult,
        }
        start += h.len;
    }
    return c;
}

test "mark blackens what the roots reach, nothing else" {
    var memory: [1024]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [64]Ref = undefined;
    var wl = Worklist.init(&items);

    const hello = try array.new(&heap, 0); // no storage block: a leaf
    const world = try array.new(&heap, 0);
    const garbage = try array.new(&heap, 1); // nothing points here
    const a = try array.new(&heap, 3);
    try array.push(&heap, a, arr(hello));
    try array.push(&heap, a, .{ .integer = 42 });
    try array.push(&heap, a, arr(a)); // self-reference: must not loop forever
    const cyc_a = try array.new(&heap, 1); // unreachable cycle
    const cyc_b = try array.new(&heap, 1);
    try array.push(&heap, cyc_a, arr(cyc_b));
    try array.push(&heap, cyc_b, arr(cyc_a));

    try t.expectEqual(ColorCounts{ .white = 10 }, try countColors(&heap)); // blocks start white

    const roots = [_]Value{ arr(a), arr(world), arr(world) }; // duplicate root
    try gc.mark(&heap, &roots, &wl);

    try t.expectEqual(.black, try colorOf(&heap, hello)); // via a
    try t.expectEqual(.black, try colorOf(&heap, world)); // root
    try expectArray(&heap, a, .black); // root, self-ref
    try expectArray(&heap, garbage, .white);
    try expectArray(&heap, cyc_a, .white); // dead cycle
    try expectArray(&heap, cyc_b, .white);
    try t.expectEqual(ColorCounts{ .white = 6, .black = 4 }, try countColors(&heap));
}

test "mark leaves storage abandoned by a grow white" {
    var memory: [512]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const child = try array.new(&heap, 0);
    const a = try array.new(&heap, 1);
    try array.push(&heap, a, arr(child));
    const old_storage = (try array.storageOf(&heap, a)).?;
    try array.push(&heap, a, .{ .integer = 1 }); // full: storage is replaced

    try gc.mark(&heap, &.{arr(a)}, &wl);

    try expectArray(&heap, a, .black);
    try t.expectEqual(.black, try colorOf(&heap, child)); // copied to the new storage
    try t.expectEqual(.white, try colorOf(&heap, old_storage));
}

test "mark leaves a popped value white" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const child = try array.new(&heap, 0);
    const a = try array.new(&heap, 1);
    try array.push(&heap, a, arr(child));
    _ = try array.pop(&heap, a);

    try gc.mark(&heap, &.{arr(a)}, &wl);

    try expectArray(&heap, a, .black);
    try t.expectEqual(.white, try colorOf(&heap, child));
}

test "mark is correct with any worklist size, even 0" {
    // A root holding 20 arrays, each holding one more: up to 20 blocks are
    // gray at once, so small worklists overflow and fall back to heap walks.
    for ([_]usize{ 0, 1, 2, 5, 64 }) |size| {
        var memory: [4096]u8 align(heap_mod.alignment) = undefined;
        var heap = Heap.init(&memory);
        var items: [64]Ref = undefined;
        var wl = Worklist.init(items[0..size]);

        const root = try array.new(&heap, 20);
        for (0..20) |_| {
            const child = try array.new(&heap, 1);
            try array.push(&heap, child, arr(try array.new(&heap, 0)));
            try array.push(&heap, root, arr(child));
        }
        _ = try array.new(&heap, 1); // garbage: object + storage

        gc.mark(&heap, &.{arr(root)}, &wl) catch |e| {
            std.debug.print("worklist size: {d}\n", .{size});
            return e;
        };
        // root (2 blocks) + 20 children (2 each) + 20 grandchildren (1 each).
        t.expectEqual(ColorCounts{ .white = 2, .black = 62 }, try countColors(&heap)) catch |e| {
            std.debug.print("worklist size: {d}\n", .{size});
            return e;
        };
    }
}

test "mark traps on refs and slots no real object can have" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const a = try array.new(&heap, 1);
    try array.push(&heap, a, .{ .integer = 1 });

    // A root that isn't a block's payload offset.
    try t.expectError(gc.MarkError.IllegalRef, gc.mark(&heap, &.{arr(Ref.toRef(12))}, &wl));

    // A slot whose tag byte no Value encodes to.
    const storage = (try array.storageOf(&heap, a)).?;
    (try heap.payload(storage))[0] = 99;
    try t.expectError(gc.MarkError.IllegalRef, gc.mark(&heap, &.{arr(a)}, &wl));
}
