const std = @import("std");
const Vm = @import("./internals.zig").Vm;

pub fn create() ?*Vm {
    const allocator = std.heap.page_allocator;
    const vm = allocator.create(Vm) catch return null;
    vm.* = .{};
    return vm;
}

pub fn destroy(vm: *Vm) void {
    std.heap.page_allocator.destroy(vm);
}

test {
    _ = @import("internals.zig");
    _ = @import("internals_test.zig");
    _ = @import("value.zig");
}
