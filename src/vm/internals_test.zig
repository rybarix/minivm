//! Guest-visible behaviour, tested only through the public API: build a
//! Program, `run` it, check `results` or the trap. Tests that need to look
//! inside the VM (frame layout, operand stack views) live in internals.zig.

const std = @import("std");
const t = std.testing;

const internals = @import("./internals.zig");
const Value = @import("./value.zig").Value;
const heap_mod = @import("./heap.zig");
const Heap = heap_mod.Heap;
const Vm = internals.Vm;
const Frame = internals.Frame;
const Program = internals.Program;
const Instruction = internals.Instruction;
const VmTrapError = internals.VmTrapError;
const RunError = internals.RunError;
const LoadError = internals.LoadError;
const loadProgram = internals.loadProgram;

// Instructions shared by the tests.
const nop: Instruction = .{ .simple = .{ .op = .nop } };
const halt: Instruction = .{ .simple = .{ .op = .halt } };
const ret: Instruction = .{ .simple = .{ .op = .ret } };
const ld0: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 0 } };
const ld1: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 1 } };
const ld2: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 2 } };
const st0: Instruction = .{ .unsig = .{ .op = .store_local, .imm = 0 } };
const st1: Instruction = .{ .unsig = .{ .op = .store_local, .imm = 1 } };
const st2: Instruction = .{ .unsig = .{ .op = .store_local, .imm = 2 } };
const k0: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 0 } };
const k1: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 1 } };
const k2: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 2 } };
const k3: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 3 } };
const k4: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 4 } };
const k5: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 5 } };
const call0: Instruction = .{ .unsig = .{ .op = .call, .imm = 0 } };
const call1: Instruction = .{ .unsig = .{ .op = .call, .imm = 1 } };
const call2: Instruction = .{ .unsig = .{ .op = .call, .imm = 2 } };

/// Runs function 0 of `program` on a fresh VM and expects it to finish
/// with exactly `expected` as results. Runs it twice: normally, and in GC
/// stress mode, which catches a ref an instruction forgot to keep rooted.
fn expectRun(program: Program, args: []const Value, expected: []const Value) !void {
    try expectRunOnce(program, args, expected, false);
    expectRunOnce(program, args, expected, true) catch |e| {
        std.debug.print("in GC stress mode\n", .{});
        return e;
    };
}

fn expectRunOnce(program: Program, args: []const Value, expected: []const Value, gc_stress: bool) !void {
    var stack: [16]Value = undefined;
    var frames: [4]Frame = undefined;
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .heap = Heap.init(&memory), .program = try loadProgram(program), .gc_stress = gc_stress };

    try vm.run(0, args);
    const r = vm.results().?;
    try t.expectEqual(expected.len, r.len);
    for (expected, r) |want, got| {
        if (!want.equal(got)) {
            std.debug.print("expected {any}, got {any}\n", .{ want, got });
            return error.TestUnexpectedResult;
        }
    }
}

/// Runs function 0 of `program` on a fresh VM and expects it to trap.
/// Like expectRun, runs it normally and in GC stress mode.
fn expectTrap(program: Program, args: []const Value, expected: VmTrapError) !void {
    try expectTrapOnce(program, args, expected, false);
    expectTrapOnce(program, args, expected, true) catch |e| {
        std.debug.print("in GC stress mode\n", .{});
        return e;
    };
}

fn expectTrapOnce(program: Program, args: []const Value, expected: VmTrapError, gc_stress: bool) !void {
    var stack: [16]Value = undefined;
    var frames: [4]Frame = undefined;
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .heap = Heap.init(&memory), .program = try loadProgram(program), .gc_stress = gc_stress };

    try t.expectError(expected, vm.run(0, args));
    try t.expectEqual(.trapped, vm.state);
    try t.expect(vm.results() == null);
}

/// Runs `fn(a, b) { return a <instr> b }` on a fresh VM.
fn runBinary(instr: Instruction, lhs: Value, rhs: Value) (LoadError || RunError)!Value {
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .program = try loadProgram(.{
        .code = &.{ ld0, ld1, instr, ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1 },
        },
    }) };

    try vm.run(0, &.{ lhs, rhs });
    return vm.results().?[0];
}

/// Prints the case name when a table-driven case fails.
fn failed(name: []const u8, err: anyerror) anyerror {
    std.debug.print("case: {s}\n", .{name});
    return err;
}

// --- run lifecycle ---

test "vm run executes the entry function to completion" {
    var stack: [8]Value = undefined;
    var frames: [4]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };

    // fn 0 (entry, 2 args): | call 1 | ret |      fn 1: | ret |
    vm.program = try loadProgram(.{
        .code = &.{ call1, ret, ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 2, .locals_count = 2, .max_operands = 0, .return_count = 0 },
            .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
        },
    });

    try t.expect(vm.results() == null);
    try vm.run(0, &.{ .{ .integer = 1 }, .{ .boolean = true } });

    try t.expectEqual(.finished, vm.state);
    try t.expectEqual(0, vm.fp);
    try t.expectEqual(0, vm.results().?.len);

    // A finished VM runs again.
    try vm.run(0, &.{ .{ .integer = 1 }, .{ .integer = 2 } });
    try t.expectEqual(.finished, vm.state);
}

test "vm run rejects bad input and stays ready" {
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
            .name = "made-up array argument",
            .index = 0,
            .args = &.{.{ .array = heap_mod.Ref.toRef(8) }},
            .expected = RunError.IllegalRef,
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
        var vm = Vm{ .stack = &stack, .frames = &frames, .program = try loadProgram(program) };

        t.expectError(case.expected, vm.run(case.index, case.args)) catch |e|
            return failed(case.name, e);
        try t.expectEqual(.ready, vm.state);
    }
}

test "vm traps are terminal" {
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };

    // Entry function adds with an empty operand stack.
    vm.program = try loadProgram(.{
        .code = &.{ .{ .simple = .{ .op = .add } }, nop },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 0 },
        },
    });

    try t.expectError(VmTrapError.StackUnderflow, vm.run(0, &.{}));
    try t.expectEqual(.trapped, vm.state);
    try t.expect(vm.results() == null);

    // The next instruction is a valid nop, but the VM must refuse to go on.
    const ip_after_trap = vm.ip;
    try t.expectError(RunError.NotReady, vm.run(0, &.{}));
    try t.expectEqual(.trapped, vm.state);
    try t.expectEqual(ip_after_trap, vm.ip);
}

test "vm trap reports the faulting instruction" {
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };

    // f() { return g() }   g() adds with an empty operand stack at ip 3.
    vm.program = try loadProgram(.{
        .code = &.{ call1, ret, nop, .{ .simple = .{ .op = .add } } },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
            .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 },
        },
    });

    try t.expect(vm.trapIp() == null);
    try t.expectError(VmTrapError.StackUnderflow, vm.run(0, &.{}));
    try t.expectEqual(3, vm.trapIp().?);
}

test "vm traps when fuel runs out" {
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .fuel = 10 };

    // f() { nop; loop: goto loop }
    vm.program = try loadProgram(.{
        .code = &.{ nop, .{ .sig = .{ .op = .goto, .imm = -1 } } },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
        },
    });

    try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{}));
    try t.expectEqual(.trapped, vm.state);
    try t.expectEqual(0, vm.fuel);
    try t.expectEqual(1, vm.trapIp().?); // the goto that had no fuel left
}

test "vm with exactly enough fuel finishes" {
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .fuel = 3 };

    vm.program = try loadProgram(.{
        .code = &.{ nop, nop, halt },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
        },
    });

    try vm.run(0, &.{});
    try t.expectEqual(.finished, vm.state);
    try t.expectEqual(0, vm.fuel);
}

test "vm unknown opcode traps" {
    try expectTrap(.{
        .code = &.{.{ .raw = 0xFF }}, // opcode byte 0xFF, not in the enum
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
        },
    }, &.{}, VmTrapError.IllegalInstruction);
}

test "loadProgram rejects malformed programs" {
    // Only a 64-bit usize can describe code longer than the u32 ip reaches.
    if (@sizeOf(usize) > 4) {
        // Never read: loadProgram rejects it on length alone.
        const one = [_]Instruction{nop};
        const too_long = @as([*]const Instruction, &one)[0 .. @as(usize, std.math.maxInt(u32)) + 1];
        try t.expectError(LoadError.ProgramTooLarge, loadProgram(.{ .code = too_long }));
    }

    const TestCase = struct {
        name: []const u8,
        program: Program,
        expected: LoadError,
    };
    const cases = [_]TestCase{
        .{
            .name = "entry_ip at the end of the code",
            .program = .{
                .code = &.{ret},
                .functions = &.{
                    .{ .entry_ip = 1, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
                },
            },
            .expected = LoadError.InvalidFunction,
        },
        .{
            .name = "more arguments than locals",
            .program = .{
                .code = &.{ret},
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 2, .locals_count = 1, .max_operands = 0, .return_count = 0 },
                },
            },
            .expected = LoadError.InvalidFunction,
        },
        .{
            .name = "non-scalar constant",
            .program = .{
                .code = &.{ret},
                .constants = &.{.{ .array = heap_mod.Ref.toRef(8) }},
            },
            .expected = LoadError.InvalidConstant,
        },
    };

    for (cases) |case| {
        t.expectError(case.expected, loadProgram(case.program)) catch |e| return failed(case.name, e);
    }
}

// --- control flow ---

test "vm goto jumps forward and backward" {
    const fwd: Instruction = .{ .sig = .{ .op = .goto, .imm = 2 } };
    const back: Instruction = .{ .sig = .{ .op = .goto, .imm = -3 } };

    // 0: goto +2  -> ip after fetch 1, 1 + 2 = 3
    // 1: k0
    // 2: ret
    // 3: goto -3  -> ip after fetch 4, 4 - 3 = 1
    try expectRun(.{
        .code = &.{ fwd, k0, ret, back },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
        },
        .constants = &.{.{ .integer = 42 }},
    }, &.{}, &.{.{ .integer = 42 }});
}

test "vm goto out of bounds traps" {
    const fwd: Instruction = .{ .sig = .{ .op = .goto, .imm = 2 } };
    const back: Instruction = .{ .sig = .{ .op = .goto, .imm = -3 } };

    const programs = [_][]const Instruction{
        // forward past the end: ip after fetch = 2, 2 + 2 = 4 > len 3
        &.{ nop, fwd, nop },
        // backward before the start: ip after fetch = 2, 2 - 3 < 0
        &.{ nop, back, nop },
    };

    for (programs) |code| {
        try expectTrap(.{
            .code = code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
            },
        }, &.{}, VmTrapError.IllegalJump);
    }
}

test "vm if_false_goto" {
    const jf: Instruction = .{ .sig = .{ .op = .if_false_goto, .imm = 2 } };

    // f(cond) { if (cond) return 1; return 2 }
    // ret requires exactly one operand, so this also checks that the
    // condition is popped on both paths.
    const program: Program = .{
        .code = &.{
            ld0, // 0
            jf, // 1 -> 4
            k0, // 2
            ret, // 3
            k1, // 4
            ret, // 5
        },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 1 },
        },
        .constants = &.{ .{ .integer = 1 }, .{ .integer = 2 } },
    };

    try expectRun(program, &.{.{ .boolean = true }}, &.{.{ .integer = 1 }}); // falls through
    try expectRun(program, &.{.{ .boolean = false }}, &.{.{ .integer = 2 }}); // jumps
}

test "vm if_false_goto traps" {
    const jf: Instruction = .{ .sig = .{ .op = .if_false_goto, .imm = 5 } };

    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        cond: Value,
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        // The argument is a local, the operand stack is empty.
        .{ .name = "no condition", .code = &.{jf}, .cond = .{ .boolean = false }, .expected = VmTrapError.StackUnderflow },
        // Strict booleans, no truthiness.
        .{ .name = "integer 0", .code = &.{ ld0, jf }, .cond = .{ .integer = 0 }, .expected = VmTrapError.TypeMismatch },
        .{ .name = "integer 1", .code = &.{ ld0, jf }, .cond = .{ .integer = 1 }, .expected = VmTrapError.TypeMismatch },
        .{ .name = "float 0.0", .code = &.{ ld0, jf }, .cond = .{ .float = 0.0 }, .expected = VmTrapError.TypeMismatch },
        .{ .name = "nil", .code = &.{ ld0, jf }, .cond = Value.nilValue(), .expected = VmTrapError.TypeMismatch },
        .{ .name = "false, target out of bounds", .code = &.{ ld0, jf }, .cond = .{ .boolean = false }, .expected = VmTrapError.IllegalJump },
    };

    for (cases) |case| {
        expectTrap(.{
            .code = case.code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 0 },
            },
        }, &.{case.cond}, case.expected) catch |e| return failed(case.name, e);
    }
}

test "vm comparison drives if_false_goto" {
    const gt: Instruction = .{ .simple = .{ .op = .gt } };
    const jf: Instruction = .{ .sig = .{ .op = .if_false_goto, .imm = 2 } };

    // max(a, b) { if (a > b) return a; return b }
    const program: Program = .{
        .code = &.{
            ld0, // 0
            ld1, // 1
            gt, // 2
            jf, // 3 -> 6
            ld0, // 4
            ret, // 5
            ld1, // 6
            ret, // 7
        },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1 },
        },
    };

    const cases = [_][3]i64{ .{ 7, 3, 7 }, .{ 3, 7, 7 }, .{ 5, 5, 5 } };
    for (cases) |case| {
        try expectRun(program, &.{ .{ .integer = case[0] }, .{ .integer = case[1] } }, &.{.{ .integer = case[2] }});
    }
}

// --- calls and returns ---

test "vm call charges a fuel per local it clears" {
    // main() { f(0); f(0); halt }   f(a) { var b, c, d, e }: clears 4 locals.
    const program: Program = .{
        .code = &.{ k0, call1, k0, call1, halt, ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 },
            .{ .entry_ip = 5, .arity = 1, .locals_count = 5, .max_operands = 0, .return_count = 0 },
        },
        .constants = &.{.{ .integer = 0 }},
    };
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;

    // 7 instructions and 2 * 4 cleared locals.
    var vm = Vm{ .stack = &stack, .frames = &frames, .fuel = 15, .program = try loadProgram(program) };
    try vm.run(0, &.{});
    try t.expectEqual(0, vm.fuel);

    // The first call has 3 fuel left for its 4 locals: it traps before
    // pushing the frame.
    vm = .{ .stack = &stack, .frames = &frames, .fuel = 5, .program = try loadProgram(program) };
    try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{}));
    try t.expectEqual(0, vm.fuel);
    try t.expectEqual(1, vm.trapIp().?);
    try t.expectEqual(1, vm.fp);
}

test "vm entry frame that can't be pushed traps at its first instruction" {
    // f0() {}   f1(a) { var b..i }: 9 locals, more than the stack holds.
    const program: Program = .{
        .code = &.{ ret, nop, ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
            .{ .entry_ip = 2, .arity = 1, .locals_count = 9, .max_operands = 0, .return_count = 0 },
            .{ .entry_ip = 2, .arity = 0, .locals_count = 3, .max_operands = 0, .return_count = 0 },
        },
    };
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;

    // After a finished run, the argument would have taken the place of its
    // results: a trap, so `results` doesn't hand it back as one.
    var vm = Vm{ .stack = &stack, .frames = &frames, .program = try loadProgram(program) };
    try vm.run(0, &.{});
    try t.expectError(VmTrapError.StackOverflow, vm.run(1, &.{.{ .integer = 7 }}));
    try t.expectEqual(.trapped, vm.state);
    try t.expect(vm.results() == null);
    try t.expectEqual(2, vm.trapIp().?);

    // No fuel to clear the entry frame's locals: the same trap as no fuel
    // for its first instruction.
    vm = .{ .stack = &stack, .frames = &frames, .fuel = 2, .program = try loadProgram(program) };
    try t.expectError(VmTrapError.OutOfFuel, vm.run(2, &.{}));
    try t.expectEqual(.trapped, vm.state);
    try t.expectEqual(0, vm.fuel);
    try t.expectEqual(2, vm.trapIp().?);
}

test "vm call passes arguments and clears the other locals" {
    // main() { fill(); return id3(10, 20) }
    // fill() leaves 99s in the slots id3's locals reuse later.
    // id3(a, b) { var c; return a, b, c }
    try expectRun(.{
        .code = &.{
            call2, k0, k1, call1, ret, // 0..4  main
            ld0, ld1, ld2, ret, // 5..8  id3
            k2, st0, k2, st1, k2, st2, ret, // 9..15 fill
        },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 3 },
            .{ .entry_ip = 5, .arity = 2, .locals_count = 3, .max_operands = 3, .return_count = 3 },
            .{ .entry_ip = 9, .arity = 0, .locals_count = 3, .max_operands = 1, .return_count = 0 },
        },
        .constants = &.{ .{ .integer = 10 }, .{ .integer = 20 }, .{ .integer = 99 } },
    }, &.{}, &.{ .{ .integer = 10 }, .{ .integer = 20 }, Value.nilValue() });
}

test "vm call traps" {
    const call5: Instruction = .{ .unsig = .{ .op = .call, .imm = 5 } };

    const TestCase = struct {
        name: []const u8,
        program: Program,
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{
            .name = "function index out of range",
            .program = .{
                .code = &.{call5},
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
                },
            },
            .expected = VmTrapError.IllegalFunction,
        },
        .{
            .name = "not enough arguments",
            .program = .{
                .code = &.{ call1, nop },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 },
                    .{ .entry_ip = 1, .arity = 1, .locals_count = 1, .max_operands = 0, .return_count = 0 },
                },
            },
            .expected = VmTrapError.StackUnderflow,
        },
        .{
            // main has 2 locals and an empty operand stack, then calls f(arity 2).
            // f must not receive main's locals as its arguments.
            .name = "arguments never come from the caller's locals",
            .program = .{
                .code = &.{ call1, nop },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 2, .max_operands = 2, .return_count = 0 },
                    .{ .entry_ip = 1, .arity = 2, .locals_count = 2, .max_operands = 0, .return_count = 0 },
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

    for (cases) |case| {
        expectTrap(case.program, &.{}, case.expected) catch |e| return failed(case.name, e);
    }
}

test "vm ret hands results back to the caller" {
    // main() { return 7, pair(10, 20) }
    // pair(a, b) { return 30, 40 }
    // The results replace pair's arguments; 7 below them is untouched.
    try expectRun(.{
        .code = &.{
            k0, k1, k2, call1, ret, // 0..4 main
            k3, k4, ret, // 5..7 pair
        },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 3 },
            .{ .entry_ip = 5, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 2 },
        },
        .constants = &.{ .{ .integer = 7 }, .{ .integer = 10 }, .{ .integer = 20 }, .{ .integer = 30 }, .{ .integer = 40 } },
    }, &.{}, &.{ .{ .integer = 7 }, .{ .integer = 30 }, .{ .integer = 40 } });
}

test "vm ret traps" {
    const TestCase = struct {
        name: []const u8,
        program: Program,
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{
            .name = "fewer results than return_count",
            .program = .{
                .code = &.{ call1, ret, k0, ret },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 2 },
                    .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 2 },
                },
                .constants = &.{.{ .integer = 1 }},
            },
            .expected = VmTrapError.ReturnCountMismatch,
        },
        .{
            .name = "more results than return_count",
            .program = .{
                .code = &.{ call1, ret, k0, k0, ret },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
                    .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 },
                },
                .constants = &.{.{ .integer = 1 }},
            },
            .expected = VmTrapError.ReturnCountMismatch,
        },
        .{
            // main has room for one operand; f returns three into it.
            .name = "results don't fit the caller's operand area",
            .program = .{
                .code = &.{ call1, ret, k0, k0, k0, ret },
                .functions = &.{
                    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
                    .{ .entry_ip = 2, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 3 },
                },
                .constants = &.{.{ .integer = 1 }},
            },
            .expected = VmTrapError.StackOverflow,
        },
    };

    for (cases) |case| {
        expectTrap(case.program, &.{}, case.expected) catch |e| return failed(case.name, e);
    }
}

test "vm halt inside a call finishes the run" {
    // main() { return f() }   f() halts while two frames are live.
    try expectRun(.{
        .code = &.{ call1, ret, halt },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
            .{ .entry_ip = 2, .arity = 0, .locals_count = 1, .max_operands = 1, .return_count = 1 },
        },
    }, &.{}, &.{}); // halt has no results
}

// --- constants and locals ---

test "vm run computes with constants and locals" {
    const add: Instruction = .{ .simple = .{ .op = .add } };
    const mul: Instruction = .{ .simple = .{ .op = .mul } };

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
        expectRun(case.program, case.args, &.{case.expected}) catch |e| return failed(case.name, e);
    }
}

test "vm constants and locals traps" {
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
        expectTrap(.{
            .code = case.code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 1, .return_count = 0 },
            },
            .constants = case.constants,
        }, &.{}, case.expected) catch |e| return failed(case.name, e);
    }
}

// --- arithmetic, bitwise, comparisons ---

test "vm integer arithmetic edges" {
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);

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

    for (cases) |case| {
        const result = runBinary(case.instr, .{ .integer = case.lhs }, .{ .integer = case.rhs });
        if (case.expected) |expected| {
            try t.expectEqual(expected, (try result).integer);
        } else {
            try t.expectError(VmTrapError.ArithmeticError, result);
        }
    }
}

test "vm bitwise ops and integer-only traps" {
    const mod: Instruction = .{ .simple = .{ .op = .mod } };
    const band: Instruction = .{ .simple = .{ .op = .band } };
    const bor: Instruction = .{ .simple = .{ .op = .bor } };
    const bxor: Instruction = .{ .simple = .{ .op = .bxor } };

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
        const result = runBinary(case.instr, case.lhs, case.rhs);
        if (case.expected) |expected| {
            try t.expectEqual(expected, (try result).integer);
        } else {
            try t.expectError(VmTrapError.TypeMismatch, result);
        }
    }
}

test "vm comparisons" {
    const nan = std.math.nan(f64);

    const eq: Instruction = .{ .simple = .{ .op = .eq } };
    const ne: Instruction = .{ .simple = .{ .op = .ne } };
    const lt: Instruction = .{ .simple = .{ .op = .lt } };
    const le: Instruction = .{ .simple = .{ .op = .le } };
    const gt: Instruction = .{ .simple = .{ .op = .gt } };
    const ge: Instruction = .{ .simple = .{ .op = .ge } };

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
        const result = runBinary(case.instr, case.lhs, case.rhs);
        if (case.expected) |expected| {
            try t.expectEqual(expected, (try result).boolean);
        } else {
            try t.expectError(VmTrapError.TypeMismatch, result);
        }
    }
}

// --- arrays ---

const length: Instruction = .{ .simple = .{ .op = .len } };
const array_get: Instruction = .{ .simple = .{ .op = .array_get } };
const array_set: Instruction = .{ .simple = .{ .op = .array_set } };
const array_push: Instruction = .{ .simple = .{ .op = .array_push } };
const array_pop: Instruction = .{ .simple = .{ .op = .array_pop } };

fn arrayNew(capacity: u24) Instruction {
    return .{ .unsig = .{ .op = .array_new, .imm = capacity } };
}

test "vm array_new and length" {
    const eq: Instruction = .{ .simple = .{ .op = .eq } };

    // 1 local, room for 2 operands, 1 result.
    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        expected: Value,
    };
    const cases = [_]TestCase{
        .{
            .name = "a new array is empty",
            .code = &.{ arrayNew(0), length, ret },
            .expected = .{ .integer = 0 },
        },
        .{
            .name = "capacity is room, not length",
            .code = &.{ arrayNew(5), length, ret },
            .expected = .{ .integer = 0 },
        },
        .{
            .name = "an array equals itself",
            .code = &.{ arrayNew(0), st0, ld0, ld0, eq, ret },
            .expected = .{ .boolean = true },
        },
        .{
            .name = "two new arrays are distinct",
            .code = &.{ arrayNew(0), arrayNew(0), eq, ret },
            .expected = .{ .boolean = false },
        },
    };

    for (cases) |case| {
        expectRun(.{
            .code = case.code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 2, .return_count = 1 },
            },
        }, &.{}, &.{case.expected}) catch |e| return failed(case.name, e);
    }
}

test "vm array_new and length traps" {
    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{
            .name = "array larger than the heap",
            .code = &.{arrayNew(std.math.maxInt(u24))},
            .expected = VmTrapError.HeapExhausted,
        },
        .{
            .name = "length of a non-array",
            .code = &.{ k0, length },
            .expected = VmTrapError.TypeMismatch,
        },
    };

    for (cases) |case| {
        expectTrap(.{
            .code = case.code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 },
            },
            .constants = &.{.{ .integer = 1 }},
        }, &.{}, case.expected) catch |e| return failed(case.name, e);
    }
}

test "vm without a heap traps on allocation" {
    var stack: [4]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .program = try loadProgram(.{
        .code = &.{arrayNew(0)},
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 },
        },
    }) };

    try t.expectError(VmTrapError.HeapExhausted, vm.run(0, &.{}));
}

test "vm arrays cross run as arguments and results" {
    // fn(a) { b = [len(a), a], return b }
    for ([_]bool{ false, true }) |gc_stress| {
        var stack: [16]Value = undefined;
        var frames: [4]Frame = undefined;
        var memory: [512]u8 align(heap_mod.alignment) = undefined;
        var vm = Vm{ .stack = &stack, .frames = &frames, .heap = Heap.init(&memory), .gc_stress = gc_stress, .program = try loadProgram(.{
            .code = &.{ arrayNew(2), st1, ld1, ld0, length, array_push, ld1, ld0, array_push, ld1, ret },
            .functions = &.{
                .{ .entry_ip = 0, .arity = 1, .locals_count = 2, .max_operands = 3, .return_count = 1 },
            },
        }) };

        // The host builds the argument before the run, plus garbage that
        // stress mode collects. The argument is rooted from `run` on.
        const a = try vm.arrayNew(2);
        try vm.arrayPush(a, .{ .integer = 7 });
        try vm.arrayPush(a, .{ .integer = 8 });
        _ = try vm.arrayNew(4);

        try vm.run(0, &.{.{ .array = a }});
        const r = vm.results().?;
        try t.expectEqual(1, r.len);
        const b = r[0].array;
        try t.expectEqual(2, try vm.arrayLen(b));
        try t.expect((try vm.arrayGet(b, 0)).equal(.{ .integer = 2 }));
        try t.expect((try vm.arrayGet(b, 1)).equal(.{ .array = a }));
        try t.expect((try vm.arrayGet(a, 1)).equal(.{ .integer = 8 }));
        if (gc_stress) try t.expect(vm.gc_runs > 0);
    }
}

/// Constants for the array element tests: two elements, two indexes and
/// a replacement value.
const array_constants = [_]Value{
    .{ .integer = 10 }, // k0
    .{ .integer = 20 }, // k1
    .{ .integer = 0 }, // k2
    .{ .integer = 1 }, // k3
    .{ .integer = 99 }, // k4
};

/// local 0 = [10, 20], built with a temp local the way a compiler would.
const two_elements = [_]Instruction{ arrayNew(0), st0, ld0, k0, array_push, ld0, k1, array_push };

test "vm array get, set, push and pop" {
    const eq: Instruction = .{ .simple = .{ .op = .eq } };

    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        expected: []const Value,
    };
    const cases = [_]TestCase{
        .{
            .name = "push appends in order",
            .code = &(two_elements ++ [_]Instruction{ ld0, k2, array_get, ld0, k3, array_get, ld0, length, ret }),
            .expected = &.{ .{ .integer = 10 }, .{ .integer = 20 }, .{ .integer = 2 } },
        },
        .{
            .name = "set replaces an element",
            .code = &(two_elements ++ [_]Instruction{ ld0, k3, k4, array_set, ld0, k3, array_get, ret }),
            .expected = &.{.{ .integer = 99 }},
        },
        .{
            .name = "pop removes the last element",
            .code = &(two_elements ++ [_]Instruction{ ld0, array_pop, ld0, length, ret }),
            .expected = &.{ .{ .integer = 20 }, .{ .integer = 1 } },
        },
        .{
            .name = "push a fresh array, then read it back",
            // The new array exists only as an operand while array_push
            // runs: it must stay rooted through a collection there.
            .code = &(two_elements ++ [_]Instruction{ ld0, arrayNew(0), array_push, ld0, array_pop, length, ret }),
            .expected = &.{.{ .integer = 0 }},
        },
        .{
            .name = "an array holds another array",
            // local 1 = [], pushed into local 0; reading it back yields
            // the same array.
            .code = &(two_elements ++ [_]Instruction{ arrayNew(0), st1, ld0, ld1, array_push, ld0, array_pop, ld1, eq, ret }),
            .expected = &.{.{ .boolean = true }},
        },
    };

    for (cases) |case| {
        expectRun(.{
            .code = case.code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 2, .max_operands = 3, .return_count = @intCast(case.expected.len) },
            },
            .constants = &array_constants,
        }, &.{}, case.expected) catch |e| return failed(case.name, e);
    }
}

test "vm array get, set, push and pop traps" {
    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{
            .name = "get past the end",
            .code = &(two_elements ++ [_]Instruction{ ld0, k0, array_get }), // index 10
            .expected = VmTrapError.IndexOutOfBounds,
        },
        .{
            .name = "set past the end",
            .code = &(two_elements ++ [_]Instruction{ ld0, k0, k4, array_set }),
            .expected = VmTrapError.IndexOutOfBounds,
        },
        .{
            .name = "pop from an empty array",
            .code = &.{ arrayNew(4), array_pop },
            .expected = VmTrapError.IndexOutOfBounds,
        },
        .{
            .name = "a float index isn't truncated",
            .code = &(two_elements ++ [_]Instruction{ ld0, k5, array_get }),
            .expected = VmTrapError.TypeMismatch,
        },
        .{
            .name = "push onto a non-array",
            .code = &.{ k0, k1, array_push },
            .expected = VmTrapError.TypeMismatch,
        },
    };

    for (cases) |case| {
        expectTrap(.{
            .code = case.code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 2, .max_operands = 3, .return_count = 0 },
            },
            .constants = &(array_constants ++ [_]Value{.{ .float = 0.0 }}), // k5
        }, &.{}, case.expected) catch |e| return failed(case.name, e);
    }
}

// --- stack ---

const dup: Instruction = .{ .simple = .{ .op = .dup } };
const drop: Instruction = .{ .simple = .{ .op = .drop } };

test "vm dup and drop" {
    const add: Instruction = .{ .simple = .{ .op = .add } };

    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        expected: Value,
    };
    const cases = [_]TestCase{
        .{
            .name = "dup copies the top",
            .code = &.{ k0, dup, add, ret }, // 10 + 10
            .expected = .{ .integer = 20 },
        },
        .{
            .name = "drop discards the top",
            .code = &.{ k0, k1, drop, ret },
            .expected = .{ .integer = 10 },
        },
        .{
            .name = "array literal [10, 20] built with dup",
            .code = &.{ arrayNew(2), dup, k0, array_push, dup, k1, array_push, k3, array_get, ret },
            .expected = .{ .integer = 20 },
        },
    };

    for (cases) |case| {
        expectRun(.{
            .code = case.code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 1 },
            },
            .constants = &array_constants,
        }, &.{}, &.{case.expected}) catch |e| return failed(case.name, e);
    }
}

test "vm dup and drop traps" {
    // Room for two operands.
    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        expected: VmTrapError,
    };
    const cases = [_]TestCase{
        .{ .name = "dup on an empty stack", .code = &.{dup}, .expected = VmTrapError.StackUnderflow },
        .{ .name = "dup on a full stack", .code = &.{ k0, k0, dup }, .expected = VmTrapError.StackOverflow },
        .{ .name = "drop on an empty stack", .code = &.{drop}, .expected = VmTrapError.StackUnderflow },
    };

    for (cases) |case| {
        expectTrap(.{
            .code = case.code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 0 },
            },
            .constants = &.{.{ .integer = 1 }},
        }, &.{}, case.expected) catch |e| return failed(case.name, e);
    }
}

// --- garbage collection ---

/// Runs `program` (function 0, no arguments) on a VM with a small heap
/// and returns it, finished or trapped, for inspection.
fn runWithSmallHeap(vm: *Vm, memory: []align(heap_mod.alignment) u8, program: Program) !void {
    vm.heap = Heap.init(memory);
    vm.program = try loadProgram(program);
    try vm.run(0, &.{});
}

const lt_op: Instruction = .{ .simple = .{ .op = .lt } };
const add_op: Instruction = .{ .simple = .{ .op = .add } };

test "gc lets a loop allocate far more than the heap holds" {
    // keep = [7]
    // for (i = 0; i < 1000; i += 1) { _ = array_new(4) }   // 96 bytes of garbage each
    // return keep[0]
    const code = [_]Instruction{
        arrayNew(0), st1, ld1, k2, array_push, // 0..4: keep = [7]
        k0, st0, // 5..6: i = 0
        ld0, k1, lt_op, // 7..9: loop: i < 1000
        .{ .sig = .{ .op = .if_false_goto, .imm = 7 } }, // 10: else goto end (18)
        arrayNew(4), drop, // 11..12: garbage
        ld0, k3, add_op, st0, // 13..16: i += 1
        .{ .sig = .{ .op = .goto, .imm = -11 } }, // 17: goto loop (7)
        ld1, k0, array_get, ret, // 18..21: end: return keep[0]
    };
    const program: Program = .{
        .code = &code,
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 2, .max_operands = 2, .return_count = 1 },
        },
        .constants = &.{ .{ .integer = 0 }, .{ .integer = 1000 }, .{ .integer = 7 }, .{ .integer = 1 } },
    };

    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };
    try runWithSmallHeap(&vm, &memory, program);

    try t.expectEqual(7, vm.results().?[0].integer); // keep survived every collection
    // 1000 * 96 bytes through a 256-byte heap: it had to collect many times.
    try t.expect(vm.gc_runs > 100);
}

test "gc can't free live data: a heap full of it still traps" {
    // keep = []; loop { keep.push(array_new(0)) }   // everything stays reachable
    const code = [_]Instruction{
        arrayNew(0), st0, // 0..1
        ld0, arrayNew(0), array_push, // 2..4: loop
        .{ .sig = .{ .op = .goto, .imm = -4 } }, // 5: goto loop (2)
    };
    const program: Program = .{
        .code = &code,
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 2, .return_count = 0 },
        },
    };

    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var memory: [512]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };
    try t.expectError(VmTrapError.HeapExhausted, runWithSmallHeap(&vm, &memory, program));
    try t.expect(vm.gc_runs > 0); // it tried before giving up
}

test "gc in stress mode collects before every allocating instruction" {
    // a = []; a.push(1); a.push(2); return len(a)  -- 3 allocating instructions
    const code = [_]Instruction{ arrayNew(0), st0, ld0, k0, array_push, ld0, k0, array_push, ld0, length, ret };
    const program: Program = .{
        .code = &code,
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 2, .return_count = 1 },
        },
        .constants = &.{.{ .integer = 1 }},
    };

    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .gc_stress = true };
    try runWithSmallHeap(&vm, &memory, program);

    try t.expectEqual(2, vm.results().?[0].integer);
    try t.expectEqual(3, vm.gc_runs);
}

// --- host calls ---

const Binding = internals.Binding;
const HostResult = internals.HostResult;

fn callHost(index: u24) Instruction {
    return .{ .unsig = .{ .op = .call_import, .imm = index } };
}

/// (a, b) -> a + b
fn hostAdd(_: ?*anyopaque, _: *Vm, args: []const Value, results: []Value) anyerror!HostResult {
    results[0] = .{ .integer = args[0].integer + args[1].integer };
    return .returned;
}

/// () -> how many times it was called. `ctx` is a *i64 counter.
fn hostCount(ctx: ?*anyopaque, _: *Vm, _: []const Value, results: []Value) anyerror!HostResult {
    const counter: *i64 = @ptrCast(@alignCast(ctx.?));
    counter.* += 1;
    results[0] = .{ .integer = counter.* };
    return .returned;
}

/// (x) -> x, handed straight back.
fn hostIdentity(_: ?*anyopaque, _: *Vm, args: []const Value, results: []Value) anyerror!HostResult {
    results[0] = args[0];
    return .returned;
}

/// () -> a ref the host made up.
fn hostForgedRef(_: ?*anyopaque, _: *Vm, _: []const Value, results: []Value) anyerror!HostResult {
    results[0] = .{ .array = heap_mod.Ref.toRef(12) };
    return .returned;
}

fn hostFail(_: ?*anyopaque, _: *Vm, _: []const Value, _: []Value) anyerror!HostResult {
    return error.ConnectionRefused;
}

/// (x) -> answers later, like a fetch. `ctx` is a *Value that receives x.
fn hostFetch(ctx: ?*anyopaque, _: *Vm, args: []const Value, _: []Value) anyerror!HostResult {
    const request: *Value = @ptrCast(@alignCast(ctx.?));
    request.* = args[0];
    return .suspended;
}

const int_constants = [_]Value{ .{ .integer = 2 }, .{ .integer = 3 }, .{ .integer = 40 }, .{ .integer = 1 } };

test "host call returns its results to the guest" {
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .bindings = &.{.{ .host = .{ .arity = 2, .return_count = 1, .func = hostAdd } }},
        .program = try loadProgram(.{
            .code = &.{ k0, k1, callHost(0), k3, add_op, ret }, // add(2, 3) + 1
            .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 }},
            .constants = &int_constants,
            .imports = &.{.{ .name = "host.f", .arity = 2, .return_count = 1 }},
        }),
    };

    try vm.run(0, &.{});
    try t.expectEqual(6, vm.results().?[0].integer);
}

test "host function keeps state through its context" {
    var counter: i64 = 0;
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .bindings = &.{.{ .host = .{ .arity = 0, .return_count = 1, .func = hostCount, .ctx = &counter } }},
        .program = try loadProgram(.{
            .code = &.{ callHost(0), drop, callHost(0), drop, callHost(0), ret },
            .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 }},
            .imports = &.{.{ .name = "host.f", .arity = 0, .return_count = 1 }},
        }),
    };

    try vm.run(0, &.{});
    try t.expectEqual(3, vm.results().?[0].integer);
    try t.expectEqual(3, counter);
}

test "host calls pass arrays both ways" {
    // a = [7], b = identity(a), return b[0]. In stress mode too: `a` lives
    // only on the operand stack across the host call.
    for ([_]bool{ false, true }) |gc_stress| {
        var stack: [8]Value = undefined;
        var frames: [1]Frame = undefined;
        var memory: [256]u8 align(heap_mod.alignment) = undefined;
        var vm = Vm{
            .stack = &stack,
            .frames = &frames,
            .heap = Heap.init(&memory),
            .gc_stress = gc_stress,
            .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostIdentity } }},
            .program = try loadProgram(.{
                .code = &.{ arrayNew(0), dup, k0, array_push, callHost(0), arrayNew(0), drop, k1, array_get, ret },
                .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 1 }},
                .constants = &.{ .{ .integer = 7 }, .{ .integer = 0 } },
                .imports = &.{.{ .name = "host.f", .arity = 1, .return_count = 1 }},
            }),
        };

        try vm.run(0, &.{});
        try t.expectEqual(7, vm.results().?[0].integer);
    }
}

test "host call traps" {
    var counter: i64 = 0;
    const bindings = [_]Binding{
        .{ .host = .{ .arity = 0, .return_count = 1, .func = hostFail } },
        .{ .host = .{ .arity = 0, .return_count = 1, .func = hostForgedRef } },
        .{ .host = .{ .arity = 2, .return_count = 1, .func = hostAdd } },
        .{ .host = .{ .arity = 0, .return_count = 1, .func = hostCount, .ctx = &counter } },
    };
    const imports = [_]internals.Import{
        .{ .name = "host.f", .arity = 0, .return_count = 1 },
        .{ .name = "host.f", .arity = 0, .return_count = 1 },
        .{ .name = "host.f", .arity = 2, .return_count = 1 },
        .{ .name = "host.f", .arity = 0, .return_count = 1 },
    };
    const TestCase = struct {
        name: []const u8,
        code: []const Instruction,
        max_operands: u16 = 2,
        expected: VmTrapError,
        trap_ip: u32,
    };
    const cases = [_]TestCase{
        .{ .name = "host function fails", .code = &.{ nop, callHost(0) }, .expected = VmTrapError.HostError, .trap_ip = 1 },
        .{ .name = "host returns a made-up ref", .code = &.{callHost(1)}, .expected = VmTrapError.IllegalRef, .trap_ip = 0 },
        .{ .name = "index outside the imports", .code = &.{callHost(4)}, .expected = VmTrapError.IllegalImport, .trap_ip = 0 },
        .{ .name = "too few arguments", .code = &.{ k0, callHost(2) }, .expected = VmTrapError.StackUnderflow, .trap_ip = 1 },
        // The counter must not be called: there's no room for its result.
        .{ .name = "no room for the results", .code = &.{callHost(3)}, .max_operands = 0, .expected = VmTrapError.StackOverflow, .trap_ip = 0 },
    };

    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [1]Frame = undefined;
        var vm = Vm{
            .stack = &stack,
            .frames = &frames,
            .bindings = &bindings,
            .program = try loadProgram(.{
                .code = case.code,
                .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = case.max_operands, .return_count = 0 }},
                .constants = &int_constants,
                .imports = &imports,
            }),
        };
        t.expectError(case.expected, vm.run(0, &.{})) catch |e| return failed(case.name, e);
        t.expectEqual(case.trap_ip, vm.trapIp().?) catch |e| return failed(case.name, e);
    }
    try t.expectEqual(0, counter);
}

test "run checks the imports once, until the slices change or a reset" {
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var bindings = [_]Binding{.{ .host = .{ .arity = 2, .return_count = 1, .func = hostAdd } }};
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .bindings = &bindings,
        .program = try loadProgram(.{
            .code = &.{ret},
            .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 }},
            .imports = &.{.{ .name = "host.f", .arity = 2, .return_count = 1 }},
        }),
    };
    try vm.run(0, &.{});
    // Changed in place: the same slice isn't checked again, as documented.
    bindings[0].host.arity = 1;
    try vm.run(0, &.{});
    // A reset forgets what was checked.
    vm.reset();
    try t.expectError(RunError.ImportMismatch, vm.run(0, &.{}));
}

test "run rejects imports the host doesn't match" {
    const add_fn: Binding = .{ .host = .{ .arity = 2, .return_count = 1, .func = hostAdd } };
    const TestCase = struct { name: []const u8, bindings: []const Binding };
    const cases = [_]TestCase{
        .{ .name = "missing", .bindings = &.{} },
        .{ .name = "arity differs", .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostAdd } }} },
        .{ .name = "return count differs", .bindings = &.{.{ .host = .{ .arity = 2, .return_count = 2, .func = hostAdd } }} },
    };

    for (cases) |case| {
        var stack: [8]Value = undefined;
        var frames: [1]Frame = undefined;
        var vm = Vm{
            .stack = &stack,
            .frames = &frames,
            .bindings = case.bindings,
            .program = try loadProgram(.{
                .code = &.{ret},
                .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 0, .return_count = 0 }},
                .imports = &.{.{ .name = "host.f", .arity = 2, .return_count = 1 }},
            }),
        };
        t.expectError(RunError.ImportMismatch, vm.run(0, &.{})) catch |e| return failed(case.name, e);
        t.expectEqual(.ready, vm.state) catch |e| return failed(case.name, e); // nothing ran
        vm.bindings = &.{add_fn}; // fixed: now it runs
        vm.run(0, &.{}) catch |e| return failed(case.name, e);
        // Broken again by a new slice: checked again.
        vm.bindings = case.bindings;
        t.expectError(RunError.ImportMismatch, vm.run(0, &.{})) catch |e| return failed(case.name, e);
    }

    // An import may not return more than the VM's result buffer holds.
    try t.expectError(LoadError.InvalidImport, loadProgram(.{
        .imports = &.{.{ .name = "host.f", .arity = 0, .return_count = internals.max_host_results + 1 }},
    }));
}

test "vm import names are checked at load" {
    const long: []const u8 = comptime blk: {
        var name: [internals.max_import_name]u8 = @splat('b');
        name[1] = '.';
        const final = name;
        break :blk &final;
    };
    const good = [_][]const u8{ "app.fetch", "a.b.c", "My_App.v2", "stdx.f", "std_lib.f", long };
    for (good) |name| {
        const p = loadProgram(.{ .imports = &.{.{ .name = name, .arity = 0, .return_count = 0 }} }) catch |e| {
            std.debug.print("name: {s}\n", .{name});
            return e;
        };
        try t.expectEqual(0, p.findImport(name));
    }

    const bad = [_][]const u8{ "", "fetch", ".a", "a.", "a..b", "a.b-c", "a.b c", "a.\u{e9}", "a.b\x00", long ++ "b", "a.b\n" };
    for (bad) |name| {
        t.expectError(LoadError.InvalidImport, loadProgram(.{
            .imports = &.{.{ .name = name, .arity = 0, .return_count = 0 }},
        })) catch |e| {
            std.debug.print("name: {s}\n", .{name});
            return e;
        };
    }

    // `std.` is the VM's, and it has no builtins yet.
    try t.expectError(LoadError.UnknownBuiltin, loadProgram(.{
        .imports = &.{.{ .name = "std.string.len", .arity = 1, .return_count = 1 }},
    }));
}

test "vm finds imports by name, the first of duplicates" {
    const p = try loadProgram(.{ .imports = &.{
        .{ .name = "app.a", .arity = 0, .return_count = 0 },
        .{ .name = "app.b", .arity = 0, .return_count = 0 },
        .{ .name = "app.a", .arity = 1, .return_count = 0 },
    } });
    try t.expectEqual(0, p.findImport("app.a"));
    try t.expectEqual(1, p.findImport("app.b"));
    try t.expectEqual(null, p.findImport("app.c"));
}

fn hostExpensive(ctx: ?*anyopaque, vm: *Vm, _: []const Value, results: []Value) anyerror!internals.HostResult {
    const cost: *const u64 = @ptrCast(@alignCast(ctx.?));
    vm.chargeFuel(cost.*) catch {}; // out of fuel: the run traps next
    results[0] = .{ .integer = 1 };
    return .returned;
}

test "vm host functions charge fuel for their work" {
    // return expensive() + expensive(), each charging `cost`
    const program = try loadProgram(.{
        .code = &.{ callHost(0), callHost(0), .{ .simple = .{ .op = .add } }, ret },
        .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 }},
        .imports = &.{.{ .name = "host.expensive", .arity = 0, .return_count = 1 }},
    });
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var cost: u64 = 10;
    var vm = Vm{ .stack = &stack, .frames = &frames, .program = program, .bindings = &.{
        .{ .host = .{ .arity = 0, .return_count = 1, .func = hostExpensive, .ctx = &cost } },
    } };

    // 4 instructions plus 2 * 10.
    vm.fuel = 24;
    try vm.run(0, &.{});
    try t.expectEqual(2, vm.results().?[0].integer);
    try t.expectEqual(0, vm.fuel);

    // Too little for the second charge: it empties the tank, and `add`
    // never runs (21 = 1 + 10 + 1, then 9 left of 10).
    vm.reset();
    vm.fuel = 21;
    try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{}));
    try t.expectEqual(2, vm.trapIp().?); // the instruction after the call
    try t.expectEqual(0, vm.fuel);

    // Charging more than there is takes it all and says so.
    vm.fuel = 5;
    try t.expectError(error.OutOfFuel, vm.chargeFuel(6));
    try t.expectEqual(0, vm.fuel);
}

/// fn 0: return fetch(40) + 1, with fetch suspending. A container-level
/// constant, so it lives in static memory: LoadedProgram only borrows the
/// slices, and an array built inside a helper function would die with it.
const fetch_program: Program = .{
    .code = &.{ k2, callHost(0), k3, add_op, ret },
    .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 }},
    .constants = &int_constants,
    .imports = &.{.{ .name = "host.f", .arity = 1, .return_count = 1 }},
};

test "host call suspends the run and resumeWith continues it" {
    var request: Value = Value.nilValue();
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostFetch, .ctx = &request } }},
        .program = try loadProgram(fetch_program),
    };

    try vm.run(0, &.{}); // returns normally, but the run isn't over
    try t.expectEqual(.suspended, vm.state);
    try t.expectEqual(40, request.integer); // the host saw the argument
    try t.expect(vm.results() == null);
    try t.expect(vm.trapIp() == null);
    try t.expectError(RunError.NotReady, vm.run(0, &.{})); // no second run meanwhile

    // ... the fetch completes ...
    try vm.resumeWith(&.{.{ .integer = 100 }});
    try t.expectEqual(.finished, vm.state);
    try t.expectEqual(101, vm.results().?[0].integer);
}

test "resumeWith rejects bad results and leaves the VM suspended" {
    var request: Value = Value.nilValue();
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostFetch, .ctx = &request } }},
        .program = try loadProgram(fetch_program),
    };

    try t.expectError(RunError.NotSuspended, vm.resumeWith(&.{}));
    try t.expectError(RunError.NotSuspended, vm.abortHostCall());

    try vm.run(0, &.{});
    try t.expectError(RunError.ReturnCountMismatch, vm.resumeWith(&.{}));
    try t.expectError(RunError.IllegalRef, vm.resumeWith(&.{.{ .array = heap_mod.Ref.toRef(12) }}));
    try t.expectEqual(.suspended, vm.state); // still waiting

    // The host ends the run (say, it's shutting down): the guest traps at the call.
    try t.expectError(VmTrapError.HostError, vm.abortHostCall());
    try t.expectEqual(.trapped, vm.state);
    try t.expectEqual(1, vm.trapIp().?);
    try t.expectError(RunError.NotSuspended, vm.resumeWith(&.{.{ .integer = 1 }}));
}

test "a run can suspend many times, like an async loop on the host" {
    // sum = 0, then 3 times: sum += fetch(sum), then return sum
    var request: Value = Value.nilValue();
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostFetch, .ctx = &request } }},
        .program = try loadProgram(.{
            .code = &.{ ld0, ld0, callHost(0), add_op, st0, ld0, ld0, callHost(0), add_op, st0, ld0, ld0, callHost(0), add_op, ret },
            .functions = &.{.{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 2, .return_count = 1 }},
            .imports = &.{.{ .name = "host.f", .arity = 1, .return_count = 1 }},
        }),
    };

    // The host loop: while suspended, answer the request with request + 1.
    try vm.run(0, &.{.{ .integer = 0 }});
    var answered: u32 = 0;
    while (vm.state == .suspended) : (answered += 1) {
        try vm.resumeWith(&.{.{ .integer = request.integer + 1 }});
    }
    try t.expectEqual(3, answered);
    // sum: 0 -> 0+1 = 1 -> 1+2 = 3 -> 3+4 = 7
    try t.expectEqual(7, vm.results().?[0].integer);
}

test "array arguments stay alive while the run is suspended" {
    // a = [5], r = fetch(a) (suspends), allocate (GC in stress mode), return r[0]
    var request: Value = Value.nilValue();
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .heap = Heap.init(&memory),
        .gc_stress = true,
        .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostFetch, .ctx = &request } }},
        .program = try loadProgram(.{
            .code = &.{ arrayNew(0), dup, k0, array_push, callHost(0), arrayNew(0), drop, k1, array_get, ret },
            .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 1 }},
            .constants = &.{ .{ .integer = 5 }, .{ .integer = 0 } },
            .imports = &.{.{ .name = "host.f", .arity = 1, .return_count = 1 }},
        }),
    };

    try vm.run(0, &.{});
    try t.expectEqual(.suspended, vm.state);
    // Answer with the very array the guest sent: it's still a valid object.
    try vm.resumeWith(&.{request});
    try t.expectEqual(5, vm.results().?[0].integer);
}

// --- host API: reading and building arrays ---

/// (n) -> [0, 1, ..., n-1], built by the host.
fn hostRange(_: ?*anyopaque, vm: *Vm, args: []const Value, results: []Value) anyerror!HostResult {
    const n = args[0].integer;
    const a = try vm.arrayNew(0);
    var i: i64 = 0;
    while (i < n) : (i += 1) {
        try vm.arrayPush(a, .{ .integer = i });
    }
    results[0] = .{ .array = a };
    return .returned;
}

/// (array of integers) -> their sum, read by the host.
fn hostSum(_: ?*anyopaque, vm: *Vm, args: []const Value, results: []Value) anyerror!HostResult {
    const a = args[0].array;
    var sum: i64 = 0;
    var i: i64 = 0;
    while (i < try vm.arrayLen(a)) : (i += 1) {
        sum += (try vm.arrayGet(a, i)).integer;
    }
    results[0] = .{ .integer = sum };
    return .returned;
}

test "host builds an array for the guest and reads one from it" {
    // return sum(range(5)), i.e. 0+1+2+3+4. Both directions through the API.
    for ([_]bool{ false, true }) |gc_stress| {
        var stack: [8]Value = undefined;
        var frames: [1]Frame = undefined;
        var memory: [512]u8 align(heap_mod.alignment) = undefined;
        var vm = Vm{
            .stack = &stack,
            .frames = &frames,
            .heap = Heap.init(&memory),
            .gc_stress = gc_stress,
            .bindings = &.{
                .{ .host = .{ .arity = 1, .return_count = 1, .func = hostRange } },
                .{ .host = .{ .arity = 1, .return_count = 1, .func = hostSum } },
            },
            .program = try loadProgram(.{
                // range(5), a garbage allocation (a GC in stress mode), sum
                .code = &.{ k0, callHost(0), arrayNew(4), drop, callHost(1), ret },
                .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 }},
                .constants = &.{.{ .integer = 5 }},
                .imports = &.{ .{ .name = "host.f", .arity = 1, .return_count = 1 }, .{ .name = "host.f", .arity = 1, .return_count = 1 } },
            }),
        };

        try vm.run(0, &.{});
        try t.expectEqual(10, vm.results().?[0].integer);
    }
}

test "host builds the response while the run is suspended" {
    // r = fetch(req), return r[0] + r[1], with req = [7] and the host
    // answering [req[0], 100] after doing its own allocations.
    var request: Value = Value.nilValue();
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var memory: [512]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .heap = Heap.init(&memory),
        .gc_stress = true,
        .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostFetch, .ctx = &request } }},
        .program = try loadProgram(.{
            .code = &.{
                arrayNew(1), dup, k0, array_push, callHost(0), // r = fetch([7])
                st0, ld0, k1, array_get, ld0, k2, array_get, add_op, ret, // r[0] + r[1]
            },
            .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 3, .return_count = 1 }},
            .constants = &.{ .{ .integer = 7 }, .{ .integer = 0 }, .{ .integer = 1 } },
            .imports = &.{.{ .name = "host.f", .arity = 1, .return_count = 1 }},
        }),
    };

    try vm.run(0, &.{});
    try t.expectEqual(.suspended, vm.state);
    const runs = vm.gc_runs;

    // The host, outside any host function: build the response.
    const response = try vm.arrayNew(0);
    _ = try vm.arrayNew(8); // garbage of its own
    try vm.arrayPush(response, try vm.arrayGet(request.array, 0)); // the request handle is still good
    try vm.arrayPush(response, .{ .integer = 100 });
    try t.expectEqual(runs, vm.gc_runs); // no GC while suspended

    try vm.resumeWith(&.{.{ .array = response }});
    try t.expectEqual(107, vm.results().?[0].integer);
}

test "host allocations never collect: a full heap fails instead" {
    // The guest fills the heap with garbage, then the host asks for more
    // than is free. No GC runs for it, so the host gets HeapExhausted.
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .heap = Heap.init(&memory),
        .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostRange } }},
        .program = try loadProgram(.{
            .code = &.{ arrayNew(8), drop, k0, callHost(0), ret }, // 160 bytes of garbage, then range(20)
            .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 }},
            .constants = &.{.{ .integer = 20 }},
            .imports = &.{.{ .name = "host.f", .arity = 1, .return_count = 1 }},
        }),
    };

    // hostRange's HeapExhausted becomes the guest's HostError.
    try t.expectError(VmTrapError.HostError, vm.run(0, &.{}));
    try t.expectEqual(0, vm.gc_runs);
}

test "host API rejects refs and values no real array has" {
    var stack: [4]Value = undefined;
    var frames: [1]Frame = undefined;
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames, .heap = Heap.init(&memory) };

    const a = try vm.arrayNew(2);
    const forged: Value = .{ .array = heap_mod.Ref.toRef(12) };
    try t.expectError(error.IllegalRef, vm.arrayLen(forged.array));
    try t.expectError(error.IllegalRef, vm.arrayPush(a, forged)); // can't plant a bad ref in the heap
    try vm.arrayPush(a, .{ .integer = 1 });
    try t.expectError(error.IllegalRef, vm.arraySet(a, 0, forged));
    try t.expectError(error.IndexOutOfBounds, vm.arrayGet(a, 5));
    try t.expectEqual(1, try vm.arrayLen(a)); // the failed calls changed nothing
    try t.expectEqual(1, (try vm.arrayPop(a)).integer);
}

test "reset brings any VM back to ready with an empty heap" {
    var request: Value = Value.nilValue();
    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .heap = Heap.init(&memory),
        .bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostFetch, .ctx = &request } }},
        .program = try loadProgram(fetch_program),
    };

    // Suspended, with an array on the heap: reset drops both.
    _ = try vm.arrayNew(4);
    try vm.run(0, &.{});
    try t.expectEqual(.suspended, vm.state);
    vm.reset();
    try t.expectEqual(.ready, vm.state);
    try t.expectEqual(0, vm.heap.top);

    // The same program runs again from the start.
    try vm.run(0, &.{});
    try vm.resumeWith(&.{.{ .integer = 1 }});
    try t.expectEqual(2, vm.results().?[0].integer);

    // And after a trap too.
    vm.reset();
    try vm.run(0, &.{});
    try t.expectError(VmTrapError.HostError, vm.abortHostCall());
    vm.reset();
    try t.expectEqual(.ready, vm.state);
    try t.expect(vm.trapIp() == null);
}

// --- fuel bounds heap work ---

/// `body`, then a goto back to its start, forever.
fn loopForever(comptime body: []const Instruction) [body.len + 1]Instruction {
    const back: i24 = -@as(i24, body.len + 1);
    return body[0..body.len].* ++ [_]Instruction{.{ .sig = .{ .op = .goto, .imm = back } }};
}

test "fuel pays for zeroing: a big array_new costs its size" {
    // array_new 2000, drop, again. Each one zeroes 32 KB, and every other
    // one collects. At a fuel per instruction that was thousands of
    // collections for 10,000 fuel. Paying for the work, it's a handful.
    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;
    var memory: [64 * 1024]u8 align(heap_mod.alignment) = undefined;
    const code = loopForever(&.{ .{ .unsig = .{ .op = .array_new, .imm = 2000 } }, .{ .simple = .{ .op = .drop } } });
    var vm = Vm{ .stack = &stack, .frames = &frames, .heap = Heap.init(&memory), .program = try loadProgram(.{
        .code = &code,
        .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 }},
    }) };
    vm.fuel = 10_000;
    try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{}));
    try t.expect(vm.gc_runs < 10);
    // Fuel bounds the work, give or take the last instruction's.
    try t.expect(vm.heap.work <= 10_000 + 2 * memory.len / heap_mod.alignment);
}

test "fuel pays for collecting: each collection costs the live data it marks" {
    // 500 live arrays (an argument), and a loop that allocates garbage. In
    // stress mode every allocation collects and marks all 500.
    for ([_]bool{ false, true }) |gc_stress| {
        var stack: [8]Value = undefined;
        var frames: [2]Frame = undefined;
        var memory: [64 * 1024]u8 align(heap_mod.alignment) = undefined;
        const code = loopForever(&.{ .{ .unsig = .{ .op = .array_new, .imm = 0 } }, .{ .simple = .{ .op = .drop } } });
        var vm = Vm{ .stack = &stack, .frames = &frames, .heap = Heap.init(&memory), .gc_stress = gc_stress, .program = try loadProgram(.{
            .code = &code,
            .functions = &.{.{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 0 }},
        }) };
        const live = try vm.arrayNew(500);
        for (0..500) |_| try vm.arrayPush(live, .{ .array = try vm.arrayNew(0) });

        vm.fuel = 10_000;
        try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{.{ .array = live }}));
        // Without stress, little garbage and no collection to speak of.
        // With it, 10,000 fuel buys about 10,000 / 1,000 collections, not 3,333.
        try t.expect(vm.gc_runs < 20);
    }
}
