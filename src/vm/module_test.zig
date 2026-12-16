const std = @import("std");
const t = std.testing;

const internals = @import("./internals.zig");
const module = @import("./module.zig");
const Value = @import("./value.zig").Value;
const Vm = internals.Vm;
const Frame = internals.Frame;
const Program = internals.Program;
const Instruction = internals.Instruction;
const ModuleError = module.ModuleError;

const k0: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 0 } };
const k1: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 1 } };
const add: Instruction = .{ .simple = .{ .op = .add } };
const ret: Instruction = .{ .simple = .{ .op = .ret } };

/// return add(2, 40) through the host. Uses every section, and the extra
/// constants cover every scalar kind.
const sample: Program = .{
    .code = &.{ k0, k1, .{ .unsig = .{ .op = .call_import, .imm = 0 } }, ret },
    .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 1 }},
    .constants = &.{ .{ .integer = 2 }, .{ .integer = 40 }, .{ .float = 0.5 }, .{ .boolean = true }, Value.nilValue() },
    .imports = &.{.{ .name = "host.f", .arity = 2, .return_count = 1 }},
    .strings = &.{"h\u{e9}"},
};

fn hostAdd(_: ?*anyopaque, _: *Vm, args: []const Value, results: []Value) anyerror!internals.HostResult {
    results[0] = .{ .integer = args[0].integer + args[1].integer };
    return .returned;
}

test "module round-trips a program, and the parsed program runs" {
    const bytes = try module.encode(t.allocator, sample);
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("MVM\x00", bytes[0..4]);

    var m = try module.parse(t.allocator, bytes);
    defer m.deinit(t.allocator);

    // Same program back, field for field.
    const p = m.program();
    try t.expectEqual(sample.code.len, p.code.len);
    for (sample.code, p.code) |want, got| try t.expectEqual(want.raw, got.raw);
    try t.expectEqualSlices(internals.FnProto, sample.functions, p.functions);
    try t.expectEqual(sample.imports.len, p.imports.len);
    for (sample.imports, p.imports) |want, got| {
        try t.expectEqualStrings(want.name, got.name);
        try t.expectEqual(want.arity, got.arity);
        try t.expectEqual(want.return_count, got.return_count);
    }
    try t.expectEqual(0, p.imports[0].name.ptr[p.imports[0].name.len]); // 0-terminated for C
    try t.expectEqual(sample.strings.len, p.strings.len);
    for (sample.strings, p.strings) |want, got| try t.expectEqualStrings(want, got);
    for (sample.constants, p.constants) |want, got| try t.expect(want.equal(got) or (want == .nil and got == .nil));

    var stack: [8]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .program = try internals.loadProgram(p),
        .bindings = &.{.{ .host = .{ .arity = 2, .return_count = 1, .func = hostAdd } }},
    };
    try vm.run(0, &.{});
    try t.expectEqual(42, vm.results().?[0].integer);
}

test "module of an empty program is just the header" {
    const bytes = try module.encode(t.allocator, .{});
    defer t.allocator.free(bytes);
    try t.expectEqual(28, bytes.len);
    var m = try module.parse(t.allocator, bytes);
    m.deinit(t.allocator);
}

test "module rejects every cut-off version of a valid module" {
    const bytes = try module.encode(t.allocator, sample);
    defer t.allocator.free(bytes);

    for (0..bytes.len) |len| {
        // Short prefixes can't even hold the magic, which reads as Truncated too.
        t.expectError(ModuleError.Truncated, module.parse(t.allocator, bytes[0..len])) catch |e| {
            std.debug.print("prefix length: {d}\n", .{len});
            return e;
        };
    }
}

test "module rejects malformed bytes" {
    const good = try module.encode(t.allocator, sample);
    defer t.allocator.free(good);

    // Offsets in `sample`'s encoding: header 28, the import 3 + 6 ("host.f"),
    // the function 12, so the constants start at 49. The import's name
    // length is at 30. The five constants end at 129, where the string "hé"
    // (4 + 3 bytes) starts.
    const TestCase = struct { name: []const u8, at: usize, byte: u8, expected: ModuleError };
    const cases = [_]TestCase{
        .{ .name = "bad magic", .at = 0, .byte = 'X', .expected = ModuleError.BadMagic },
        .{ .name = "newer version", .at = 4, .byte = 2, .expected = ModuleError.UnsupportedVersion },
        .{ .name = "header reserved", .at = 6, .byte = 1, .expected = ModuleError.ReservedNotZero },
        .{ .name = "constant tag no Value has", .at = 49, .byte = 99, .expected = ModuleError.InvalidConstant },
        .{ .name = "constant reserved byte", .at = 50, .byte = 1, .expected = ModuleError.InvalidConstant },
        .{ .name = "name longer than the module", .at = 30, .byte = 255, .expected = ModuleError.Truncated },
        .{ .name = "name eats into the function", .at = 30, .byte = 7, .expected = ModuleError.Truncated },
        // One byte short shifts everything after it, so the string's length
        // is read from the wrong place and runs past the end.
        .{ .name = "name one byte short", .at = 30, .byte = 5, .expected = ModuleError.Truncated },
        .{ .name = "string longer than the module", .at = 129, .byte = 200, .expected = ModuleError.Truncated },
        .{ .name = "string eats into the code", .at = 129, .byte = 4, .expected = ModuleError.Truncated },
        .{ .name = "string leaves a byte over", .at = 129, .byte = 2, .expected = ModuleError.TrailingBytes },
        .{ .name = "more code than bytes", .at = 20, .byte = 5, .expected = ModuleError.Truncated },
        .{ .name = "less code than bytes", .at = 20, .byte = 3, .expected = ModuleError.TrailingBytes },
    };

    for (cases) |case| {
        const bytes = try t.allocator.dupe(u8, good);
        defer t.allocator.free(bytes);
        bytes[case.at] = case.byte;
        t.expectError(case.expected, module.parse(t.allocator, bytes)) catch |e| {
            std.debug.print("case: {s}\n", .{case.name});
            return e;
        };
    }

    // A byte after the code.
    const longer = try std.mem.concat(t.allocator, u8, &.{ good, "\x00" });
    defer t.allocator.free(longer);
    try t.expectError(ModuleError.TrailingBytes, module.parse(t.allocator, longer));
}

test "module with huge counts fails before allocating" {
    // Counts of maxInt(u32) in a 28-byte input: rejected by the size check,
    // so the failing allocator is never asked for anything.
    var bytes: [28]u8 = undefined;
    @memcpy(bytes[0..4], module.magic);
    std.mem.writeInt(u16, bytes[4..6], module.version, .little);
    std.mem.writeInt(u16, bytes[6..8], 0, .little);
    for (0..5) |i| std.mem.writeInt(u32, bytes[8 + 4 * i ..][0..4], std.math.maxInt(u32), .little);

    try t.expectError(ModuleError.Truncated, module.parse(t.failing_allocator, &bytes));
}

test "module can't carry a heap ref as a constant" {
    const ref = @import("./heap.zig").Ref.toRef(8);
    for ([_]Value{ .{ .array = ref }, .{ .string = ref }, .{ .map = ref }, .{ .closure = ref }, .{ .cell = ref } }) |c| {
        try t.expectError(module.EncodeError.InvalidConstant, module.encode(t.allocator, .{ .constants = &.{c} }));
    }
}

test "module carries a function's capture count" {
    // A lone function sits right after the 28-byte header: entry_ip u32,
    // arity, return_count, locals_count u16, max_operands u16, then the
    // capture count at 38.
    const program: Program = .{
        .code = &.{ret},
        .functions = &.{.{ .entry_ip = 0, .arity = 1, .return_count = 0, .locals_count = 1, .max_operands = 0, .capture_count = 300 }},
    };
    const bytes = try module.encode(t.allocator, program);
    defer t.allocator.free(bytes);
    try t.expectEqual(300, std.mem.readInt(u16, bytes[38..40], .little));

    bytes[38] = 7;
    bytes[39] = 0;
    var m = try module.parse(t.allocator, bytes);
    defer m.deinit(t.allocator);
    try t.expectEqual(7, m.program().functions[0].capture_count);
}

test "module with a 255-byte import name, the longest allowed" {
    // Found by the fuzzer: the name length plus its 0 byte overflowed a u8.
    const name: [255]u8 = comptime blk: {
        var n: [255]u8 = @splat('a');
        n[1] = '.';
        break :blk n;
    };
    const bytes = try module.encode(t.allocator, .{ .imports = &.{.{ .name = &name, .arity = 0, .return_count = 0 }} });
    defer t.allocator.free(bytes);
    var m = try module.parse(t.allocator, bytes);
    defer m.deinit(t.allocator);
    try t.expectEqualStrings(&name, m.imports[0].name);
}
