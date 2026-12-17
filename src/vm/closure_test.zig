const std = @import("std");
const t = std.testing;

const internals = @import("./internals.zig");
const heap_mod = @import("./heap.zig");
const closure = @import("./closure.zig");
const Value = @import("./value.zig").Value;
const Vm = internals.Vm;
const Frame = internals.Frame;
const Instruction = internals.Instruction;
const Program = internals.Program;
const FnProto = internals.FnProto;
const LoadError = internals.LoadError;
const VmTrapError = internals.VmTrapError;

fn ins(comptime op: anytype, imm: u24) Instruction {
    return .{ .unsig = .{ .op = op, .imm = imm } };
}

const ret = ins(.ret, 0);
const add = ins(.add, 0);
const drop = ins(.drop, 0);
const dup = ins(.dup, 0);
const cell_new = ins(.cell_new, 0);
const cell_get = ins(.cell_get, 0);
const cell_set = ins(.cell_set, 0);

fn k(i: u24) Instruction {
    return ins(.push_const, i);
}
fn ld(i: u24) Instruction {
    return ins(.load_local, i);
}
fn st(i: u24) Instruction {
    return ins(.store_local, i);
}
fn capture(i: u24) Instruction {
    return ins(.load_capture, i);
}
fn makeClosure(f: u24) Instruction {
    return ins(.make_closure, f);
}
fn callClosure(argc: u24) Instruction {
    return ins(.call_closure, argc);
}

/// Constants every test can use: 0, 1, 10, 100.
const constants = [_]Value{ .{ .integer = 0 }, .{ .integer = 1 }, .{ .integer = 10 }, .{ .integer = 100 } };

const TestVm = struct {
    stack: [32]Value = undefined,
    frames: [8]Frame = undefined,
    memory: [1024]u8 align(heap_mod.alignment) = undefined,
    worklist: [2]heap_mod.Ref = undefined,
    pins: [4]Value = @splat(Value.nilValue()),
    vm: Vm = undefined,

    fn init(tv: *TestVm, program: Program, gc_stress: bool) !*Vm {
        tv.vm = .{
            .stack = &tv.stack,
            .frames = &tv.frames,
            .heap = heap_mod.Heap.init(&tv.memory),
            .gc_worklist = &tv.worklist,
            .pins = &tv.pins,
            .gc_stress = gc_stress,
            .program = try internals.loadProgram(program),
        };
        return &tv.vm;
    }
};

/// Runs `program` normally and in GC stress mode, expecting integer results.
fn expectInts(program: Program, expected: []const i64) !void {
    for ([_]bool{ false, true }) |gc_stress| {
        var tv: TestVm = .{};
        const vm = try tv.init(program, gc_stress);
        vm.run(0, &.{}) catch |e| {
            std.debug.print("gc_stress={}: {t} at ip {?d}\n", .{ gc_stress, e, vm.trapIp() });
            return e;
        };
        const r = vm.results().?;
        try t.expectEqual(expected.len, r.len);
        for (expected, r) |want, got| try t.expectEqual(want, got.integer);
    }
}

// counter(): n = n + 1, return n. Its closure is local 0, n lives in a cell
// (capture 0), and local 1 holds the new value.
const counter_fn = [_]Instruction{
    capture(0), cell_get, k(1), add, st(1), // v = cell.get() + 1
    capture(0), ld(1), cell_set, // cell.set(v)
    ld(1),      ret,
};
const counter_proto: FnProto = .{ .entry_ip = 0, .arity = 1, .locals_count = 2, .max_operands = 3, .return_count = 1, .capture_count = 1 };

test "closure: a counter shares its variable through a cell" {
    // c = make_counter(), return c(), c(), c()
    const main = [_]Instruction{
        k(0),  cell_new,       makeClosure(1), st(0), // c = closure(counter, [cell(0)])
        ld(0), callClosure(0), ld(0),          callClosure(0),
        ld(0), callClosure(0), ret,
    };
    const code = main ++ counter_fn;
    var counter = counter_proto;
    counter.entry_ip = main.len;
    try expectInts(.{
        .code = &code,
        .functions = &.{ .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 3, .return_count = 3 }, counter },
        .constants = &constants,
    }, &.{ 1, 2, 3 });
}

test "closure: two counters are independent, two closures on one cell aren't" {
    // a = counter(cell(0)), b = counter(cell(0)), s = cell(10),
    // c = counter(s), d = counter(s): a(), a(), b(), c(), d()
    const main = [_]Instruction{
        k(0), cell_new, makeClosure(1), st(0), // a
        k(0), cell_new, makeClosure(1), st(1), // b
        k(2), cell_new, st(2), // s = cell(10)
        ld(2), makeClosure(1), st(3), // c captures s
        ld(2), makeClosure(1), st(4), // d captures s too
        ld(0), callClosure(0), drop,
        ld(0), callClosure(0), // 2
        ld(1), callClosure(0), // 1
        ld(3), callClosure(0), // 11
        ld(4), callClosure(0), // 12: d sees c's write
        ret,
    };
    const code = main ++ counter_fn;
    var counter = counter_proto;
    counter.entry_ip = main.len;
    try expectInts(.{
        .code = &code,
        .functions = &.{ .{ .entry_ip = 0, .arity = 0, .locals_count = 5, .max_operands = 4, .return_count = 4 }, counter },
        .constants = &constants,
    }, &.{ 2, 1, 11, 12 });
}

test "closure: values are captured by copy" {
    // x = 1, f = closure(add_capture, [x]), x = 100, return f(10), x
    // add_capture(self, y) = capture 0 + y
    const main = [_]Instruction{
        k(1), st(0), // x = 1
        ld(0), makeClosure(1), st(1), // f captures x's value now
        k(3), st(0), // x = 100: f still has 1
        ld(1), k(2), callClosure(1), // f(10)
        ld(0), ret,
    };
    const add_capture = [_]Instruction{ capture(0), ld(1), add, ret };
    const code = main ++ add_capture;
    try expectInts(.{
        .code = &code,
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 2, .max_operands = 3, .return_count = 2 },
            .{ .entry_ip = main.len, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1, .capture_count = 1 },
        },
        .constants = &constants,
    }, &.{ 11, 100 });
}

test "closure: captures and the running closure survive collections" {
    // f = closure(g, [array, cell(string)]) built and called right away, so
    // the closure is only on the stack (then only in g's local 0). g makes
    // garbage, then reads both captures: len(array) + len(cell.get()).
    const main = [_]Instruction{
        ins(.array_new, 3), dup, k(2), ins(.array_push, 0), // [10]
        ins(.push_string, 0), cell_new, // cell("héllo")
        makeClosure(1),       callClosure(0),
        ret,
    };
    const g = [_]Instruction{
        ins(.array_new, 8), drop,         ins(.push_string, 0), drop, // garbage: collections in stress mode
        capture(0),         ins(.len, 0), capture(1),           cell_get,
        ins(.len, 0),       add,          ret,
    };
    const code = main ++ g;
    for ([_]bool{ false, true }) |gc_stress| {
        var tv: TestVm = .{};
        const vm = try tv.init(.{
            .code = &code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 4, .return_count = 1 },
                .{ .entry_ip = main.len, .arity = 1, .locals_count = 1, .max_operands = 2, .return_count = 1, .capture_count = 2 },
            },
            .constants = &constants,
            .strings = &.{"h\u{e9}llo"},
        }, gc_stress);
        try vm.run(0, &.{});
        try t.expectEqual(1 + 5, vm.results().?[0].integer);
        if (gc_stress) try t.expect(vm.gc_runs > 0);
    }
}

test "closure: make_closure charges a fuel per capture" {
    // push 0, push 1, make_closure (2 captures), drop, ret: 5 instructions + 2.
    var tv: TestVm = .{};
    const vm = try tv.init(.{
        .code = &.{ k(0), k(1), makeClosure(1), drop, ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 0 },
            .{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 0, .return_count = 0, .capture_count = 2 },
        },
        .constants = &constants,
    }, false);
    // Plus the heap work of allocating the closure (no collection here).
    vm.fuel = 1000;
    try vm.run(0, &.{});
    try t.expectEqual(5 + 2 + vm.heap.work, 1000 - vm.fuel);
}

test "closure and cell traps" {
    // fn 1 captures 1 (arity 1), fn 2 captures nothing and has no locals.
    const functions = [_]FnProto{
        .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 3, .return_count = 0 },
        .{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 2, .return_count = 0, .capture_count = 1 },
        .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 2, .return_count = 0 },
    };
    const TestCase = struct { name: []const u8, code: []const Instruction, expected: VmTrapError };
    const cases = [_]TestCase{
        .{ .name = "call_closure on an integer", .code = &.{ k(0), callClosure(0) }, .expected = VmTrapError.TypeMismatch },
        .{ .name = "call_closure with too many arguments", .code = &.{ k(0), makeClosure(1), k(0), callClosure(1) }, .expected = VmTrapError.ArityMismatch },
        .{ .name = "call_closure with nothing on the stack", .code = &.{callClosure(0)}, .expected = VmTrapError.StackUnderflow },
        .{ .name = "make_closure of no function", .code = &.{makeClosure(9)}, .expected = VmTrapError.IllegalFunction },
        .{ .name = "make_closure without its captures", .code = &.{makeClosure(1)}, .expected = VmTrapError.StackUnderflow },
        .{ .name = "load_capture where local 0 isn't a closure", .code = &.{capture(0)}, .expected = VmTrapError.TypeMismatch },
        .{ .name = "load_capture past the captures", .code = &.{ k(0), makeClosure(1), st(0), ld(0), st(0), capture(1) }, .expected = VmTrapError.IllegalCapture },
        .{ .name = "cell_get on an integer", .code = &.{ k(0), cell_get }, .expected = VmTrapError.TypeMismatch },
        .{ .name = "cell_set on a closure", .code = &.{ k(0), makeClosure(1), k(0), cell_set }, .expected = VmTrapError.TypeMismatch },
    };
    for (cases) |case| {
        var tv: TestVm = .{};
        const vm = try tv.init(.{ .code = case.code, .functions = &functions, .constants = &constants }, false);
        t.expectError(case.expected, vm.run(0, &.{})) catch |e| {
            std.debug.print("case: {s}\n", .{case.name});
            return e;
        };
    }

    // load_capture in a frame with no locals at all: no local 0.
    var tv: TestVm = .{};
    const vm = try tv.init(.{ .code = &.{capture(0)}, .functions = &.{functions[2]}, .constants = &constants }, false);
    try t.expectError(VmTrapError.IllegalCapture, vm.run(0, &.{}));

    // A function that captures needs local 0 for its closure.
    try t.expectError(LoadError.InvalidFunction, internals.loadProgram(.{
        .code = &.{ret},
        .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 0, .return_count = 0, .capture_count = 1 }},
    }));
}

test "closure objects reject refs to anything else, and corruption" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = heap_mod.Heap.init(&memory);
    const c = try closure.new(&heap, 3, &.{ .{ .integer = 7 }, Value.nilValue() });
    try t.expectEqual(3, try closure.functionOf(&heap, c));
    try t.expectEqual(7, (try closure.capture(&heap, c, 0)).?.integer);
    try t.expectEqual(null, try closure.capture(&heap, c, 2));

    const cell = try closure.newCell(&heap, .{ .integer = 1 });
    try t.expectError(error.IllegalRef, closure.functionOf(&heap, cell));
    try t.expectError(error.IllegalRef, closure.cellGet(&heap, c));

    // More captures than the block holds.
    const obj: *[2]u32 = @ptrCast(@alignCast((try heap.payload(c)).ptr));
    obj[1] = 3;
    try t.expectError(error.IllegalRef, closure.capture(&heap, c, 0));
    obj[1] = 2;
    try t.expectEqual(7, (try closure.capture(&heap, c, 0)).?.integer);
}

test "closure: closures and cells are map keys by identity" {
    // Two closures of the same function and capture are different keys.
    // m[c] = 10, m[cell] = 100, m[c2] = 1: return m[c], m[cell], m[c2], len(m)
    const map_set = ins(.map_set, 0);
    const map_get = ins(.map_get, 0);
    const code = [_]Instruction{
        ins(.map_new, 0), st(0),
        k(0), makeClosure(1), st(1), // c
        k(0), makeClosure(1), st(3), // c2
        k(0),    cell_new,     st(2), // cell
        ld(0),   ld(1),        k(2),
        map_set, ld(0),        ld(2),
        k(3),    map_set,      ld(0),
        ld(3),   k(1),         map_set,
        ld(0),   ld(1),        map_get,
        ld(0),   ld(2),        map_get,
        ld(0),   ld(3),        map_get,
        ld(0),   ins(.len, 0), ret,
    };
    try expectInts(.{
        .code = &code,
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 4, .max_operands = 4, .return_count = 4 },
            .{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 0, .return_count = 0, .capture_count = 1 },
        },
        .constants = &constants,
    }, &.{ 10, 100, 1, 3 });
}

/// (x) -> answers later. `ctx` is a *Value that receives x.
fn hostFetch(ctx: ?*anyopaque, _: *Vm, args: []const Value, _: []Value) anyerror!internals.HostResult {
    const request: *Value = @ptrCast(@alignCast(ctx.?));
    request.* = args[0];
    return .suspended;
}

test "closure: a host call suspends inside a closure, and the closure survives" {
    // f = closure(g, [[10]]), return f(1). g(self, x): fetch(x) suspends,
    // then after the answer g makes garbage and returns answer + len(array).
    const main = [_]Instruction{
        ins(.array_new, 2), dup,  k(2),           ins(.array_push, 0),
        makeClosure(1),     k(1), callClosure(1), ret,
    };
    const g = [_]Instruction{
        ld(1),      ins(.call_import, 0), ins(.array_new, 8), drop,
        capture(0), ins(.len, 0),         add,                ret,
    };
    const code = main ++ g;
    for ([_]bool{ false, true }) |gc_stress| {
        var request: Value = Value.nilValue();
        var tv: TestVm = .{};
        const vm = try tv.init(.{
            .code = &code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 1 },
                .{ .entry_ip = main.len, .arity = 2, .locals_count = 2, .max_operands = 2, .return_count = 1, .capture_count = 1 },
            },
            .constants = &constants,
            .imports = &.{.{ .name = "host.fetch", .arity = 1, .return_count = 1 }},
        }, gc_stress);
        vm.bindings = &.{.{ .host = .{ .arity = 1, .return_count = 1, .func = hostFetch, .ctx = &request } }};

        try vm.run(0, &.{});
        try t.expectEqual(.suspended, vm.state);
        try t.expectEqual(1, request.integer);
        try vm.resumeWith(&.{.{ .integer = 100 }});
        try t.expectEqual(.finished, vm.state);
        try t.expectEqual(100 + 1, vm.results().?[0].integer);
        if (gc_stress) try t.expect(vm.gc_runs > 0);
    }
}

test "closure: endless recursion through a closure runs out of frames" {
    // f = closure(g, []), f(). g(self): self().
    var tv: TestVm = .{};
    const vm = try tv.init(.{
        .code = &.{ makeClosure(1), callClosure(0), ret, ld(0), callClosure(0), ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 },
            .{ .entry_ip = 3, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 0 },
        },
        .constants = &constants,
    }, false);
    try t.expectError(VmTrapError.FrameOverflow, vm.run(0, &.{}));
}

test "closure: a cycle of a cell and a closure is collected" {
    // cell = cell(0), cell.set(closure(g, [cell])), forget both, then
    // allocate: the collection must free the cycle (the GC marks each block
    // once, so it ends too).
    const code = [_]Instruction{
        k(0), cell_new, st(0), // cell, the first block
        ld(0), ld(0), makeClosure(1), cell_set, // cell -> closure -> cell
        k(0),                st(0), // forgotten
        ins(.array_new, 16), drop,
        ret,
    };
    var tv: TestVm = .{};
    const vm = try tv.init(.{
        .code = &code,
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 1, .max_operands = 3, .return_count = 0 },
            .{ .entry_ip = 0, .arity = 1, .locals_count = 1, .max_operands = 0, .return_count = 0, .capture_count = 1 },
        },
        .constants = &constants,
    }, true);
    try vm.run(0, &.{});
    try t.expect(vm.gc_runs > 0);
    try expectNoClosures(vm);
}

test "closure: a plain call of a capturing function reads whatever closure is in local 0" {
    // Not a trap: g gets a closure as argument 0 and reads its captures, as
    // `call_closure` would have. It grants nothing the caller didn't hold.
    var tv: TestVm = .{};
    const vm = try tv.init(.{
        .code = &.{ k(2), makeClosure(1), ins(.call, 1), ret, capture(0), ret },
        .functions = &.{
            .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
            .{ .entry_ip = 4, .arity = 1, .locals_count = 1, .max_operands = 1, .return_count = 1, .capture_count = 1 },
        },
        .constants = &constants,
    }, false);
    try vm.run(0, &.{});
    try t.expectEqual(10, vm.results().?[0].integer);
}

// --- the host calls closures ---

/// fn 0 makes a counter closure, fn 1 is the counter, fn 2 makes garbage
/// (so the next allocation collects), fn 3 returns a fresh array.
const host_main = [_]Instruction{ k(0), cell_new, makeClosure(1), ret };
const host_garbage = [_]Instruction{ ins(.array_new, 16), drop, ins(.array_new, 16), drop, ret };
const host_code = host_main ++ counter_fn ++ host_garbage ++ [_]Instruction{ ins(.array_new, 0), ret };
const host_functions = [_]FnProto{
    .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 1 },
    blk: {
        var f = counter_proto;
        f.entry_ip = host_main.len;
        break :blk f;
    },
    .{ .entry_ip = host_main.len + counter_fn.len, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 },
    .{ .entry_ip = host_main.len + counter_fn.len + host_garbage.len, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 1 },
};
const host_program: Program = .{ .code = &host_code, .functions = &host_functions, .constants = &constants };

/// No cell or closure is left in the heap.
fn expectNoClosures(vm: *const Vm) !void {
    var at: u32 = 0;
    while (at < vm.heap.top) {
        const h = try vm.heap.header(heap_mod.Ref.toRef(at + heap_mod.header_len));
        try t.expect(h.kind != .cell and h.kind != .closure);
        at += h.len;
    }
}

test "host closure: a pinned closure keeps its cell across runs and collections" {
    for ([_]bool{ false, true }) |gc_stress| {
        var tv: TestVm = .{};
        const vm = try tv.init(host_program, gc_stress);
        try vm.run(0, &.{});
        const counter = vm.results().?[0];
        const handle = try vm.pin(counter);

        try vm.callClosure(counter, &.{});
        try t.expectEqual(1, vm.results().?[0].integer);
        // Runs that collect, and a collection by the host, between calls.
        try vm.run(2, &.{});
        try vm.collect();
        try vm.callClosure(counter, &.{});
        try t.expectEqual(2, vm.results().?[0].integer);
        try vm.run(2, &.{});
        try vm.callClosure(counter, &.{});
        try t.expectEqual(3, vm.results().?[0].integer);
        try t.expect(vm.gc_runs > 0);

        // Unpinned, it's garbage.
        try vm.unpin(handle);
        try vm.collect();
        try expectNoClosures(vm);
        try t.expectError(error.IllegalRef, vm.callClosure(counter, &.{}));
    }
}

fn hostOn(ctx: ?*anyopaque, vm: *Vm, args: []const Value, _: []Value) anyerror!internals.HostResult {
    const saved: *Value = @ptrCast(@alignCast(ctx.?));
    _ = try vm.pin(args[0]);
    saved.* = args[0];
    return .returned;
}

test "host closure: a host function pins a closure the guest hands it" {
    // main: app.on(counter closure), then the host calls it.
    const main = [_]Instruction{ k(0), cell_new, makeClosure(1), ins(.call_import, 0), ret };
    const code = main ++ counter_fn ++ host_garbage;
    var counter = counter_proto;
    counter.entry_ip = main.len;
    for ([_]bool{ false, true }) |gc_stress| {
        var saved: Value = Value.nilValue();
        var tv: TestVm = .{};
        const vm = try tv.init(.{
            .code = &code,
            .functions = &.{
                .{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 3, .return_count = 0 },
                counter,
                .{ .entry_ip = main.len + counter_fn.len, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 },
            },
            .constants = &constants,
            .imports = &.{.{ .name = "app.on", .arity = 1, .return_count = 0 }},
        }, gc_stress);
        vm.bindings = &.{.{ .host = .{ .arity = 1, .return_count = 0, .func = hostOn, .ctx = &saved } }};

        try vm.run(0, &.{});
        try vm.run(2, &.{}); // garbage, so the closure must be pinned to survive
        try vm.callClosure(saved, &.{});
        try t.expectEqual(1, vm.results().?[0].integer);
        try vm.callClosure(saved, &.{});
        try t.expectEqual(2, vm.results().?[0].integer);
    }
}

test "host closure: a finished run's results survive a collection, other host refs don't" {
    var tv: TestVm = .{};
    const vm = try tv.init(host_program, false);
    try vm.run(3, &.{});
    const result = vm.results().?[0];
    const loose = try vm.arrayNew(4); // built by the host, never passed or pinned
    try vm.collect();
    _ = try vm.arrayLen(result.array);
    try t.expectError(error.IllegalRef, vm.arrayLen(loose));
}

test "host closure: pins" {
    var tv: TestVm = .{};
    const vm = try tv.init(host_program, false);
    try t.expectError(error.TypeMismatch, vm.pin(.{ .integer = 1 }));
    try t.expectError(error.IllegalRef, vm.pin(.{ .array = heap_mod.Ref.toRef(8) }));
    try t.expectError(error.InvalidPin, vm.unpin(0));
    try t.expectError(error.InvalidPin, vm.unpin(99));

    const a = Value{ .array = try vm.arrayNew(0) };
    for (0..tv.pins.len) |i| {
        try t.expectEqual(i, try vm.pin(a));
    }
    try t.expectError(error.PinsFull, vm.pin(a));
    try vm.unpin(2);
    try t.expectError(error.InvalidPin, vm.unpin(2));
    try t.expectEqual(2, try vm.pin(a)); // the free pin is reused

    vm.reset();
    try t.expectError(error.InvalidPin, vm.unpin(0));
}

test "host closure: calls that are rejected" {
    var tv: TestVm = .{};
    const vm = try tv.init(host_program, false);
    try vm.run(0, &.{});
    const counter = vm.results().?[0];
    try t.expectError(error.TypeMismatch, vm.callClosure(.{ .integer = 1 }, &.{}));
    try t.expectError(error.ArityMismatch, vm.callClosure(counter, &.{.{ .integer = 1 }}));
    try t.expectEqual(.finished, vm.state); // rejected before anything ran

    // A trapped VM takes no calls until it's reset.
    vm.fuel = 0;
    try t.expectError(error.OutOfFuel, vm.callClosure(counter, &.{}));
    vm.fuel = 1000;
    try t.expectError(error.NotReady, vm.callClosure(counter, &.{}));
    try t.expectError(error.NotReady, vm.run(0, &.{}));
    try t.expectError(error.NotReady, vm.collect());
}
