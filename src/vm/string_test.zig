const std = @import("std");
const t = std.testing;

const internals = @import("./internals.zig");
const heap_mod = @import("./heap.zig");
const string = @import("./string.zig");
const Value = @import("./value.zig").Value;
const Vm = internals.Vm;
const Frame = internals.Frame;
const Instruction = internals.Instruction;
const Program = internals.Program;
const LoadError = internals.LoadError;
const VmTrapError = internals.VmTrapError;
const Heap = heap_mod.Heap;

// --- string.zig ---

test "string validate counts code points and rejects bad UTF-8" {
    try t.expectEqual(0, try string.validate(""));
    try t.expectEqual(5, try string.validate("hello"));
    try t.expectEqual(2, try string.validate("h\u{e9}")); // é: 2 bytes
    try t.expectEqual(1, try string.validate("\u{1f600}")); // 😀: 4 bytes
    try t.expectEqual(2, try string.validate("\u{1f44d}\u{1f3fd}")); // 👍🏽: 2 code points

    const bad = [_][]const u8{
        "\x80", // a lone continuation byte
        "\xc3", // cut short
        "\xc0\xaf", // overlong '/'
        "\xed\xa0\x80", // a surrogate
        "\xf4\x90\x80\x80", // past U+10FFFF
        "ok\xff",
    };
    for (bad) |text| {
        try t.expectError(error.InvalidUtf8, string.validate(text));
    }
}

test "string alloc, bytes and len" {
    var memory: [128]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    const ref = try string.alloc(&heap, 3, 2);
    @memcpy(try string.bytesMut(&heap, ref), "h\u{e9}");
    try t.expectEqualStrings("h\u{e9}", try string.bytes(&heap, ref));
    try t.expectEqual(2, try string.len(&heap, ref));
    try t.expect(!try string.isAscii(&heap, ref));

    // Inconsistent counts are refused, and too much for the heap is HeapExhausted.
    try t.expectError(error.HeapExhausted, string.alloc(&heap, 2, 3));
    try t.expectError(error.HeapExhausted, string.alloc(&heap, 1000, 1000));
}

test "string ops reject refs to anything else" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    const arr = try @import("./array.zig").new(&heap, 2);
    try t.expectError(error.IllegalRef, string.len(&heap, arr));
    try t.expectError(error.IllegalRef, string.bytes(&heap, arr));
    try t.expectError(error.IllegalRef, string.len(&heap, heap_mod.Ref.toRef(0)));

    // A corrupted object: more code points than bytes, or bytes past its block.
    const ref = try string.alloc(&heap, 4, 4);
    const obj: *[2]u32 = @ptrCast(@alignCast((try heap.payload(ref)).ptr));
    obj[1] = 5;
    try t.expectError(error.IllegalRef, string.len(&heap, ref));
    obj[1] = 4;
    obj[0] = 100;
    try t.expectError(error.IllegalRef, string.bytes(&heap, ref));
}

test "string byteOffset walks code points" {
    const text = "a\u{e9}\u{1f600}b"; // 1 + 2 + 4 + 1 bytes
    try t.expectEqual(0, string.byteOffset(text, 4, 0));
    try t.expectEqual(1, string.byteOffset(text, 4, 1));
    try t.expectEqual(3, string.byteOffset(text, 4, 2));
    try t.expectEqual(7, string.byteOffset(text, 4, 3));
    try t.expectEqual(8, string.byteOffset(text, 4, 4));
    try t.expectEqual(2, string.byteOffset("ab", 2, 2)); // ASCII: no walk
}

// --- the VM's string instructions ---

const k0: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 0 } };
const s0: Instruction = .{ .unsig = .{ .op = .push_string, .imm = 0 } };
const s1: Instruction = .{ .unsig = .{ .op = .push_string, .imm = 1 } };
const s2: Instruction = .{ .unsig = .{ .op = .push_string, .imm = 2 } };
const concat: Instruction = .{ .simple = .{ .op = .concat } };
const length: Instruction = .{ .simple = .{ .op = .len } };
const eq: Instruction = .{ .simple = .{ .op = .eq } };
const ne: Instruction = .{ .simple = .{ .op = .ne } };
const lt: Instruction = .{ .simple = .{ .op = .lt } };
const ge: Instruction = .{ .simple = .{ .op = .ge } };
const drop: Instruction = .{ .simple = .{ .op = .drop } };
const ret: Instruction = .{ .simple = .{ .op = .ret } };

const TestVm = struct {
    stack: [16]Value = undefined,
    frames: [2]Frame = undefined,
    memory: [256]u8 align(heap_mod.alignment) = undefined,
    worklist: [4]heap_mod.Ref = undefined,
    vm: Vm = undefined,

    fn init(tv: *TestVm, program: Program, gc_stress: bool) !*Vm {
        tv.vm = .{
            .stack = &tv.stack,
            .frames = &tv.frames,
            .heap = Heap.init(&tv.memory),
            .gc_worklist = &tv.worklist,
            .gc_stress = gc_stress,
            .program = try internals.loadProgram(program),
        };
        return &tv.vm;
    }
};

/// fn() { <code> } with one result and `strings`.
fn stringProgram(code: []const Instruction, strings: []const []const u8) Program {
    return .{
        .code = code,
        .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 4, .return_count = 1 }},
        .constants = &.{.{ .integer = 1 }},
        .strings = strings,
    };
}

test "vm push_string, concat and len" {
    const strings = [_][]const u8{ "h\u{e9}", "llo \u{1f600}", "" };
    for ([_]bool{ false, true }) |gc_stress| {
        // Garbage first (a dropped string), so stress mode has something to free.
        var tv: TestVm = .{};
        const vm = try tv.init(stringProgram(&.{ s1, drop, s0, s1, concat, s2, concat, ret }, &strings), gc_stress);
        try vm.run(0, &.{});
        const out = vm.results().?[0].string;
        try t.expectEqualStrings("h\u{e9}llo \u{1f600}", try vm.stringBytes(out));
        try t.expectEqual(7, try string.len(&vm.heap, out));
        if (gc_stress) try t.expect(vm.gc_runs > 0);

        tv = .{};
        const vm2 = try tv.init(stringProgram(&.{ s0, s1, concat, length, ret }, &strings), gc_stress);
        try vm2.run(0, &.{});
        try t.expectEqual(7, vm2.results().?[0].integer); // code points, not bytes (11)
    }
}

test "vm compares strings by content" {
    const TestCase = struct { a: []const u8, b: []const u8, op: Instruction, expected: bool };
    const cases = [_]TestCase{
        .{ .a = "abc", .b = "abc", .op = eq, .expected = true }, // two copies, equal
        .{ .a = "abc", .b = "abd", .op = eq, .expected = false },
        .{ .a = "abc", .b = "ab", .op = ne, .expected = true },
        .{ .a = "ab", .b = "abc", .op = lt, .expected = true },
        .{ .a = "b", .b = "abc", .op = lt, .expected = false },
        .{ .a = "\u{e9}", .b = "z", .op = ge, .expected = true }, // code point order
        .{ .a = "", .b = "", .op = ge, .expected = true },
    };
    for (cases) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(stringProgram(&.{ s0, s1, case.op, ret }, &.{ case.a, case.b }), false);
        try vm.run(0, &.{});
        try t.expectEqual(case.expected, vm.results().?[0].boolean);
    }

    // A string is never equal to anything else, and doesn't order against it.
    var tv: TestVm = .{};
    const vm = try tv.init(stringProgram(&.{ s0, k0, eq, ret }, &.{"1"}), false);
    try vm.run(0, &.{});
    try t.expectEqual(false, vm.results().?[0].boolean);
    tv = .{};
    const vm2 = try tv.init(stringProgram(&.{ s0, k0, lt, ret }, &.{"1"}), false);
    try t.expectError(VmTrapError.TypeMismatch, vm2.run(0, &.{}));
}

test "vm string instructions charge fuel per byte" {
    // push "hello" (5), push "hello" (5), eq (5), ret: 4 instructions + 15.
    var tv: TestVm = .{};
    const vm = try tv.init(stringProgram(&.{ s0, s0, eq, ret }, &.{"hello"}), false);
    // Plus the heap work of allocating two strings.
    vm.fuel = 1000;
    try vm.run(0, &.{});
    const two_strings = vm.heap.work;
    try t.expectEqual(4 + 15 + two_strings, 1000 - vm.fuel);

    // concat of two 5-byte strings costs 1 + 10. With 9 left for its copy
    // (3 instructions, 10 bytes and two strings' heap work of pushes before
    // it), it traps there.
    tv = .{};
    const vm2 = try tv.init(stringProgram(&.{ s0, s0, concat, ret }, &.{"hello"}), false);
    vm2.fuel = 3 + 10 + two_strings + 9;
    try t.expectError(VmTrapError.OutOfFuel, vm2.run(0, &.{}));
    try t.expectEqual(2, vm2.trapIp().?);
}

test "vm string instruction traps" {
    const TestCase = struct { name: []const u8, code: []const Instruction, expected: VmTrapError };
    const cases = [_]TestCase{
        .{ .name = "string index out of range", .code = &.{ s2, ret }, .expected = VmTrapError.IllegalConstant },
        .{ .name = "concat a non-string", .code = &.{ s0, k0, concat, ret }, .expected = VmTrapError.TypeMismatch },
        .{ .name = "len of an integer", .code = &.{ k0, length, ret }, .expected = VmTrapError.TypeMismatch },
        .{ .name = "string too big for the heap", .code = &.{ s1, ret }, .expected = VmTrapError.HeapExhausted },
    };
    const big: [300]u8 = @splat('x');
    for (cases) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(stringProgram(case.code, &.{ "a", &big }), false);
        t.expectError(case.expected, vm.run(0, &.{})) catch |e| {
            std.debug.print("case: {s}\n", .{case.name});
            return e;
        };
    }
}

test "vm program strings must be valid UTF-8" {
    try t.expectError(LoadError.InvalidUtf8, internals.loadProgram(.{ .strings = &.{ "ok", "\xff" } }));
}

test "vm GC frees dead strings and keeps live ones" {
    // 20 rounds of: push "0123456789abcdef" (a 32-byte block) and drop it,
    // then return one. The 256-byte heap only fits it with collections.
    const code = comptime blk: {
        var c: [42]Instruction = undefined;
        for (0..20) |i| {
            c[2 * i] = s0;
            c[2 * i + 1] = drop;
        }
        c[40] = s0;
        c[41] = ret;
        const final = c;
        break :blk final;
    };
    var tv: TestVm = .{};
    const vm = try tv.init(stringProgram(&code, &.{"0123456789abcdef"}), false);
    try vm.run(0, &.{});
    try t.expect(vm.gc_runs > 0);
    try t.expectEqualStrings("0123456789abcdef", try vm.stringBytes(vm.results().?[0].string));
}

test "vm host string API" {
    var tv: TestVm = .{};
    const vm = try tv.init(stringProgram(&.{ s0, ret }, &.{"x"}), false);
    const ref = try vm.stringNew("caf\u{e9}");
    try t.expectEqualStrings("caf\u{e9}", try vm.stringBytes(ref));
    try t.expectEqual(4, try string.len(&vm.heap, ref));
    try t.expectError(error.InvalidUtf8, vm.stringNew("caf\xe9"));

    // A string goes in as an argument and comes back.
    vm.program = try internals.loadProgram(.{
        .code = &.{ .{ .unsig = .{ .op = .load_local, .imm = 0 } }, ret },
        .functions = &.{.{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 1 }},
    });
    try vm.run(0, &.{.{ .string = ref }});
    try t.expect(vm.results().?[0].string.eql(ref));

    // A made-up string handle is refused, like an array one.
    vm.reset();
    try t.expectError(error.IllegalRef, vm.run(0, &.{.{ .string = heap_mod.Ref.toRef(8) }}));
}
