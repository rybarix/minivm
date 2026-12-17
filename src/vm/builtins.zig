//! The VM's builtins: functions under `std.` that a module imports by name
//! like any host function, but that are part of the VM. They behave the same
//! on every host, and since modules are untrusted, each is written as
//! carefully as an instruction handler.
//!
//! The rules every builtin follows:
//!
//! - Fuel in proportion to work. The `call_import` costs 1 like any
//!   instruction, and a builtin that loops over n elements charges n more,
//!   before doing the work.
//! - Allocation only through `Vm.allocArray`, the GC safepoint. The
//!   arguments stay on the guest's stack during the call, so they're roots.
//!   A ref the builtin made itself is not: after allocating it, a builtin
//!   must not allocate again (no `array.push` past the capacity it asked for).
//! - No recursion, and nothing on the native stack that grows with the input.
//! - Bad arguments trap (TypeMismatch, ArithmeticError...). Builtins never
//!   suspend.

const std = @import("std");
const internals = @import("./internals.zig");
const array = @import("./array.zig");
const string = @import("./string.zig");
const map = @import("./map.zig");
const Value = @import("./value.zig").Value;

const Vm = internals.Vm;
const VmTrapError = internals.VmTrapError;

pub const Builtin = struct {
    /// The full import name, `std.` included.
    name: []const u8,
    arity: u8,
    return_count: u8,
    /// `args` has `arity` values, `results` has `return_count` slots, all
    /// nil. Fill them in, or return a trap.
    func: *const fn (vm: *Vm, args: []const Value, results: []Value) VmTrapError!void,
};

pub const all = [_]Builtin{
    .{ .name = "std.math.abs", .arity = 1, .return_count = 1, .func = mathAbs },
    .{ .name = "std.array.slice", .arity = 3, .return_count = 1, .func = arraySlice },
    .{ .name = "std.string.slice", .arity = 3, .return_count = 1, .func = stringSlice },
    .{ .name = "std.string.index_of", .arity = 2, .return_count = 1, .func = stringIndexOf },
    .{ .name = "std.string.from_int", .arity = 1, .return_count = 1, .func = stringFromInt },
    .{ .name = "std.map.keys", .arity = 1, .return_count = 1, .func = mapKeys },
    .{ .name = "std.map.values", .arity = 1, .return_count = 1, .func = mapValues },
};

comptime {
    for (all) |b| {
        std.debug.assert(std.mem.startsWith(u8, b.name, internals.builtin_namespace ++ "."));
        std.debug.assert(b.return_count <= internals.max_host_results);
    }
}

/// The builtin named `name`, or null. Linear: it runs at load and at
/// `run`, never per call.
pub fn lookup(name: []const u8) ?*const Builtin {
    for (&all) |*b| {
        if (std.mem.eql(u8, b.name, name)) return b;
    }
    return null;
}

/// `abs(x)` for an integer or a float. abs(minInt) doesn't fit: ArithmeticError.
fn mathAbs(_: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    results[0] = switch (args[0]) {
        .integer => |i| .{ .integer = if (i == std.math.minInt(i64)) return VmTrapError.ArithmeticError else @intCast(@abs(i)) },
        .float => |f| .{ .float = @abs(f) },
        else => return VmTrapError.TypeMismatch,
    };
}

/// `slice(a, start, end)`: a new array with a[start..end], like JavaScript's
/// `a.slice(start, end)`. A negative index counts from the end, indexes
/// are clamped to 0..len, and start >= end gives an empty array. Never
/// out of bounds. Costs one fuel per element copied.
fn arraySlice(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const source = switch (args[0]) {
        .array => |ref| ref,
        else => return VmTrapError.TypeMismatch,
    };
    const start_arg = switch (args[1]) {
        .integer => |i| i,
        else => return VmTrapError.TypeMismatch,
    };
    const end_arg = switch (args[2]) {
        .integer => |i| i,
        else => return VmTrapError.TypeMismatch,
    };

    const len = try array.len(&vm.heap, source);
    const start = clampIndex(start_arg, len);
    const end = clampIndex(end_arg, len);
    const count = if (end > start) end - start else 0;

    vm.chargeFuel(count) catch return VmTrapError.OutOfFuel;
    // May collect: `source` is an argument, so it's still on the stack.
    const out = try vm.allocArray(count);
    for (start..start + count) |i| {
        // Capacity is `count`: these pushes never allocate.
        try array.push(&vm.heap, out, try array.get(&vm.heap, source, @intCast(i)));
    }
    results[0] = .{ .array = out };
}

/// `slice(s, start, end)`: a new string with code points start..end of s,
/// with the same index rules as `std.array.slice`. Costs a fuel per byte
/// copied, and for non-ASCII strings a fuel per code point walked to find
/// `end`, each charged before that work.
fn stringSlice(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const source = try stringArg(args[0]);
    const start_arg = try integerArg(args[1]);
    const end_arg = try integerArg(args[2]);

    const cp_len = try string.len(&vm.heap, source);
    const text = try string.bytes(&vm.heap, source);
    const start = clampIndex(start_arg, cp_len);
    const end = @max(start, clampIndex(end_arg, cp_len));

    // ASCII needs no walk: code point i is byte i.
    if (cp_len != text.len) try vm.chargeWork(end);
    const end_byte = string.byteOffset(text, cp_len, end);
    const start_byte = string.byteOffset(text, cp_len, start);
    try vm.chargeWork(end_byte - start_byte);

    const n: u32 = @intCast(end_byte - start_byte);
    // May collect: `source` is an argument, still on the stack.
    const out = try vm.allocString(n, end - start);
    const again = try string.bytesAfterAlloc(&vm.heap, source, text.len, out);
    @memmove(try string.bytesMut(&vm.heap, out), again[start_byte..end_byte]);
    results[0] = .{ .string = out };
}

/// `index_of(s, needle)`: the code point index of needle's first occurrence
/// in s, or -1. An empty needle is at 0. Costs a fuel per byte compared,
/// so a search that compares a lot (n * m in the worst case) pays for it
/// and runs out instead of running long.
fn stringIndexOf(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const haystack_ref = try stringArg(args[0]);
    const needle_ref = try stringArg(args[1]);
    const haystack = try string.bytes(&vm.heap, haystack_ref);
    const needle = try string.bytes(&vm.heap, needle_ref);

    const found: ?usize = found: {
        if (needle.len > haystack.len) break :found null;
        for (0..haystack.len - needle.len + 1) |at| {
            // One for looking at this position, plus the bytes that matched.
            var matched: usize = 0;
            while (matched < needle.len and haystack[at + matched] == needle[matched]) {
                matched += 1;
            }
            try vm.chargeWork(1 + matched);
            if (matched == needle.len) break :found at;
        }
        break :found null;
    };

    results[0] = .{
        .integer = if (found) |at| blk: {
            // Matches start on a code point: needle is valid UTF-8, so its
            // first byte isn't a continuation byte.
            const prefix = haystack[0..at];
            if (try string.isAscii(&vm.heap, haystack_ref)) break :blk @intCast(at);
            try vm.chargeWork(prefix.len);
            break :blk string.countCodepoints(prefix);
        } else -1,
    };
}

/// `from_int(i)`: the decimal digits of i, like `String(i)` or `str(i)`.
fn stringFromInt(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const i = try integerArg(args[0]);
    var buf: [20]u8 = undefined; // "-9223372036854775808" is 20 bytes
    const text = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
    const out = try vm.allocString(@intCast(text.len), @intCast(text.len));
    @memcpy(try string.bytesMut(&vm.heap, out), text);
    results[0] = .{ .string = out };
}

/// `keys(m)`: a new array of m's keys, in insertion order. A snapshot:
/// changing the map afterwards doesn't change it. Costs a fuel per entry
/// walked, deleted ones included (they stay until the map grows).
fn mapKeys(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    results[0] = .{ .array = try mapToArray(vm, args[0], .key) };
}

/// `values(m)`: like `keys`, with the values.
fn mapValues(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    results[0] = .{ .array = try mapToArray(vm, args[0], .value) };
}

fn mapToArray(vm: *Vm, arg: Value, comptime field: enum { key, value }) VmTrapError!@import("./heap.zig").Ref {
    const ref = switch (arg) {
        .map => |r| r,
        else => return VmTrapError.TypeMismatch,
    };
    const n = try map.len(&vm.heap, ref);
    try vm.chargeWork(try map.walkLen(&vm.heap, ref));
    // May collect: the map is an argument, still on the stack.
    const out = try vm.allocArray(n);
    var cursor: u32 = 0;
    var pushed: u32 = 0;
    while (try map.next(&vm.heap, ref, &cursor)) |entry| : (pushed += 1) {
        // Capacity is the entry count, so these pushes never allocate. More
        // live entries than that means a corrupted map: trap before a push
        // would grow the array (a second allocation).
        if (pushed == n) return VmTrapError.IllegalRef;
        try array.push(&vm.heap, out, if (field == .key) entry.key else entry.value);
    }
    if (pushed != n) return VmTrapError.IllegalRef;
    return out;
}

fn stringArg(v: Value) VmTrapError!@import("./heap.zig").Ref {
    return switch (v) {
        .string => |ref| ref,
        else => VmTrapError.TypeMismatch,
    };
}

fn integerArg(v: Value) VmTrapError!i64 {
    return switch (v) {
        .integer => |i| i,
        else => VmTrapError.TypeMismatch,
    };
}

/// A slice index in 0..len: negative counts from the end, then clamped.
fn clampIndex(index: i64, len: u32) u32 {
    const n: i64 = len;
    const i = if (index < 0) n +| index else index;
    return @intCast(std.math.clamp(i, 0, n));
}
