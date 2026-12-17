const std = @import("std");
const t = std.testing;

const internals = @import("./internals.zig");
const heap_mod = @import("./heap.zig");
const Value = @import("./value.zig").Value;
const Vm = internals.Vm;
const Frame = internals.Frame;
const Binding = internals.Binding;
const Instruction = internals.Instruction;
const Program = internals.Program;
const LoadError = internals.LoadError;
const RunError = internals.RunError;
const VmTrapError = internals.VmTrapError;

const ld0: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 0 } };
const ld1: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 1 } };
const ld2: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 2 } };
const call0: Instruction = .{ .unsig = .{ .op = .call_import, .imm = 0 } };
const ret: Instruction = .{ .simple = .{ .op = .ret } };

/// fn(args...) { return <import 0>(args...) }, for a 1, 2 or 3 -> 1 import.
fn callProgram(comptime name: []const u8, comptime arity: u8) Program {
    const loads = [_]Instruction{ ld0, ld1, ld2 };
    return .{
        .code = loads[0..arity] ++ [_]Instruction{ call0, ret },
        .functions = &.{.{ .entry_ip = 0, .arity = arity, .locals_count = arity, .max_operands = arity, .return_count = 1 }},
        .imports = &.{.{ .name = name, .arity = arity, .return_count = 1 }},
    };
}

const abs_program = callProgram("std.math.abs", 1);
const slice_program = callProgram("std.array.slice", 3);

/// A VM with room for a few small arrays, its imports bound to the builtins.
const TestVm = struct {
    stack: [16]Value = undefined,
    frames: [2]Frame = undefined,
    memory: [512]u8 align(heap_mod.alignment) = undefined,
    worklist: [4]heap_mod.Ref = undefined,
    bindings: [1]Binding = undefined,
    vm: Vm = undefined,

    fn init(tv: *TestVm, program: Program, gc_stress: bool) !*Vm {
        const loaded = try internals.loadProgram(program);
        tv.bindings[0] = Binding.forBuiltin(program.imports[0].name).?;
        tv.vm = .{
            .stack = &tv.stack,
            .frames = &tv.frames,
            .heap = heap_mod.Heap.init(&tv.memory),
            .gc_worklist = &tv.worklist,
            .gc_stress = gc_stress,
            .program = loaded,
            .bindings = &tv.bindings,
        };
        return &tv.vm;
    }
};

test "builtin std.math.abs" {
    const TestCase = struct { arg: Value, expected: Value };
    const cases = [_]TestCase{
        .{ .arg = .{ .integer = -5 }, .expected = .{ .integer = 5 } },
        .{ .arg = .{ .integer = 7 }, .expected = .{ .integer = 7 } },
        .{ .arg = .{ .integer = std.math.maxInt(i64) }, .expected = .{ .integer = std.math.maxInt(i64) } },
        .{ .arg = .{ .float = -2.5 }, .expected = .{ .float = 2.5 } },
        .{ .arg = .{ .float = -0.0 }, .expected = .{ .float = 0.0 } },
    };
    for (cases) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(abs_program, false);
        try vm.run(0, &.{case.arg});
        try t.expect(vm.results().?[0].equal(case.expected));
    }

    const traps = [_]struct { arg: Value, expected: VmTrapError }{
        .{ .arg = .{ .integer = std.math.minInt(i64) }, .expected = VmTrapError.ArithmeticError },
        .{ .arg = .{ .boolean = true }, .expected = VmTrapError.TypeMismatch },
        .{ .arg = Value.nilValue(), .expected = VmTrapError.TypeMismatch },
    };
    for (traps) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(abs_program, false);
        try t.expectError(case.expected, vm.run(0, &.{case.arg}));
        try t.expectEqual(1, vm.trapIp().?); // the call_import
    }
}

test "builtin std.array.slice works like JavaScript's slice" {
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const TestCase = struct { start: i64, end: i64, expected: []const i64 };
    const cases = [_]TestCase{
        .{ .start = 1, .end = 3, .expected = &.{ 20, 30 } },
        .{ .start = 0, .end = 4, .expected = &.{ 10, 20, 30, 40 } },
        .{ .start = -2, .end = 4, .expected = &.{ 30, 40 } },
        .{ .start = 1, .end = -1, .expected = &.{ 20, 30 } },
        .{ .start = -100, .end = 2, .expected = &.{ 10, 20 } },
        .{ .start = 2, .end = 100, .expected = &.{ 30, 40 } },
        .{ .start = 3, .end = 1, .expected = &.{} },
        .{ .start = 4, .end = 4, .expected = &.{} },
        .{ .start = min, .end = max, .expected = &.{ 10, 20, 30, 40 } },
        .{ .start = max, .end = min, .expected = &.{} },
    };

    for ([_]bool{ false, true }) |gc_stress| {
        for (cases) |case| {
            var tv: TestVm = .{};
            const vm = try tv.init(slice_program, gc_stress);
            const source = try vm.arrayNew(4);
            for ([_]i64{ 10, 20, 30, 40 }) |x| try vm.arrayPush(source, .{ .integer = x });
            _ = try vm.arrayNew(8); // garbage, so a collection has something to free

            // 5 instructions, 1 per element copied, plus the heap work of
            // allocating the slice (and collecting, under stress).
            const before = vm.heap.work;
            vm.fuel = 1000;
            vm.run(0, &.{ .{ .array = source }, .{ .integer = case.start }, .{ .integer = case.end } }) catch |e| {
                std.debug.print("slice({d}, {d}), gc_stress={}\n", .{ case.start, case.end, gc_stress });
                return e;
            };
            try t.expectEqual(5 + case.expected.len + (vm.heap.work - before), 1000 - vm.fuel);
            if (gc_stress) try t.expect(vm.gc_runs > 0);

            const out = vm.results().?[0].array;
            try t.expectEqual(case.expected.len, try vm.arrayLen(out));
            for (case.expected, 0..) |want, i| {
                try t.expectEqual(want, (try vm.arrayGet(out, @intCast(i))).integer);
            }
            try t.expectEqual(4, try vm.arrayLen(source)); // the source is untouched
        }
    }
}

test "builtin std.array.slice charges fuel before copying, and checks its arguments" {
    var tv: TestVm = .{};
    const vm = try tv.init(slice_program, false);
    const source = try vm.arrayNew(4);
    for ([_]i64{ 10, 20, 30, 40 }) |x| try vm.arrayPush(source, .{ .integer = x });
    vm.fuel = 4 + 3; // the 4 instructions up to the call, then 3 of the 4 elements
    try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{ .{ .array = source }, .{ .integer = 0 }, .{ .integer = 4 } }));
    try t.expectEqual(3, vm.trapIp().?); // the call_import, before any work

    const bad = [_][3]Value{
        .{ .{ .integer = 1 }, .{ .integer = 0 }, .{ .integer = 1 } },
        .{ .{ .array = source }, .{ .float = 0 }, .{ .integer = 1 } },
        .{ .{ .array = source }, .{ .integer = 0 }, Value.nilValue() },
    };
    for (bad) |args| {
        tv = .{};
        const fresh = try tv.init(slice_program, false);
        const a = try fresh.arrayNew(0);
        var with_ref = args;
        if (with_ref[0] == .array) with_ref[0] = .{ .array = a };
        try t.expectError(VmTrapError.TypeMismatch, fresh.run(0, &with_ref));
    }
}

test "builtins are checked by name and signature at load" {
    // Unknown, or known with another signature.
    try t.expectError(LoadError.UnknownBuiltin, internals.loadProgram(callProgram("std.math.nope", 1)));
    try t.expectError(LoadError.UnknownBuiltin, internals.loadProgram(.{
        .imports = &.{.{ .name = "std.math.abs", .arity = 2, .return_count = 1 }},
    }));
    try t.expectError(LoadError.UnknownBuiltin, internals.loadProgram(.{
        .imports = &.{.{ .name = "std.math.abs", .arity = 1, .return_count = 0 }},
    }));
    try t.expect(Binding.forBuiltin("app.abs") == null);
    try t.expect(Binding.forBuiltin("std.math.nope") == null);
}

fn hostAbs(_: ?*anyopaque, _: *Vm, args: []const Value, results: []Value) anyerror!internals.HostResult {
    results[0] = .{ .integer = -args[0].integer }; // wrong on purpose
    return .returned;
}

test "run refuses a std. import bound to anything but its builtin" {
    const wrong = [_]Binding{
        .{ .host = .{ .arity = 1, .return_count = 1, .func = hostAbs } }, // a host can't provide std.
        Binding.forBuiltin("std.array.slice").?, // another builtin
    };
    for (wrong) |binding| {
        var tv: TestVm = .{};
        const vm = try tv.init(abs_program, false);
        tv.bindings[0] = binding;
        try t.expectError(RunError.ImportMismatch, vm.run(0, &.{.{ .integer = -1 }}));
        try t.expectEqual(.ready, vm.state);
    }

    // And a builtin can't stand in for a host import.
    var tv: TestVm = .{};
    const vm = try tv.init(abs_program, false);
    vm.program = try internals.loadProgram(callProgram("app.abs", 1));
    tv.bindings[0] = Binding.forBuiltin("std.math.abs").?;
    try t.expectError(RunError.ImportMismatch, vm.run(0, &.{.{ .integer = -1 }}));
}

// --- std.string ---

const string_slice_program = callProgram("std.string.slice", 3);
const index_of_program = callProgram("std.string.index_of", 2);
const from_int_program = callProgram("std.string.from_int", 1);

test "builtin std.string.slice counts code points" {
    const max = std.math.maxInt(i64);
    const TestCase = struct { text: []const u8, start: i64, end: i64, expected: []const u8 };
    const cases = [_]TestCase{
        .{ .text = "hello", .start = 1, .end = 3, .expected = "el" },
        .{ .text = "hello", .start = -3, .end = max, .expected = "llo" },
        .{ .text = "hello", .start = 4, .end = 2, .expected = "" },
        .{ .text = "a\u{e9}\u{1f600}b", .start = 1, .end = 3, .expected = "\u{e9}\u{1f600}" },
        .{ .text = "a\u{e9}\u{1f600}b", .start = -1, .end = 4, .expected = "b" },
        .{ .text = "a\u{e9}\u{1f600}b", .start = 2, .end = 2, .expected = "" },
        .{ .text = "", .start = 0, .end = 1, .expected = "" },
    };
    for ([_]bool{ false, true }) |gc_stress| {
        for (cases) |case| {
            var tv: TestVm = .{};
            const vm = try tv.init(string_slice_program, gc_stress);
            const s = try vm.stringNew(case.text);
            _ = try vm.stringNew("garbage, for a collection to free");
            vm.run(0, &.{ .{ .string = s }, .{ .integer = case.start }, .{ .integer = case.end } }) catch |e| {
                std.debug.print("slice({s}, {d}, {d})\n", .{ case.text, case.start, case.end });
                return e;
            };
            const out = vm.results().?[0].string;
            try t.expectEqualStrings(case.expected, try vm.stringBytes(out));
            try t.expectEqual(std.unicode.utf8CountCodepoints(case.expected) catch unreachable, try @import("./string.zig").len(&vm.heap, out));
        }
    }
}

test "builtin std.string.index_of" {
    const TestCase = struct { haystack: []const u8, needle: []const u8, expected: i64 };
    const cases = [_]TestCase{
        .{ .haystack = "hello", .needle = "ll", .expected = 2 },
        .{ .haystack = "hello", .needle = "lo", .expected = 3 },
        .{ .haystack = "hello", .needle = "hello!", .expected = -1 },
        .{ .haystack = "hello", .needle = "x", .expected = -1 },
        .{ .haystack = "hello", .needle = "", .expected = 0 },
        .{ .haystack = "", .needle = "", .expected = 0 },
        .{ .haystack = "caf\u{e9} \u{1f600}!", .needle = "!", .expected = 6 }, // code points, not byte 10
        .{ .haystack = "aaab", .needle = "aab", .expected = 1 },
    };
    for (cases) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(index_of_program, false);
        const h = try vm.stringNew(case.haystack);
        const n = try vm.stringNew(case.needle);
        try vm.run(0, &.{ .{ .string = h }, .{ .string = n } });
        t.expectEqual(case.expected, vm.results().?[0].integer) catch |e| {
            std.debug.print("index_of({s}, {s})\n", .{ case.haystack, case.needle });
            return e;
        };
    }
}

test "builtin std.string.index_of pays for a slow search" {
    // "aaaa...a" for "aa...ab": every position matches all but the last
    // byte, so the search compares about n * m bytes, and the fuel says so.
    const hay: [64]u8 = @splat('a');
    const needle = [_]u8{'a'} ++ @as([30]u8, @splat('a')) ++ [_]u8{'b'};
    var tv: TestVm = .{};
    const vm = try tv.init(index_of_program, false);
    const h = try vm.stringNew(&hay);
    const n = try vm.stringNew(&needle);
    vm.fuel = 4 + 33 * 32; // 33 positions, 1 + 31 each, plus the instructions
    try vm.run(0, &.{ .{ .string = h }, .{ .string = n } });
    try t.expectEqual(-1, vm.results().?[0].integer);
    try t.expectEqual(0, vm.fuel);

    vm.reset();
    const h2 = try vm.stringNew(&hay);
    const n2 = try vm.stringNew(&needle);
    vm.fuel = 1000; // not enough: stops partway with OutOfFuel
    try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{ .{ .string = h2 }, .{ .string = n2 } }));
}

test "builtin std.string.from_int" {
    const cases = [_]struct { i: i64, expected: []const u8 }{
        .{ .i = 0, .expected = "0" },
        .{ .i = -42, .expected = "-42" },
        .{ .i = std.math.maxInt(i64), .expected = "9223372036854775807" },
        .{ .i = std.math.minInt(i64), .expected = "-9223372036854775808" },
    };
    for (cases) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(from_int_program, true);
        try vm.run(0, &.{.{ .integer = case.i }});
        try t.expectEqualStrings(case.expected, try vm.stringBytes(vm.results().?[0].string));
    }
    var tv: TestVm = .{};
    const vm = try tv.init(from_int_program, false);
    try t.expectError(VmTrapError.TypeMismatch, vm.run(0, &.{.{ .float = 1 }}));
}
