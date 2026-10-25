const std = @import("std");

const Opcode = enum(u8) {
    halt = 0x0,
    nop = 0x1,
};

const Instruction = packed union {
    raw: u32,
    unsig: packed struct(u32) {
        op: Opcode,
        imm: u24,
    },
    sig: packed struct(u32) {
        op: Opcode,
        imm: i24,
    },
};

const Program = struct {
    code: []const Instruction = &.{},
};

pub const Vm = struct {
    program: Program = .{},
};

pub fn create() ?*Vm {
    const allocator = std.heap.page_allocator;
    const vm = allocator.create(Vm) catch return null;
    vm.* = .{};
    return vm;
}

pub fn destroy(vm: *Vm) void {
    std.heap.page_allocator.destroy(vm);
}
