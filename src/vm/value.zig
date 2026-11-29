const std = @import("std");
const Ref = @import("./heap.zig").Ref;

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

pub const Value = union(enum) {
    nil: void,
    integer: i64,
    float: f64,
    boolean: bool,
    string: String,
    hashmap: *HashMap,
    /// An array object in the VM heap.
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
                .array => |b| a == b,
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
    /// The value can't be stored in the heap (the old host-allocated
    /// string/hashmap; the guest can't produce them).
    TypeMismatch,
};

/// A Value as it sits in heap memory (e.g. an array element).
/// A Zig `union(enum)` has no defined layout, and loading one from bytes it
/// didn't write is UB. A Slot has a fixed layout and every bit pattern is a
/// valid Slot; `decode` checks the contents explicitly.
/// All-zero bytes are nil, so zeroed heap memory is a run of nils.
pub const Slot = extern struct {
    tag: u8,
    _reserved: [7]u8 = @splat(0),
    /// The integer's or float's bits, 0/1 for a boolean, a ref's offset.
    payload: u64,

    pub const nil = 0;
    pub const integer = 1;
    pub const float = 2;
    pub const boolean = 3;
    pub const array = 4;

    pub fn encode(value: Value) SlotError!Slot {
        return switch (value) {
            .nil => .{ .tag = nil, .payload = 0 },
            .integer => |i| .{ .tag = integer, .payload = @bitCast(i) },
            .float => |f| .{ .tag = float, .payload = @bitCast(f) },
            .boolean => |b| .{ .tag = boolean, .payload = @intFromBool(b) },
            .array => |r| .{ .tag = array, .payload = r.offset() },
            .string, .hashmap => SlotError.TypeMismatch,
        };
    }

    pub fn decode(slot: Slot) SlotError!Value {
        if (!std.mem.allEqual(u8, &slot._reserved, 0)) return SlotError.IllegalRef;
        return switch (slot.tag) {
            nil => if (slot.payload == 0) Value.nilValue() else SlotError.IllegalRef,
            integer => .{ .integer = @bitCast(slot.payload) },
            float => .{ .float = @bitCast(slot.payload) },
            boolean => switch (slot.payload) {
                0 => .{ .boolean = false },
                1 => .{ .boolean = true },
                else => SlotError.IllegalRef,
            },
            array => .{ .array = @fromBackingInt(@intCast(std.math.cast(u32, slot.payload) orelse
                return SlotError.IllegalRef)) },
            else => SlotError.IllegalRef,
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(Slot) == 16);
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

fn stringValue(allocator: std.mem.Allocator, raw: []const u8) !Value {
    return .{ .string = try String.init(allocator, raw) };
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

    try putHashMap(map, key, .{ .string = key });

    const value = map.get(lookup) orelse
        return error.ExpectedValue;

    try std.testing.expectEqualStrings(
        "hello",
        value.string.bytes,
    );
}

test "nested map" {
    const allocator = std.testing.allocator;

    const key = try String.init(allocator, "nested");
    defer key.deinit(allocator);

    var map = HashMap.init(allocator);
    defer map.deinit();

    var nestedMap = HashMap.init(allocator);
    defer nestedMap.deinit();

    const nestedKey = try String.init(allocator, "nestedKey");
    defer nestedKey.deinit(allocator);

    const val = try String.init(allocator, "value");
    defer val.deinit(allocator);
    try nestedMap.put(nestedKey, .{ .string = val });

    try map.put(key, .{ .hashmap = &nestedMap });

    const nested = map.get(key).?.hashmap;
    const actual = nested.get(nestedKey).?.string;

    try std.testing.expectEqualDeep(val, actual);
}
