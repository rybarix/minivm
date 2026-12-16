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

/// A slice index in 0..len: negative counts from the end, then clamped.
fn clampIndex(index: i64, len: u32) u32 {
    const n: i64 = len;
    const i = if (index < 0) n +| index else index;
    return @intCast(std.math.clamp(i, 0, n));
}
