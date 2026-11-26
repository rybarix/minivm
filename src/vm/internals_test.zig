const internals = @import("./internals.zig");
const Value = @import("./value.zig").Value;

const Vm = internals.Vm;
const Frame = internals.Frame;
const Instruction = internals.Instruction;
const VmTrapError = internals.VmTrapError;
const createTestVm = internals.createTestVm;
const destroyTestVm = internals.destroyTestVm;

test "vm goto backward" {
    const t = @import("std").testing;
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    const nop: Instruction = .{ .simple = .{ .op = .nop } };
    const back: Instruction = .{ .sig = .{ .op = .goto, .imm = -3 } };

    // | nop | nop | nop | goto -3 |
    //   ^ target         ip after fetch = 4, 4 - 3 = 1
    vm.ip = 3;
    vm.program = .{ .code = &.{ nop, nop, nop, back } };
    try vm.single();
    try t.expectEqual(1, vm.ip);
}

test "vm goto out of bounds traps" {
    const t = @import("std").testing;
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    const nop: Instruction = .{ .simple = .{ .op = .nop } };
    const fwd: Instruction = .{ .sig = .{ .op = .goto, .imm = 2 } };
    const back: Instruction = .{ .sig = .{ .op = .goto, .imm = -3 } };

    // forward past the end: ip after fetch = 2, 2 + 2 = 4 > len 3
    vm.ip = 1;
    vm.program = .{ .code = &.{ nop, fwd, nop } };
    try t.expectError(VmTrapError.IllegalJump, vm.single());

    // backward before the start: ip after fetch = 2, 2 - 3 < 0
    vm.ip = 1;
    vm.program = .{ .code = &.{ nop, back, nop } };
    try t.expectError(VmTrapError.IllegalJump, vm.single());
}

test "vm if_false_goto" {
    const t = @import("std").testing;

    const nop: Instruction = .{ .simple = .{ .op = .nop } };
    const jf: Instruction = .{ .sig = .{ .op = .if_false_goto, .imm = 2 } };

    // | if_false_goto +2 | nop | nop | nop |
    //   ip after fetch = 1; jump target = 3
    const code = [_]Instruction{ jf, nop, nop, nop };

    const TestCase = struct {
        cond: Value,
        expected_ip: u32,
    };
    const cases = [_]TestCase{
        .{ .cond = .{ .boolean = false }, .expected_ip = 3 }, // jumps
        .{ .cond = .{ .boolean = true }, .expected_ip = 1 }, // falls through
    };

    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;

        const vm: *Vm = try createTestVm(&stack, &frames);
        defer destroyTestVm(vm);

        stack[0] = case.cond;
        vm.sp = 1;
        vm.program = .{ .code = &code };

        try vm.single();
        try t.expectEqual(case.expected_ip, vm.ip);
        try t.expectEqual(0, vm.sp); // condition is popped either way
    }
}

test "vm if_false_goto traps" {
    const t = @import("std").testing;

    const jf: Instruction = .{ .sig = .{ .op = .if_false_goto, .imm = 5 } };
    const code = [_]Instruction{jf};

    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);
    vm.program = .{ .code = &code };

    // empty stack
    vm.ip = 0;
    vm.sp = 0;
    try t.expectError(VmTrapError.StackUnderflow, vm.single());

    // non-boolean conditions: strict, no truthiness
    const non_bools = [_]Value{
        .{ .integer = 0 },
        .{ .integer = 1 },
        .{ .float = 0.0 },
        Value.nilValue(),
    };
    for (non_bools) |cond| {
        vm.ip = 0;
        stack[0] = cond;
        vm.sp = 1;
        try t.expectError(VmTrapError.TypeMismatch, vm.single());
    }

    // false with out-of-bounds target
    vm.ip = 0;
    stack[0] = .{ .boolean = false };
    vm.sp = 1;
    try t.expectError(VmTrapError.IllegalJump, vm.single());
}
