const api = @import("root.zig");

export fn minivm_create() ?*api.vm.Vm {
    return api.vm.create();
}
export fn minivm_destroy(vm: ?*api.vm.Vm) void {
    if (vm) |ptr| api.vm.destroy(ptr);
}
