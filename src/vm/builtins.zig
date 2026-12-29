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
//!   A builtin that needs a stack (deep equality) or must keep refs alive
//!   across several allocations (split) uses `Scratch`: the guest stack
//!   above the caller's operands, which the GC scans.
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
    .{ .name = "std.value.kind", .arity = 1, .return_count = 1, .func = valueKind },
    .{ .name = "std.value.equal", .arity = 2, .return_count = 1, .func = valueEqual },
    .{ .name = "std.math.to_float", .arity = 1, .return_count = 1, .func = mathToFloat },
    .{ .name = "std.string.split", .arity = 2, .return_count = 1, .func = stringSplit },
    .{ .name = "std.string.join", .arity = 2, .return_count = 1, .func = stringJoin },
    .{ .name = "std.string.from_float", .arity = 1, .return_count = 1, .func = stringFromFloat },
    .{ .name = "std.string.parse_int", .arity = 1, .return_count = 1, .func = stringParseInt },
    .{ .name = "std.string.parse_float", .arity = 1, .return_count = 1, .func = stringParseFloat },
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

/// `kind(v)`: 0 nil, 1 integer, 2 float, 3 boolean, 4 string, 5 array,
/// 6 map, 7 closure, 8 cell.
fn valueKind(_: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    results[0] = .{ .integer = switch (args[0]) {
        .nil => 0,
        .integer => 1,
        .float => 2,
        .boolean => 3,
        .string => 4,
        .array => 5,
        .map => 6,
        .closure => 7,
        .cell => 8,
    } };
}

/// `to_float(i)`: the float nearest to integer i. A float is returned as is.
fn mathToFloat(_: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    results[0] = switch (args[0]) {
        .integer => |i| .{ .float = @floatFromInt(i) },
        .float => args[0],
        else => return VmTrapError.TypeMismatch,
    };
}

/// Values a builtin keeps on the guest stack above the caller's operands.
/// The GC scans the stack up to `sp`, so they're roots, and the space is
/// the guest's own: running out traps StackOverflow. Call `deinit` before
/// returning, on every path.
const Scratch = struct {
    vm: *Vm,
    base: usize,

    fn init(vm: *Vm) Scratch {
        return .{ .vm = vm, .base = vm.sp };
    }

    fn push(s: Scratch, v: Value) VmTrapError!void {
        if (s.vm.sp >= s.vm.stack.len) return VmTrapError.StackOverflow;
        s.vm.stack[s.vm.sp] = v;
        s.vm.sp += 1;
    }

    /// The values pushed so far.
    fn items(s: Scratch) []Value {
        return s.vm.stack[s.base..s.vm.sp];
    }

    fn deinit(s: Scratch) void {
        s.vm.sp = s.base;
    }
};

/// `equal(a, b)`: structural equality. Arrays are equal when they have the
/// same length and equal elements, maps when they have the same keys (by
/// map key rules) with equal values, in any order. Numbers compare by
/// value, so `1` equals `1.0`. Strings compare by content, closures and
/// cells by identity, and an array or map always equals itself. Other
/// values compare like `eq`. No recursion: nesting is tracked on the guest
/// stack, so a value nested deeper than the free stack traps StackOverflow.
/// Costs a fuel per pair of values compared, per byte of equal-length
/// strings, per map entry walked, and the map lookups' own fuel.
fn valueEqual(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const scratch = Scratch.init(vm);
    defer scratch.deinit();
    results[0] = .{ .boolean = try equalPair(vm, scratch, args[0], args[1]) };
}

/// Compares a and b, using `scratch` as a stack of containers in progress:
/// three values each, the two containers and a cursor (array index or map
/// cursor).
fn equalPair(vm: *Vm, scratch: Scratch, a: Value, b: Value) VmTrapError!bool {
    if (!try equalShallow(vm, scratch, a, b)) return false;
    while (scratch.items().len > 0) {
        const top = scratch.items()[scratch.items().len - 3 ..];
        const cursor: u32 = @intCast(top[2].integer);
        const pair: ?[2]Value = switch (top[0]) {
            .array => |x| next: {
                if (cursor == try array.len(&vm.heap, x)) break :next null;
                top[2] = .{ .integer = cursor + 1 };
                break :next .{ try array.get(&vm.heap, x, cursor), try array.get(&vm.heap, top[1].array, cursor) };
            },
            .map => |x| next: {
                var c = cursor;
                const entry = try map.next(&vm.heap, x, &c) orelse break :next null;
                top[2] = .{ .integer = c };
                const other = try map.get(&vm.heap, top[1].map, entry.key, .{ .fuel = &vm.fuel }) orelse return false;
                break :next .{ entry.value, other };
            },
            else => return VmTrapError.IllegalRef,
        };
        if (pair) |p| {
            if (!try equalShallow(vm, scratch, p[0], p[1])) return false;
        } else {
            vm.sp -= 3;
        }
    }
    return true;
}

/// Compares a and b without looking inside containers: false if they
/// differ, true if they're equal or are two containers that might be. The
/// containers are pushed onto `scratch` for `equalPair` to walk.
fn equalShallow(vm: *Vm, scratch: Scratch, a: Value, b: Value) VmTrapError!bool {
    try vm.chargeWork(1);
    switch (a) {
        .integer => |x| return switch (b) {
            .integer => |y| x == y,
            .float => |y| intEqualsFloat(x, y),
            else => false,
        },
        .float => |x| return switch (b) {
            .integer => |y| intEqualsFloat(y, x),
            .float => |y| x == y,
            else => false,
        },
        .string => |x| {
            const y = switch (b) {
                .string => |y| y,
                else => return false,
            };
            const sx = try string.bytes(&vm.heap, x);
            const sy = try string.bytes(&vm.heap, y);
            if (sx.len != sy.len) return false;
            try vm.chargeWork(sx.len);
            return std.mem.eql(u8, sx, sy);
        },
        .array => |x| {
            const y = switch (b) {
                .array => |y| y,
                else => return false,
            };
            if (x.eql(y)) return true;
            const n = try array.len(&vm.heap, x);
            if (n != try array.len(&vm.heap, y)) return false;
            if (n > 0) try pushContainer(scratch, a, b);
            return true;
        },
        .map => |x| {
            const y = switch (b) {
                .map => |y| y,
                else => return false,
            };
            if (x.eql(y)) return true;
            const n = try map.len(&vm.heap, x);
            if (n != try map.len(&vm.heap, y)) return false;
            try vm.chargeWork(try map.walkLen(&vm.heap, x));
            if (n > 0) try pushContainer(scratch, a, b);
            return true;
        },
        else => return a.equal(b),
    }
}

fn pushContainer(scratch: Scratch, a: Value, b: Value) VmTrapError!void {
    try scratch.push(a);
    try scratch.push(b);
    try scratch.push(.{ .integer = 0 });
}

/// Exact: 2^53 + 1 doesn't equal the float 2^53.
fn intEqualsFloat(i: i64, f: f64) bool {
    // -2^63 <= f < 2^63, so the cast can't overflow.
    if (!(f >= -0x1p63 and f < 0x1p63) or @trunc(f) != f) return false;
    return @as(i64, @intFromFloat(f)) == i;
}

/// `split(s, sep)`: a new array of the pieces of s between occurrences of
/// sep, left to right. `split("a,b,", ",")` is `["a", "b", ""]`. An empty
/// sep splits s into its code points, and `split("", "")` is `[]`. Costs a
/// fuel per byte compared while searching (twice: once to count the
/// pieces), and a fuel per piece and per byte copied.
fn stringSplit(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const source = try stringArg(args[0]);
    const sep_ref = try stringArg(args[1]);
    const text = try string.bytes(&vm.heap, source);
    const sep = try string.bytes(&vm.heap, sep_ref);
    const ascii = try string.isAscii(&vm.heap, source);

    const count: u32 = if (sep.len == 0) try string.len(&vm.heap, source) else count: {
        var n: u32 = 1;
        var at: usize = 0;
        while (try findFrom(vm, text, sep, at)) |found| : (n += 1) at = found + sep.len;
        break :count n;
    };

    const scratch = Scratch.init(vm);
    defer scratch.deinit();
    // May collect: s and sep are arguments, still on the stack.
    const out = try vm.allocArray(count);
    // Rooted while the pieces are allocated.
    try scratch.push(.{ .array = out });

    var start: usize = 0;
    for (0..count) |_| {
        // Read again after each allocation (`bytesAfterAlloc` checks).
        const now = try string.bytes(&vm.heap, source);
        if (now.len != text.len) return VmTrapError.IllegalRef;
        const end: usize = if (sep.len == 0)
            start + (std.unicode.utf8ByteSequenceLength(now[start]) catch return VmTrapError.IllegalRef)
        else
            (try findFrom(vm, now, try string.bytes(&vm.heap, sep_ref), start)) orelse now.len;
        if (end > now.len) return VmTrapError.IllegalRef;
        const piece = now[start..end];
        try vm.chargeWork(1 + piece.len);
        const cp: u32 = if (ascii) @intCast(piece.len) else string.countCodepoints(piece);
        const ref = try vm.allocString(@intCast(piece.len), cp);
        const src = try string.bytesAfterAlloc(&vm.heap, source, text.len, ref);
        @memmove(try string.bytesMut(&vm.heap, ref), src[start..end]);
        // Capacity is `count`: this push never allocates.
        try array.push(&vm.heap, out, .{ .string = ref });
        start = end + sep.len;
    }
    results[0] = .{ .array = out };
}

/// The byte offset of the first `needle` in `haystack` at or after `from`,
/// or null. `needle` isn't empty. Costs like `index_of`: a fuel per
/// position tried plus the bytes that matched there.
fn findFrom(vm: *Vm, haystack: []const u8, needle: []const u8, from: usize) VmTrapError!?usize {
    if (from > haystack.len or needle.len > haystack.len - from) return null;
    for (from..haystack.len - needle.len + 1) |at| {
        var matched: usize = 0;
        while (matched < needle.len and haystack[at + matched] == needle[matched]) {
            matched += 1;
        }
        try vm.chargeWork(1 + matched);
        if (matched == needle.len) return at;
    }
    return null;
}

/// `join(xs, sep)`: one new string, the strings in array xs with sep
/// between them. A non-string element traps TypeMismatch. Costs a fuel per
/// element and per byte of the result.
fn stringJoin(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const list = switch (args[0]) {
        .array => |r| r,
        else => return VmTrapError.TypeMismatch,
    };
    const sep_ref = try stringArg(args[1]);
    const n = try array.len(&vm.heap, list);
    try vm.chargeWork(n);
    const sep_bytes: u64 = (try string.bytes(&vm.heap, sep_ref)).len;
    const sep_cps: u64 = try string.len(&vm.heap, sep_ref);
    var bytes: u64 = if (n > 0) sep_bytes * (n - 1) else 0;
    var cps: u64 = if (n > 0) sep_cps * (n - 1) else 0;
    for (0..n) |i| {
        const item = try stringArg(try array.get(&vm.heap, list, @intCast(i)));
        bytes += (try string.bytes(&vm.heap, item)).len;
        cps += try string.len(&vm.heap, item);
    }
    if (bytes > string.max_bytes) return VmTrapError.HeapExhausted;
    try vm.chargeWork(bytes);

    // May collect: xs and sep are arguments, so they and the strings in xs
    // stay alive. One allocation, then only copying.
    const out = try vm.allocString(@intCast(bytes), @intCast(cps));
    const dest = try string.bytesMut(&vm.heap, out);
    var at: usize = 0;
    for (0..n) |i| {
        if (i > 0) at = try copyInto(&vm.heap, dest, at, sep_ref, out);
        at = try copyInto(&vm.heap, dest, at, try stringArg(try array.get(&vm.heap, list, @intCast(i))), out);
    }
    if (at != dest.len) return VmTrapError.IllegalRef;
    results[0] = .{ .string = out };
}

/// Copies string `ref` into `dest` at `at`, returns the new end. The
/// array could only have changed through a VM bug: IllegalRef then.
fn copyInto(heap: *const @import("./heap.zig").Heap, dest: []u8, at: usize, ref: @import("./heap.zig").Ref, out: @import("./heap.zig").Ref) VmTrapError!usize {
    if (ref.eql(out)) return VmTrapError.IllegalRef;
    const src = try string.bytes(heap, ref);
    if (src.len > dest.len - at) return VmTrapError.IllegalRef;
    @memmove(dest[at..][0..src.len], src);
    return at + src.len;
}

/// `from_float(f)`: the shortest decimal text that reads back as f, like
/// JavaScript's `String(f)`: `7` for 7.0, `0.1`, `1e+21`, `NaN`,
/// `Infinity`, `-Infinity`. `-0` is `0`.
fn stringFromFloat(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const f = switch (args[0]) {
        .float => |f| f,
        else => return VmTrapError.TypeMismatch,
    };
    var buf: [64]u8 = undefined;
    const text = formatFloat(&buf, f);
    const out = try vm.allocString(@intCast(text.len), @intCast(text.len));
    @memcpy(try string.bytesMut(&vm.heap, out), text);
    results[0] = .{ .string = out };
}

fn formatFloat(buf: *[64]u8, f: f64) []const u8 {
    if (std.math.isNan(f)) return "NaN";
    if (std.math.isInf(f)) return if (f > 0) "Infinity" else "-Infinity";
    if (f == 0) return "0";
    const a = @abs(f);
    // Plain decimal in JavaScript's range, exponent form outside it.
    if (a >= 1e-6 and a < 1e21) return std.fmt.bufPrint(buf, "{d}", .{f}) catch unreachable;
    const text = std.fmt.bufPrint(buf, "{e}", .{f}) catch unreachable;
    // Zig writes `1e21` and `1e-7`. JavaScript writes `1e+21`.
    const e = std.mem.indexOfScalar(u8, text, 'e') orelse return text;
    if (text[e + 1] == '-') return text;
    std.mem.copyBackwards(u8, buf[e + 2 .. text.len + 1], buf[e + 1 .. text.len]);
    buf[e + 1] = '+';
    return buf[0 .. text.len + 1];
}

/// `parse_int(s)`: the integer written in s in decimal, with an optional
/// `+` or `-`, nothing else (no spaces, no `_`). nil if s isn't one or
/// doesn't fit in 64 bits. Costs a fuel per byte.
fn stringParseInt(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const text = try string.bytes(&vm.heap, try stringArg(args[0]));
    try vm.chargeWork(text.len);
    const digits = if (text.len > 0 and (text[0] == '+' or text[0] == '-')) text[1..] else text;
    if (digits.len == 0) return;
    for (digits) |c| if (!std.ascii.isDigit(c)) return;
    // Parsed first: `catch return` inside the initializer would leave
    // results[0] tagged integer with an undefined payload.
    const i = std.fmt.parseInt(i64, text, 10) catch return;
    results[0] = .{ .integer = i };
}

/// `parse_float(s)`: the float written in s, nil if it isn't one. Accepts
/// an optional sign, digits with an optional `.` (at least one digit on
/// some side), and an optional exponent: `1`, `-2.5`, `.5`, `3.`, `1e-3`.
/// Nothing else (no spaces, `_`, hex, `inf` or `nan`). Costs a fuel per
/// byte.
fn stringParseFloat(vm: *Vm, args: []const Value, results: []Value) VmTrapError!void {
    const text = try string.bytes(&vm.heap, try stringArg(args[0]));
    try vm.chargeWork(text.len);
    if (!isDecimalFloat(text)) return;
    const f = std.fmt.parseFloat(f64, text) catch return;
    results[0] = .{ .float = f };
}

fn isDecimalFloat(text: []const u8) bool {
    var i: usize = 0;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    var digits: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) digits += 1;
    if (i < text.len and text[i] == '.') {
        i += 1;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return false;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        const exp_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == exp_start) return false;
    }
    return i == text.len;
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
