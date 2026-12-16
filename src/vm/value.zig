const std = @import("std");

const heap = @import("./heap.zig");
const Ref = heap.Ref;

pub const String = struct {
    bytes: []const u8,
    hash: u64,

    pub fn init(
        allocator: std.mem.Allocator,
        raw: []const u8,
    ) !@This() {
        const bytes = try allocator.dupe(u8, raw);
        return .{
            .bytes = bytes,
            .hash = std.hash.Wyhash.hash(0, bytes),
        };
    }

    pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};

const StringContext = struct {
    pub fn hash(_: @This(), key: String) u64 {
        return key.hash;
    }

    pub fn eql(_: @This(), a: String, b: String) bool {
        return a.hash == b.hash and
            std.mem.eql(u8, a.bytes, b.bytes);
    }
};

pub const HashMap = std.HashMap(
    String,
    Value,
    StringContext,
    std.hash_map.default_max_load_percentage,
);

pub const ValueTag = enum(u8) {
    nil,
    integer,
    float,
    boolean,
    string,
    hashmap,
    array,
};

pub const Value = union(ValueTag) {
    nil: void,
    integer: i64,
    float: f64,
    boolean: bool,
    string: Ref,
    hashmap: Ref,
    array: Ref,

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
            else => false,
        };
    }
};

pub const SlotError = error{
    /// Bytes that no encoded Value can have. Heap memory is VM-internal,
    /// so this means a VM bug, caught before it becomes UB.
    IllegalRef,
    /// The value can't be stored in the heap yet (strings and hashmaps
    /// have no heap representation so far; the guest can't produce them).
    TypeMismatch,
};

/// A Value as it sits in heap memory (e.g. an array element).
/// A Zig `union(enum)` has no defined layout, and loading one from bytes it
/// didn't write is UB. A Slot has a fixed layout and every bit pattern is a
/// valid Slot; `decode` checks the contents explicitly.
/// All-zero bytes are nil, so zeroed heap memory is a run of nils.
pub const Slot = extern struct {
    /// Non-exhaustive: any byte is a valid Tag; unknown ones are rejected
    /// in `decode`.
    pub const Tag = enum(u8) { nil, integer, float, boolean, array, _ };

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

    pub fn encode(value: Value) SlotError!Slot {
        return switch (value) {
            .nil => .{ .tag = .nil, .as = .{ .raw = 0 } },
            .integer => |i| .{ .tag = .integer, .as = .{ .integer = i } },
            .float => |f| .{ .tag = .float, .as = .{ .float = f } },
            .boolean => |b| .{ .tag = .boolean, .as = .{ .raw = @intFromBool(b) } },
            .array => |r| .{ .tag = .array, .as = .{ .raw = r.offset() } },
            .string, .hashmap => SlotError.TypeMismatch,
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

fn createHashMap(allocator: std.mem.Allocator) !*HashMap {
    const map = try allocator.create(HashMap);
    map.* = HashMap.init(allocator);
    return map;
}

pub fn destroyHashMap(
    allocator: std.mem.Allocator,
    hashmap: *HashMap,
) void {
    hashmap.deinit();
    allocator.destroy(hashmap);
}

fn putHashMap(
    map: *HashMap,
    key: String,
    value: Value,
) !void {
    try map.put(key, value);
}

fn unsetHashMap(map: *HashMap, key: String) bool {
    return map.remove(key);
}

fn getHashMap(map: *const HashMap, key: String) ?Value {
    return map.get(key);
}

fn hasHashMap(map: *const HashMap, key: String) bool {
    return map.contains(key);
}

test "map finds a string key by content" {
    const allocator = std.testing.allocator;

    const key = try String.init(allocator, "hello");
    defer key.deinit(allocator);

    const lookup = try String.init(allocator, "hello");
    defer lookup.deinit(allocator);

    var map = try createHashMap(allocator);
    defer destroyHashMap(allocator, map);

    try putHashMap(map, key, .{ .integer = 42 });

    const value = map.get(lookup) orelse
        return error.ExpectedValue;

    try std.testing.expectEqual(42, value.integer);
}
