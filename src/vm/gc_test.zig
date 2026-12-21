const std = @import("std");
const t = std.testing;

const heap_mod = @import("./heap.zig");
const array = @import("./array.zig");
const gc = @import("./gc.zig");
const Value = @import("./value.zig").Value;
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const Color = heap_mod.Color;
const Worklist = gc.Worklist;
const ArrayError = array.ArrayError;

fn arr(ref: Ref) Value {
    return .{ .array = ref };
}

fn colorOf(heap: *const Heap, ref: Ref) !Color {
    return (try heap.header(ref)).color;
}

/// Colors of an array object and of its storage block (it must have one).
fn expectArray(heap: *const Heap, ref: Ref, want: Color) !void {
    try t.expectEqual(want, try colorOf(heap, ref));
    try t.expectEqual(want, try colorOf(heap, (try array.storageOf(heap, ref)).?));
}

const ColorCounts = struct { white: u32 = 0, gray: u32 = 0, black: u32 = 0 };

/// Counts blocks by color, walking the heap from start to end.
fn countColors(heap: *const Heap) !ColorCounts {
    var c: ColorCounts = .{};
    var start: u32 = 0;
    while (start < heap.top) {
        const h = try heap.header(Ref.toRef(start + heap_mod.header_len));
        switch (h.color) {
            .white => c.white += 1,
            .gray => c.gray += 1,
            .black => c.black += 1,
            _ => return error.TestUnexpectedResult,
        }
        start += h.len;
    }
    return c;
}

test "mark blackens what the roots reach, nothing else" {
    var memory: [1024]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [64]Ref = undefined;
    var wl = Worklist.init(&items);

    const hello = try array.new(&heap, 0); // no storage block: a leaf
    const world = try array.new(&heap, 0);
    const garbage = try array.new(&heap, 1); // nothing points here
    const a = try array.new(&heap, 3);
    try array.push(&heap, a, arr(hello));
    try array.push(&heap, a, .{ .integer = 42 });
    try array.push(&heap, a, arr(a)); // self-reference: must not loop forever
    const cyc_a = try array.new(&heap, 1); // unreachable cycle
    const cyc_b = try array.new(&heap, 1);
    try array.push(&heap, cyc_a, arr(cyc_b));
    try array.push(&heap, cyc_b, arr(cyc_a));

    try t.expectEqual(ColorCounts{ .white = 10 }, try countColors(&heap)); // blocks start white

    const roots = [_]Value{ arr(a), arr(world), arr(world) }; // duplicate root
    try gc.mark(&heap, &roots, &wl);

    try t.expectEqual(.black, try colorOf(&heap, hello)); // via a
    try t.expectEqual(.black, try colorOf(&heap, world)); // root
    try expectArray(&heap, a, .black); // root, self-ref
    try expectArray(&heap, garbage, .white);
    try expectArray(&heap, cyc_a, .white); // dead cycle
    try expectArray(&heap, cyc_b, .white);
    try t.expectEqual(ColorCounts{ .white = 6, .black = 4 }, try countColors(&heap));
}

test "mark leaves storage abandoned by a grow white" {
    var memory: [512]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const child = try array.new(&heap, 0);
    const a = try array.new(&heap, 1);
    try array.push(&heap, a, arr(child));
    const old_storage = (try array.storageOf(&heap, a)).?;
    try array.push(&heap, a, .{ .integer = 1 }); // full: storage is replaced

    try gc.mark(&heap, &.{arr(a)}, &wl);

    try expectArray(&heap, a, .black);
    try t.expectEqual(.black, try colorOf(&heap, child)); // copied to the new storage
    try t.expectEqual(.white, try colorOf(&heap, old_storage));
}

test "mark leaves a popped value white" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const child = try array.new(&heap, 0);
    const a = try array.new(&heap, 1);
    try array.push(&heap, a, arr(child));
    _ = try array.pop(&heap, a);

    try gc.mark(&heap, &.{arr(a)}, &wl);

    try expectArray(&heap, a, .black);
    try t.expectEqual(.white, try colorOf(&heap, child));
}

test "mark is correct with any worklist size, even 0" {
    // A root holding 20 arrays, each holding one more: up to 20 blocks are
    // gray at once, so small worklists overflow and fall back to heap walks.
    for ([_]usize{ 0, 1, 2, 5, 64 }) |size| {
        var memory: [4096]u8 align(heap_mod.alignment) = undefined;
        var heap = Heap.init(&memory);
        var items: [64]Ref = undefined;
        var wl = Worklist.init(items[0..size]);

        const root = try array.new(&heap, 20);
        for (0..20) |_| {
            const child = try array.new(&heap, 1);
            try array.push(&heap, child, arr(try array.new(&heap, 0)));
            try array.push(&heap, root, arr(child));
        }
        _ = try array.new(&heap, 1); // garbage: object + storage

        gc.mark(&heap, &.{arr(root)}, &wl) catch |e| {
            std.debug.print("worklist size: {d}\n", .{size});
            return e;
        };
        // root (2 blocks) + 20 children (2 each) + 20 grandchildren (1 each).
        t.expectEqual(ColorCounts{ .white = 2, .black = 62 }, try countColors(&heap)) catch |e| {
            std.debug.print("worklist size: {d}\n", .{size});
            return e;
        };
    }
}

test "mark traps on refs and slots no real object can have" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const a = try array.new(&heap, 1);
    try array.push(&heap, a, .{ .integer = 1 });

    // A root that isn't a block's payload offset.
    try t.expectError(gc.GcError.IllegalRef, gc.mark(&heap, &.{arr(Ref.toRef(12))}, &wl));

    // A slot whose tag byte no Value encodes to.
    const storage = (try array.storageOf(&heap, a)).?;
    (try heap.payload(storage))[0] = 99;
    try t.expectError(gc.GcError.IllegalRef, gc.mark(&heap, &.{arr(a)}, &wl));
}

const Block = struct { kind: heap_mod.Kind, len: u32 };

/// The heap's blocks from start to end. Every block must be white (the
/// state sweep leaves behind).
fn expectBlocks(heap: *const Heap, want: []const Block) !void {
    var start: u32 = 0;
    var i: usize = 0;
    while (start < heap.top) : (i += 1) {
        const h = try heap.header(Ref.toRef(start + heap_mod.header_len));
        try t.expect(i < want.len);
        try t.expectEqual(want[i].kind, h.kind);
        try t.expectEqual(want[i].len, h.len);
        try t.expectEqual(.white, h.color);
        start += h.len;
    }
    try t.expectEqual(want.len, i);
}

test "sweep frees white blocks, merges neighbours, keeps black ones" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    // Arrays without storage: one 24-byte block each.
    const a = try array.new(&heap, 0);
    const dead1 = try array.new(&heap, 0);
    const dead2 = try array.new(&heap, 0);
    const b = try array.new(&heap, 0);
    _ = try array.new(&heap, 0); // dead
    const c = try array.new(&heap, 0);
    const top = heap.top;

    try gc.mark(&heap, &.{ arr(a), arr(b), arr(c) }, &wl);
    try gc.sweep(&heap);

    try expectBlocks(&heap, &.{
        .{ .kind = .array, .len = 24 }, // a
        .{ .kind = .free, .len = 48 }, // dead1 + dead2, merged
        .{ .kind = .array, .len = 24 }, // b
        .{ .kind = .free, .len = 24 },
        .{ .kind = .array, .len = 24 }, // c
    });
    try t.expectEqual(top, heap.top); // c is live, so nothing to give back

    // Stale refs are rejected, including one into the middle of a merged run.
    try t.expectError(ArrayError.IllegalRef, array.len(&heap, dead1));
    try t.expectError(ArrayError.IllegalRef, array.len(&heap, dead2));
}

test "sweep gives a dead tail back to top" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const a = try array.new(&heap, 1); // object + storage
    const after_a = heap.top;
    _ = try array.new(&heap, 4); // dead
    _ = try array.new(&heap, 0); // dead

    try gc.mark(&heap, &.{arr(a)}, &wl);
    try gc.sweep(&heap);

    try t.expectEqual(after_a, heap.top);
    try expectBlocks(&heap, &.{
        .{ .kind = .array, .len = 24 },
        .{ .kind = .values, .len = 24 },
    });
}

test "a collection makes room, and live arrays keep their contents" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const keep = try array.new(&heap, 0);
    try array.push(&heap, keep, .{ .integer = 7 });
    // Fill the rest with garbage until nothing fits.
    while (array.new(&heap, 0)) |_| {} else |err| try t.expectEqual(ArrayError.HeapExhausted, err);

    try gc.mark(&heap, &.{arr(keep)}, &wl);
    try gc.sweep(&heap);

    const fresh = try array.new(&heap, 2); // fits again
    try array.push(&heap, fresh, .{ .integer = 1 });
    try t.expectEqual(7, (try array.get(&heap, keep, 0)).integer);
}

test "a second collection sees refs stored after the first" {
    // Without sweep turning survivors white, `a` would stay black and the
    // second mark would never look inside it again.
    var memory: [512]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const a = try array.new(&heap, 4);
    try gc.mark(&heap, &.{arr(a)}, &wl);
    try gc.sweep(&heap);

    const late = try array.new(&heap, 0);
    try array.push(&heap, a, arr(late));
    try gc.mark(&heap, &.{arr(a)}, &wl);

    try t.expectEqual(.black, try colorOf(&heap, late));
    try gc.sweep(&heap);
    try t.expectEqual(0, try array.len(&heap, late)); // survived
}

test "sweep refuses a gray block" {
    var memory: [64]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);

    const a = try array.new(&heap, 0);
    (try heap.header(a)).color = .gray; // as if mark had stopped halfway
    try t.expectError(gc.GcError.IllegalRef, gc.sweep(&heap));
}

test "sweep merges an old free block with a newly dead tail" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    const a = try array.new(&heap, 0);
    const old = try array.new(&heap, 0); // dies in the first collection
    const b = try array.new(&heap, 0); // keeps `old`'s free block in the middle
    const tail = try array.new(&heap, 0); // dies in the second
    const old_start = old.offset() - heap_mod.header_len;

    try gc.mark(&heap, &.{ arr(a), arr(b), arr(tail) }, &wl);
    try gc.sweep(&heap);
    try expectBlocks(&heap, &.{
        .{ .kind = .array, .len = 24 },
        .{ .kind = .free, .len = 24 }, // old
        .{ .kind = .array, .len = 24 },
        .{ .kind = .array, .len = 24 },
    });

    // Now b and tail die too: old free + b + tail form one run at the end.
    try gc.mark(&heap, &.{arr(a)}, &wl);
    try gc.sweep(&heap);
    try t.expectEqual(old_start, heap.top);
    try expectBlocks(&heap, &.{.{ .kind = .array, .len = 24 }});
}

test "sweep of an all-dead heap empties it" {
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var items: [8]Ref = undefined;
    var wl = Worklist.init(&items);

    _ = try array.new(&heap, 2);
    _ = try array.new(&heap, 0);

    try gc.mark(&heap, &.{}, &wl);
    try gc.sweep(&heap);
    try t.expectEqual(0, heap.top);
    try gc.sweep(&heap); // and an empty heap sweeps to itself
    try t.expectEqual(0, heap.top);
}

test "mark stops at its budget, and unmark undoes it" {
    // The tree from "mark is correct with any worklist size", with no
    // worklist: every gray block waits for a heap walk.
    var memory: [4096]u8 align(heap_mod.alignment) = undefined;
    var heap = Heap.init(&memory);
    var wl = Worklist.init(&.{});

    const root = try array.new(&heap, 20);
    for (0..20) |_| {
        const child = try array.new(&heap, 1);
        try array.push(&heap, child, arr(try array.new(&heap, 0)));
        try array.push(&heap, root, arr(child));
    }

    // What a whole mark costs. Exactly that much is enough.
    try gc.mark(&heap, &.{arr(root)}, &wl);
    const full = wl.work;
    try gc.sweep(&heap);
    wl.work = 0;
    wl.budget = full;
    try gc.mark(&heap, &.{arr(root)}, &wl);
    try t.expectEqual(full, wl.work);
    try gc.sweep(&heap);

    // One less isn't: the mark stops partway, with gray blocks left.
    wl.work = 0;
    wl.budget = full - 1;
    try t.expectError(gc.GcError.OutOfFuel, gc.mark(&heap, &.{arr(root)}, &wl));
    const stopped = try countColors(&heap);
    try t.expect(stopped.gray > 0 or stopped.black > 0);

    // unmark makes it all white, as before the mark, and the heap marks
    // and sweeps as if nothing happened.
    try gc.unmark(&heap);
    try t.expectEqual(ColorCounts{ .white = 62 }, try countColors(&heap));
    wl.work = 0;
    wl.budget = full;
    try gc.mark(&heap, &.{arr(root)}, &wl);
    try t.expectEqual(ColorCounts{ .black = 62 }, try countColors(&heap));
    try gc.sweep(&heap);
}

// --- collections the guest causes (G3) ---

const internals = @import("./internals.zig");
const Vm = internals.Vm;
const Frame = internals.Frame;
const Instruction = internals.Instruction;

fn op(comptime o: anytype) Instruction {
    return .{ .simple = .{ .op = o } };
}
fn unsig(comptime o: anytype, imm: u24) Instruction {
    return .{ .unsig = .{ .op = o, .imm = imm } };
}
fn sig(comptime o: anytype, imm: i24) Instruction {
    return .{ .sig = .{ .op = o, .imm = imm } };
}

/// A list built by prepending, until the heap is full: each node is an
/// array of `leaves` fresh empty arrays, then a link to the node before
/// it, at a lower address. Once its leaves fill the worklist, every heap
/// walk of the mark gets one node further: O(blocks^2) work.
/// Locals: 0 prev, 1 node, 2 j. Constants: 0, 1, leaves.
fn backwardList(leaves: u24) [28]Instruction {
    return .{
        unsig(.array_new, leaves + 1), unsig(.store_local, 1), // 0-1  node = array_new(leaves + 1)
        unsig(.push_const, 0), unsig(.store_local, 2), // 2-3  j = 0
        unsig(.load_local, 2), unsig(.push_const, 2), op(.lt), sig(.if_false_goto, 8), // 4-7 while j < leaves (-> 16)
        unsig(.load_local, 1), unsig(.array_new, 0), op(.array_push), // 8-10 node.push(array_new(0))
        unsig(.load_local, 2), unsig(.push_const, 1), op(.add), unsig(.store_local, 2), // 11-14 j += 1
        sig(.goto, -12), // 15  (-> 4)
        unsig(.load_local, 1), unsig(.load_local, 0), op(.array_push), // 16-18 node.push(prev)
        unsig(.load_local, 1), unsig(.store_local, 0), // 19-20 prev = node
        sig(.goto, -22), // 21  (-> 0)
        op(.nop), op(.nop), op(.nop), op(.nop), op(.nop), op(.nop), // never reached
    };
}

const GuestGc = struct {
    memory: [64 << 10]u8 align(heap_mod.alignment) = undefined,
    worklist: [(64 << 10) / 16]Ref = undefined,
    stack: [8]Value = undefined,
    frames: [1]Frame = undefined,
    vm: Vm = undefined,

    /// Runs the list program until it traps, with `fuel` and a worklist of
    /// `worklist_len` entries.
    fn run(g: *GuestGc, worklist_len: usize, fuel: u64) !void {
        const code = backwardList(4);
        g.vm = .{
            .stack = &g.stack,
            .frames = &g.frames,
            .heap = Heap.init(&g.memory),
            .gc_worklist = g.worklist[0..worklist_len],
            .fuel = fuel,
            .program = try internals.loadProgram(.{
                .code = &code,
                .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 3, .max_operands = 3, .return_count = 0 }},
                .constants = &.{ .{ .integer = 0 }, .{ .integer = 1 }, .{ .integer = 4 } },
            }),
        };
        try g.vm.run(0, &.{});
        return error.TestUnexpectedResult; // the list never ends
    }

    fn blocks(g: *const GuestGc) !u64 {
        var n: u64 = 0;
        var start: u32 = 0;
        while (start < g.vm.heap.top) : (n += 1) {
            start += (try g.vm.heap.header(Ref.toRef(start + heap_mod.header_len))).len;
        }
        return n;
    }
};

test "a collection the guest causes costs no more than its fuel" {
    const unlimited = std.math.maxInt(u64);
    var g: GuestGc = .{};

    // With a worklist that never overflows, the guest fills the heap, the
    // collection finds it all live, and the retry traps HeapExhausted.
    // That's what an honest run costs: the fuel it used.
    try t.expectError(error.HeapExhausted, g.run(g.worklist.len, unlimited));
    try t.expectEqual(1, g.vm.gc_runs);
    const honest = unlimited - g.vm.fuel;

    // Twice that is plenty with the big worklist...
    try t.expectError(error.HeapExhausted, g.run(g.worklist.len, 2 * honest));

    // ...but the same collection with a 4-entry worklist would cost
    // O(blocks^2). It stops when the fuel runs out instead, frees nothing,
    // and leaves every block white.
    try t.expectError(error.OutOfFuel, g.run(4, 2 * honest));
    try t.expectEqual(0, g.vm.gc_runs);
    try t.expectEqual(0, g.vm.fuel);
    // Everything it did: the fuel, plus at most the piece the mark refused
    // (5 slots) and the walk that whitened the heap.
    const blocks = try g.blocks();
    try t.expect(g.vm.heap.work <= 2 * honest + 5 + blocks);
    const colors = try countColors(&g.vm.heap);
    try t.expectEqual(ColorCounts{ .white = @intCast(blocks) }, colors);

    // Without the limit, the same mark costs far more than the fuel.
    var wl = Worklist.init(g.worklist[0..4]);
    try gc.mark(&g.vm.heap, g.vm.stack[0..g.vm.sp], &wl);
    try t.expect(wl.work > 10 * honest);
}

test "a trapping instruction's heap work is charged" {
    // array_new(100) doesn't fit in 256 bytes: allocating, collecting and
    // retrying all happen before the trap, and all of it is charged.
    var memory: [256]u8 align(heap_mod.alignment) = undefined;
    var stack: [4]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{
        .stack = &stack,
        .frames = &frames,
        .heap = Heap.init(&memory),
        .fuel = 1000,
        .program = try internals.loadProgram(.{
            .code = &.{unsig(.array_new, 100)},
            .functions = &.{.{ .entry_ip = 0, .arity = 0, .locals_count = 0, .max_operands = 1, .return_count = 0 }},
        }),
    };
    try t.expectError(error.HeapExhausted, vm.run(0, &.{}));
    try t.expectEqual(1, vm.gc_runs);
    try t.expect(vm.heap.work > 0);
    try t.expectEqual(1 + vm.heap.work, 1000 - vm.fuel);
}
