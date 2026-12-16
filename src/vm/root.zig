const std = @import("std");
pub const Vm = @import("./internals.zig").Vm;

/// Placeholder until `create(buffer, bytecode)`: a VM with no stack, no
/// frames and an empty program. A run fails cleanly, since nothing fits.
pub fn create() ?*Vm {
    const allocator = std.heap.page_allocator;
    const vm = allocator.create(Vm) catch return null;
    vm.* = .{ .stack = &.{}, .frames = &.{} };
    return vm;
}

pub fn destroy(vm: *Vm) void {
    std.heap.page_allocator.destroy(vm);
}

test {
    _ = @import("internals.zig");
    _ = @import("internals_test.zig");
    _ = @import("value.zig");
    _ = @import("heap.zig");
    _ = @import("heap_test.zig");
    _ = @import("value_test.zig");
    _ = @import("array.zig");
    _ = @import("array_test.zig");
    _ = @import("gc.zig");
    _ = @import("gc_test.zig");
}
