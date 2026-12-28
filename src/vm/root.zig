pub const internals = @import("./internals.zig");
pub const module = @import("./module.zig");
pub const value = @import("./value.zig");
pub const heap = @import("./heap.zig");
pub const string = @import("./string.zig");
pub const Vm = internals.Vm;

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
    _ = @import("module.zig");
    _ = @import("module_test.zig");
    _ = @import("builtins.zig");
    _ = @import("builtins_test.zig");
    _ = @import("string.zig");
    _ = @import("string_test.zig");
    _ = @import("map.zig");
    _ = @import("map_test.zig");
    _ = @import("fuzz_test.zig");
    _ = @import("closure.zig");
    _ = @import("closure_test.zig");
}
