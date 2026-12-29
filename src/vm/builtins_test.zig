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

// --- std.value, std.math.to_float, and the string builtins that build ---

/// Like TestVm, with room for a few dozen small objects.
const RoomyVm = struct {
    stack: [64]Value = undefined,
    frames: [2]Frame = undefined,
    memory: [8192]u8 align(heap_mod.alignment) = undefined,
    worklist: [16]heap_mod.Ref = undefined,
    bindings: [1]Binding = undefined,
    vm: Vm = undefined,

    fn init(rv: *RoomyVm, program: Program, gc_stress: bool) !*Vm {
        const loaded = try internals.loadProgram(program);
        rv.bindings[0] = Binding.forBuiltin(program.imports[0].name).?;
        rv.vm = .{
            .stack = &rv.stack,
            .frames = &rv.frames,
            .heap = heap_mod.Heap.init(&rv.memory),
            .gc_worklist = &rv.worklist,
            .gc_stress = gc_stress,
            .program = loaded,
            .bindings = &rv.bindings,
        };
        return &rv.vm;
    }
};

test "builtin std.value.kind" {
    var tv: TestVm = .{};
    const vm = try tv.init(callProgram("std.value.kind", 1), false);
    const s = try vm.stringNew("x");
    const a = try vm.arrayNew(0);
    const m = try vm.mapNew();
    const cases = [_]struct { v: Value, kind: i64 }{
        .{ .v = Value.nilValue(), .kind = 0 },
        .{ .v = .{ .integer = 1 }, .kind = 1 },
        .{ .v = .{ .float = 1 }, .kind = 2 },
        .{ .v = .{ .boolean = false }, .kind = 3 },
        .{ .v = .{ .string = s }, .kind = 4 },
        .{ .v = .{ .array = a }, .kind = 5 },
        .{ .v = .{ .map = m }, .kind = 6 },
    };
    for (cases) |case| {
        try vm.run(0, &.{case.v});
        try t.expectEqual(case.kind, vm.results().?[0].integer);
    }
}

test "builtin std.math.to_float" {
    var tv: TestVm = .{};
    const vm = try tv.init(callProgram("std.math.to_float", 1), false);
    try vm.run(0, &.{.{ .integer = -3 }});
    try t.expectEqual(-3.0, vm.results().?[0].float);
    try vm.run(0, &.{.{ .float = 2.5 }});
    try t.expectEqual(2.5, vm.results().?[0].float);
    try t.expectError(VmTrapError.TypeMismatch, vm.run(0, &.{.{ .boolean = true }}));
}

const equal_program = callProgram("std.value.equal", 2);

/// [items...] as a new array.
fn arrayOf(vm: *Vm, items: []const Value) !heap_mod.Ref {
    const a = try vm.arrayNew(@intCast(items.len));
    for (items) |v| try vm.arrayPush(a, v);
    return a;
}

fn expectEqualBuiltin(vm: *Vm, a: Value, b: Value, expected: bool) !void {
    try vm.run(0, &.{ a, b });
    try t.expectEqual(expected, vm.results().?[0].boolean);
    // Symmetric.
    try vm.run(0, &.{ b, a });
    try t.expectEqual(expected, vm.results().?[0].boolean);
}

test "builtin std.value.equal compares structure" {
    var rv: RoomyVm = .{};
    const vm = try rv.init(equal_program, false);
    const int = struct {
        fn v(i: i64) Value {
            return .{ .integer = i };
        }
    }.v;

    // Scalars: numbers by value, exactly.
    try expectEqualBuiltin(vm, int(1), .{ .float = 1.0 }, true);
    try expectEqualBuiltin(vm, int(1), .{ .float = 1.5 }, false);
    try expectEqualBuiltin(vm, int((1 << 53) + 1), .{ .float = 0x1p53 }, false);
    try expectEqualBuiltin(vm, int(std.math.maxInt(i64)), .{ .float = 0x1p63 }, false);
    try expectEqualBuiltin(vm, .{ .float = std.math.nan(f64) }, .{ .float = std.math.nan(f64) }, false);
    try expectEqualBuiltin(vm, int(1), .{ .boolean = true }, false);
    try expectEqualBuiltin(vm, Value.nilValue(), Value.nilValue(), true);
    try expectEqualBuiltin(vm, .{ .string = try vm.stringNew("ab") }, .{ .string = try vm.stringNew("ab") }, true);
    try expectEqualBuiltin(vm, .{ .string = try vm.stringNew("ab") }, .{ .string = try vm.stringNew("ac") }, false);

    // Arrays: nested, by content.
    const inner1 = try arrayOf(vm, &.{ int(1), .{ .string = try vm.stringNew("x") } });
    const inner2 = try arrayOf(vm, &.{ .{ .float = 1 }, .{ .string = try vm.stringNew("x") } });
    const a = try arrayOf(vm, &.{ .{ .array = inner1 }, int(2) });
    const b = try arrayOf(vm, &.{ .{ .array = inner2 }, int(2) });
    const c = try arrayOf(vm, &.{ .{ .array = inner2 }, int(3) });
    const short = try arrayOf(vm, &.{.{ .array = inner2 }});
    try expectEqualBuiltin(vm, .{ .array = a }, .{ .array = b }, true);
    try expectEqualBuiltin(vm, .{ .array = a }, .{ .array = c }, false);
    try expectEqualBuiltin(vm, .{ .array = a }, .{ .array = short }, false);
    try expectEqualBuiltin(vm, .{ .array = try vm.arrayNew(0) }, .{ .array = try vm.arrayNew(4) }, true);
    // An array always equals itself, even holding NaN.
    const nan = try arrayOf(vm, &.{.{ .float = std.math.nan(f64) }});
    try expectEqualBuiltin(vm, .{ .array = nan }, .{ .array = nan }, true);

    // Maps: same keys and values, in any order.
    const m1 = try vm.mapNew();
    try vm.mapSet(m1, int(1), .{ .array = inner1 });
    try vm.mapSet(m1, .{ .string = try vm.stringNew("k") }, int(5));
    const m2 = try vm.mapNew();
    try vm.mapSet(m2, .{ .string = try vm.stringNew("k") }, .{ .float = 5 });
    try vm.mapSet(m2, int(1), .{ .array = inner2 });
    const m3 = try vm.mapNew();
    try vm.mapSet(m3, int(1), .{ .array = inner2 });
    try vm.mapSet(m3, int(2), int(5));
    try expectEqualBuiltin(vm, .{ .map = m1 }, .{ .map = m2 }, true);
    try expectEqualBuiltin(vm, .{ .map = m1 }, .{ .map = m3 }, false);
    // 1 and 1.0 are different map keys.
    const k_int = try vm.mapNew();
    try vm.mapSet(k_int, int(1), int(0));
    const k_float = try vm.mapNew();
    try vm.mapSet(k_float, .{ .float = 1 }, int(0));
    try expectEqualBuiltin(vm, .{ .map = k_int }, .{ .map = k_float }, false);
    // Different kinds of container.
    try expectEqualBuiltin(vm, .{ .map = try vm.mapNew() }, .{ .array = try vm.arrayNew(0) }, false);
}

test "builtin std.value.equal tracks nesting on the guest stack" {
    // Nest two equal arrays 30 deep: 3 stack slots a level is 90, more
    // than RoomyVm's 64 (the frame uses some too).
    var rv: RoomyVm = .{};
    const vm = try rv.init(equal_program, false);
    var a = try arrayOf(vm, &.{.{ .integer = 1 }});
    var b = try arrayOf(vm, &.{.{ .integer = 1 }});
    for (0..10) |_| {
        a = try arrayOf(vm, &.{.{ .array = a }});
        b = try arrayOf(vm, &.{.{ .array = b }});
    }
    try vm.run(0, &.{ .{ .array = a }, .{ .array = b } });
    try t.expect(vm.results().?[0].boolean);
    for (0..20) |_| {
        a = try arrayOf(vm, &.{.{ .array = a }});
        b = try arrayOf(vm, &.{.{ .array = b }});
    }
    try t.expectError(VmTrapError.StackOverflow, vm.run(0, &.{ .{ .array = a }, .{ .array = b } }));
}

test "builtin std.value.equal charges per value, so shared structure can't run long" {
    // a = [a, a] ten times: 2^10 paths to compare, each one charged.
    var rv: RoomyVm = .{};
    const vm = try rv.init(equal_program, false);
    var a = try arrayOf(vm, &.{.{ .integer = 1 }});
    var b = try arrayOf(vm, &.{.{ .integer = 1 }});
    for (0..10) |_| {
        a = try arrayOf(vm, &.{ .{ .array = a }, .{ .array = a } });
        b = try arrayOf(vm, &.{ .{ .array = b }, .{ .array = b } });
    }
    vm.fuel = 1000;
    try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{ .{ .array = a }, .{ .array = b } }));
    // With enough, it finishes.
    vm.reset();
    vm.fuel = 100_000;
    a = try arrayOf(vm, &.{.{ .integer = 1 }});
    b = try arrayOf(vm, &.{.{ .integer = 1 }});
    for (0..10) |_| {
        a = try arrayOf(vm, &.{ .{ .array = a }, .{ .array = a } });
        b = try arrayOf(vm, &.{ .{ .array = b }, .{ .array = b } });
    }
    try vm.run(0, &.{ .{ .array = a }, .{ .array = b } });
    try t.expect(vm.results().?[0].boolean);
    try t.expect(vm.fuel < 100_000 - 2047);
}

test "builtin std.string.split" {
    const cases = [_]struct { s: []const u8, sep: []const u8, expected: []const []const u8 }{
        .{ .s = "a,b,", .sep = ",", .expected = &.{ "a", "b", "" } },
        .{ .s = "", .sep = ",", .expected = &.{""} },
        .{ .s = "abc", .sep = "abc", .expected = &.{ "", "" } },
        .{ .s = "a--b---c", .sep = "--", .expected = &.{ "a", "b", "-c" } },
        .{ .s = "caf\u{e9} ok", .sep = " ", .expected = &.{ "caf\u{e9}", "ok" } },
        .{ .s = "a\u{e9}\u{1f600}", .sep = "", .expected = &.{ "a", "\u{e9}", "\u{1f600}" } },
        .{ .s = "", .sep = "", .expected = &.{} },
    };
    for ([_]bool{ false, true }) |gc_stress| {
        for (cases) |case| {
            var rv: RoomyVm = .{};
            const vm = try rv.init(callProgram("std.string.split", 2), gc_stress);
            const s = try vm.stringNew(case.s);
            const sep = try vm.stringNew(case.sep);
            _ = try vm.stringNew("garbage, for a collection to free");
            vm.run(0, &.{ .{ .string = s }, .{ .string = sep } }) catch |e| {
                std.debug.print("split({s}, {s})\n", .{ case.s, case.sep });
                return e;
            };
            const out = vm.results().?[0].array;
            try t.expectEqual(case.expected.len, try vm.arrayLen(out));
            for (case.expected, 0..) |want, i| {
                const piece = (try vm.arrayGet(out, @intCast(i))).string;
                try t.expectEqualStrings(want, try vm.stringBytes(piece));
                try t.expectEqual(std.unicode.utf8CountCodepoints(want) catch unreachable, try @import("./string.zig").len(&vm.heap, piece));
            }
            try t.expectEqual(vm.stack.len, rv.stack.len); // scratch released
        }
    }
}

test "builtin std.string.join" {
    for ([_]bool{ false, true }) |gc_stress| {
        var rv: RoomyVm = .{};
        const vm = try rv.init(callProgram("std.string.join", 2), gc_stress);
        const items = try arrayOf(vm, &.{
            .{ .string = try vm.stringNew("a") },
            .{ .string = try vm.stringNew("\u{e9}") },
            .{ .string = try vm.stringNew("") },
        });
        const sep = try vm.stringNew(", ");
        try vm.run(0, &.{ .{ .array = items }, .{ .string = sep } });
        const out = vm.results().?[0].string;
        try t.expectEqualStrings("a, \u{e9}, ", try vm.stringBytes(out));
        try t.expectEqual(6, try @import("./string.zig").len(&vm.heap, out));

        try vm.run(0, &.{ .{ .array = try vm.arrayNew(0) }, .{ .string = sep } });
        try t.expectEqualStrings("", try vm.stringBytes(vm.results().?[0].string));

        const bad = try arrayOf(vm, &.{ .{ .string = sep }, .{ .integer = 1 } });
        try t.expectError(VmTrapError.TypeMismatch, vm.run(0, &.{ .{ .array = bad }, .{ .string = sep } }));
    }
}

test "builtin std.string.from_float" {
    const cases = [_]struct { f: f64, expected: []const u8 }{
        .{ .f = 7, .expected = "7" },
        .{ .f = -0.0, .expected = "0" },
        .{ .f = 0.1, .expected = "0.1" },
        .{ .f = -2.5, .expected = "-2.5" },
        .{ .f = 1e21, .expected = "1e+21" },
        .{ .f = 1.5e300, .expected = "1.5e+300" },
        .{ .f = 1e-7, .expected = "1e-7" },
        .{ .f = 1.2345678901234568e20, .expected = "123456789012345680000" },
        .{ .f = std.math.nan(f64), .expected = "NaN" },
        .{ .f = std.math.inf(f64), .expected = "Infinity" },
        .{ .f = -std.math.inf(f64), .expected = "-Infinity" },
    };
    for (cases) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(callProgram("std.string.from_float", 1), false);
        try vm.run(0, &.{.{ .float = case.f }});
        t.expectEqualStrings(case.expected, try vm.stringBytes(vm.results().?[0].string)) catch |e| {
            std.debug.print("from_float({e})\n", .{case.f});
            return e;
        };
    }
}

test "builtin std.string.parse_int and parse_float" {
    const ints = [_]struct { s: []const u8, expected: ?i64 }{
        .{ .s = "42", .expected = 42 },
        .{ .s = "-7", .expected = -7 },
        .{ .s = "+7", .expected = 7 },
        .{ .s = "-9223372036854775808", .expected = std.math.minInt(i64) },
        .{ .s = "9223372036854775808", .expected = null },
        .{ .s = "", .expected = null },
        .{ .s = "-", .expected = null },
        .{ .s = " 1", .expected = null },
        .{ .s = "1_000", .expected = null },
        .{ .s = "1.0", .expected = null },
        .{ .s = "0x10", .expected = null },
    };
    for (ints) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(callProgram("std.string.parse_int", 1), false);
        try vm.run(0, &.{.{ .string = try vm.stringNew(case.s) }});
        const r = vm.results().?[0];
        errdefer std.debug.print("parse_int({s}) = {any}\n", .{ case.s, r });
        if (case.expected) |want| try t.expectEqual(want, r.integer) else try t.expect(r == .nil);
    }
    const floats = [_]struct { s: []const u8, expected: ?f64 }{
        .{ .s = "1", .expected = 1 },
        .{ .s = "-2.5", .expected = -2.5 },
        .{ .s = ".5", .expected = 0.5 },
        .{ .s = "3.", .expected = 3 },
        .{ .s = "1e-3", .expected = 0.001 },
        .{ .s = "1E+3", .expected = 1000 },
        .{ .s = ".", .expected = null },
        .{ .s = "1e", .expected = null },
        .{ .s = "inf", .expected = null },
        .{ .s = "nan", .expected = null },
        .{ .s = "1_0", .expected = null },
        .{ .s = "0x1p3", .expected = null },
        .{ .s = " 1", .expected = null },
        .{ .s = "", .expected = null },
    };
    for (floats) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(callProgram("std.string.parse_float", 1), false);
        try vm.run(0, &.{.{ .string = try vm.stringNew(case.s) }});
        const r = vm.results().?[0];
        if (case.expected) |want| try t.expectEqual(want, r.float) else try t.expect(r == .nil);
    }
}
