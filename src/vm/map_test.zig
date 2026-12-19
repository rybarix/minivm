const std = @import("std");
const t = std.testing;

const internals = @import("./internals.zig");
const heap_mod = @import("./heap.zig");
const map = @import("./map.zig");
const Value = @import("./value.zig").Value;
const Vm = internals.Vm;
const Frame = internals.Frame;
const Binding = internals.Binding;
const Instruction = internals.Instruction;
const Program = internals.Program;
const VmTrapError = internals.VmTrapError;
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;

const TestVm = struct {
    stack: [16]Value = undefined,
    frames: [2]Frame = undefined,
    memory: [32768]u8 align(heap_mod.alignment) = undefined,
    worklist: [4]Ref = undefined,
    bindings: [1]Binding = undefined,
    vm: Vm = undefined,

    fn init(tv: *TestVm, program: Program, gc_stress: bool) !*Vm {
        const loaded = try internals.loadProgram(program);
        for (program.imports, 0..) |import, i| tv.bindings[i] = Binding.forBuiltin(import.name).?;
        tv.vm = .{
            .stack = &tv.stack,
            .frames = &tv.frames,
            .heap = Heap.init(&tv.memory),
            .gc_worklist = &tv.worklist,
            .gc_stress = gc_stress,
            .program = loaded,
            .bindings = tv.bindings[0..program.imports.len],
        };
        return &tv.vm;
    }

    fn host(tv: *TestVm) !*Vm {
        return tv.init(.{}, false);
    }
};

fn int(i: i64) Value {
    return .{ .integer = i };
}

/// The map's keys, in iteration order, as integers.
fn expectKeys(vm: *Vm, m: Ref, expected: []const i64) !void {
    var cursor: u32 = 0;
    var i: usize = 0;
    while (try vm.mapNext(m, &cursor)) |entry| : (i += 1) {
        try t.expect(i < expected.len);
        try t.expectEqual(expected[i], entry.key.integer);
    }
    try t.expectEqual(expected.len, i);
    try t.expectEqual(expected.len, try vm.mapLen(m));
}

// --- map.zig, through the host API ---

test "map set, get, overwrite and delete" {
    var tv: TestVm = .{};
    const vm = try tv.host();
    const m = try vm.mapNew();
    try t.expectEqual(null, try vm.mapGet(m, int(1)));
    try t.expectEqual(0, try vm.mapLen(m));

    try vm.mapSet(m, int(1), int(10));
    try vm.mapSet(m, int(2), int(20));
    try vm.mapSet(m, int(1), int(11)); // overwrite: same place, same count
    try t.expectEqual(11, (try vm.mapGet(m, int(1))).?.integer);
    try t.expectEqual(20, (try vm.mapGet(m, int(2))).?.integer);
    try expectKeys(vm, m, &.{ 1, 2 });

    var unlimited: u64 = std.math.maxInt(u64);
    const meter: map.Meter = .{ .fuel = &unlimited };
    try t.expect(try map.delete(&vm.heap, m, int(1), meter));
    try t.expect(!try map.delete(&vm.heap, m, int(1), meter));
    try t.expectEqual(null, try vm.mapGet(m, int(1)));
    try expectKeys(vm, m, &.{2});

    // Back again: at the end, like a new key.
    try vm.mapSet(m, int(1), int(12));
    try expectKeys(vm, m, &.{ 2, 1 });
}

test "map keeps insertion order as it grows and deletes" {
    var tv: TestVm = .{};
    const vm = try tv.host();
    const m = try vm.mapNew();
    var unlimited: u64 = std.math.maxInt(u64);
    const meter: map.Meter = .{ .fuel = &unlimited };

    var expected: [100]i64 = undefined;
    for (0..100) |i| {
        try vm.mapSet(m, int(@intCast(i)), int(@intCast(i * 10)));
        expected[i] = @intCast(i);
    }
    try expectKeys(vm, m, &expected);
    for (0..100) |i| {
        try t.expectEqual(@as(i64, @intCast(i * 10)), (try vm.mapGet(m, int(@intCast(i)))).?.integer);
    }

    // Delete the even keys, then add more: growing compacts the deleted
    // entries away and keeps the order.
    var kept: [110]i64 = undefined;
    var n: usize = 0;
    for (0..100) |i| {
        if (i % 2 == 0) {
            try t.expect(try map.delete(&vm.heap, m, int(@intCast(i)), meter));
        } else {
            kept[n] = @intCast(i);
            n += 1;
        }
    }
    // 60 more: past the capacity of 128, so it grows with 50 deleted entries in it.
    for (100..160) |i| {
        try vm.mapSet(m, int(@intCast(i)), int(0));
        kept[n] = @intCast(i);
        n += 1;
    }
    try expectKeys(vm, m, kept[0..n]);
}

test "map key equality: strings by content, floats like SameValueZero, refs by identity" {
    var tv: TestVm = .{};
    const vm = try tv.host();
    const m = try vm.mapNew();

    // Two string objects, same text: the same key.
    try vm.mapSet(m, .{ .string = try vm.stringNew("caf\u{e9}") }, int(1));
    try t.expectEqual(1, (try vm.mapGet(m, .{ .string = try vm.stringNew("caf\u{e9}") })).?.integer);
    try t.expectEqual(null, try vm.mapGet(m, .{ .string = try vm.stringNew("cafe") }));

    // Integer 1 and float 1.0 are different keys.
    try vm.mapSet(m, int(1), int(2));
    try vm.mapSet(m, .{ .float = 1.0 }, int(3));
    try t.expectEqual(2, (try vm.mapGet(m, int(1))).?.integer);
    try t.expectEqual(3, (try vm.mapGet(m, .{ .float = 1.0 })).?.integer);

    // NaN finds NaN, and -0 finds 0.
    try vm.mapSet(m, .{ .float = std.math.nan(f64) }, int(4));
    try t.expectEqual(4, (try vm.mapGet(m, .{ .float = -std.math.nan(f64) })).?.integer);
    try vm.mapSet(m, .{ .float = 0.0 }, int(5));
    try t.expectEqual(5, (try vm.mapGet(m, .{ .float = -0.0 })).?.integer);

    // nil and booleans are keys too.
    try vm.mapSet(m, Value.nilValue(), int(6));
    try vm.mapSet(m, .{ .boolean = false }, int(7));
    try t.expectEqual(6, (try vm.mapGet(m, Value.nilValue())).?.integer);
    try t.expectEqual(7, (try vm.mapGet(m, .{ .boolean = false })).?.integer);

    // Two empty arrays are different keys, and a map can be a key.
    const a = try vm.arrayNew(0);
    const b = try vm.arrayNew(0);
    try vm.mapSet(m, .{ .array = a }, int(8));
    try t.expectEqual(8, (try vm.mapGet(m, .{ .array = a })).?.integer);
    try t.expectEqual(null, try vm.mapGet(m, .{ .array = b }));
    try vm.mapSet(m, .{ .map = m }, int(9));
    try t.expectEqual(9, (try vm.mapGet(m, .{ .map = m })).?.integer);
    try t.expectEqual(9, try vm.mapLen(m));
}

test "map rejects refs to anything else, and corrupted maps" {
    var tv: TestVm = .{};
    const vm = try tv.host();
    const arr = try vm.arrayNew(0);
    try t.expectError(error.IllegalRef, vm.mapLen(arr));
    try t.expectError(error.IllegalRef, vm.mapSet(arr, int(1), int(1)));

    const m = try vm.mapNew();
    try vm.mapSet(m, int(1), int(1));
    const obj: *[8]u32 = @ptrCast(@alignCast((try vm.heap.payload(m)).ptr));
    const good = obj.*;
    const corruptions = [_]struct { field: usize, value: u32 }{
        .{ .field = 0, .value = 5 }, // count > used
        .{ .field = 1, .value = 9 }, // used > cap
        .{ .field = 3, .value = 12 }, // index_cap not a power of two
        .{ .field = 3, .value = 4 }, // index_cap < 2 * cap
        .{ .field = 4, .value = good[5] }, // slots pointing at the table block
        .{ .field = 5, .value = 8 }, // table pointing somewhere else
    };
    for (corruptions) |c| {
        obj.* = good;
        obj[c.field] = c.value;
        t.expectError(error.IllegalRef, vm.mapGet(m, int(1))) catch |e| {
            std.debug.print("corrupt field {d} = {d}\n", .{ c.field, c.value });
            return e;
        };
    }
    obj.* = good;
    try t.expectEqual(1, (try vm.mapGet(m, int(1))).?.integer);
}

// --- the VM's map instructions ---

const k0: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 0 } };
const k1: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 1 } };
const k2: Instruction = .{ .unsig = .{ .op = .push_const, .imm = 2 } };
const s0: Instruction = .{ .unsig = .{ .op = .push_string, .imm = 0 } };
const s1: Instruction = .{ .unsig = .{ .op = .push_string, .imm = 1 } };
const ld0: Instruction = .{ .unsig = .{ .op = .load_local, .imm = 0 } };
const st0: Instruction = .{ .unsig = .{ .op = .store_local, .imm = 0 } };
const map_new: Instruction = .{ .simple = .{ .op = .map_new } };
const map_get: Instruction = .{ .simple = .{ .op = .map_get } };
const map_set: Instruction = .{ .simple = .{ .op = .map_set } };
const map_has: Instruction = .{ .simple = .{ .op = .map_has } };
const map_delete: Instruction = .{ .simple = .{ .op = .map_delete } };
const length: Instruction = .{ .simple = .{ .op = .len } };
const dup: Instruction = .{ .simple = .{ .op = .dup } };
const drop: Instruction = .{ .simple = .{ .op = .drop } };
const add: Instruction = .{ .simple = .{ .op = .add } };
const ret: Instruction = .{ .simple = .{ .op = .ret } };
const call0: Instruction = .{ .unsig = .{ .op = .call_import, .imm = 0 } };

/// Container-level, so the slices outlive `mapProgram`'s frame.
const map_constants = [_]Value{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 } };

fn mapProgram(code: []const Instruction, comptime return_count: u8) Program {
    return .{
        .code = code,
        .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 6, .return_count = return_count }},
        .constants = &map_constants,
        .strings = &.{ "apple", "pear" },
    };
}

test "vm map_set, map_get, map_has, map_delete and len" {
    // m = {}, m["apple"] = 1, m["pear"] = 2, m["apple"] = 3 (each key a fresh
    // string), then: m["apple"] + m["pear"], has "pear", delete "pear",
    // delete "pear" again, m["pear"] (nil), len(m)
    const code = [_]Instruction{
        map_new,    st0,
        ld0,        s0,
        k0,         map_set,
        ld0,        s1,
        k1,         map_set,
        ld0,        s0,
        k2,         map_set,
        ld0,        s0,
        map_get,    ld0,
        s1,         map_get,
        add,        ld0,
        s1,         map_has,
        ld0,        s1,
        map_delete, ld0,
        s1,         map_delete,
        ld0,        s1,
        map_get,    ld0,
        length,     ret,
    };
    for ([_]bool{ false, true }) |gc_stress| {
        var tv: TestVm = .{};
        const vm = try tv.init(mapProgram(&code, 6), gc_stress);
        try vm.run(0, &.{});
        const r = vm.results().?;
        try t.expectEqual(5, r[0].integer);
        try t.expect(r[1].boolean);
        try t.expect(r[2].boolean);
        try t.expect(!r[3].boolean);
        try t.expect(r[4] == .nil);
        try t.expectEqual(1, r[5].integer);
        if (gc_stress) try t.expect(vm.gc_runs > 0);
    }
}

test "vm maps keep their keys and values alive through collections" {
    // 30 entries {i: "apple" + ...}: the strings are only reachable through
    // the map, and stress mode collects before every allocation.
    var tv: TestVm = .{};
    const vm = try tv.init(.{}, true);
    // Built by the guest, so collections run in between: a loop would need
    // more instructions than this test is about, so it builds 30 by hand.
    var code: [30 * 5 + 3]Instruction = undefined;
    code[0] = map_new;
    code[1] = st0;
    for (0..30) |i| {
        code[2 + 5 * i ..][0..5].* = .{ ld0, .{ .unsig = .{ .op = .push_const, .imm = @intCast(i) } }, s0, map_set, .{ .simple = .{ .op = .nop } } };
    }
    code[152] = ret;
    var constants: [30]Value = undefined;
    for (&constants, 0..) |*c, i| c.* = int(@intCast(i));
    code[151] = ld0;
    vm.program = try internals.loadProgram(.{
        .code = &code,
        .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 4, .return_count = 1 }},
        .constants = &constants,
        .strings = &.{"apple"},
    });
    try vm.run(0, &.{});
    try t.expect(vm.gc_runs >= 30);
    const m = vm.results().?[0].map;
    try t.expectEqual(30, try vm.mapLen(m));
    for (0..30) |i| {
        const v = (try vm.mapGet(m, int(@intCast(i)))).?;
        try t.expectEqualStrings("apple", try vm.stringBytes(v.string));
    }
}

test "vm map instructions charge fuel for hashing, probing and comparing" {
    // map_new, dup, push "apple", push 1, map_set, push "apple", map_get, ret
    const code = [_]Instruction{ map_new, dup, s0, k0, map_set, s0, map_get, ret };
    // 8 instructions, plus: clearing the entry frame's local (1), two
    // pushes of "apple" (5 each), the set (hash 5, one probe), the get
    // (hash 5, one probe, and 5 comparing two copies).
    const total = 8 + 1 + 5 + 5 + (5 + 1) + (5 + 1 + 5);
    var tv: TestVm = .{};
    const vm = try tv.init(mapProgram(&code, 1), false);
    // Plus the heap work of allocating the map, its storage and the strings.
    vm.fuel = 1000;
    try vm.run(0, &.{});
    try t.expectEqual(1, vm.results().?[0].integer);
    const work = vm.heap.work;
    try t.expectEqual(total + work, 1000 - vm.fuel);

    vm.reset();
    // 1 short is the ret's fuel: 2 short runs out in the get, which
    // allocates nothing, so all the heap work came before it.
    vm.fuel = total + work - 2;
    try t.expectError(VmTrapError.OutOfFuel, vm.run(0, &.{}));
    try t.expectEqual(6, vm.trapIp().?); // the map_get, comparing
}

test "vm map instruction traps" {
    const TestCase = struct { name: []const u8, code: []const Instruction };
    const cases = [_]TestCase{
        .{ .name = "map_get on an integer", .code = &.{ k0, k0, map_get, ret } },
        .{ .name = "map_set on a string", .code = &.{ s0, k0, k0, map_set, k0, ret } },
        .{ .name = "map_has on nil", .code = &.{ k0, s0, map_has, ret } },
    };
    for (cases) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(mapProgram(case.code, 1), false);
        t.expectError(VmTrapError.TypeMismatch, vm.run(0, &.{})) catch |e| {
            std.debug.print("case: {s}\n", .{case.name});
            return e;
        };
    }

    // A map too big for the heap: HeapExhausted, not a crash.
    var tv: TestVm = .{};
    const code = [_]Instruction{ map_new, st0 } ++ grow_forever;
    const vm = try tv.init(mapProgram(&code, 1), false);
    try t.expectError(VmTrapError.HeapExhausted, vm.run(0, &.{}));
}

/// m[len(m)] = 1, forever: the map grows until the heap is full.
const grow_forever = [_]Instruction{ ld0, ld0, length, k0, map_set, .{ .sig = .{ .op = .goto, .imm = -6 } } };

test "builtin std.map.keys and std.map.values" {
    var tv: TestVm = .{};
    const keys_vm = try tv.init(.{
        .code = &.{ .{ .unsig = .{ .op = .load_local, .imm = 0 } }, call0, ret },
        .functions = &.{.{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 1 }},
        .imports = &.{.{ .name = "std.map.keys", .arity = 1, .return_count = 1 }},
    }, true);
    const m = try keys_vm.mapNew();
    for ([_]i64{ 3, 1, 2 }) |k| try keys_vm.mapSet(m, int(k), int(k * 10));
    try keys_vm.run(0, &.{.{ .map = m }});
    const keys = keys_vm.results().?[0].array;
    try t.expectEqual(3, try keys_vm.arrayLen(keys));
    for ([_]i64{ 3, 1, 2 }, 0..) |k, i| try t.expectEqual(k, (try keys_vm.arrayGet(keys, @intCast(i))).integer);

    var tv2: TestVm = .{};
    const values_vm = try tv2.init(.{
        .code = &.{ .{ .unsig = .{ .op = .load_local, .imm = 0 } }, call0, ret },
        .functions = &.{.{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 1 }},
        .imports = &.{.{ .name = "std.map.values", .arity = 1, .return_count = 1 }},
    }, true);
    const m2 = try values_vm.mapNew();
    for ([_]i64{ 3, 1, 2 }) |k| try values_vm.mapSet(m2, int(k), int(k * 10));
    try values_vm.run(0, &.{.{ .map = m2 }});
    const values = values_vm.results().?[0].array;
    for ([_]i64{ 30, 10, 20 }, 0..) |v, i| try t.expectEqual(v, (try values_vm.arrayGet(values, @intCast(i))).integer);

    values_vm.reset();
    try t.expectError(VmTrapError.TypeMismatch, values_vm.run(0, &.{int(1)}));
}

test "builtin std.map.keys pays for deleted entries it walks past" {
    var tv: TestVm = .{};
    const vm = try tv.init(.{
        .code = &.{ .{ .unsig = .{ .op = .load_local, .imm = 0 } }, call0, ret },
        .functions = &.{.{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 1 }},
        .imports = &.{.{ .name = "std.map.keys", .arity = 1, .return_count = 1 }},
    }, false);
    var unlimited: u64 = std.math.maxInt(u64);
    const meter: map.Meter = .{ .fuel = &unlimited };
    const m = try vm.mapNew();
    for (0..10) |i| try vm.mapSet(m, int(@intCast(i)), int(0));
    for (0..9) |i| try t.expect(try map.delete(&vm.heap, m, int(@intCast(i)), meter));

    // One key left, but iterating walks all 10 entries: 3 instructions + 10,
    // plus the heap work of allocating the keys array.
    const before = vm.heap.work;
    vm.fuel = 1000;
    try vm.run(0, &.{.{ .map = m }});
    try t.expectEqual(3 + 10 + (vm.heap.work - before), 1000 - vm.fuel);
    try t.expectEqual(1, try vm.arrayLen(vm.results().?[0].array));
}

test "map with a corrupted count traps instead of wrapping" {
    var tv: TestVm = .{};
    const vm = try tv.host();
    var unlimited: u64 = std.math.maxInt(u64);
    const meter: map.Meter = .{ .fuel = &unlimited };
    const m = try vm.mapNew();
    try vm.mapSet(m, int(1), int(1));
    const obj: *[8]u32 = @ptrCast(@alignCast((try vm.heap.payload(m)).ptr));
    obj[0] = 0; // count 0, though entry 0 is live
    try t.expectError(error.IllegalRef, map.delete(&vm.heap, m, int(1), meter));
    try t.expectEqual(0, obj[0]);
}

test "map growth with a corrupted count traps before writing past the new storage" {
    var tv: TestVm = .{};
    const vm = try tv.host();
    const m = try vm.mapNew();
    for (0..8) |i| try vm.mapSet(m, int(@intCast(i)), int(0)); // cap 8, full
    const obj: *[8]u32 = @ptrCast(@alignCast((try vm.heap.payload(m)).ptr));
    obj[0] = 1; // count 1: growth sizes the new storage for 1, but 8 are live
    // Before the fix: writes past the new 4-entry storage, then an endless probe.
    try t.expectError(error.IllegalRef, vm.mapSet(m, int(100), int(0)));
    try t.expectEqual(8, obj[1]); // all or nothing: the map wasn't replaced
}

test "builtin std.map.keys on a corrupted count allocates once, then traps" {
    var tv: TestVm = .{};
    const vm = try tv.init(.{
        .code = &.{ .{ .unsig = .{ .op = .load_local, .imm = 0 } }, call0, ret },
        .functions = &.{.{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 1 }},
        .imports = &.{.{ .name = "std.map.keys", .arity = 1, .return_count = 1 }},
    }, false);
    const m = try vm.mapNew();
    for (0..3) |i| try vm.mapSet(m, int(@intCast(i)), int(0));
    const obj: *[8]u32 = @ptrCast(@alignCast((try vm.heap.payload(m)).ptr));
    obj[0] = 1; // count 1, 3 live

    // What one array with room for 1 takes: the builtin's only allocation.
    const before = vm.heap.top;
    _ = try vm.arrayNew(1);
    const one_array = vm.heap.top - before;

    const top = vm.heap.top;
    try t.expectError(VmTrapError.IllegalRef, vm.run(0, &.{.{ .map = m }}));
    try t.expectEqual(one_array, vm.heap.top - top); // no growth of the array
}

test "vm map growth pays for every entry it walks, deleted ones included" {
    var tv: TestVm = .{};
    const vm = try tv.init(.{
        .code = &.{ ld0, k0, k1, map_set, ret },
        .functions = &.{.{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 3, .return_count = 0 }},
        .constants = &map_constants,
    }, false);
    var unlimited: u64 = std.math.maxInt(u64);
    const meter: map.Meter = .{ .fuel = &unlimited };
    const m = try vm.mapNew();
    for (10..14) |i| try vm.mapSet(m, int(@intCast(i)), int(0)); // cap 4, full
    for (10..13) |i| try t.expect(try map.delete(&vm.heap, m, int(@intCast(i)), meter));

    // m[1] = 2 grows the map: it walks all 4 entries (3 deleted) and moves
    // key 13 into an empty index (no extra probes). Then the set probes
    // once, or twice if key 1 starts where key 13 sits (index_cap is 8).
    // Integer keys cost nothing to hash.
    const h1 = try map.hash(&vm.heap, int(1), meter) & 7;
    const h13 = try map.hash(&vm.heap, int(13), meter) & 7;
    const probes: u64 = if (h1 == h13) 2 else 1;
    const total = 5 + 4 + probes;
    // Plus the heap work of allocating the grown storage.
    const before = vm.heap.work;
    vm.fuel = 1000;
    try vm.run(0, &.{.{ .map = m }});
    try t.expectEqual(total + (vm.heap.work - before), 1000 - vm.fuel);
    try t.expectEqual(2, try vm.mapLen(m));
}
