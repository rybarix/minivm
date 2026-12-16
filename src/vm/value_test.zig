const std = @import("std");
const t = std.testing;

const value_mod = @import("./value.zig");
const Value = value_mod.Value;
const Slot = value_mod.Slot;
const SlotError = value_mod.SlotError;
const Ref = @import("./heap.zig").Ref;

test "slot round-trips every storable value" {
    const values = [_]Value{
        Value.nilValue(),
        .{ .integer = std.math.minInt(i64) },
        .{ .integer = -1 },
        .{ .float = -0.0 },
        .{ .float = std.math.inf(f64) },
        .{ .boolean = true },
        .{ .boolean = false },
        .{ .array = Ref.toRef(std.math.maxInt(u32)) },
    };
    for (values) |v| {
        const back = try (try Slot.encode(v)).decode();
        try t.expectEqual(std.meta.activeTag(v), std.meta.activeTag(back));
        // Bit-exact, so -0.0 and the integer extremes survive.
        try t.expectEqual((try Slot.encode(v)).as.raw, (try Slot.encode(back)).as.raw);
    }
}

test "slot of zeroed memory is nil" {
    const zero = std.mem.zeroes(Slot);
    try t.expect((try zero.decode()) == .nil);
}

test "slot rejects bytes no encoded value can have" {
    const cases = [_]Slot{
        .{ .tag = @enumFromInt(99), .as = .{ .raw = 0 } }, // unknown tag
        .{ .tag = .boolean, .as = .{ .raw = 2 } }, // a bool that isn't 0 or 1
        .{ .tag = .array, .as = .{ .raw = @as(u64, std.math.maxInt(u32)) + 1 } }, // ref beyond u32
        .{ .tag = .nil, .as = .{ .raw = 1 } }, // a nil carrying a payload
        .{ .tag = .integer, ._reserved = .{ 0, 0, 0, 1, 0, 0, 0 }, .as = .{ .raw = 0 } }, // reserved bytes set
    };
    for (cases) |slot| try t.expectError(SlotError.IllegalRef, slot.decode());
}

test "slot refuses values with no heap representation yet" {
    try t.expectError(SlotError.TypeMismatch, Slot.encode(.{ .string = Ref.toRef(8) }));
    try t.expectError(SlotError.TypeMismatch, Slot.encode(.{ .hashmap = Ref.toRef(8) }));
}

test "arrays compare by identity" {
    const a: Value = .{ .array = Ref.toRef(8) };
    const b: Value = .{ .array = Ref.toRef(40) };
    try t.expect(a.equal(a));
    try t.expect(!a.equal(b));
    try t.expect(!a.equal(.{ .integer = 8 }));
}
