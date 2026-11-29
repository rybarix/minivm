const std = @import("std");
const t = std.testing;

const heap_mod = @import("./heap.zig");
const array = @import("./array.zig");
const Value = @import("./value.zig").Value;
const Heap = heap_mod.Heap;
const ArrayError = array.ArrayError;

fn int(i: i64) Value {
    return .{ .integer = i };
}

test "array push, get, set and pop" {
    var memory: [512]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try array.new(&heap, 0);
    try t.expectEqual(0, try array.len(&heap, a));

    // Mixed types, including a nested array.
    const inner = try array.new(&heap, 0);
    try array.push(&heap, a, int(10));
    try array.push(&heap, a, .{ .float = 2.5 });
    try array.push(&heap, a, .{ .boolean = true });
    try array.push(&heap, a, .{ .array = inner });
    try t.expectEqual(4, try array.len(&heap, a));

    try t.expectEqual(10, (try array.get(&heap, a, 0)).integer);
    try t.expectEqual(2.5, (try array.get(&heap, a, 1)).float);
    try t.expectEqual(inner, (try array.get(&heap, a, 3)).array);

    try array.set(&heap, a, 0, Value.nilValue());
    try t.expect((try array.get(&heap, a, 0)) == .nil);

    try t.expectEqual(inner, (try array.pop(&heap, a)).array);
    try t.expectEqual(true, (try array.pop(&heap, a)).boolean);
    try t.expectEqual(2, try array.len(&heap, a));
}

test "array grows and keeps its elements and identity" {
    var memory: [2048]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try array.new(&heap, 0);
    for (0..20) |i| try array.push(&heap, a, int(@intCast(i))); // grows 0 -> 4 -> 8 -> 16 -> 32
    try t.expectEqual(20, try array.len(&heap, a));
    for (0..20) |i| try t.expectEqual(@as(i64, @intCast(i)), (try array.get(&heap, a, @intCast(i))).integer);
}

test "array capacity reserves room up front" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try array.new(&heap, 3);
    try t.expectEqual(0, try array.len(&heap, a)); // room, not elements
    const top = heap.top;
    for (0..3) |i| try array.push(&heap, a, int(@intCast(i)));
    try t.expectEqual(top, heap.top); // no allocation while there is room
}

test "array index out of bounds" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try array.new(&heap, 4);
    try t.expectError(ArrayError.IndexOutOfBounds, array.pop(&heap, a)); // empty
    try array.push(&heap, a, int(1));

    try t.expectError(ArrayError.IndexOutOfBounds, array.get(&heap, a, -1));
    try t.expectError(ArrayError.IndexOutOfBounds, array.get(&heap, a, 1)); // == len, < cap
    try t.expectError(ArrayError.IndexOutOfBounds, array.set(&heap, a, 1, int(2)));
    try t.expectError(ArrayError.IndexOutOfBounds, array.get(&heap, a, std.math.maxInt(i64)));
}

test "array heap exhausted leaves it unchanged" {
    var memory: [128]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    try t.expectError(ArrayError.HeapExhausted, array.new(&heap, 1 << 24)); // largest array_new
    heap = Heap.init(&memory);

    // 24-byte object + 72-byte storage for 4: 96 of 128 bytes used.
    const a = try array.new(&heap, 0);
    for (0..4) |i| try array.push(&heap, a, int(@intCast(i)));
    // The 5th push needs 8 slots (136 bytes): it fails, and nothing changes.
    try t.expectError(ArrayError.HeapExhausted, array.push(&heap, a, int(4)));
    try t.expectEqual(4, try array.len(&heap, a));
    try t.expectEqual(3, (try array.get(&heap, a, 3)).integer);
}

test "array refuses refs and objects that aren't valid arrays" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    // A ref to a block that isn't an array.
    const values = try heap.alloc(.values, 16);
    try t.expectError(ArrayError.IllegalRef, array.len(&heap, values));

    // A corrupted object: len > cap.
    const a = try array.new(&heap, 2);
    const bytes = try heap.payload(a);
    std.mem.writeInt(u32, bytes[0..4], 3, .little); // len
    try t.expectError(ArrayError.IllegalRef, array.get(&heap, a, 0));
}

test "array push checks the old storage before growing" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try array.new(&heap, 1);
    try array.push(&heap, a, int(7)); // full: the next push grows

    // A corrupted storage ref pointing where the grown storage will land.
    // Checked after the alloc it would pass, and the copy would alias.
    const bytes = try heap.payload(a);
    std.mem.writeInt(u32, bytes[8..12], heap.top + heap_mod.header_len, .little); // storage
    const top = heap.top;

    try t.expectError(ArrayError.IllegalRef, array.push(&heap, a, int(8)));
    try t.expectEqual(top, heap.top); // rejected before allocating
    try t.expectEqual(1, try array.len(&heap, a));
}
