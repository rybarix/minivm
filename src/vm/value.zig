const std = @import("std");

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

pub const Array = std.ArrayList(Value);

pub const Value = union(enum) {
    nil: void,
    integer: i64,
    float: f64,
    boolean: bool,
    string: String,
    hashmap: *HashMap,
    array: *Array,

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
            else => false,
        };
    }
};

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

pub fn createArray(allocator: std.mem.Allocator) !*Array {
    const array = try allocator.create(Array);
    array.* = .empty;
    return array;
}

pub fn destroyArray(
    allocator: std.mem.Allocator,
    array: *Array,
) void {
    array.deinit(allocator);
    allocator.destroy(array);
}

pub fn appendArray(
    allocator: std.mem.Allocator,
    array: *Array,
    value: Value,
) std.mem.Allocator.Error!void {
    try array.append(allocator, value);
}

pub fn popArray(array: *Array) ?Value {
    return array.pop();
}

pub fn setArray(
    array: *Array,
    index: usize,
    value: Value,
) error{IndexOutOfBounds}!void {
    if (index >= array.items.len) return error.IndexOutOfBounds;
    array.items[index] = value;
}

pub fn getArray(
    array: *const Array,
    index: usize,
) error{IndexOutOfBounds}!Value {
    if (index >= array.items.len) return error.IndexOutOfBounds;
    return array.items[index];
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

test "arrays multi item type" {
    const allocator = std.testing.allocator;

    const array = try createArray(allocator);
    defer destroyArray(allocator, array);

    const v1 = integerValue(10);
    const v2 = floatValue(10.1);
    const v3 = booleanValue(true);

    try appendArray(allocator, array, v1);
    try appendArray(allocator, array, v2);
    try appendArray(allocator, array, v3);

    const p1 = popArray(array); // pops last v3
    try std.testing.expect(p1.?.boolean == v3.boolean);
    const p2 = popArray(array); // pops last v2
    try std.testing.expect(p2.?.float == v2.float);
    const p3 = try getArray(array, 0);
    try std.testing.expect(p3.integer == v1.integer);
    try setArray(array, 0, integerValue(12));
    const p4 = try getArray(array, 0);
    try std.testing.expect(p4.integer == integerValue(12).integer);
}
