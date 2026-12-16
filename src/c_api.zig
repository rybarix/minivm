const api = @import("root.zig");

export fn minivm_create() ?*api.vm.Vm {
    return api.vm.create();
}
export fn minivm_destroy(vm: ?*api.vm.Vm) void {
    if (vm) |ptr| api.vm.destroy(ptr);
}

/// Sets how many instructions the guest may still execute. `vm` must not
/// be NULL.
export fn minivm_set_fuel(vm: *api.vm.Vm, fuel: u64) void {
    vm.fuel = fuel;
}

/// The fuel left, e.g. after a run. `vm` must not be NULL.
export fn minivm_get_fuel(vm: *const api.vm.Vm) u64 {
    return vm.fuel;
}
