const internals = @import("./internals.zig");
const Value = @import("./value.zig").Value;

const Vm = internals.Vm;
const Frame = internals.Frame;
const Program = internals.Program;
const Instruction = internals.Instruction;
const VmTrapError = internals.VmTrapError;
const RunError = internals.RunError;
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
    try t.expectEqual(.trapped, vm.state);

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
    const mod: Instruction = .{ .simple = .{ .op = .mod } };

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
        // mod truncates: the sign follows the dividend.
        .{ .instr = mod, .lhs = -7, .rhs = 3, .expected = -1 },
        .{ .instr = mod, .lhs = 7, .rhs = -3, .expected = 1 },
        .{ .instr = mod, .lhs = min, .rhs = -1, .expected = 0 },
        .{ .instr = mod, .lhs = 1, .rhs = 0, .expected = null },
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
            try t.expectEqual(.trapped, vm.state);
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
    try t.expectEqual(.finished, vm.state);

    try vm.single();
    try t.expectEqual(1, vm.ip);
    try t.expectEqual(.finished, vm.state); // still finished, not trapped
}

test "vm call sets up the callee frame" {
    const t = @import("std").testing;
    var stack: [8]Value = undefined;
    var frames: [4]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    const call0: Instruction = .{ .unsig = .{ .op = .call, .imm = 0 } };
    const nop: Instruction = .{ .simple = .{ .op = .nop } };
    const halt: Instruction = .{ .simple = .{ .op = .halt } };

    // | call 0 | halt | nop (fn 0) |
    vm.program = .{
        .code = &.{ call0, halt, nop },
        .functions = &.{
            .{ .entry_ip = 2, .arity = 2, .locals_count = 3, .max_operands = 2, .return_count = 1 },
        },
    };
    // Caller pushed two arguments.
    stack[0] = .{ .integer = 10 };
    stack[1] = .{ .integer = 20 };
    vm.sp = 2;

    try vm.single();

    try t.expectEqual(2, vm.ip); // at the callee's entry
    try t.expectEqual(2, vm.fp); // root + callee
    try t.expectEqual(1, vm.frames[1].return_ip); // back to `halt`
    try t.expectEqual(0, vm.frames[1].base); // args become locals 0 and 1
    try t.expectEqual(10, stack[0].integer);
    try t.expectEqual(20, stack[1].integer);
    try t.expect(stack[2] == .nil); // third local cleared
    try t.expectEqual(3, vm.sp); // empty operand area right after the locals
}

test "vm call traps" {
    const t = @import("std").testing;

    const nop: Instruction = .{ .simple = .{ .op = .nop } };
    const call0: Instruction = .{ .unsig = .{ .op = .call, .imm = 0 } };
    const call1: Instruction = .{ .unsig = .{ .op = .call, .imm = 1 } };
    const call5: Instruction = .{ .unsig = .{ .op = .call, .imm = 5 } };

    const TestCase = struct {
        name: []const u8,
        program: Program,
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{
            .name = "function index out of range",
            .program = .{ .code = &.{call5} },
            .expected = VmTrapError.IllegalFunction,
        },
        .{
            .name = "not enough arguments",
            .program = .{
                .code = &.{ call0, nop },
                .functions = &.{
                    .{ .entry_ip = 1, .arity = 1, .locals_count = 1, .max_operands = 0, .return_count = 0 },
                },
            },
            .expected = VmTrapError.StackUnderflow,
        },
        .{
            // A has 2 locals and an empty operand stack, then calls B(arity 2).
            // B must not receive A's locals as its arguments.
            .name = "arguments never come from the caller's locals",
            .program = .{
                .code = &.{ call0, call1, nop },
                .functions = &.{
                    .{ .entry_ip = 1, .arity = 0, .locals_count = 2, .max_operands = 2, .return_count = 0 },
                    .{ .entry_ip = 2, .arity = 2, .locals_count = 2, .max_operands = 0, .return_count = 0 },
                },
            },
            .expected = VmTrapError.StackUnderflow,
        },
        .{
            .name = "unbounded recursion",
            .program = .{
                .code = &.{call0},
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
                },
            },
            .expected = VmTrapError.FrameOverflow,
        },
    };

    // Traps are terminal, so every case gets a fresh VM.
    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [4]Frame = undefined;

        const vm: *Vm = try createTestVm(&stack, &frames);
        defer destroyTestVm(vm);
        vm.program = case.program;

        const max_steps = 10;
        const err = for (0..max_steps) |_| {
            vm.single() catch |e| break e;
        } else {
            @import("std").debug.print("no trap: {s}\n", .{case.name});
            return error.TestExpectedTrap;
        };
        t.expectEqual(case.expected, err) catch |e| {
            @import("std").debug.print("case: {s}\n", .{case.name});
            return e;
        };
    }
}

test "vm ret hands results back to the caller" {
    const t = @import("std").testing;
    var stack: [8]Value = undefined;
    var frames: [4]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    const call0: Instruction = .{ .unsig = .{ .op = .call, .imm = 0 } };
    const ret: Instruction = .{ .simple = .{ .op = .ret } };
    const halt: Instruction = .{ .simple = .{ .op = .halt } };

    // | call 0 | halt | ret (fn 0) |
    vm.program = .{
        .code = &.{ call0, halt, ret },
        .functions = &.{
            .{ .entry_ip = 2, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 2 },
        },
    };
    stack[0] = .{ .integer = 7 }; // caller operand below the arguments
    stack[1] = .{ .integer = 10 }; // arg 0
    stack[2] = .{ .integer = 20 }; // arg 1
    vm.sp = 3;

    try vm.single(); // call: callee base = 1, locals at 1..3, operands at 3..5

    // The callee leaves two results on its operand stack.
    stack[3] = .{ .integer = 30 };
    stack[4] = .{ .integer = 40 };
    vm.sp = 5;

    try vm.single(); // ret

    try t.expectEqual(1, vm.ip); // back at `halt`
    try t.expectEqual(1, vm.fp);
    try t.expectEqual(3, vm.sp); // 7, 30, 40
    try t.expectEqual(7, stack[0].integer); // untouched
    try t.expectEqual(30, stack[1].integer); // results replaced the arguments
    try t.expectEqual(40, stack[2].integer);
}

test "vm ret traps" {
    const t = @import("std").testing;

    const halt: Instruction = .{ .simple = .{ .op = .halt } };
    const ret: Instruction = .{ .simple = .{ .op = .ret } };
    const call0: Instruction = .{ .unsig = .{ .op = .call, .imm = 0 } };
    const call1: Instruction = .{ .unsig = .{ .op = .call, .imm = 1 } };

    const TestCase = struct {
        name: []const u8,
        program: Program,
        calls: usize, // instructions to run before the callee pushes results
        results: usize, // values the callee leaves on its operand stack
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{
            .name = "fewer results than return_count",
            .program = .{
                .code = &.{ call0, halt, ret },
                .functions = &.{
                    .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 2 },
                },
            },
            .calls = 1,
            .results = 1,
            .expected = VmTrapError.ReturnCountMismatch,
        },
        .{
            .name = "more results than return_count",
            .program = .{
                .code = &.{ call0, halt, ret },
                .functions = &.{
                    .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 },
                },
            },
            .calls = 1,
            .results = 2,
            .expected = VmTrapError.ReturnCountMismatch,
        },
        .{
            // A has room for one operand; B returns three into it.
            .name = "results don't fit the caller's operand area",
            .program = .{
                .code = &.{ call0, call1, ret },
                .functions = &.{
                    .{ .entry_ip = 1, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 },
                    .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 3 },
                },
            },
            .calls = 2,
            .results = 3,
            .expected = VmTrapError.StackOverflow,
        },
    };

    // Traps are terminal, so every case gets a fresh VM.
    for (cases) |case| {
        var stack: [16]Value = undefined;
        var frames: [4]Frame = undefined;

        const vm: *Vm = try createTestVm(&stack, &frames);
        defer destroyTestVm(vm);
        vm.program = case.program;

        for (0..case.calls) |_| try vm.single();
        for (0..case.results) |i| {
            stack[vm.sp] = .{ .integer = @intCast(i) };
            vm.sp += 1;
        }

        t.expectError(case.expected, vm.single()) catch |e| {
            @import("std").debug.print("case: {s}\n", .{case.name});
            return e;
        };
    }
}

test "vm halt inside a call finishes the run" {
    const t = @import("std").testing;
    var stack: [8]Value = undefined;
    var frames: [4]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    const call0: Instruction = .{ .unsig = .{ .op = .call, .imm = 0 } };
    const halt: Instruction = .{ .simple = .{ .op = .halt } };

    // | call 0 | halt (fn 0) |   fn 0 halts while two frames are live
    vm.program = .{
        .code = &.{ call0, halt },
        .functions = &.{
            .{ .entry_ip = 1, .arity = 0, .locals_count = 1, .max_operands = 1, .return_count = 1 },
        },
    };

    try vm.single(); // call
    try t.expectEqual(2, vm.fp);
    try vm.single(); // halt

    try t.expectEqual(.finished, vm.state);
    try t.expectEqual(0, vm.fp); // all frames dropped
    try t.expectEqual(0, vm.results().?.len); // halt has no results
}

test "vm run executes the entry function to completion" {
    const t = @import("std").testing;
    var stack: [8]Value = undefined;
    var frames: [4]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };

    const call1: Instruction = .{ .unsig = .{ .op = .call, .imm = 1 } };
    const ret: Instruction = .{ .simple = .{ .op = .ret } };

    // fn 0 (entry, 2 args): | call 1 | ret |      fn 1: | ret |
    vm.program = .{
        .code = &.{ call1, ret, ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 2, .locals_count = 2, .max_operands = 0, .return_count = 0 },
            .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
        },
    };

    try t.expect(vm.results() == null);
    try vm.run(0, &.{ .{ .integer = 1 }, .{ .boolean = true } });

    try t.expectEqual(.finished, vm.state);
    try t.expectEqual(0, vm.fp);
    try t.expectEqual(0, vm.results().?.len);

    // One run per VM: a second call is rejected and the VM stays finished.
    try t.expectError(RunError.NotReady, vm.run(0, &.{ .{ .integer = 1 }, .{ .integer = 2 } }));
    try t.expectEqual(.finished, vm.state);
}

test "vm run rejects bad input and stays ready" {
    const t = @import("std").testing;

    const ret: Instruction = .{ .simple = .{ .op = .ret } };
    const program: Program = .{
        .code = &.{ret},
        .functions = &.{
            .{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 0, .return_count = 0 },
            .{ .entry_ip = 0, .arity = 9, .locals_count = 9, .max_operands = 0, .return_count = 0 },
        },
    };

    const nine_nils: [9]Value = @splat(Value.nilValue());

    const TestCase = struct {
        name: []const u8,
        index: usize,
        args: []const Value,
        expected: RunError,
    };
    const cases = [_]TestCase{
        .{
            .name = "unknown function",
            .index = 5,
            .args = &.{},
            .expected = RunError.IllegalFunction,
        },
        .{
            .name = "wrong number of arguments",
            .index = 0,
            .args = &.{},
            .expected = RunError.ArityMismatch,
        },
        .{
            .name = "non-scalar argument",
            .index = 0,
            .args = &.{.{ .string = .{ .bytes = "host memory", .hash = 0 } }},
            .expected = RunError.NonScalarArgument,
        },
        .{
            .name = "arguments don't fit the stack",
            .index = 1,
            .args = &nine_nils,
            .expected = RunError.StackOverflow,
        },
    };

    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [4]Frame = undefined;
        var vm = Vm{ .stack = &stack, .frames = &frames, .program = program };

        t.expectError(case.expected, vm.run(case.index, case.args)) catch |e| {
            @import("std").debug.print("case: {s}\n", .{case.name});
            return e;
        };
        try t.expectEqual(.ready, vm.state);
    }
}

test "vm run reports a guest trap" {
    const t = @import("std").testing;
    var stack: [8]Value = undefined;
    var frames: [4]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };

    // Entry function adds with an empty operand stack.
    vm.program = .{
        .code = &.{.{ .simple = .{ .op = .add } }},
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 0 },
        },
    };

    try t.expectError(VmTrapError.StackUnderflow, vm.run(0, &.{}));
    try t.expectEqual(.trapped, vm.state);
    try t.expect(vm.results() == null);
}

test "vm run computes with constants and locals" {
    const t = @import("std").testing;

    const ld0: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 0 } };
    const ld1: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 1 } };
    const st0: Instruction = .{ .unsig = .{ .op = .store_local, .imm = 0 } };
    const k0: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 0 } };
    const k1: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 1 } };
    const add: Instruction = .{ .simple = .{ .op = .add } };
    const mul: Instruction = .{ .simple = .{ .op = .mul } };
    const call1: Instruction = .{ .unsig = .{ .op = .call, .imm = 1 } };
    const ret: Instruction = .{ .simple = .{ .op = .ret } };

    const TestCase = struct {
        name: []const u8,
        program: Program,
        args: []const Value,
        expected: Value,
    };
    const cases = [_]TestCase{
        .{
            // add(a, b) = a + b
            .name = "arguments as locals",
            .program = .{
                .code = &.{ ld0, ld1, add, ret },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1 },
                },
            },
            .args = &.{ .{ .integer = 20 }, .{ .integer = 22 } },
            .expected = .{ .integer = 42 },
        },
        .{
            // main() = add(10, 32)
            .name = "constants as arguments to a guest call",
            .program = .{
                .code = &.{ k0, k1, call1, ret, ld0, ld1, add, ret },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 },
                    .{ .entry_ip = 4, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1 },
                },
                .constants = &.{ .{ .integer = 10 }, .{ .integer = 32 } },
            },
            .args = &.{},
            .expected = .{ .integer = 42 },
        },
        .{
            // main() { x = 7; return x * x }
            .name = "store then load a local",
            .program = .{
                .code = &.{ k0, st0, ld0, ld0, mul, ret },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 2, .return_count = 1 },
                },
                .constants = &.{.{ .integer = 7 }},
            },
            .args = &.{},
            .expected = .{ .integer = 49 },
        },
        .{
            .name = "float constants",
            .program = .{
                .code = &.{ k0, k1, add, ret },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 },
                },
                .constants = &.{ .{ .float = 1.5 }, .{ .float = 2.5 } },
            },
            .args = &.{},
            .expected = .{ .float = 4.0 },
        },
    };

    for (cases) |case| {
        var stack: [16]Value = undefined;
        var frames: [4]Frame = undefined;
        var vm = Vm{ .stack = &stack, .frames = &frames, .program = case.program };

        vm.run(0, case.args) catch |e| {
            @import("std").debug.print("case: {s}\n", .{case.name});
            return e;
        };
        const r = vm.results().?;
        try t.expectEqual(1, r.len);
        try t.expect(r[0].equal(case.expected));
    }
}

test "vm constants and locals traps" {
    const t = @import("std").testing;

    const k0: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 0 } };
    const k3: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 3 } };
    const ld1: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 1 } };
    const st0: Instruction = .{ .unsig = .{ .op = .store_local, .imm = 0 } };

    // Every case runs as an entry function with one local and room for
    // one operand.
    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        constants: []const Value,
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{
            .name = "constant index out of range",
            .code = &.{k3},
            .constants = &.{.{ .integer = 1 }},
            .expected = VmTrapError.IllegalConstant,
        },
        .{
            .name = "non-scalar constant",
            .code = &.{k0},
            .constants = &.{.{ .string = .{ .bytes = "host memory", .hash = 0 } }},
            .expected = VmTrapError.IllegalConstant,
        },
        .{
            .name = "push beyond max_operands",
            .code = &.{ k0, k0 },
            .constants = &.{.{ .integer = 1 }},
            .expected = VmTrapError.StackOverflow,
        },
        .{
            .name = "load a local outside the frame",
            .code = &.{ld1},
            .constants = &.{},
            .expected = VmTrapError.IllegalLocal,
        },
        .{
            .name = "store with an empty operand stack",
            .code = &.{st0},
            .constants = &.{},
            .expected = VmTrapError.StackUnderflow,
        },
    };

    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;
        var vm = Vm{
            .stack = &stack,
            .frames = &frames,
            .program = .{
                .code = case.code,
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 1, .return_count = 0 },
                },
                .constants = case.constants,
            },
        };

        t.expectError(case.expected, vm.run(0, &.{})) catch |e| {
            @import("std").debug.print("case: {s}\n", .{case.name});
            return e;
        };
        try t.expectEqual(.trapped, vm.state);
    }
}

test "vm comparisons" {
    const t = @import("std").testing;
    const nan = @import("std").math.nan(f64);

    const eq: Instruction = .{ .simple = .{ .op = .eq } };
    const ne: Instruction = .{ .simple = .{ .op = .ne } };
    const lt: Instruction = .{ .simple = .{ .op = .lt } };
    const le: Instruction = .{ .simple = .{ .op = .le } };
    const gt: Instruction = .{ .simple = .{ .op = .gt } };
    const ge: Instruction = .{ .simple = .{ .op = .ge } };
    const ld0: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 0 } };
    const ld1: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 1 } };
    const ret: Instruction = .{ .simple = .{ .op = .ret } };

    const TestCase = struct {
        instr: Instruction,
        lhs: Value,
        rhs: Value,
        expected: ?bool, // null = must trap with TypeMismatch
    };
    const cases = [_]TestCase{
        .{ .instr = lt, .lhs = .{ .integer = 1 }, .rhs = .{ .integer = 2 }, .expected = true },
        .{ .instr = le, .lhs = .{ .integer = 2 }, .rhs = .{ .integer = 2 }, .expected = true },
        .{ .instr = gt, .lhs = .{ .integer = 1 }, .rhs = .{ .integer = 2 }, .expected = false },
        .{ .instr = ge, .lhs = .{ .integer = 2 }, .rhs = .{ .integer = 2 }, .expected = true },
        .{ .instr = lt, .lhs = .{ .float = 1.5 }, .rhs = .{ .float = 2.5 }, .expected = true },
        .{ .instr = eq, .lhs = .{ .integer = 3 }, .rhs = .{ .integer = 3 }, .expected = true },
        .{ .instr = ne, .lhs = .{ .integer = 3 }, .rhs = .{ .integer = 3 }, .expected = false },
        // eq/ne never trap: different types are unequal.
        .{ .instr = eq, .lhs = .{ .integer = 1 }, .rhs = .{ .float = 1.0 }, .expected = false },
        .{ .instr = ne, .lhs = .{ .integer = 1 }, .rhs = .{ .boolean = true }, .expected = true },
        .{ .instr = eq, .lhs = Value.nilValue(), .rhs = Value.nilValue(), .expected = true },
        // IEEE 754: NaN is unordered, so !(a < b) is not a >= b.
        .{ .instr = eq, .lhs = .{ .float = nan }, .rhs = .{ .float = nan }, .expected = false },
        .{ .instr = ne, .lhs = .{ .float = nan }, .rhs = .{ .float = nan }, .expected = true },
        .{ .instr = lt, .lhs = .{ .float = nan }, .rhs = .{ .float = 1.0 }, .expected = false },
        .{ .instr = ge, .lhs = .{ .float = nan }, .rhs = .{ .float = 1.0 }, .expected = false },
        // Ordering is only int/int and float/float.
        .{ .instr = lt, .lhs = .{ .integer = 1 }, .rhs = .{ .float = 2.5 }, .expected = null },
        .{ .instr = lt, .lhs = .{ .boolean = false }, .rhs = .{ .boolean = true }, .expected = null },
        .{ .instr = le, .lhs = Value.nilValue(), .rhs = Value.nilValue(), .expected = null },
    };

    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;
        var vm = Vm{ .stack = &stack, .frames = &frames, .program = .{
            .code = &.{ ld0, ld1, case.instr, ret },
            .functions = &.{
                .{ .entry_ip = 0, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1 },
            },
        } };

        if (case.expected) |expected| {
            try vm.run(0, &.{ case.lhs, case.rhs });
            const r = vm.results().?;
            try t.expectEqual(1, r.len);
            try t.expectEqual(expected, r[0].boolean);
        } else {
            try t.expectError(VmTrapError.TypeMismatch, vm.run(0, &.{ case.lhs, case.rhs }));
            try t.expectEqual(.trapped, vm.state);
        }
    }
}

test "vm comparison drives if_false_goto" {
    const t = @import("std").testing;

    // max(a, b) { if (a > b) return a; return b }
    const program: Program = .{
        .code = &.{
            .{ .unsig = .{ .op = .load_local, .imm = 0 } }, // 0
            .{ .unsig = .{ .op = .load_local, .imm = 1 } }, // 1
            .{ .simple = .{ .op = .gt } }, // 2
            .{ .sig = .{ .op = .if_false_goto, .imm = 2 } }, // 3 -> 6
            .{ .unsig = .{ .op = .load_local, .imm = 0 } }, // 4
            .{ .simple = .{ .op = .ret } }, // 5
            .{ .unsig = .{ .op = .load_local, .imm = 1 } }, // 6
            .{ .simple = .{ .op = .ret } }, // 7
        },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1 },
        },
    };

    const cases = [_][3]i64{ .{ 7, 3, 7 }, .{ 3, 7, 7 }, .{ 5, 5, 5 } };
    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;
        var vm = Vm{ .stack = &stack, .frames = &frames, .program = program };

        try vm.run(0, &.{ .{ .integer = case[0] }, .{ .integer = case[1] } });
        const r = vm.results().?;
        try t.expectEqual(1, r.len);
        try t.expectEqual(case[2], r[0].integer);
    }
}

test "vm bitwise ops and integer-only traps" {
    const t = @import("std").testing;

    const mod: Instruction = .{ .simple = .{ .op = .mod } };
    const band: Instruction = .{ .simple = .{ .op = .band } };
    const bor: Instruction = .{ .simple = .{ .op = .bor } };
    const bxor: Instruction = .{ .simple = .{ .op = .bxor } };
    const ld0: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 0 } };
    const ld1: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 1 } };
    const ret: Instruction = .{ .simple = .{ .op = .ret } };

    const TestCase = struct {
        instr: Instruction,
        lhs: Value,
        rhs: Value,
        expected: ?i64, // null = must trap with TypeMismatch
    };
    const cases = [_]TestCase{
        .{ .instr = band, .lhs = .{ .integer = 0b1100 }, .rhs = .{ .integer = 0b1010 }, .expected = 0b1000 },
        .{ .instr = bor, .lhs = .{ .integer = 0b1100 }, .rhs = .{ .integer = 0b1010 }, .expected = 0b1110 },
        .{ .instr = bxor, .lhs = .{ .integer = 0b1100 }, .rhs = .{ .integer = 0b1010 }, .expected = 0b0110 },
        // Two's complement: x ^ -1 is bitwise not.
        .{ .instr = bxor, .lhs = .{ .integer = 5 }, .rhs = .{ .integer = -1 }, .expected = -6 },
        .{ .instr = mod, .lhs = .{ .float = 5.5 }, .rhs = .{ .float = 2.0 }, .expected = null },
        .{ .instr = band, .lhs = .{ .float = 1.0 }, .rhs = .{ .float = 1.0 }, .expected = null },
        .{ .instr = bor, .lhs = .{ .boolean = true }, .rhs = .{ .boolean = false }, .expected = null },
        .{ .instr = bxor, .lhs = .{ .integer = 1 }, .rhs = .{ .float = 1.0 }, .expected = null },
    };

    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;
        var vm = Vm{ .stack = &stack, .frames = &frames, .program = .{
            .code = &.{ ld0, ld1, case.instr, ret },
            .functions = &.{
                .{ .entry_ip = 0, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1 },
            },
        } };

        if (case.expected) |expected| {
            try vm.run(0, &.{ case.lhs, case.rhs });
            const r = vm.results().?;
            try t.expectEqual(1, r.len);
            try t.expectEqual(expected, r[0].integer);
        } else {
            try t.expectError(VmTrapError.TypeMismatch, vm.run(0, &.{ case.lhs, case.rhs }));
            try t.expectEqual(.trapped, vm.state);
        }
    }
}

test "vm unknown opcode traps" {
    const t = @import("std").testing;

    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .program = .{
        .code = &.{.{ .raw = 0xFF }}, // opcode byte 0xFF, not in the enum
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
        },
    } };

    try t.expectError(VmTrapError.IllegalInstruction, vm.run(0, &.{}));
    try t.expectEqual(.trapped, vm.state);
}
