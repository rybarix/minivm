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

    const nop: Instruction = .{ .simple = .{ .op = .nop } };
    const fwd: Instruction = .{ .sig = .{ .op = .goto, .imm = 2 } };
    const back: Instruction = .{ .sig = .{ .op = .goto, .imm = -3 } };

    const programs = [_][]const Instruction{
        // forward past the end: ip after fetch = 2, 2 + 2 = 4 > len 3
        &.{ nop, fwd, nop },
        // backward before the start: ip after fetch = 2, 2 - 3 < 0
        &.{ nop, back, nop },
    };

    // Traps are terminal, so every case gets a fresh VM.
    for (programs) |code| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;

        const vm: *Vm = try createTestVm(&stack, &frames);
        defer destroyTestVm(vm);

        vm.ip = 1;
        vm.program = .{ .code = code };
        try t.expectError(VmTrapError.IllegalJump, vm.single());
    }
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

    const TestCase = struct {
        cond: ?Value, // null = empty stack
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{ .cond = null, .expected = VmTrapError.StackUnderflow },
        // non-boolean conditions: strict, no truthiness
        .{ .cond = .{ .integer = 0 }, .expected = VmTrapError.TypeMismatch },
        .{ .cond = .{ .integer = 1 }, .expected = VmTrapError.TypeMismatch },
        .{ .cond = .{ .float = 0.0 }, .expected = VmTrapError.TypeMismatch },
        .{ .cond = Value.nilValue(), .expected = VmTrapError.TypeMismatch },
        // false with out-of-bounds target
        .{ .cond = .{ .boolean = false }, .expected = VmTrapError.IllegalJump },
    };

    // Traps are terminal, so every case gets a fresh VM.
    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;

        const vm: *Vm = try createTestVm(&stack, &frames);
        defer destroyTestVm(vm);

        vm.program = .{ .code = &code };
        if (case.cond) |cond| {
            stack[0] = cond;
            vm.sp = 1;
        }
        try t.expectError(case.expected, vm.single());
    }
}

test "vm traps are terminal" {
    const t = @import("std").testing;
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    const jf: Instruction = .{ .sig = .{ .op = .if_false_goto, .imm = 0 } };
    const nop: Instruction = .{ .simple = .{ .op = .nop } };

    // | if_false_goto | nop |  with an integer condition -> TypeMismatch
    vm.program = .{ .code = &.{ jf, nop } };
    stack[0] = .{ .integer = 1 };
    vm.sp = 1;
    try t.expectError(VmTrapError.TypeMismatch, vm.single());
    try t.expect(vm.trapped);

    // The next instruction is a valid nop, but the VM must refuse to run it.
    const ip_after_trap = vm.ip;
    try t.expectError(VmTrapError.Trapped, vm.single());
    try t.expectEqual(ip_after_trap, vm.ip);
}

test "vm integer arithmetic edges" {
    const t = @import("std").testing;
    const max = @import("std").math.maxInt(i64);
    const min = @import("std").math.minInt(i64);

    const add: Instruction = .{ .simple = .{ .op = .add } };
    const sub: Instruction = .{ .simple = .{ .op = .sub } };
    const mul: Instruction = .{ .simple = .{ .op = .mul } };
    const div: Instruction = .{ .simple = .{ .op = .div } };

    const TestCase = struct {
        instr: Instruction,
        lhs: i64,
        rhs: i64,
        expected: ?i64, // null = must trap with ArithmeticError
    };
    const cases = [_]TestCase{
        .{ .instr = add, .lhs = max - 1, .rhs = 1, .expected = max },
        .{ .instr = add, .lhs = max, .rhs = 1, .expected = null },
        .{ .instr = sub, .lhs = min + 1, .rhs = 1, .expected = min },
        .{ .instr = sub, .lhs = min, .rhs = 1, .expected = null },
        .{ .instr = mul, .lhs = max, .rhs = 1, .expected = max },
        .{ .instr = mul, .lhs = max, .rhs = 2, .expected = null },
        .{ .instr = mul, .lhs = min, .rhs = -1, .expected = null },
        .{ .instr = div, .lhs = min, .rhs = 1, .expected = min },
        .{ .instr = div, .lhs = min, .rhs = -1, .expected = null },
        .{ .instr = div, .lhs = 1, .rhs = 0, .expected = null },
    };

    // Traps are terminal, so every case gets a fresh VM.
    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;

        const vm: *Vm = try createTestVm(&stack, &frames);
        defer destroyTestVm(vm);

        vm.program = .{ .code = &.{case.instr} };
        stack[0] = .{ .integer = case.lhs };
        stack[1] = .{ .integer = case.rhs };
        vm.sp = 2;

        if (case.expected) |expected| {
            try vm.single();
            try t.expectEqual(1, vm.sp);
            try t.expectEqual(expected, stack[0].integer);
        } else {
            try t.expectError(VmTrapError.ArithmeticError, vm.single());
            try t.expect(vm.trapped);
        }
    }
}

test "vm does nothing after halt" {
    const t = @import("std").testing;
    var stack: [4]Value = undefined;
    var frames: [2]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    const halt: Instruction = .{ .simple = .{ .op = .halt } };

    // | halt |  after it ip == code.len
    // Executing again would trap IllegalIp.
    vm.program = .{ .code = &.{halt} };
    try vm.single();
    try t.expect(vm.halted);

    try vm.single();
    try t.expectEqual(1, vm.ip);
    try t.expect(!vm.trapped);
}
