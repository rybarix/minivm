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

    // One run per VM: a second call is rejected and the VM stays finished.
    try t.expectError(RunError.NotReady, vm.run(0, &.{ .{ .integer = 1 }, .{ .integer = 2 } }));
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
            .name = "non-scalar argument",
            .index = 0,
            .args = &.{.{ .array = heap_mod.Ref.toRef(8) }},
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

const array_len: Instruction = .{ .simple = .{ .op = .array_len } };
const array_get: Instruction = .{ .simple = .{ .op = .array_get } };
const array_set: Instruction = .{ .simple = .{ .op = .array_set } };
const array_push: Instruction = .{ .simple = .{ .op = .array_push } };
const array_pop: Instruction = .{ .simple = .{ .op = .array_pop } };

fn arrayNew(capacity: u24) Instruction {
    return .{ .unsig = .{ .op = .array_new, .imm = capacity } };
}

test "vm array_new and array_len" {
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
            .code = &.{ arrayNew(0), array_len, ret },
            .expected = .{ .integer = 0 },
        },
        .{
            .name = "capacity is room, not length",
            .code = &.{ arrayNew(5), array_len, ret },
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

test "vm array_new and array_len traps" {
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
            .code = &.{ k0, array_len },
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

test "vm entry function can't return an array" {
    // Inside the VM arrays pass between functions freely; only the entry
    // function's results cross to the host, and those must be scalars.
    try expectRun(.{
        .code = &.{ call1, array_len, ret, arrayNew(0), ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
            .{ .entry_ip = 3, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
        },
    }, &.{}, &.{.{ .integer = 0 }});

    try expectTrap(.{
        .code = &.{ arrayNew(0), ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
        },
    }, &.{}, VmTrapError.NonScalarResult);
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
            .code = &(two_elements ++ [_]Instruction{ ld0, k2, array_get, ld0, k3, array_get, ld0, array_len, ret }),
            .expected = &.{ .{ .integer = 10 }, .{ .integer = 20 }, .{ .integer = 2 } },
        },
        .{
            .name = "set replaces an element",
            .code = &(two_elements ++ [_]Instruction{ ld0, k3, k4, array_set, ld0, k3, array_get, ret }),
            .expected = &.{.{ .integer = 99 }},
        },
        .{
            .name = "pop removes the last element",
            .code = &(two_elements ++ [_]Instruction{ ld0, array_pop, ld0, array_len, ret }),
            .expected = &.{ .{ .integer = 20 }, .{ .integer = 1 } },
        },
        .{
            .name = "push a fresh array, then read it back",
            // The new array exists only as an operand while array_push
            // runs: it must stay rooted through a collection there.
            .code = &(two_elements ++ [_]Instruction{ ld0, arrayNew(0), array_push, ld0, array_pop, array_len, ret }),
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
    const code = [_]Instruction{ arrayNew(0), st0, ld0, k0, array_push, ld0, k0, array_push, ld0, array_len, ret };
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
