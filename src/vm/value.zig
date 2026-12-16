const std = @import("std");

const heap = @import("./heap.zig");
const Ref = heap.Ref;

pub const ValueTag = enum(u8) {
    nil,
    integer,
    float,
    boolean,
    array,
    string,
    map,
    closure,
    cell,
};

pub const Value = union(ValueTag) {
    nil: void,
    integer: i64,
    float: f64,
    boolean: bool,
    array: Ref,
    /// Immutable UTF-8 text (string.zig).
    string: Ref,
    /// Keys to values, in insertion order (map.zig).
    map: Ref,
    /// A function plus the values it captured (closure.zig).
    closure: Ref,
    /// A box holding one value, for variables closures share (closure.zig).
    cell: Ref,

    pub fn nilValue() Value {
        return .{ .nil = {} };
    }

    pub fn equal(self: Value, rhs: Value) bool {
        return switch (self) {
            .nil => rhs == .nil,
            .integer => |a| switch (rhs) {
                .integer => |b| a == b,
                else => false,
            },
            .float => |a| switch (rhs) {
                .float => |b| a == b,
                else => false,
            },
            .boolean => |a| switch (rhs) {
                .boolean => |b| a == b,
                else => false,
            },
            // Identity: the same array object, not equal contents.
            .array => |a| switch (rhs) {
                .array => |b| a.eql(b),
                else => false,
            },
            // Identity too, since this can't read the heap. The VM's `eq`
            // compares strings by content.
            .string => |a| switch (rhs) {
                .string => |b| a.eql(b),
                else => false,
            },
            .map => |a| switch (rhs) {
                .map => |b| a.eql(b),
                else => false,
            },
            .closure => |a| switch (rhs) {
                .closure => |b| a.eql(b),
                else => false,
            },
            .cell => |a| switch (rhs) {
                .cell => |b| a.eql(b),
                else => false,
            },
        };
    }
};

pub const SlotError = error{
    /// Bytes that no encoded Value can have. Heap memory is VM-internal,
    /// so this means a VM bug, caught before it becomes UB.
    IllegalRef,
};

/// A Value as it sits in heap memory (e.g. an array element).
/// A Zig `union(enum)` has no defined layout, and loading one from bytes it
/// didn't write is UB. A Slot has a fixed layout and every bit pattern is a
/// valid Slot; `decode` checks the contents explicitly.
/// All-zero bytes are nil, so zeroed heap memory is a run of nils.
pub const Slot = extern struct {
    /// Non-exhaustive: any byte is a valid Tag; unknown ones are rejected
    /// in `decode`.
    pub const Tag = enum(u8) { nil, integer, float, boolean, array, string, map, closure, cell, _ };

    tag: Tag,
    _reserved: [7]u8 = @splat(0),
    as: Payload,

    /// Every field accepts any bits. nil, boolean and ref go through `raw`,
    /// so the whole 8 bytes are checked and each Value has exactly one
    /// encoding (and decoding doesn't depend on byte order).
    pub const Payload = extern union {
        raw: u64,
        integer: i64,
        float: f64,
    };

    pub fn encode(value: Value) Slot {
        return switch (value) {
            .nil => .{ .tag = .nil, .as = .{ .raw = 0 } },
            .integer => |i| .{ .tag = .integer, .as = .{ .integer = i } },
            .float => |f| .{ .tag = .float, .as = .{ .float = f } },
            .boolean => |b| .{ .tag = .boolean, .as = .{ .raw = @intFromBool(b) } },
            .array => |r| .{ .tag = .array, .as = .{ .raw = r.offset() } },
            .string => |r| .{ .tag = .string, .as = .{ .raw = r.offset() } },
            .map => |r| .{ .tag = .map, .as = .{ .raw = r.offset() } },
            .closure => |r| .{ .tag = .closure, .as = .{ .raw = r.offset() } },
            .cell => |r| .{ .tag = .cell, .as = .{ .raw = r.offset() } },
        };
    }

    pub fn decode(slot: Slot) SlotError!Value {
        if (!std.mem.allEqual(u8, &slot._reserved, 0)) return SlotError.IllegalRef;
        return switch (slot.tag) {
            .nil => if (slot.as.raw == 0) Value.nilValue() else SlotError.IllegalRef,
            .integer => .{ .integer = slot.as.integer },
            .float => .{ .float = slot.as.float },
            .boolean => switch (slot.as.raw) {
                0 => .{ .boolean = false },
                1 => .{ .boolean = true },
                else => SlotError.IllegalRef,
            },
            .array => .{ .array = Ref.toRef(std.math.cast(u32, slot.as.raw) orelse
                return SlotError.IllegalRef) },
            .string => .{ .string = Ref.toRef(std.math.cast(u32, slot.as.raw) orelse
                return SlotError.IllegalRef) },
            .map => .{ .map = Ref.toRef(std.math.cast(u32, slot.as.raw) orelse
                return SlotError.IllegalRef) },
            .closure => .{ .closure = Ref.toRef(std.math.cast(u32, slot.as.raw) orelse
                return SlotError.IllegalRef) },
            .cell => .{ .cell = Ref.toRef(std.math.cast(u32, slot.as.raw) orelse
                return SlotError.IllegalRef) },
            _ => SlotError.IllegalRef,
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(Slot) == 16);
    std.debug.assert(@offsetOf(Slot, "as") == 8);
    std.debug.assert(@sizeOf(Slot.Payload) == 8);
    // Slots sit in heap payloads, which start at multiples of heap.alignment.
    std.debug.assert(heap.alignment % @alignOf(Slot) == 0);
}

fn integerValue(raw: i64) Value {
    return .{ .integer = raw };
}

fn floatValue(raw: f64) Value {
    return .{ .float = raw };
}

fn booleanValue(raw: bool) Value {
    return .{ .boolean = raw };
}
