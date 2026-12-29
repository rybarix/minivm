//! Fuzz tests: the fuzzer feeds bytes, `Smith` turns them into choices,
//! and each test checks a property that must hold for every input.
//!
//! `zig build test` runs each once on empty input, and "fuzz smoke" below
//! runs each on a few hundred programs from a seeded PRNG.
//! `zig build test --fuzz` searches for failing inputs until stopped.
//!
//! The tests draw their choices from a `Gen`: the fuzzer's Smith, or the
//! PRNG. (Smith can replay saved inputs, but it reads 8 bytes per choice and
//! turns anything out of range into the minimum, so random bytes make
//! nearly every choice 0. The PRNG makes real programs.)
//!
//! A failure is anything but a clean result: a panic (Zig's safety checks
//! in debug builds catch out-of-bounds, overflow, bad unions...), a hang, or
//! a broken oracle. Traps and load errors are clean results: the guest is
//! allowed to be wrong, the VM isn't.

const std = @import("std");
const t = std.testing;
const Smith = t.Smith;

const internals = @import("./internals.zig");
const module = @import("./module.zig");
const builtins = @import("./builtins.zig");
const heap_mod = @import("./heap.zig");
const gc = @import("./gc.zig");
const string = @import("./string.zig");
const closure = @import("./closure.zig");
const Value = @import("./value.zig").Value;
const Slot = @import("./value.zig").Slot;
const Vm = internals.Vm;
const Frame = internals.Frame;
const Binding = internals.Binding;
const Instruction = internals.Instruction;
const Program = internals.Program;
/// Not exported by internals: it's the type of an instruction's opcode field.
const Opcode = @FieldType(@FieldType(Instruction, "unsig"), "op");
const Ref = heap_mod.Ref;

// --- generating programs ---

/// Room for one generated program. Programs borrow their slices, so these
/// live in a struct the test keeps on its stack for the whole run.
const ProgramBuf = struct {
    /// Every body, each balanced by up to a full `KindStack` of drops and a `ret`.
    code: [max_main + 2 * max_callee + 3 * (stack_model + 1)]Instruction = undefined,
    functions: [3]internals.FnProto = undefined,
    constants: [6]Value = undefined,
    strings: [3][]const u8 = undefined,
    imports: [3]internals.Import = undefined,
    program: Program = .{},
};

/// Strings programs may use: ASCII, multi-byte, empty, and repeats that
/// make `index_of` and map collisions interesting.
const string_pool = [_][]const u8{ "", "a", "ab", "aaab", "h\u{e9}llo", "\u{1f600}x", "caf\u{e9}" };

/// The host function `fuzz.corrupt` (0 -> 0): flips heap bytes. Only the
/// corruption test binds it.
const corrupt_name = "fuzz.corrupt";

/// Fuel for a run, drawn first: once the input runs out, Smith returns
/// zeros, and a run with no fuel tests nothing. 1000 more than the input
/// says, enough for loops to go around and fill the heap.
fn genFuel(s: Gen) u64 {
    return 1000 + @as(u64, s.value(u16));
}

/// Where a test's choices come from.
const Gen = union(enum) {
    smith: *Smith,
    random: std.Random,

    /// A value in lo..hi (inclusive).
    fn range(g: Gen, T: type, lo: T, hi: T) T {
        return switch (g) {
            .smith => |s| s.valueRangeAtMost(T, lo, hi),
            .random => |r| r.intRangeAtMost(T, lo, hi),
        };
    }

    fn value(g: Gen, T: type) T {
        return switch (g) {
            .smith => |s| s.value(T),
            .random => |r| if (T == bool) r.boolean() else r.int(T),
        };
    }

    fn index(g: Gen, len: usize) usize {
        return switch (g) {
            .smith => |s| s.index(len),
            .random => |r| r.uintLessThan(usize, len),
        };
    }

    /// Fills a prefix of `buf` and returns its length.
    fn slice(g: Gen, buf: []u8) usize {
        return switch (g) {
            .smith => |s| s.slice(buf),
            .random => |r| n: {
                const n = r.uintAtMost(usize, buf.len);
                r.bytes(buf[0..n]);
                break :n n;
            },
        };
    }
};

/// A count in lo..hi. Smith only makes fixed-size integers, not usize.
fn count(s: Gen, lo: usize, hi: usize) usize {
    return s.range(u32, @intCast(lo), @intCast(hi));
}

/// Most operands the generator models.
const stack_model = 12;

/// What the generator believes a stack slot holds. `any` comes from
/// locals, array elements and map values, which it doesn't track.
const Kind = enum { int, float, boolean, nil, str, arr, map, closure, cell, any };

/// The generator's model of the operand stack, to emit instructions that
/// mostly find the operands they need. Mostly: a wrong guess is a trap,
/// which is a fine outcome too.
const KindStack = struct {
    kinds: [stack_model]Kind = undefined,
    /// For each `closure` slot, the function it calls.
    functions: [stack_model]u8 = undefined,
    len: usize = 0,

    fn push(ks: *KindStack, k: Kind) void {
        if (ks.len < ks.kinds.len) {
            ks.kinds[ks.len] = k;
            ks.len += 1;
        }
    }

    fn pushClosure(ks: *KindStack, function: u8) void {
        if (ks.len < ks.kinds.len) {
            ks.kinds[ks.len] = .closure;
            ks.functions[ks.len] = function;
            ks.len += 1;
        }
    }

    /// Pushes a copy of the top slot.
    fn dup(ks: *KindStack) void {
        const top = ks.len - 1;
        if (ks.kinds[top] == .closure) ks.pushClosure(ks.functions[top]) else ks.push(ks.kinds[top]);
    }

    fn pop(ks: *KindStack, n: usize) void {
        ks.len -= @min(n, ks.len);
    }

    /// The top `want.len` slots match `want` (bottom first). `any` matches
    /// anything on either side.
    fn has(ks: *const KindStack, want: []const Kind) bool {
        if (ks.len < want.len) return false;
        for (want, ks.kinds[ks.len - want.len ..][0..want.len]) |w, k| {
            if (w != .any and k != .any and w != k) return false;
        }
        return true;
    }
};

fn kindOf(v: Value) Kind {
    return switch (v) {
        .nil => .nil,
        .integer => .int,
        .float => .float,
        .boolean => .boolean,
        .array => .arr,
        .string => .str,
        .map => .map,
        .closure => .closure,
        .cell => .cell,
    };
}

/// Argument kinds of the builtins the generator calls, by name.
fn builtinArgs(name: []const u8) []const Kind {
    const table = .{
        .{ "std.math.abs", &[_]Kind{.int} },
        .{ "std.array.slice", &[_]Kind{ .arr, .int, .int } },
        .{ "std.string.slice", &[_]Kind{ .str, .int, .int } },
        .{ "std.string.index_of", &[_]Kind{ .str, .str } },
        .{ "std.string.from_int", &[_]Kind{.int} },
        .{ "std.map.keys", &[_]Kind{.map} },
        .{ "std.map.values", &[_]Kind{.map} },
        .{ "std.value.kind", &[_]Kind{.any} },
        .{ "std.value.equal", &[_]Kind{ .any, .any } },
        .{ "std.math.to_float", &[_]Kind{.int} },
        .{ "std.string.split", &[_]Kind{ .str, .str } },
        .{ "std.string.join", &[_]Kind{ .arr, .str } },
        .{ "std.string.from_float", &[_]Kind{.float} },
        .{ "std.string.parse_int", &[_]Kind{.str} },
        .{ "std.string.parse_float", &[_]Kind{.str} },
    };
    inline for (table) |entry| {
        if (std.mem.eql(u8, entry[0], name)) return entry[1];
    }
    return &.{};
}

fn builtinResult(name: []const u8) Kind {
    if (std.mem.startsWith(u8, name, "std.string.slice") or std.mem.eql(u8, name, "std.string.from_int")) return .str;
    if (std.mem.eql(u8, name, "std.string.index_of") or std.mem.eql(u8, name, "std.math.abs")) return .int;
    if (std.mem.eql(u8, name, "std.fuzz")) return .nil;
    if (std.mem.eql(u8, name, "std.value.kind")) return .int;
    if (std.mem.eql(u8, name, "std.value.equal")) return .boolean;
    if (std.mem.eql(u8, name, "std.math.to_float")) return .float;
    if (std.mem.eql(u8, name, "std.string.join") or std.mem.eql(u8, name, "std.string.from_float")) return .str;
    if (std.mem.startsWith(u8, name, "std.string.parse_")) return .any;
    return .arr; // slices of arrays, keys, values, split
}

/// A random program, mostly well-formed: each function body is code whose
/// instructions usually find operands of the right kinds, so runs go deep
/// (allocating, growing maps, calling closures, collecting) instead of
/// trapping on the first pop.
fn genProgram(s: Gen, buf: *ProgramBuf, with_corrupt: bool) Program {
    // Constants first: the code needs their kinds.
    const n_consts = count(s, 1, buf.constants.len);
    for (buf.constants[0..n_consts]) |*c| {
        c.* = switch (s.range(u8, 0, 7)) {
            0 => Value.nilValue(),
            1 => .{ .boolean = s.value(bool) },
            2, 3, 4 => .{ .integer = s.range(i64, -3, 5) },
            5 => .{ .integer = s.value(i64) },
            6 => .{ .float = @floatFromInt(s.range(i8, -2, 2)) },
            else => .{ .float = @bitCast(s.value(u64)) }, // NaNs, infinities, -0
        };
    }
    const n_strings = count(s, 1, buf.strings.len);
    for (buf.strings[0..n_strings]) |*str| str.* = string_pool[s.index(string_pool.len)];
    const n_imports = count(s, 0, buf.imports.len);
    for (buf.imports[0..n_imports]) |*import| {
        if (with_corrupt and s.range(u8, 0, 2) == 0) {
            import.* = .{ .name = corrupt_name, .arity = 0, .return_count = 0 };
        } else {
            const b = &builtins.all[s.index(builtins.all.len)];
            import.* = .{ .name = b.name, .arity = b.arity, .return_count = b.return_count };
        }
    }

    // Signatures first: closures in the code need each function's
    // captures and arity. Function 0 is the one run.
    const n_fns = count(s, 1, buf.functions.len);
    const arity = s.range(u8, 0, 2);
    buf.functions[0] = .{
        .entry_ip = 0,
        .arity = arity,
        .return_count = s.range(u8, 0, 2),
        .locals_count = arity + 2,
        .max_operands = 8,
    };
    // Those that capture take their closure as local 0.
    for (buf.functions[1..n_fns]) |*f| {
        const captures = s.range(u16, 0, 2);
        const a = s.range(u8, @intFromBool(captures > 0), 2);
        f.* = .{
            .entry_ip = 0,
            .arity = a,
            .return_count = s.range(u8, 0, 2),
            .locals_count = a + s.range(u16, 0, 2),
            .max_operands = 8,
            .capture_count = captures,
        };
    }

    var ctx: Ctx = .{
        .constants = buf.constants[0..n_consts],
        .n_strings = n_strings,
        .imports = buf.imports[0..n_imports],
        .functions = buf.functions[0..n_fns],
        .locals = buf.functions[0].locals_count,
        .captures = 0,
    };
    var n: usize = 0;
    genBody(s, buf, &n, buf.functions[0].return_count, ctx, max_main);
    // The others mostly get a body of their own after it, where
    // `load_capture` finds their closure. The rest start anywhere in the
    // code, with a random operand limit.
    for (buf.functions[1..n_fns]) |*f| {
        if (s.range(u8, 0, 3) == 0) {
            f.entry_ip = s.range(u32, 0, @intCast(n - 1));
            f.max_operands = s.range(u16, 0, 8);
        } else {
            f.entry_ip = @intCast(n);
            ctx.locals = f.locals_count;
            ctx.captures = f.capture_count;
            genBody(s, buf, &n, f.return_count, ctx, max_callee);
        }
    }

    buf.program = .{
        .code = buf.code[0..n],
        .functions = buf.functions[0..n_fns],
        .constants = buf.constants[0..n_consts],
        .strings = buf.strings[0..n_strings],
        .imports = buf.imports[0..n_imports],
    };
    return buf.program;
}

/// Most instructions in function 0's body and in another function's, before
/// balancing the stack (up to `KindStack` capacity drops) and `ret`.
const max_main = 40;
const max_callee = 12;

/// What `genInstruction` may refer to, and the function it's writing.
const Ctx = struct {
    constants: []const Value,
    n_strings: usize,
    imports: []const internals.Import,
    functions: []const internals.FnProto,
    locals: u16,
    captures: u16,
};

/// A function body at `n`: straight-line code whose instructions usually
/// find operands of the right kinds (1 in 16 is anything at all, so the
/// error paths still get their share), then exactly `return_count`
/// operands and `ret`.
fn genBody(s: Gen, buf: *ProgramBuf, n: *usize, return_count: u8, ctx: Ctx, max_len: usize) void {
    var ks: KindStack = .{};
    const start = n.*;
    const end = start + count(s, 1, max_len);
    while (n.* < end) : (n.* += 1) {
        buf.code[n.*] = if (s.range(u8, 0, 15) == 0)
            randomInstruction(s)
        else
            genInstruction(s, &ks, &ctx, n.* - start);
    }
    while (ks.len > return_count) : (n.* += 1) {
        buf.code[n.*] = op(.drop, 0);
        ks.pop(1);
    }
    while (ks.len < return_count) : (n.* += 1) {
        buf.code[n.*] = op(.push_const, 0);
        ks.push(.any);
    }
    buf.code[n.*] = op(.ret, 0);
    n.* += 1;
}

fn op(o: Opcode, imm: u24) Instruction {
    return .{ .raw = @as(u32, @backingInt(o)) | (@as(u32, imm) << 8) };
}

/// Any opcode up to one past the last (0x2c), with a small or arbitrary
/// operand.
fn randomInstruction(s: Gen) Instruction {
    const imm: u24 = if (s.range(u8, 0, 7) == 0)
        s.value(u24)
    else
        @bitCast(@as(i24, s.range(i8, -6, 8)));
    return .{ .raw = @as(u32, s.range(u8, 0, 0x2d)) | (@as(u32, imm) << 8) };
}

/// One instruction that fits the modelled stack, chosen among those whose
/// operands are there. Updates the model. `at` is the offset in the body,
/// so loops stay inside it.
fn genInstruction(s: Gen, ks: *KindStack, ctx: *const Ctx, at: usize) Instruction {
    // A few tries for an instruction whose needs are met, then a push.
    for (0..8) |_| {
        // Two numbers past the last case, for the loop below.
        switch (s.range(u8, 0, 27)) {
            // Values in.
            0, 1 => {
                const i = s.index(ctx.constants.len);
                ks.push(kindOf(ctx.constants[i]));
                return op(.push_const, @intCast(i));
            },
            2 => {
                ks.push(.str);
                return op(.push_string, @intCast(s.index(ctx.n_strings)));
            },
            3 => if (ctx.locals > 0) {
                ks.push(.any);
                return op(.load_local, @intCast(s.index(ctx.locals)));
            },
            4 => {
                ks.push(.arr);
                return op(.array_new, s.range(u24, 0, 5));
            },
            5 => {
                ks.push(.map);
                return op(.map_new, 0);
            },
            // Values out and around.
            6 => if (ctx.locals > 0 and ks.has(&.{.any})) {
                ks.pop(1);
                return op(.store_local, @intCast(s.index(ctx.locals)));
            },
            7 => if (ks.has(&.{.any})) {
                ks.dup();
                return op(.dup, 0);
            },
            8 => if (ks.has(&.{.any})) {
                ks.pop(1);
                return op(.drop, 0);
            },
            // Arithmetic and comparison.
            9 => if (ks.has(&.{ .int, .int })) {
                ks.pop(2);
                ks.push(.int);
                const ops = [_]Opcode{ .add, .sub, .mul, .div, .mod, .band, .bor, .bxor };
                return op(ops[s.index(ops.len)], 0);
            },
            10 => if (ks.has(&.{ .any, .any })) {
                ks.pop(2);
                ks.push(.boolean);
                const ops = [_]Opcode{ .eq, .ne, .lt, .le, .gt, .ge };
                return op(ops[s.index(ops.len)], 0);
            },
            // Strings.
            11 => if (ks.has(&.{ .str, .str })) {
                ks.pop(2);
                ks.push(.str);
                return op(.concat, 0);
            },
            12 => if (ks.has(&.{.any})) {
                ks.pop(1);
                ks.push(.int);
                return op(.len, 0);
            },
            // Arrays.
            13 => if (ks.has(&.{ .arr, .any })) {
                ks.pop(2);
                return op(.array_push, 0);
            },
            14 => if (ks.has(&.{ .arr, .int })) {
                ks.pop(2);
                ks.push(.any);
                return op(.array_get, 0);
            },
            15 => if (ks.has(&.{ .arr, .int, .any })) {
                ks.pop(3);
                return op(.array_set, 0);
            },
            16 => if (ks.has(&.{.arr})) {
                ks.pop(1);
                ks.push(.any);
                return op(.array_pop, 0);
            },
            // Maps.
            17, 18 => if (ks.has(&.{ .map, .any, .any })) {
                ks.pop(3);
                return op(.map_set, 0);
            },
            19 => if (ks.has(&.{ .map, .any })) {
                ks.pop(2);
                const which = s.range(u8, 0, 2);
                ks.push(if (which == 0) .any else .boolean);
                return op(([_]Opcode{ .map_get, .map_has, .map_delete })[which], 0);
            },
            // Builtins and the corrupter.
            20 => if (ctx.imports.len > 0) {
                const i = s.index(ctx.imports.len);
                const name = ctx.imports[i].name;
                const args = if (std.mem.eql(u8, name, corrupt_name)) &[_]Kind{} else builtinArgs(name);
                if (ks.has(args)) {
                    ks.pop(args.len);
                    if (!std.mem.eql(u8, name, corrupt_name)) ks.push(builtinResult(name));
                    return op(.call_import, @intCast(i));
                }
            },
            // Closures: as many captures as the function asks for, and
            // called with as many arguments as it takes after itself.
            21 => {
                const f = s.index(ctx.functions.len);
                const captures = ctx.functions[f].capture_count;
                if (ks.len >= captures) {
                    ks.pop(captures);
                    ks.pushClosure(@intCast(f));
                    return op(.make_closure, @intCast(f));
                }
            },
            22 => for (0..3) |argc| {
                if (ks.len <= argc) break;
                const slot = ks.len - 1 - argc;
                if (ks.kinds[slot] != .closure) continue;
                const callee = ctx.functions[ks.functions[slot]];
                if (callee.arity != argc + 1) continue;
                ks.pop(argc + 1);
                for (0..callee.return_count) |_| ks.push(.any);
                return op(.call_closure, @intCast(argc));
            },
            23 => if (ctx.captures > 0) {
                ks.push(.any);
                return op(.load_capture, s.range(u24, 0, ctx.captures - 1));
            },
            // Cells.
            24 => if (ks.has(&.{.any})) {
                ks.pop(1);
                ks.push(.cell);
                return op(.cell_new, 0);
            },
            25 => if (ks.has(&.{ .cell, .any })) {
                ks.pop(2);
                return op(.cell_set, 0);
            } else if (ks.has(&.{.cell})) {
                ks.pop(1);
                ks.push(.any);
                return op(.cell_get, 0);
            },
            // A short loop back: the model is wrong afterwards, which is fine.
            else => if (at > 0 and s.range(u8, 0, 3) == 0) {
                return op(.goto, @bitCast(@as(i24, -@as(i24, @intCast(@min(at, 6))))));
            },
        }
    }
    ks.push(kindOf(ctx.constants[0]));
    return op(.push_const, 0);
}

/// A small VM: a tiny heap and worklist, so collections, worklist overflow
/// and HeapExhausted all happen often.
const FuzzVm = struct {
    stack: [24]Value = undefined,
    frames: [6]Frame = undefined,
    memory: [1024]u8 align(heap_mod.alignment) = undefined,
    worklist: [2]Ref = undefined,
    bindings: [3]Binding = undefined,
    vm: Vm = undefined,

    fn init(fv: *FuzzVm, program: internals.LoadedProgram, gc_stress: bool, corrupt: ?*Corrupter) void {
        for (program.imports, 0..) |import, i| {
            fv.bindings[i] = Binding.forBuiltin(import.name) orelse .{ .host = .{
                .arity = 0,
                .return_count = 0,
                .func = Corrupter.hostFn,
                .ctx = corrupt,
            } };
        }
        fv.vm = .{
            .stack = &fv.stack,
            .frames = &fv.frames,
            .heap = heap_mod.Heap.init(&fv.memory),
            .gc_worklist = &fv.worklist,
            .gc_stress = gc_stress,
            .program = program,
            .bindings = fv.bindings[0..program.imports.len],
        };
    }

    /// Runs function 0 with integer arguments and `fuel`. Traps are fine.
    fn run(fv: *FuzzVm, fuel: u64) internals.RunError!void {
        fv.vm.fuel = fuel;
        const arity = if (fv.vm.program.functions.len > 0) fv.vm.program.functions[0].arity else 0;
        const args = [_]Value{ .{ .integer = 1 }, .{ .integer = -1 } };
        return fv.vm.run(0, args[0..arity]);
    }
};

/// The heap is consistent: a full collection from the VM's roots finds
/// nothing it can't make sense of. Every block reachable from the stack is
/// a valid object, and a heap walk finds only valid headers.
fn expectHeapConsistent(vm: *Vm) !void {
    var wl = gc.Worklist.init(vm.gc_worklist);
    try gc.mark(&vm.heap, vm.stack[0..vm.sp], &wl);
    try gc.sweep(&vm.heap);
}

// --- 1. module bytes ---

test "fuzz module parse and load" {
    try t.fuzz({}, withSmith(fuzzModule), .{
        .corpus = &.{
            // A valid empty module, so mutations start from the right shape.
            "MVM\x00\x01\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++
                "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00",
        },
    });
}

/// Any bytes either fail to parse or load cleanly, and what loads runs
/// without crashing.
fn fuzzModule(s: Gen) anyerror!void {
    var input: [512]u8 = undefined;
    var len: usize = 0;
    // Half the time a valid header, so the fuzzer gets past the magic.
    if (s.value(bool)) {
        @memcpy(input[0..8], "MVM\x00\x01\x00\x00\x00");
        len = 8;
    }
    len += s.slice(input[len..]);

    var arena: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena);
    const m = module.parse(fba.allocator(), input[0..len]) catch return;
    const loaded = internals.loadProgram(m.program()) catch return;
    for (loaded.imports) |import| {
        if (Binding.forBuiltin(import.name) == null) return; // needs a host
    }

    var fv: FuzzVm = .{};
    fv.init(loaded, s.value(bool), null);
    fv.run(300) catch {};
    try expectHeapConsistent(&fv.vm);
}

// --- 2. generated programs ---

test "fuzz generated programs" {
    try t.fuzz({}, withSmith(fuzzProgram), .{});
}

/// What a run ended with, for comparing two runs.
const Outcome = union(enum) {
    trapped: anyerror,
    finished: [4]?Value,
};

/// A generated program:
/// - never crashes, and leaves a consistent heap, trap or not
/// - gives the same outcome with and without GC stress (collecting more
///   often must never change what a program does), except when it ran
///   out of fuel or heap, which legitimately depend on the heap's layout
/// - round-trips through the module format
fn fuzzProgram(s: Gen) anyerror!void {
    const fuel = genFuel(s);
    var buf: ProgramBuf = .{};
    const program = genProgram(s, &buf, false);
    const loaded = internals.loadProgram(program) catch return;

    var outcomes: [2]Outcome = undefined;
    var vms: [2]FuzzVm = .{ .{}, .{} };
    for (&vms, &outcomes, [_]bool{ false, true }) |*fv, *outcome, stress| {
        fv.init(loaded, stress, null);
        outcome.* = if (fv.run(fuel)) |_| .{ .finished = undefined } else |err| .{ .trapped = err };
        try expectHeapConsistent(&fv.vm);
        if (outcome.* == .finished) {
            outcome.finished = @splat(null);
            for (fv.vm.results().?, 0..) |v, i| {
                if (i < 4) outcome.finished[i] = v;
            }
        }
    }
    try expectSameOutcome(&vms, outcomes);
    try expectRoundTrip(program);
}

fn expectSameOutcome(vms: *[2]FuzzVm, outcomes: [2]Outcome) !void {
    for (outcomes) |o| {
        if (o == .trapped and (o.trapped == error.OutOfFuel or o.trapped == error.HeapExhausted)) return;
    }
    try t.expectEqual(std.meta.activeTag(outcomes[0]), std.meta.activeTag(outcomes[1]));
    switch (outcomes[0]) {
        .trapped => |err| try t.expectEqual(err, outcomes[1].trapped),
        .finished => |a| for (a, outcomes[1].finished) |x, y| {
            if (x == null) {
                try t.expect(y == null);
                continue;
            }
            try expectSameValue(&vms[0].vm, x.?, &vms[1].vm, y.?);
        },
    }
}

/// Same scalar, same string text, arrays or maps of the same size, closures
/// of the same function, cells holding the same value. (Refs differ between
/// the runs: the heaps were collected differently.)
fn expectSameValue(va: *Vm, a: Value, vb: *Vm, b: Value) !void {
    try t.expectEqual(std.meta.activeTag(a), std.meta.activeTag(b));
    switch (a) {
        .string => |r| try t.expectEqualStrings(try va.stringBytes(r), try vb.stringBytes(b.string)),
        .array => |r| try t.expectEqual(try va.arrayLen(r), try vb.arrayLen(b.array)),
        .map => |r| try t.expectEqual(try va.mapLen(r), try vb.mapLen(b.map)),
        .closure => |r| try t.expectEqual(try closure.functionOf(&va.heap, r), try closure.functionOf(&vb.heap, b.closure)),
        // A cell may hold itself (or a cycle of cells), so only one level.
        .cell => |r| {
            const x = try closure.cellGet(&va.heap, r);
            const y = try closure.cellGet(&vb.heap, b.cell);
            try t.expectEqual(std.meta.activeTag(x), std.meta.activeTag(y));
        },
        .float => |f| try t.expect(f == b.float or (std.math.isNan(f) and std.math.isNan(b.float))),
        else => try t.expect(a.equal(b)),
    }
}

/// encode then parse gives the same program back.
fn expectRoundTrip(program: Program) !void {
    const bytes = try module.encode(t.allocator, program);
    defer t.allocator.free(bytes);
    var m = try module.parse(t.allocator, bytes);
    defer m.deinit(t.allocator);
    const p = m.program();
    try t.expectEqual(program.code.len, p.code.len);
    for (program.code, p.code) |x, y| try t.expectEqual(x.raw, y.raw);
    try t.expectEqualSlices(internals.FnProto, program.functions, p.functions);
    for (program.constants, p.constants) |x, y| {
        // Bit for bit, so NaN payloads and -0 count too.
        try t.expectEqual(Slot.encode(x).tag, Slot.encode(y).tag);
        try t.expectEqual(Slot.encode(x).as.raw, Slot.encode(y).as.raw);
    }
    for (program.strings, p.strings) |x, y| try t.expectEqualStrings(x, y);
    for (program.imports, p.imports) |x, y| try t.expectEqualStrings(x.name, y.name);
}

// --- 3. heap corruption ---

test "fuzz heap corruption" {
    try t.fuzz({}, withSmith(fuzzCorruption), .{});
}

/// Corrupts the heap when the guest calls `fuzz.corrupt`. Random byte flips
/// alone rarely hit what matters, so mostly it picks a block and nudges a
/// u32 at the start of its payload, where objects keep their counts,
/// capacities and refs: a count off by one, a ref to the next block.
const Corrupter = struct {
    gen: Gen,

    fn hostFn(ctx: ?*anyopaque, vm: *Vm, _: []const Value, _: []Value) anyerror!internals.HostResult {
        const c: *Corrupter = @ptrCast(@alignCast(ctx.?));
        const used = vm.heap.memory[0..vm.heap.top];
        if (used.len == 0) return .returned;
        for (0..c.gen.range(u8, 1, 3)) |_| {
            if (c.gen.range(u8, 0, 3) == 0) {
                c.flipByte(used);
            } else {
                c.nudgeField(&vm.heap) catch c.flipByte(used);
            }
        }
        return .returned;
    }

    fn flipByte(c: *Corrupter, used: []u8) void {
        const at = c.gen.index(used.len);
        used[at] = switch (c.gen.range(u8, 0, 3)) {
            0 => 0,
            1 => 0xff,
            2 => used[at] +% 1,
            else => c.gen.value(u8),
        };
    }

    /// Walks to a random block (the heap may already be corrupt, so the
    /// walk is checked) and changes one of its first eight u32s.
    fn nudgeField(c: *Corrupter, heap: *heap_mod.Heap) !void {
        var starts: [32]u32 = undefined;
        var n: usize = 0;
        var at: u32 = 0;
        while (at < heap.top and n < starts.len) {
            const h = try heap.header(Ref.toRef(at + heap_mod.header_len));
            starts[n] = at;
            n += 1;
            at += h.len;
        }
        if (n == 0) return error.Empty;
        const start = starts[c.gen.index(n)];
        const h = try heap.header(Ref.toRef(start + heap_mod.header_len));
        const words = @min(8, (h.len - heap_mod.header_len) / 4);
        if (words == 0) return error.Empty;
        const field: *align(1) u32 = @ptrCast(&heap.memory[start + heap_mod.header_len + 4 * c.gen.index(words)]);
        const v = field.*;
        field.* = switch (c.gen.range(u8, 0, 5)) {
            0 => 0,
            1 => 1,
            2 => v -% 1,
            3 => v +% 1,
            4 => v *% 2,
            else => c.gen.value(u32),
        };
    }
};

/// A program that corrupts its own heap mid-run: whatever the VM reads
/// afterwards, it traps (IllegalRef, TypeMismatch...) or carries on, but
/// never crashes, loops forever, or touches memory outside the heap.
fn fuzzCorruption(s: Gen) anyerror!void {
    const fuel = genFuel(s);
    var buf: ProgramBuf = .{};
    const program = genProgram(s, &buf, true);
    const loaded = internals.loadProgram(program) catch return;
    var corrupter: Corrupter = .{ .gen = s };
    var fv: FuzzVm = .{};
    fv.init(loaded, s.value(bool), &corrupter);
    fv.run(fuel) catch {};
    // The heap may be corrupt now: a collection must notice, not crash.
    expectHeapConsistent(&fv.vm) catch {};
}

// --- seeded random inputs, for every `zig build test` ---

/// A fuzz test as std.testing.fuzz wants it: choices from the fuzzer.
fn withSmith(comptime f: fn (Gen) anyerror!void) fn (void, *Smith) anyerror!void {
    return struct {
        fn testOne(_: void, s: *Smith) anyerror!void {
            return f(.{ .smith = s });
        }
    }.testOne;
}

// Without `--fuzz`, each fuzz test above only sees an empty input. This
// runs each on PRNG choices too, so every `zig build test` covers real
// programs. Each case has its own seed, printed on failure to replay it.
test "fuzz smoke: seeded random programs" {
    for (0..2000) |i| {
        inline for (.{ fuzzModule, fuzzProgram, fuzzCorruption }, 0..) |f, which| {
            const seed = i * 3 + which;
            var prng = std.Random.DefaultPrng.init(seed);
            f(.{ .random = prng.random() }) catch |err| {
                std.debug.print("fuzz smoke failed: seed {d}\n", .{seed});
                return err;
            };
        }
    }
}
