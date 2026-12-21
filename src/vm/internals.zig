const Value = @import("./value.zig").Value;
const heap_mod = @import("./heap.zig");
const array = @import("./array.zig");
const gc = @import("./gc.zig");
const builtins = @import("./builtins.zig");
const string = @import("./string.zig");
const map = @import("./map.zig");
const closure = @import("./closure.zig");
const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;

const Opcode = enum(u8) {
    halt = 0x0,
    nop = 0x1,
    add = 0x2,
    sub = 0x3,
    mul = 0x4,
    div = 0x5,
    mod = 0x6,
    band = 0x7,
    bor = 0x8,
    bxor = 0x9,
    goto = 0xa,
    if_false_goto = 0xb,
    call = 0xc,
    ret = 0xd,
    push_const = 0xe,
    load_local = 0xf,
    store_local = 0x10,
    eq = 0x11,
    ne = 0x12,
    lt = 0x13,
    le = 0x14,
    gt = 0x15,
    ge = 0x16,
    array_new = 0x17,
    /// Elements of an array, code points of a string, entries of a map.
    len = 0x18,
    array_get = 0x19,
    array_set = 0x1a,
    array_push = 0x1b,
    array_pop = 0x1c,
    dup = 0x1d,
    drop = 0x1e,
    concat = 0x1f,
    call_import = 0x20,
    push_string = 0x21,
    map_new = 0x22,
    /// `[m, k]` -> m[k], or nil if k isn't there.
    map_get = 0x23,
    /// `[m, k, v]` -> nothing. Sets m[k] = v.
    map_set = 0x24,
    /// `[m, k]` -> whether k is there.
    map_has = 0x25,
    /// `[m, k]` -> whether k was there. Removes it.
    map_delete = 0x26,
    /// `[c1..cn]` -> a closure of function imm capturing c1..cn, where n is
    /// the function's `capture_count`.
    make_closure = 0x27,
    /// `[closure, a1..an]` -> the closure's results, n = imm. Calls its
    /// function with the closure as local 0 and the arguments after it,
    /// so the function's arity is n + 1.
    call_closure = 0x28,
    /// Pushes capture imm of the closure in local 0.
    load_capture = 0x29,
    /// `[v]` -> a new cell holding v.
    cell_new = 0x2a,
    /// `[cell]` -> its value.
    cell_get = 0x2b,
    /// `[cell, v]` -> nothing. Stores v in the cell.
    cell_set = 0x2c,
    /// Opcodes come from untrusted bytes: any other value is a valid enum
    /// value (not UB) and traps with IllegalInstruction.
    _,
};

pub const Instruction = packed union {
    raw: u32,
    simple: packed struct(u32) {
        op: Opcode,
        _pad: u24 = 0,
    },
    unsig: packed struct(u32) {
        op: Opcode,
        imm: u24,
    },
    sig: packed struct(u32) {
        op: Opcode,
        imm: i24,
    },
};

pub const Program = struct {
    code: []const Instruction = &.{},
    /// Indexed by `call imm24`.
    functions: []const FnProto = &.{},
    /// Indexed by `push_const imm24`. Scalars only for now; `loadProgram`
    /// rejects anything else (an array ref means nothing before the program runs).
    constants: []const Value = &.{},
    /// Functions the program calls, indexed by `call_import imm24`. Only
    /// names and signatures: `Vm.bindings` supplies the functions, the VM's
    /// own for `std.` names and the host's for the rest.
    imports: []const Import = &.{},
    /// Text, indexed by `push_string imm24`. Must be valid UTF-8.
    strings: []const []const u8 = &.{},
};

/// A function the program calls, as the program expects it.
pub const Import = struct {
    /// Dot-separated segments of letters, digits and `_`, at least two
    /// ("app.fetch"), at most `max_import_name` bytes. Names starting with
    /// `std.` are the VM's own builtins, which the host can't provide.
    /// Two imports may share a name.
    name: []const u8,
    arity: u8,
    /// At most `max_host_results`.
    return_count: u8,
};

/// Longest import name, so the module format can store its length in a u8.
pub const max_import_name = 255;

/// The namespace reserved for the VM's builtins.
pub const builtin_namespace = "std";

/// A well-formed import name: see `Import.name`.
fn validImportName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_import_name) return false;
    var segments: usize = 1;
    var segment_len: usize = 0;
    for (name) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_' => segment_len += 1,
            '.' => {
                if (segment_len == 0) return false;
                segments += 1;
                segment_len = 0;
            },
            else => return false,
        }
    }
    return segment_len > 0 and segments >= 2;
}

/// The name is in the builtin namespace.
fn isBuiltinName(name: []const u8) bool {
    return name.len > builtin_namespace.len and
        @import("std").mem.startsWith(u8, name, builtin_namespace) and
        name[builtin_namespace.len] == '.';
}

/// Most results a host function can return. Results go to a fixed buffer
/// in the VM, so `loadProgram` rejects imports that return more.
pub const max_host_results = 16;

/// What a host function tells the VM when it returns.
pub const HostResult = enum {
    /// `results` is filled in, and the guest continues right away.
    returned,
    /// The answer comes later (e.g. a fetch): `run` (or `resumeWith`)
    /// returns with the VM `.suspended`, and the host finishes the call
    /// with `resumeWith(results)` or ends the run with `abortHostCall()`.
    suspended,
};

/// A function the host provides to the guest.
///
/// `args` are the guest's arguments: any Values, array refs included. They
/// stay on the guest's stack (so they stay alive) until the call completes,
/// even while the VM is suspended. `results` has exactly `return_count`
/// slots, all nil. Fill them in before returning `.returned`. Result refs
/// are checked: anything but a real array traps with IllegalRef.
///
/// Returning an error ends the run: the guest traps with HostError. For a
/// failure the guest should handle (a failed fetch, a missing file), return
/// it as a value instead, e.g. results `(ok: boolean, value)`.
///
/// To read or build arrays, use the Vm's host API (`arrayNew`, `arrayGet`,
/// ...). No GC runs while host code runs or the VM is suspended, so every
/// ref the host holds stays valid until the call completes.
pub const HostFn = struct {
    arity: u8,
    return_count: u8,
    func: *const fn (ctx: ?*anyopaque, vm: *Vm, args: []const Value, results: []Value) anyerror!HostResult,
    ctx: ?*anyopaque = null,
};

pub const Builtin = builtins.Builtin;

/// What an import is bound to: a host function, or for a `std.` name, the
/// builtin of that name (`bindingFor` finds it).
pub const Binding = union(enum) {
    host: HostFn,
    builtin: *const Builtin,

    /// The binding for a `std.` import, null for any other name. Hosts
    /// fill `Vm.bindings` with this for the imports they don't provide.
    pub fn forBuiltin(name: []const u8) ?Binding {
        if (!isBuiltinName(name)) return null;
        return .{ .builtin = builtins.lookup(name) orelse return null };
    }

    fn arity(b: Binding) u8 {
        return switch (b) {
            .host => |h| h.arity,
            .builtin => |f| f.arity,
        };
    }

    fn returnCount(b: Binding) u8 {
        return switch (b) {
            .host => |h| h.return_count,
            .builtin => |f| f.return_count,
        };
    }
};

pub const LoadError = error{
    /// `code.len` doesn't fit the u32 instruction pointer.
    ProgramTooLarge,
    /// A function table entry is malformed.
    InvalidFunction,
    /// A constant isn't a scalar.
    InvalidConstant,
    /// An import's name is malformed, or it returns more than
    /// `max_host_results` values.
    InvalidImport,
    /// An import names a `std.` builtin this VM doesn't have, or has with
    /// another signature.
    UnknownBuiltin,
    /// A program string isn't valid UTF-8.
    InvalidUtf8,
};

/// A Program that passed `loadProgram`. Create it only through
/// `loadProgram`: the VM relies on its checks.
/// Borrows the Program's slices; the host keeps them alive.
pub const LoadedProgram = struct {
    /// `code.len <= maxInt(u32)`.
    code: []const Instruction = &.{},
    /// Every entry has `entry_ip < code.len` and `arity <= locals_count`.
    functions: []const FnProto = &.{},
    /// Scalars only.
    constants: []const Value = &.{},
    /// Every entry has a valid name, `return_count <= max_host_results`,
    /// and a `std.` name is a builtin with the same signature.
    imports: []const Import = &.{},

    /// Every entry is valid UTF-8 and at most `string.max_bytes` long.
    strings: []const []const u8 = &.{},

    /// The index of the first import named `name`, for the host to bind its
    /// functions by name.
    pub fn findImport(p: *const LoadedProgram, name: []const u8) ?u32 {
        for (p.imports, 0..) |import, i| {
            if (@import("std").mem.eql(u8, import.name, name)) return @intCast(i);
        }
        return null;
    }
};

/// Checks a Program once, before any VM runs it.
/// Not a verifier: runtime checks are the safety. This only guarantees what
/// the interpreter relies on without a runtime check (`code.len`), plus
/// cheap early rejection of a malformed function table and constants.
pub fn loadProgram(program: Program) LoadError!LoadedProgram {
    // `fetch` checks ip < code.len before ip += 1, so ip never overflows.
    if (program.code.len > @import("std").math.maxInt(u32)) return LoadError.ProgramTooLarge;

    for (program.functions) |f| {
        if (f.entry_ip >= program.code.len) return LoadError.InvalidFunction;
        if (f.arity > f.locals_count) return LoadError.InvalidFunction;
        if (f.capture_count > 0 and f.arity == 0) return LoadError.InvalidFunction;
    }
    for (program.constants) |value| {
        if (!isScalar(value)) return LoadError.InvalidConstant;
    }
    // An import index is a 24-bit operand.
    if (program.imports.len > @import("std").math.maxInt(u24) + 1) return LoadError.InvalidImport;
    for (program.imports) |import| {
        if (!validImportName(import.name)) return LoadError.InvalidImport;
        if (import.return_count > max_host_results) return LoadError.InvalidImport;
        if (isBuiltinName(import.name)) {
            const b = builtins.lookup(import.name) orelse return LoadError.UnknownBuiltin;
            if (b.arity != import.arity or b.return_count != import.return_count)
                return LoadError.UnknownBuiltin;
        }
    }

    for (program.strings) |text| {
        _ = string.validate(text) catch |err| return switch (err) {
            error.InvalidUtf8 => LoadError.InvalidUtf8,
            // Too long for a string: no heap could ever hold it.
            else => LoadError.ProgramTooLarge,
        };
    }

    return .{
        .code = program.code,
        .functions = program.functions,
        .constants = program.constants,
        .imports = program.imports,
        .strings = program.strings,
    };
}

/// One entry of the program's function table. Everything `call` needs to
/// set up a frame. `loadProgram` checks
/// `entry_ip < code.len` and `arity <= locals_count`, and `call` re-checks what it relies on.
pub const FnProto = struct {
    /// First instruction of the function.
    entry_ip: u32,
    /// Arguments popped from the caller's operand stack. They become the
    /// first `arity` locals.
    arity: u8,
    /// Total locals, arguments included.
    locals_count: u16,
    /// Size of the function's operand area.
    max_operands: u16,
    /// Values `ret` hands back to the caller (fixed per function).
    return_count: u8,
    /// Values `make_closure` captures for this function. A function that
    /// captures takes its closure as local 0, so it needs arity >= 1.
    capture_count: u16 = 0,
};

/// Minimalistic implementation open to more fields in the future.
/// Base is offset to vm's global stack.
pub const Frame = struct {
    base: u32,
    return_ip: u32,
    /// Absolute stack indices of this frame's operand area:
    /// `stack[operand_base..operand_end]`. Operand ops never reach outside it.
    operand_base: u32,
    operand_end: u32,
    /// Exactly this many values are handed back to the caller on `ret`.
    return_count: u8,
};

const OperandStack = struct {
    sp: usize,
    storage: []Value,

    pub fn push(self: *OperandStack, value: Value) !void {
        if (self.sp >= self.storage.len) return error.StackOverflow;

        self.storage[self.sp] = value;
        self.sp += 1;
    }

    pub fn pop(self: *OperandStack) !Value {
        if (self.sp > self.storage.len) return error.StackOverflow;
        if (self.sp == 0) return error.StackUnderflow;

        self.sp -= 1;
        return self.storage[self.sp];
    }

    pub fn peek(self: *const OperandStack) !Value {
        if (self.sp > self.storage.len) return error.StackOverflow;
        if (self.sp == 0) return error.StackUnderflow;

        return self.storage[self.sp - 1];
    }

    pub fn count(self: *const OperandStack) usize {
        return self.sp;
    }

    pub fn isEmpty(self: *const OperandStack) bool {
        return self.sp == 0;
    }
};

// operations
const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    bin_and,
    bin_or,
    bin_xor,
};

/// Unwraps the result of @addWithOverflow & co. Overflow traps.
fn noOverflow(result: struct { i64, u1 }) VmTrapError!i64 {
    if (result[1] != 0) return VmTrapError.ArithmeticError;
    return result[0];
}

/// Integer ops never rely on Zig safety checks: overflow, division by zero
/// and minInt / -1 are checked explicitly and trap in every build mode.
/// div and mod truncate (like Go): a == (a / b) * b + a % b.
/// Float ops follow IEEE 754 (inf / NaN), which is defined behaviour.
/// mod and bitwise ops are integer-only.
fn executeBinary(
    stack: *OperandStack,
    comptime op: BinaryOp,
) VmTrapError!void {
    const rhs = try stack.pop();
    const lhs = try stack.pop();

    const result: Value = switch (lhs) {
        .integer => |a| switch (rhs) {
            .integer => |b| .{
                .integer = switch (op) {
                    .add => try noOverflow(@addWithOverflow(a, b)),
                    .sub => try noOverflow(@subWithOverflow(a, b)),
                    .mul => try noOverflow(@mulWithOverflow(a, b)),
                    .div => blk: {
                        if (b == 0) return VmTrapError.ArithmeticError;
                        if (a == @import("std").math.minInt(i64) and b == -1)
                            return VmTrapError.ArithmeticError;
                        break :blk @divTrunc(a, b);
                    },
                    .mod => blk: {
                        if (b == 0) return VmTrapError.ArithmeticError;
                        // minInt % -1 is 0 and doesn't overflow, but the CPU
                        // instruction faults on it (and LLVM calls it UB).
                        if (b == -1) break :blk 0;
                        break :blk @rem(a, b);
                    },
                    .bin_and => a & b,
                    .bin_or => a | b,
                    .bin_xor => a ^ b,
                },
            },
            else => return VmTrapError.TypeMismatch,
        },
        .float => |a| switch (rhs) {
            .float => |b| .{
                .float = switch (op) {
                    .add => a + b,
                    .sub => a - b,
                    .mul => a * b,
                    .div => a / b,
                    .mod,
                    .bin_and,
                    .bin_or,
                    .bin_xor,
                    => return VmTrapError.TypeMismatch,
                },
            },
            else => return VmTrapError.TypeMismatch,
        },
        else => return VmTrapError.TypeMismatch,
    };

    try stack.push(result);
}

const CompareOp = enum { eq, ne, lt, le, gt, ge };

/// eq/ne never trap: values of different types are unequal (1 == 1.0 is false).
/// Ordering is only defined for int/int and float/float, anything else traps.
/// Floats follow IEEE 754: every comparison with NaN is false, except ne.
fn executeCompare(
    stack: *OperandStack,
    comptime op: CompareOp,
) VmTrapError!void {
    const rhs = try stack.pop();
    const lhs = try stack.pop();

    const result: bool = switch (op) {
        .eq => lhs.equal(rhs),
        .ne => !lhs.equal(rhs),
        .lt, .le, .gt, .ge => switch (lhs) {
            .integer => |a| switch (rhs) {
                .integer => |b| ordered(i64, op, a, b),
                else => return VmTrapError.TypeMismatch,
            },
            .float => |a| switch (rhs) {
                .float => |b| ordered(f64, op, a, b),
                else => return VmTrapError.TypeMismatch,
            },
            else => return VmTrapError.TypeMismatch,
        },
    };

    try stack.push(.{ .boolean = result });
}

fn ordered(comptime T: type, comptime op: CompareOp, a: T, b: T) bool {
    return switch (op) {
        .lt => a < b,
        .le => a <= b,
        .gt => a > b,
        .ge => a >= b,
        .eq, .ne => @compileError("not an ordering"),
    };
}

test "operand stack ALU" {
    const t = @import("std").testing;

    const TestCase = struct {
        op: BinaryOp,
        lhs: i64,
        rhs: i64,
        expected: i64,
    };

    const cases = [_]TestCase{
        .{ .op = .add, .lhs = 10, .rhs = 20, .expected = 30 },
        .{ .op = .sub, .lhs = 10, .rhs = 20, .expected = -10 },
        .{ .op = .mul, .lhs = 10, .rhs = 20, .expected = 200 },
        .{ .op = .div, .lhs = 20, .rhs = 10, .expected = 2 },
    };

    var storage: [2]Value = undefined;

    var stack = OperandStack{
        .sp = 0,
        .storage = &storage,
    };

    inline for (cases) |case| {
        try stack.push(.{ .integer = case.lhs });
        try stack.push(.{ .integer = case.rhs });

        const op = case.op;
        try executeBinary(&stack, op);

        const result = try stack.pop();

        try t.expect(result.equal(.{ .integer = case.expected }));
        try t.expectEqual(@as(usize, 0), 0);
    }
}

test "operand stack boundaries" {
    const t = @import("std").testing;

    // Test all boundaries if we're good
    var storage: [2]Value = undefined;

    var stack = OperandStack{
        .sp = 0,
        .storage = &storage,
    };

    // Initially empty.
    try t.expect(stack.isEmpty());
    try t.expectEqual(@as(usize, 0), stack.count());

    // Cannot pop or peek an empty stack.
    try t.expectError(error.StackUnderflow, stack.pop());
    try t.expectError(error.StackUnderflow, stack.peek());

    // Fill to capacity.
    try stack.push(Value.nilValue());
    try stack.push(Value.nilValue());

    try t.expectEqual(@as(usize, 2), stack.count());

    // Cannot exceed capacity.
    try t.expectError(
        error.StackOverflow,
        stack.push(Value.nilValue()),
    );

    // Pop everything.
    _ = try stack.pop();
    _ = try stack.pop();

    try t.expect(stack.isEmpty());

    // Cannot pop again.
    try t.expectError(error.StackUnderflow, stack.pop());
}

// goto (jmp)
pub const VmTrapError = error{
    IllegalInstruction,
    IllegalJump,
    IllegalIp,
    IllegalFunction,
    /// Constant or string index out of range, or the constant isn't a scalar.
    IllegalConstant,
    /// `load_capture` with an index past the closure's captures.
    IllegalCapture,
    /// `call_closure` with an argument count that isn't the closure
    /// function's arity minus 1 (for the closure itself).
    ArityMismatch,
    /// Local index outside the current frame's locals.
    IllegalLocal,
    IllegalFrameState,
    ArithmeticError,
    StackOverflow,
    StackUnderflow,
    FrameOverflow,
    FrameUnderflow,
    InvalidFrameLayout,
    /// `ret` found a different number of operands than the function's
    /// fixed return count.
    ReturnCountMismatch,
    TypeMismatch,
    /// The guest heap is full.
    HeapExhausted,
    /// A heap ref that doesn't point at a valid object. The guest can't
    /// make refs, so this means a VM bug, caught before any bad access.
    IllegalRef,
    /// An array index outside 0..len, or pop on an empty array.
    IndexOutOfBounds,
    /// The run used up its fuel (`Vm.fuel`).
    OutOfFuel,
    /// `call_import` with an index outside the program's imports.
    IllegalImport,
    /// A host function returned an error, or the host ended a suspended
    /// call with `abortHostCall`.
    HostError,
    /// The VM already trapped. Traps are terminal; nothing runs after one.
    Trapped,
};

/// Errors `Vm.run` can return. If the VM is still `.ready` afterwards, the
/// call was rejected before anything ran. If it's `.trapped`, the guest trapped.
pub const RunError = error{
    /// `run` only works on a READY VM.
    NotReady,
    /// `args.len` differs from the entry function's arity.
    ArityMismatch,
    /// An import has no host function at its index, or their signatures differ.
    ImportMismatch,
    /// `resumeWith` / `abortHostCall` only work on a SUSPENDED VM.
    NotSuspended,
} || VmTrapError;

/// Errors of `Vm.pin` and `Vm.unpin`.
pub const PinError = error{
    /// Every pin is in use.
    PinsFull,
    /// `unpin` of a handle that isn't pinned.
    InvalidPin,
    /// Only heap values can be pinned. Scalars need no pin.
    TypeMismatch,
    IllegalRef,
};

/// Values that carry no heap ref, the only kind a constant can be: a
/// program outlives every heap.
pub fn isScalar(value: Value) bool {
    return switch (value) {
        .nil, .integer, .float, .boolean => true,
        .array, .string, .map, .closure, .cell => false,
    };
}

/// Run lifecycle.
pub const State = enum {
    /// Fresh or reset, waiting for the host to call an entry function.
    ready,
    /// Executing guest code.
    running,
    /// Paused in a host call that returned `.suspended`, waiting for
    /// `resumeWith` or `abortHostCall`.
    suspended,
    /// The run ended normally (`ret` from the entry frame, or `halt`).
    /// The next run can start from here, on the same heap.
    finished,
    /// The run ended with a trap. Terminal until reset.
    trapped,
};

/// A host call that returned `.suspended`. Its arguments are still the
/// top `arity` operands of the current frame.
const PendingHostCall = struct {
    /// The `call_import` instruction, for trapIp.
    ip: u32 = 0,
    arity: u8 = 0,
    return_count: u8 = 0,
};

pub const Vm = struct {
    ip: u32 = 0,
    program: LoadedProgram = .{},
    /// Locals and operands of every frame. Must hold valid Values (all nil
    /// is fine). The VM only reads below sp, but the contents must never be
    /// undefined memory.
    stack: []Value,
    sp: usize = 0,
    frames: []Frame,
    fp: usize = 0,
    /// Guest objects (arrays). Empty by default: every allocation traps
    /// with HeapExhausted.
    heap: Heap = .empty,
    /// Buffer for the GC's worklist of gray blocks. Any size works, even
    /// empty (the default): a small one only makes marking walk the heap more.
    gc_worklist: []Ref = &.{},
    /// Testing aid: collect before every allocating instruction, not just
    /// when the heap is full. A ref the GC can't see (a missed root) then
    /// gets freed right away, and the next use traps with IllegalRef.
    gc_stress: bool = false,
    /// Collections so far. Never reset by the VM.
    gc_runs: u64 = 0,
    /// The program's imports, by index. A run checks that every import has
    /// a host function here with the same signature, when the program's
    /// imports or this slice changed since the last check. Change a binding
    /// by assigning a new slice: one changed in place isn't checked again.
    /// (Unchecked, a wrong binding still can't break memory: `call_import`
    /// trusts only the binding's own signature.)
    bindings: []const Binding = &.{},
    /// The imports and bindings the last successful `checkImports` saw.
    checked_imports: ?[]const Import = null,
    checked_bindings: ?[]const Binding = null,
    /// GC roots the host owns: heap values it keeps between runs, like a
    /// guest closure it calls later. A free pin is nil. See `pin`.
    pins: []Value = &.{},
    /// The host call a SUSPENDED VM is waiting on.
    pending: PendingHostCall = .{},
    /// Instructions the guest may still execute. Each one costs 1, plus the
    /// work it makes the heap do (`chargeHeapWork`) and, for some, the
    /// bytes or values it handles. At 0 the run traps with OutOfFuel before
    /// executing the next instruction.
    fuel: u64 = @import("std").math.maxInt(u64),
    /// `heap.work` when heap work was last charged.
    heap_work_charged: u64 = 0,

    state: State = .ready,
    /// ip of the instruction that trapped. Only meaningful when trapped.
    trap_ip: u32 = 0,

    fn pushFrame(
        vm: *Vm,
        locals_count: u16,
        max_operands: u16,
        arg_count: u16,
        return_count: u8,
        return_ip: u32,
    ) VmTrapError!void {
        const stdMathCast = @import("std").math.cast;

        if (vm.fp >= vm.frames.len) return VmTrapError.FrameOverflow;
        if (locals_count < arg_count) return VmTrapError.InvalidFrameLayout;
        if (vm.sp < arg_count) return VmTrapError.StackUnderflow;
        if (vm.sp > vm.stack.len) return VmTrapError.StackOverflow;

        // Arguments must come from the caller's operand stack, never from
        // its locals or anything below. (The root frame has no caller.)
        if (vm.fp > 0) {
            const caller = &vm.frames[vm.fp - 1];
            if (vm.sp > caller.operand_end) return VmTrapError.IllegalFrameState;
            if (vm.sp - arg_count < caller.operand_base) return VmTrapError.StackUnderflow;
        }

        const base = vm.sp - arg_count;
        const needed = @as(usize, locals_count) + @as(usize, max_operands);

        if (vm.stack.len - base < needed) return VmTrapError.StackOverflow;
        // From here: base + arg_count <= base + locals_count <= base + needed
        // <= stack.len, so none of the additions below can overflow.

        const base_u32 = stdMathCast(u32, base) orelse return VmTrapError.StackOverflow;
        const operand_base = stdMathCast(u32, base + locals_count) orelse return VmTrapError.StackOverflow;
        const operand_end = stdMathCast(u32, base + needed) orelse return VmTrapError.StackOverflow;

        // Clearing the non-argument locals is up to 65,535 slots of work
        // for one instruction: a fuel per slot, before anything changes.
        try vm.chargeWork(locals_count - arg_count);

        vm.frames[vm.fp] = Frame{
            .base = base_u32,
            .return_ip = return_ip,
            .operand_base = operand_base,
            .operand_end = operand_end,
            .return_count = return_count,
        };

        // Non-argument locals hold whatever an earlier frame left behind
        @memset(vm.stack[base + arg_count .. base + locals_count], Value.nilValue());

        vm.fp += 1;
        vm.sp = base + locals_count;
    }

    /// Returns from the current frame. Its operand stack must hold exactly
    /// `return_count` values; they are moved down to the frame's base, where
    /// the caller's arguments were, and become operands of the caller.
    /// Returning from the entry frame finishes the run instead.
    fn popFrame(vm: *Vm) VmTrapError!void {
        if (vm.fp == 0 or vm.fp > vm.frames.len) return VmTrapError.FrameUnderflow;

        const callee = &vm.frames[vm.fp - 1];
        const n: usize = callee.return_count;

        const ops = try vm.frameOperands(callee);
        if (ops.count() != n) return VmTrapError.ReturnCountMismatch;

        if (vm.fp == 1) return vm.finishRun(ops.storage[ops.sp - n .. ops.sp]);

        const caller = &vm.frames[vm.fp - 2];

        // Results land where the arguments were: inside the caller's operand
        // area, and they must fit there. Written as subtractions after
        // ordering checks, so nothing here can overflow or underflow.
        const base: usize = callee.base;
        if (caller.operand_end > vm.stack.len) return VmTrapError.IllegalFrameState;
        if (base < caller.operand_base or base > caller.operand_end)
            return VmTrapError.IllegalFrameState;
        if (n > caller.operand_end - base) return VmTrapError.StackOverflow;
        // From here: base + n <= caller.operand_end <= stack.len.

        // The ranges may overlap
        // Top n operands from the callee's own operand stack (count() == n).
        @memmove(vm.stack[base .. base + n], ops.storage[ops.sp - n .. ops.sp]);

        vm.sp = base + n;
        vm.ip = callee.return_ip;
        vm.fp -= 1;
    }

    /// Ends the run normally. All frames are dropped and `run_results`
    /// (possibly none) end up at `stack[0..run_results.len]`, where
    /// `results()` reads them. `run_results` must be a slice of `vm.stack`.
    fn finishRun(vm: *Vm, run_results: []const Value) void {
        // The ranges may overlap
        @memmove(vm.stack[0..run_results.len], run_results);
        vm.sp = run_results.len;
        vm.fp = 0;
        vm.state = .finished;
    }

    /// Starts a run: calls function `index` of the program with `args` and
    /// executes until the run finishes or traps. Read results with `results()`.
    /// Works on a READY or FINISHED VM. The heap carries over from the last
    /// run, but nothing in it stays alive unless it's pinned or an argument:
    /// the last run's results lose their root here.
    /// A heap argument must be a live object, one the host built with the
    /// host API or got from the guest, and still pinned if a run happened
    /// in between. The run roots it from here on.
    /// Bounded by `fuel`: an endless loop traps with OutOfFuel.
    pub fn run(vm: *Vm, index: usize, args: []const Value) RunError!void {
        try vm.checkIdle();
        if (index >= vm.program.functions.len) return RunError.IllegalFunction;
        if (args.len != vm.program.functions[index].arity) return RunError.ArityMismatch;
        try vm.start(index, null, args);
    }

    /// Starts a run like `run`, calling `closure` with `args`, as
    /// `call_closure` would: the closure is its function's local 0 and the
    /// arguments come after it. For a closure the host got from the guest
    /// and kept (pinned) since.
    pub fn callClosure(vm: *Vm, closure_value: Value, args: []const Value) RunError!void {
        try vm.checkIdle();
        const ref = switch (closure_value) {
            .closure => |r| r,
            else => return RunError.TypeMismatch,
        };
        const index = closure.functionOf(&vm.heap, ref) catch return RunError.IllegalRef;
        if (index >= vm.program.functions.len) return RunError.IllegalFunction;
        if (args.len + 1 != vm.program.functions[index].arity) return RunError.ArityMismatch;
        try vm.start(index, closure_value, args);
    }

    fn checkIdle(vm: *Vm) RunError!void {
        if (vm.state != .ready and vm.state != .finished) return RunError.NotReady;
        try vm.checkImports();
    }

    /// Calls function `index` with `first` (if any) and `args` as its
    /// arguments. The caller checked the index and the arity.
    fn start(vm: *Vm, index: usize, first: ?Value, args: []const Value) RunError!void {
        const entry = vm.program.functions[index];
        const lead: usize = if (first != null) 1 else 0;
        if (first) |f| try vm.checkHostValue(f);
        for (args) |arg| {
            try vm.checkHostValue(arg);
        }
        if (lead + args.len > vm.stack.len) return RunError.StackOverflow;

        // No frames between runs. The arguments go to the bottom of the
        // stack and become the entry frame's first locals. That drops the
        // last run's results. `args` may be those results, so they move
        // before `first` is written over them.
        vm.fp = 0;
        @memmove(vm.stack[lead..][0..args.len], args);
        if (first) |f| vm.stack[0] = f;
        vm.sp = lead + args.len;
        // What the host did between runs isn't the guest's work.
        vm.heap_work_charged = vm.heap.work;
        // The entry frame's return_ip is never used: ret from it finishes the run.
        // A frame that doesn't fit, or fuel that can't pay for clearing its
        // locals, is the guest's trap at its first instruction, as a `call`
        // to it would be. (Not a rejection: the arguments are already over
        // the last run's results.)
        vm.pushFrame(entry.locals_count, entry.max_operands, entry.arity, entry.return_count, 0) catch |err| {
            vm.state = .trapped;
            vm.trap_ip = entry.entry_ip;
            return err;
        };
        vm.ip = entry.entry_ip;
        vm.state = .running;

        try vm.execute();
    }

    /// Back to READY, from any state: drops the current run (its stack,
    /// frames and any pending host call), every pin and every heap object.
    /// Keeps the program, the host functions, the fuel and `gc_runs`, and
    /// checks the imports again on the next run. Reset after changing the
    /// program, or a slice changed in place.
    pub fn reset(vm: *Vm) void {
        @memset(vm.pins, Value.nilValue());
        vm.checked_imports = null;
        vm.checked_bindings = null;
        vm.ip = 0;
        vm.sp = 0;
        vm.fp = 0;
        vm.trap_ip = 0;
        vm.pending = .{};
        vm.heap = Heap.init(vm.heap.memory);
        vm.state = .ready;
    }

    /// The entry function's results once the run has finished, null before.
    /// Empty after `halt`. Heap values among them stay readable with the
    /// host API until the next run, collection or reset. Pin one to keep it.
    pub fn results(vm: *const Vm) ?[]const Value {
        if (vm.state != .finished) return null;
        return vm.stack[0..vm.sp];
    }

    /// Finishes the host call a SUSPENDED VM is waiting on, with `values`
    /// as its results, and continues the run until it finishes, traps or
    /// suspends again. Rejected without any change (the VM stays suspended)
    /// if the count is wrong or a result ref isn't a real array.
    pub fn resumeWith(vm: *Vm, values: []const Value) RunError!void {
        if (vm.state != .suspended) return RunError.NotSuspended;
        if (values.len != vm.pending.return_count) return RunError.ReturnCountMismatch;
        for (values) |value| {
            try vm.checkHostValue(value);
        }

        vm.state = .running;
        vm.finishHostCall(vm.pending.arity, values) catch |err| {
            vm.state = .trapped;
            vm.trap_ip = vm.pending.ip;
            return err;
        };
        try vm.execute();
    }

    /// Ends the run of a SUSPENDED VM: the guest traps with HostError at
    /// the `call_import`. For when the guest can't or shouldn't continue
    /// (shutdown, a time limit). A failure the guest should handle is a
    /// value: pass it with `resumeWith`.
    pub fn abortHostCall(vm: *Vm) RunError!void {
        if (vm.state != .suspended) return RunError.NotSuspended;
        vm.state = .trapped;
        vm.trap_ip = vm.pending.ip;
        return VmTrapError.HostError;
    }

    // --- Host API: reading and building guest arrays ---
    //
    // For host functions, and for the host while the VM is suspended (e.g.
    // to build a fetch response before `resumeWith`). Array refs are
    // handles: pass them back to these functions, never compute with them.
    // Every call is checked like the guest's own instructions: a made-up
    // ref fails with IllegalRef, it never reaches memory.
    //
    // These never collect garbage, and no GC runs while host code runs or
    // the VM is suspended: every ref the host holds stays valid until the
    // guest runs again, or the host calls `collect`. The cost: an
    // allocation can fail with HeapExhausted even when the heap holds
    // garbage. Between runs, `collect` frees it.
    //
    // A ref the host keeps across runs must be pinned, or the GC frees its
    // object, and the ref may later point at a different object, or into
    // the middle of one. `Heap.header` can't tell a block start from bytes
    // inside a block, so in a guest string the guest controls, it can read
    // as a forged header. Accesses still stay inside the heap buffer, but
    // what such a ref reads and writes is up to the guest. Pin, or drop
    // refs at the next run.

    /// Keeps the heap value `value` alive until `unpin`, across runs and
    /// collections (not resets). Returns its pin's handle. Works in any state,
    /// so a host function can pin a closure the guest hands it.
    pub fn pin(vm: *Vm, value: Value) PinError!u32 {
        if (isScalar(value)) return PinError.TypeMismatch;
        try vm.checkHostValue(value);
        for (vm.pins, 0..) |*p, i| {
            if (p.* == .nil) {
                p.* = value;
                return @intCast(i);
            }
        }
        return PinError.PinsFull;
    }

    /// Frees a pin. Its value lives on only if something else reaches it.
    pub fn unpin(vm: *Vm, handle: u32) PinError!void {
        if (handle >= vm.pins.len or vm.pins[handle] == .nil) return PinError.InvalidPin;
        vm.pins[handle] = Value.nilValue();
    }

    /// Collects garbage on a READY or FINISHED VM. Pins and a finished
    /// run's results survive, every other ref the host holds is dead.
    /// Costs no fuel. A failure means a corrupt heap: the VM traps, as it
    /// would in a run, since a half-marked heap would free live objects.
    pub fn collect(vm: *Vm) RunError!void {
        if (vm.state != .ready and vm.state != .finished) return RunError.NotReady;
        vm.collectNow(@import("std").math.maxInt(u64)) catch |err| {
            vm.state = .trapped;
            vm.trap_ip = 0;
            return err;
        };
    }

    /// A new empty array with room for `capacity` elements.
    pub fn arrayNew(vm: *Vm, capacity: u32) array.ArrayError!Ref {
        return array.new(&vm.heap, capacity);
    }

    pub fn arrayLen(vm: *const Vm, ref: Ref) array.ArrayError!u32 {
        return array.len(&vm.heap, ref);
    }

    pub fn arrayGet(vm: *const Vm, ref: Ref, index: i64) array.ArrayError!Value {
        return array.get(&vm.heap, ref, index);
    }

    pub fn arraySet(vm: *Vm, ref: Ref, index: i64, value: Value) array.ArrayError!void {
        try vm.checkHostValue(value);
        return array.set(&vm.heap, ref, index, value);
    }

    pub fn arrayPush(vm: *Vm, ref: Ref, value: Value) array.ArrayError!void {
        try vm.checkHostValue(value);
        return array.push(&vm.heap, ref, value);
    }

    pub fn arrayPop(vm: *Vm, ref: Ref) array.ArrayError!Value {
        return array.pop(&vm.heap, ref);
    }

    /// A new empty map. Like the array API, never collects.
    pub fn mapNew(vm: *Vm) heap_mod.HeapError!Ref {
        return map.new(&vm.heap);
    }

    pub fn mapLen(vm: *const Vm, ref: Ref) heap_mod.HeapError!u32 {
        return map.len(&vm.heap, ref);
    }

    /// The value for `key`, or null. Costs the guest no fuel.
    pub fn mapGet(vm: *const Vm, ref: Ref, key: Value) map.MapError!?Value {
        try vm.checkHostValue(key);
        var unlimited: u64 = @import("std").math.maxInt(u64);
        return map.get(&vm.heap, ref, key, .{ .fuel = &unlimited });
    }

    /// Sets `key` to `value`, growing the map if needed. Never collects, so
    /// growing can fail with HeapExhausted even when the heap holds garbage.
    pub fn mapSet(vm: *Vm, ref: Ref, key: Value, value: Value) map.MapError!void {
        try vm.checkHostValue(key);
        try vm.checkHostValue(value);
        var unlimited: u64 = @import("std").math.maxInt(u64);
        const m: map.Meter = .{ .fuel = &unlimited };
        if (try map.isFull(&vm.heap, ref)) {
            const g = try map.growth(&vm.heap, ref);
            const blocks = try vm.allocMapStorage(g);
            try map.rebuild(&vm.heap, ref, g, blocks[0], blocks[1], m);
        }
        try map.set(&vm.heap, ref, key, value, m);
    }

    /// The next entry from `cursor.*` on, in insertion order (start at 0).
    pub fn mapNext(vm: *const Vm, ref: Ref, cursor: *u32) heap_mod.HeapError!?map.Entry {
        return map.next(&vm.heap, ref, cursor);
    }

    /// A new string holding `text`, which must be valid UTF-8. Like the
    /// array API, never collects: HeapExhausted can mean garbage.
    pub fn stringNew(vm: *Vm, text: []const u8) string.StringError!Ref {
        const cp_len = try string.validate(text);
        const ref = try string.alloc(&vm.heap, @intCast(text.len), cp_len);
        @memcpy(try string.bytesMut(&vm.heap, ref), text);
        return ref;
    }

    /// The string's UTF-8 bytes, inside the heap. Valid until the string
    /// could be collected: the next run, resume or reset.
    pub fn stringBytes(vm: *const Vm, ref: Ref) string.StringError![]const u8 {
        return string.bytes(&vm.heap, ref);
    }

    /// Takes `amount` fuel for work a host function does on the guest's
    /// behalf, so expensive calls count against the guest's budget like
    /// instructions do. If there isn't that much, the fuel drops to 0 and
    /// the run traps with OutOfFuel before its next instruction (after the
    /// resume, if the call suspends). The host can stop its work early then.
    pub fn chargeFuel(vm: *Vm, amount: u64) error{OutOfFuel}!void {
        if (amount > vm.fuel) {
            vm.fuel = 0;
            return error.OutOfFuel;
        }
        vm.fuel -= amount;
    }

    /// Every import has a binding at its index with the same signature: the
    /// builtin of its name for a `std.` import, a host function otherwise.
    /// Remembers what it accepted, so runs with the same slices skip it.
    fn checkImports(vm: *Vm) RunError!void {
        const imports = vm.program.imports;
        if (sameSlice(Import, vm.checked_imports, imports) and sameSlice(Binding, vm.checked_bindings, vm.bindings)) return;
        if (imports.len > vm.bindings.len) return RunError.ImportMismatch;
        for (imports, vm.bindings[0..imports.len]) |import, binding| {
            if (import.arity != binding.arity() or import.return_count != binding.returnCount())
                return RunError.ImportMismatch;
            switch (binding) {
                .host => if (isBuiltinName(import.name)) return RunError.ImportMismatch,
                .builtin => |b| if (b != builtins.lookup(import.name)) return RunError.ImportMismatch,
            }
        }
        vm.checked_imports = imports;
        vm.checked_bindings = vm.bindings;
    }

    fn sameSlice(comptime T: type, checked: ?[]const T, current: []const T) bool {
        const c = checked orelse return false;
        return c.ptr == current.ptr and c.len == current.len;
    }

    /// Where the run trapped: the ip of the faulting instruction, null
    /// unless trapped. With no verifier, this is how compiler authors find
    /// a malformed instruction.
    pub fn trapIp(vm: *const Vm) ?u32 {
        if (vm.state != .trapped) return null;
        return vm.trap_ip;
    }

    fn fetch(vm: *Vm) VmTrapError!Instruction {
        // ip < code.len <= maxInt(u32) (loadProgram), so ip += 1 can't overflow.
        if (vm.ip >= vm.program.code.len) return VmTrapError.IllegalIp;
        const instr = vm.program.code[vm.ip];
        vm.ip += 1;
        return instr;
    }

    fn handleNop(_: *Vm) void {}
    fn handleHalt(vm: *Vm) void {
        vm.finishRun(&.{});
    }
    /// Operand stack view limited to the current frame's operand area.
    /// `ops.sp` is relative to `frame.operand_base`.
    /// Writes back with `vm.sp = frame.operand_base + ops.sp`.
    fn frameOperands(vm: *Vm, frame: *const Frame) VmTrapError!OperandStack {
        if (frame.operand_base > frame.operand_end) return VmTrapError.IllegalFrameState;
        if (frame.operand_end > vm.stack.len) return VmTrapError.IllegalFrameState;
        if (vm.sp < frame.operand_base or vm.sp > frame.operand_end)
            return VmTrapError.IllegalFrameState;

        return .{
            .sp = vm.sp - frame.operand_base,
            .storage = vm.stack[frame.operand_base..frame.operand_end],
        };
    }

    /// The frame instructions execute in. There is no frameless execution.
    fn activeFrame(vm: *Vm) VmTrapError!*const Frame {
        if (vm.fp == 0 or vm.fp > vm.frames.len) return VmTrapError.IllegalFrameState;
        return &vm.frames[vm.fp - 1];
    }

    fn handleBinary(vm: *Vm, comptime op: BinaryOp) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        try executeBinary(&ops, op);
        vm.sp = frame.operand_base + ops.sp;
    }

    fn handleCompare(vm: *Vm, comptime op: CompareOp) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        if (ops.sp >= 2 and ops.storage[ops.sp - 1] == .string and ops.storage[ops.sp - 2] == .string) {
            try vm.compareStrings(&ops, op);
        } else {
            try executeCompare(&ops, op);
        }
        vm.sp = frame.operand_base + ops.sp;
    }

    /// Strings compare by content: equal bytes, or ordered byte by byte,
    /// which for UTF-8 is code point order (like Python). Costs a fuel per
    /// byte compared.
    fn compareStrings(vm: *Vm, ops: *OperandStack, comptime op: CompareOp) VmTrapError!void {
        const std = @import("std");
        const rhs = try string.bytes(&vm.heap, try popString(ops));
        const lhs = try string.bytes(&vm.heap, try popString(ops));
        const result = switch (op) {
            // Different lengths can't be equal: no need to look at the bytes.
            .eq, .ne => blk: {
                const same = lhs.len == rhs.len and same: {
                    try vm.chargeWork(lhs.len);
                    break :same std.mem.eql(u8, lhs, rhs);
                };
                break :blk if (op == .eq) same else !same;
            },
            .lt, .le, .gt, .ge => blk: {
                try vm.chargeWork(@min(lhs.len, rhs.len));
                const order = std.mem.order(u8, lhs, rhs);
                break :blk switch (op) {
                    .lt => order == .lt,
                    .le => order != .gt,
                    .gt => order == .gt,
                    .ge => order != .lt,
                    else => unreachable,
                };
            },
        };
        try ops.push(.{ .boolean = result });
    }

    fn handleGotoBounds(endi: u32, ip: u32, offset: i24) VmTrapError!u32 {
        if (ip > endi) return VmTrapError.IllegalJump;

        if (offset >= 0) {
            const forward: u32 = @intCast(offset);
            if (forward > endi - ip) return VmTrapError.IllegalJump;

            return ip + forward;
        }

        const backward: u32 = @intCast(-@as(i25, offset));
        if (backward > ip) return VmTrapError.IllegalJump;

        return ip - backward;
    }
    fn handleGoto(vm: *Vm, offset: i24) VmTrapError!void {
        // code.len <= maxInt(u32) (loadProgram).
        const code_len: u32 = @intCast(vm.program.code.len);

        vm.ip = try Vm.handleGotoBounds(code_len, vm.ip, offset);
    }

    /// Pushes constant `index` from the program's constant pool.
    fn handlePushConst(vm: *Vm, index: u24) VmTrapError!void {
        if (index >= vm.program.constants.len) return VmTrapError.IllegalConstant;
        const value = vm.program.constants[index];
        if (!isScalar(value)) return VmTrapError.IllegalConstant;

        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        try ops.push(value);
        vm.sp = frame.operand_base + ops.sp;
    }

    /// Absolute stack index of local `index` in `frame`. Call after
    /// `frameOperands(frame)`, which guarantees operand_base <= stack.len.
    fn localSlot(frame: *const Frame, index: u24) VmTrapError!usize {
        if (frame.base > frame.operand_base) return VmTrapError.IllegalFrameState;
        const locals_count = frame.operand_base - frame.base;
        if (index >= locals_count) return VmTrapError.IllegalLocal;
        return frame.base + index; // < operand_base
    }

    /// Pushes local `index` onto the operand stack.
    fn handleLoadLocal(vm: *Vm, index: u24) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const slot = try localSlot(frame, index);
        try ops.push(vm.stack[slot]);
        vm.sp = frame.operand_base + ops.sp;
    }

    /// Pops the top operand into local `index`.
    fn handleStoreLocal(vm: *Vm, index: u24) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const slot = try localSlot(frame, index);
        vm.stack[slot] = try ops.pop();
        vm.sp = frame.operand_base + ops.sp;
    }

    /// Calls function `index` from the program's function table. Its
    /// arguments are the top `arity` values of the caller's operand stack;
    /// they become the callee's first locals.
    fn handleCall(vm: *Vm, index: u24) VmTrapError!void {
        if (index >= vm.program.functions.len) return VmTrapError.IllegalFunction;
        const callee = vm.program.functions[index];

        try vm.pushFrame(
            callee.locals_count,
            callee.max_operands,
            callee.arity,
            callee.return_count,
            vm.ip, // already points past the call
        );
        // entry_ip is not checked here: fetch traps IllegalIp on a bad one.
        vm.ip = callee.entry_ip;
    }

    /// `[a]` -> `[a, a]`.
    fn handleDup(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        try ops.push(try ops.peek());
        vm.sp = frame.operand_base + ops.sp;
    }

    /// `[a]` -> nothing.
    fn handleDrop(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        _ = try ops.pop();
        vm.sp = frame.operand_base + ops.sp;
    }

    /// Frees every heap block the guest can no longer reach. Stop-the-world:
    /// runs inside an instruction, and only at the start of an allocating
    /// handler or after its allocation failed (never inside array.zig, where
    /// refs live in Zig locals).
    ///
    /// Roots are `stack[0..sp]`: every frame's locals and operands. Handlers
    /// pop from a local OperandStack view and write `vm.sp` back only at the
    /// end, so the operands a handler popped are still roots while it runs.
    ///
    /// Marking does at most `budget` work (plus one unit). Past it, the
    /// collection turns every block white again and traps with OutOfFuel,
    /// freeing nothing. Sweeping, or that unmarking, is one walk, O(blocks).
    fn collectNow(vm: *Vm, budget: u64) VmTrapError!void {
        var wl = gc.Worklist.init(vm.gc_worklist);
        wl.budget = budget;
        defer vm.heap.work +%= wl.work;
        gc.markAll(&vm.heap, &.{ vm.stack[0..vm.sp], vm.pins }, &wl) catch |err| switch (err) {
            error.OutOfFuel => {
                gc.unmark(&vm.heap) catch return VmTrapError.IllegalRef;
                return VmTrapError.OutOfFuel;
            },
            error.IllegalRef => return VmTrapError.IllegalRef,
        };
        gc.sweep(&vm.heap) catch return VmTrapError.IllegalRef;
        vm.gc_runs += 1;
    }

    /// A collection the guest causes: marking can't cost more than the fuel
    /// left after the heap work this instruction already did. Without the
    /// limit, one mark can cost O(blocks^2) (see gc.zig), far beyond
    /// the fuel that's charged for it after the instruction.
    fn collectForGuest(vm: *Vm) VmTrapError!void {
        const unpaid = vm.heap.work -% vm.heap_work_charged;
        try vm.collectNow(vm.fuel -| unpaid);
    }

    /// In stress mode, collects before an allocating instruction does its work.
    fn stressCollect(vm: *Vm) VmTrapError!void {
        if (vm.gc_stress) try vm.collectForGuest();
    }

    /// For a failed allocation: rethrows anything but HeapExhausted. For
    /// that, collects, so the caller can retry once. If the retry fails too,
    /// the heap is full of live data and HeapExhausted reaches the guest.
    fn collectAfter(vm: *Vm, err: array.ArrayError) VmTrapError!void {
        if (err != error.HeapExhausted) return err;
        try vm.collectForGuest();
    }

    /// Calls import `index`: a builtin or a host function. Its arguments are
    /// the top `arity` operands. They stay there while the function runs
    /// (and while the VM is suspended), so array arguments stay GC roots.
    /// When the call completes they're replaced by the results.
    fn handleCallImport(vm: *Vm, index: u24) VmTrapError!void {
        // run() checked the binding against the import.
        if (index >= vm.program.imports.len or index >= vm.bindings.len)
            return VmTrapError.IllegalImport;
        const binding = vm.bindings[index];
        const arity = binding.arity();
        const return_count = binding.returnCount();
        if (return_count > max_host_results) return VmTrapError.IllegalImport;

        const frame = try vm.activeFrame();
        const ops = try vm.frameOperands(frame);
        if (ops.sp < arity) return VmTrapError.StackUnderflow;
        // Checked before calling out: the results must fit where the
        // arguments are, or the function would act on a call that then traps.
        if (return_count > ops.storage.len - (ops.sp - arity))
            return VmTrapError.StackOverflow;

        const args = ops.storage[ops.sp - arity .. ops.sp];
        var values: [max_host_results]Value = @splat(Value.nilValue());
        const call_results = values[0..return_count];
        switch (binding) {
            .builtin => |b| {
                try b.func(vm, args, call_results);
                try vm.finishHostCall(arity, call_results);
            },
            .host => |host| {
                const outcome = host.func(host.ctx, vm, args, call_results) catch
                    return VmTrapError.HostError;
                switch (outcome) {
                    .returned => try vm.finishHostCall(arity, call_results),
                    .suspended => {
                        vm.pending = .{ .ip = vm.ip - 1, .arity = arity, .return_count = return_count };
                        vm.state = .suspended; // execute() stops after this instruction
                    },
                }
            },
        }
    }

    /// Completes a host call: its `arity` arguments on top of the operand
    /// stack are replaced by `values`.
    fn finishHostCall(vm: *Vm, arity: u8, values: []const Value) VmTrapError!void {
        for (values) |value| {
            try vm.checkHostValue(value);
        }
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        if (ops.sp < arity) return VmTrapError.StackUnderflow;
        ops.sp -= arity;
        for (values) |value| {
            try ops.push(value);
        }
        vm.sp = frame.operand_base + ops.sp;
    }

    /// A Value from the host is safe to hand to the guest: an array ref must
    /// name a real array object. (The host is trusted, but a made-up ref
    /// would break every heap invariant, and the check is cheap.)
    fn checkHostValue(vm: *const Vm, value: Value) error{IllegalRef}!void {
        switch (value) {
            .array => |ref| _ = array.len(&vm.heap, ref) catch return error.IllegalRef,
            .string => |ref| _ = string.len(&vm.heap, ref) catch return error.IllegalRef,
            .map => |ref| _ = map.len(&vm.heap, ref) catch return error.IllegalRef,
            .closure => |ref| _ = closure.functionOf(&vm.heap, ref) catch return error.IllegalRef,
            .cell => |ref| _ = closure.cellGet(&vm.heap, ref) catch return error.IllegalRef,
            .nil, .integer, .float, .boolean => {},
        }
    }

    /// A new empty array with room for `capacity` elements, for
    /// instructions and builtins. A GC safepoint: it may collect, so every
    /// ref the caller still needs must be on the stack (below `vm.sp`).
    pub fn allocArray(vm: *Vm, capacity: u32) VmTrapError!Ref {
        try vm.stressCollect();
        return array.new(&vm.heap, capacity) catch |err| retry: {
            try vm.collectAfter(err);
            break :retry try array.new(&vm.heap, capacity);
        };
    }

    /// Pushes a new empty array with room for `capacity` elements.
    fn handleArrayNew(vm: *Vm, capacity: u24) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const ref = try vm.allocArray(capacity);
        try ops.push(.{ .array = ref });
        vm.sp = frame.operand_base + ops.sp;
    }

    /// Pops an array and pushes its length.
    fn handleLen(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const n = switch (try ops.pop()) {
            .array => |ref| try array.len(&vm.heap, ref),
            .string => |ref| try string.len(&vm.heap, ref),
            .map => |ref| try map.len(&vm.heap, ref),
            else => return VmTrapError.TypeMismatch,
        };
        try ops.push(.{ .integer = n });
        vm.sp = frame.operand_base + ops.sp;
    }

    // --- strings ---

    /// A new string with room for `byte_len` bytes holding `cp_len` code
    /// points, for the caller to fill. A GC safepoint like `allocArray`.
    pub fn allocString(vm: *Vm, byte_len: u32, cp_len: u32) VmTrapError!Ref {
        try vm.stressCollect();
        return string.alloc(&vm.heap, byte_len, cp_len) catch |err| retry: {
            try vm.collectAfter(err);
            break :retry try string.alloc(&vm.heap, byte_len, cp_len);
        };
    }

    /// Takes fuel for `n` units of work (bytes copied or compared) that one
    /// instruction or builtin does, on top of its own 1.
    pub fn chargeWork(vm: *Vm, n: u64) VmTrapError!void {
        vm.chargeFuel(n) catch return VmTrapError.OutOfFuel;
    }

    /// Pushes a copy of program string `index`. Costs a fuel per byte.
    fn handlePushString(vm: *Vm, index: u24) VmTrapError!void {
        if (index >= vm.program.strings.len) return VmTrapError.IllegalConstant;
        const text = vm.program.strings[index];
        // loadProgram checked it's valid UTF-8 and short enough.
        const byte_len = @import("std").math.cast(u32, text.len) orelse return VmTrapError.IllegalConstant;

        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        try vm.chargeWork(byte_len);
        const ref = try vm.allocString(byte_len, string.countCodepoints(text));
        @memcpy(try string.bytesMut(&vm.heap, ref), text);
        try ops.push(.{ .string = ref });
        vm.sp = frame.operand_base + ops.sp;
    }

    /// `[a, b]` -> a new string, a followed by b. Costs a fuel per byte.
    fn handleConcat(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const b = try popString(&ops);
        const a = try popString(&ops);
        // Popped, but still below vm.sp: the GC sees them while we allocate.
        const a_len = try string.len(&vm.heap, a);
        const b_len = try string.len(&vm.heap, b);
        const a_bytes = (try string.bytes(&vm.heap, a)).len;
        const b_bytes = (try string.bytes(&vm.heap, b)).len;
        const total = @import("std").math.cast(u32, a_bytes + b_bytes) orelse return VmTrapError.HeapExhausted;
        try vm.chargeWork(total);

        const ref = try vm.allocString(total, a_len + b_len);
        const out = try string.bytesMut(&vm.heap, ref);
        // Read again after the allocation, which may have collected, and
        // checked: a missed root would show up here as IllegalRef.
        @memmove(out[0..a_bytes], try string.bytesAfterAlloc(&vm.heap, a, a_bytes, ref));
        @memmove(out[a_bytes..], try string.bytesAfterAlloc(&vm.heap, b, b_bytes, ref));
        try ops.push(.{ .string = ref });
        vm.sp = frame.operand_base + ops.sp;
    }

    // --- closures and cells ---

    /// Pops the function's capture_count values and pushes a closure of
    /// them. Costs a fuel per value captured.
    fn handleMakeClosure(vm: *Vm, index: u24) VmTrapError!void {
        if (index >= vm.program.functions.len) return VmTrapError.IllegalFunction;
        const n = vm.program.functions[index].capture_count;
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        if (ops.sp < n) return VmTrapError.StackUnderflow;
        try vm.chargeWork(n);
        // The captures stay below vm.sp, and rooted, until the closure has
        // its copies of them.
        const captures = ops.storage[ops.sp - n .. ops.sp];
        try vm.stressCollect();
        const ref = closure.new(&vm.heap, index, captures) catch |err| retry: {
            try vm.collectAfter(err);
            break :retry try closure.new(&vm.heap, index, captures);
        };
        ops.sp -= n;
        try ops.push(.{ .closure = ref });
        vm.sp = frame.operand_base + ops.sp;
    }

    /// `[closure, a1..an]`: calls the closure's function with the closure
    /// as local 0, where it stays (a GC root) while the function runs.
    fn handleCallClosure(vm: *Vm, argc: u24) VmTrapError!void {
        const frame = try vm.activeFrame();
        const ops = try vm.frameOperands(frame);
        if (ops.sp < @as(usize, argc) + 1) return VmTrapError.StackUnderflow;
        const ref = switch (ops.storage[ops.sp - argc - 1]) {
            .closure => |r| r,
            else => return VmTrapError.TypeMismatch,
        };
        const index = try closure.functionOf(&vm.heap, ref);
        if (index >= vm.program.functions.len) return VmTrapError.IllegalFunction;
        const callee = vm.program.functions[index];
        if (@as(usize, callee.arity) != @as(usize, argc) + 1) return VmTrapError.ArityMismatch;

        try vm.pushFrame(
            callee.locals_count,
            callee.max_operands,
            callee.arity,
            callee.return_count,
            vm.ip, // already points past the call
        );
        vm.ip = callee.entry_ip;
    }

    /// Pushes capture `index` of the closure in local 0.
    fn handleLoadCapture(vm: *Vm, index: u24) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        // A frame without locals has no local 0 (and no closure).
        if (frame.base >= frame.operand_base) return VmTrapError.IllegalCapture;
        const ref = switch (vm.stack[frame.base]) {
            .closure => |r| r,
            else => return VmTrapError.TypeMismatch,
        };
        const value = try closure.capture(&vm.heap, ref, index) orelse return VmTrapError.IllegalCapture;
        try ops.push(value);
        vm.sp = frame.operand_base + ops.sp;
    }

    fn handleCellNew(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const value = try ops.pop();
        // Popped, but still below vm.sp: rooted while the cell is allocated.
        try vm.stressCollect();
        const ref = closure.newCell(&vm.heap, value) catch |err| retry: {
            try vm.collectAfter(err);
            break :retry try closure.newCell(&vm.heap, value);
        };
        try ops.push(.{ .cell = ref });
        vm.sp = frame.operand_base + ops.sp;
    }

    fn handleCellGet(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const ref = try popCell(&ops);
        try ops.push(try closure.cellGet(&vm.heap, ref));
        vm.sp = frame.operand_base + ops.sp;
    }

    fn handleCellSet(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const value = try ops.pop();
        const ref = try popCell(&ops);
        try closure.cellSet(&vm.heap, ref, value);
        vm.sp = frame.operand_base + ops.sp;
    }

    fn popCell(ops: *OperandStack) VmTrapError!Ref {
        return switch (try ops.pop()) {
            .cell => |ref| ref,
            else => VmTrapError.TypeMismatch,
        };
    }

    // --- maps ---

    /// What map operations charge: the guest's fuel.
    fn meter(vm: *Vm) map.Meter {
        return .{ .fuel = &vm.fuel };
    }

    /// Makes room in a full map: new storage with room for twice its live
    /// entries. A GC safepoint. Both blocks are allocated with no collection
    /// in between (neither is reachable until `rebuild` links them in), and
    /// if the second doesn't fit, the first is garbage for the collection
    /// before the retry.
    fn growMap(vm: *Vm, ref: Ref, m: map.Meter) VmTrapError!void {
        const g = try map.growth(&vm.heap, ref);
        try vm.stressCollect();
        const blocks = vm.allocMapStorage(g) catch |err| retry: {
            try vm.collectAfter(err);
            break :retry try vm.allocMapStorage(g);
        };
        try map.rebuild(&vm.heap, ref, g, blocks[0], blocks[1], m);
    }

    fn allocMapStorage(vm: *Vm, g: map.Growth) heap_mod.HeapError![2]Ref {
        const slots = try vm.heap.alloc(.values, g.slotsBytes());
        const table = try vm.heap.alloc(.table, g.tableBytes());
        return .{ slots, table };
    }

    fn handleMapNew(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        try vm.stressCollect();
        const ref = map.new(&vm.heap) catch |err| retry: {
            try vm.collectAfter(err);
            break :retry try map.new(&vm.heap);
        };
        try ops.push(.{ .map = ref });
        vm.sp = frame.operand_base + ops.sp;
    }

    fn handleMapGet(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const key = try ops.pop();
        const ref = try popMap(&ops);
        const value = try map.get(&vm.heap, ref, key, vm.meter()) orelse Value.nilValue();
        try ops.push(value);
        vm.sp = frame.operand_base + ops.sp;
    }

    fn handleMapSet(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const value = try ops.pop();
        const key = try ops.pop();
        const ref = try popMap(&ops);
        // Popped, but still below vm.sp: the GC sees all three if growing collects.
        if (try map.isFull(&vm.heap, ref)) try vm.growMap(ref, vm.meter());
        try map.set(&vm.heap, ref, key, value, vm.meter());
        vm.sp = frame.operand_base + ops.sp;
    }

    fn handleMapHas(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const key = try ops.pop();
        const ref = try popMap(&ops);
        const found = try map.get(&vm.heap, ref, key, vm.meter()) != null;
        try ops.push(.{ .boolean = found });
        vm.sp = frame.operand_base + ops.sp;
    }

    fn handleMapDelete(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const key = try ops.pop();
        const ref = try popMap(&ops);
        try ops.push(.{ .boolean = try map.delete(&vm.heap, ref, key, vm.meter()) });
        vm.sp = frame.operand_base + ops.sp;
    }

    fn popMap(ops: *OperandStack) VmTrapError!Ref {
        return switch (try ops.pop()) {
            .map => |ref| ref,
            else => VmTrapError.TypeMismatch,
        };
    }

    fn popString(ops: *OperandStack) VmTrapError!Ref {
        return switch (try ops.pop()) {
            .string => |ref| ref,
            else => VmTrapError.TypeMismatch,
        };
    }

    /// `[arr, idx]` -> `arr[idx]`.
    fn handleArrayGet(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const index = try popInteger(&ops);
        const ref = try popArray(&ops);
        try ops.push(try array.get(&vm.heap, ref, index));
        vm.sp = frame.operand_base + ops.sp;
    }

    /// `[arr, idx, val]` -> nothing; `arr[idx] = val`.
    fn handleArraySet(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const value = try ops.pop();
        const index = try popInteger(&ops);
        const ref = try popArray(&ops);
        try array.set(&vm.heap, ref, index, value);
        vm.sp = frame.operand_base + ops.sp;
    }

    /// `[arr, val]` -> nothing; appends `val`, growing the array if needed.
    fn handleArrayPush(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const value = try ops.pop();
        const ref = try popArray(&ops);
        try vm.stressCollect();
        array.push(&vm.heap, ref, value) catch |err| {
            try vm.collectAfter(err);
            try array.push(&vm.heap, ref, value);
        };
        vm.sp = frame.operand_base + ops.sp;
    }

    /// `[arr]` -> the removed last element.
    fn handleArrayPop(vm: *Vm) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const ref = try popArray(&ops);
        try ops.push(try array.pop(&vm.heap, ref));
        vm.sp = frame.operand_base + ops.sp;
    }

    /// Pops the top operand, which must be an array.
    fn popArray(ops: *OperandStack) VmTrapError!Ref {
        return switch (try ops.pop()) {
            .array => |ref| ref,
            else => VmTrapError.TypeMismatch,
        };
    }

    /// Pops the top operand, which must be an integer (floats aren't
    /// truncated to indexes).
    fn popInteger(ops: *OperandStack) VmTrapError!i64 {
        return switch (try ops.pop()) {
            .integer => |i| i,
            else => VmTrapError.TypeMismatch,
        };
    }

    /// Pops the condition. Jumps only on `false`, falls through on `true`.
    /// Any non-boolean condition traps.
    fn handleIfFalseGoto(vm: *Vm, offset: i24) VmTrapError!void {
        const frame = try vm.activeFrame();
        var ops = try vm.frameOperands(frame);
        const cond = try ops.pop();
        vm.sp = frame.operand_base + ops.sp;

        switch (cond) {
            .boolean => |b| if (!b) try vm.handleGoto(offset),
            else => return VmTrapError.TypeMismatch,
        }
    }

    /// Executes instructions until the run finishes or traps. Traps are
    /// terminal: the first error marks the VM as trapped.
    fn execute(vm: *Vm) VmTrapError!void {
        while (vm.state == .running) {
            const ip = vm.ip;
            if (vm.fuel == 0) {
                vm.state = .trapped;
                vm.trap_ip = ip;
                return VmTrapError.OutOfFuel;
            }
            vm.fuel -= 1;
            vm.step() catch |err| {
                // The work an instruction did before trapping is the guest's too.
                vm.chargeHeapWork();
                vm.state = .trapped;
                vm.trap_ip = ip;
                return err;
            };
            vm.chargeHeapWork();
        }
    }

    /// Charges the heap work (`Heap.work`) done since the last charge. It's
    /// charged after the instruction that did it, like `chargeFuel`: if
    /// there wasn't enough fuel, it drops to 0 and the next instruction
    /// traps. So fuel bounds a run's work, give or take one instruction's
    /// allocation and sweep, which the heap's size bounds. (Marking can't
    /// overshoot: `collectForGuest` limits it to the fuel left.) Work the
    /// host API does during a host call is the guest's too. A trapping
    /// instruction's work is charged too, so `fuel` counts it.
    fn chargeHeapWork(vm: *Vm) void {
        const work = vm.heap.work -% vm.heap_work_charged;
        if (work == 0) return;
        vm.heap_work_charged = vm.heap.work;
        vm.fuel -|= work;
    }

    fn step(vm: *Vm) VmTrapError!void {
        // Fetch & Decode
        const instr = try vm.fetch();
        const opcode: Opcode = instr.sig.op;

        // Execute
        switch (opcode) {
            .halt => return vm.handleHalt(),
            .nop => return vm.handleNop(),
            .add => return try vm.handleBinary(.add),
            .sub => return try vm.handleBinary(.sub),
            .mul => return try vm.handleBinary(.mul),
            .div => return try vm.handleBinary(.div),
            .mod => return try vm.handleBinary(.mod),
            .band => return try vm.handleBinary(.bin_and),
            .bor => return try vm.handleBinary(.bin_or),
            .bxor => return try vm.handleBinary(.bin_xor),
            .eq => return try vm.handleCompare(.eq),
            .ne => return try vm.handleCompare(.ne),
            .lt => return try vm.handleCompare(.lt),
            .le => return try vm.handleCompare(.le),
            .gt => return try vm.handleCompare(.gt),
            .ge => return try vm.handleCompare(.ge),
            .goto => return try vm.handleGoto(instr.sig.imm),
            .if_false_goto => return try vm.handleIfFalseGoto(instr.sig.imm),
            .call => return try vm.handleCall(instr.unsig.imm),
            .ret => return try vm.popFrame(),
            .push_const => return try vm.handlePushConst(instr.unsig.imm),
            .load_local => return try vm.handleLoadLocal(instr.unsig.imm),
            .store_local => return try vm.handleStoreLocal(instr.unsig.imm),
            .array_new => return try vm.handleArrayNew(instr.unsig.imm),
            .len => return try vm.handleLen(),
            .concat => return try vm.handleConcat(),
            .push_string => return try vm.handlePushString(instr.unsig.imm),
            .map_new => return try vm.handleMapNew(),
            .map_get => return try vm.handleMapGet(),
            .map_set => return try vm.handleMapSet(),
            .map_has => return try vm.handleMapHas(),
            .map_delete => return try vm.handleMapDelete(),
            .make_closure => return try vm.handleMakeClosure(instr.unsig.imm),
            .call_closure => return try vm.handleCallClosure(instr.unsig.imm),
            .load_capture => return try vm.handleLoadCapture(instr.unsig.imm),
            .cell_new => return try vm.handleCellNew(),
            .cell_get => return try vm.handleCellGet(),
            .cell_set => return try vm.handleCellSet(),
            .array_get => return try vm.handleArrayGet(),
            .array_set => return try vm.handleArraySet(),
            .array_push => return try vm.handleArrayPush(),
            .array_pop => return try vm.handleArrayPop(),
            .dup => return try vm.handleDup(),
            .drop => return try vm.handleDrop(),
            .call_import => return try vm.handleCallImport(instr.unsig.imm),
            _ => return VmTrapError.IllegalInstruction,
        }
    }
};

test "handleGotoBounds" {
    const t = @import("std").testing;
    const TestCase = struct { expecterr: bool, expected: u32, endi: u32, ip: u32, offset: i24 };
    const cases = [_]TestCase{
        .{
            .expecterr = false,
            .expected = 7,
            .endi = 7,
            .ip = 3,
            .offset = 4,
        },
        .{
            .expecterr = true,
            .expected = 0,
            .endi = 0xFFFFFFFF,
            .ip = 0xFFFFFFFE,
            .offset = 2,
        },
        .{
            .expecterr = true,
            .expected = 0,
            .endi = 1,
            .ip = 0,
            .offset = -1,
        },
        .{
            .expecterr = true,
            .expected = 0,
            .endi = 10,
            .ip = 11,
            .offset = 1,
        },
        .{
            .expecterr = false,
            .expected = 0x80000000,
            .endi = 0xFFFFFFFF,
            .ip = 0x80000000,
            .offset = 0,
        },
    };

    for (cases) |case| {
        const actual = Vm.handleGotoBounds(case.endi, case.ip, case.offset);

        if (case.expecterr) {
            try t.expectError(VmTrapError.IllegalJump, actual);
        } else {
            try t.expectEqual(
                case.expected,
                actual catch unreachable,
            );
        }
    }
}
test "vm opcodes" {
    const t = @import("std").testing;
    const TestCase = struct {
        op: Opcode,
        expected: i64,
    };

    const cases = [_]TestCase{
        .{ .op = .add, .expected = 30 },
        .{ .op = .sub, .expected = -10 },
    };

    for (cases) |case| {
        var stack: [256]Value = undefined;
        var frames: [32]Frame = undefined;

        const vm: *Vm = try createTestVm(&stack, &frames);
        defer destroyTestVm(vm);

        stack[0] = .{ .integer = 10 };
        stack[1] = .{ .integer = 20 };
        vm.sp = 2;

        const add: Instruction = .{ .simple = .{ .op = case.op } };

        vm.program = .{ .code = &.{add} };
        try vm.step();

        try t.expectEqual(case.expected, stack[0].integer);
        try t.expectEqual(1, vm.sp);
    }
}

test "vm goto" {
    const t = @import("std").testing;
    var stack: [32]Value = undefined;
    var frames: [8]Frame = undefined;

    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    const i: Instruction = .{ .simple = .{ .op = Opcode.add } };

    const inst: Instruction = .{ .sig = .{ .op = Opcode.goto, .imm = 0 } }; // the jump calculation needs to be revisted.

    // Jumping:
    //
    //
    //                v.ip(during fetch)
    // | add | push | goto | noop | noop | add
    //                        ^ v.ip (during jump)
    //  so jumping 0 does nothing and execution continues normally

    vm.ip = 4;
    vm.program = .{ .code = &.{ i, i, i, i, inst, i, i, i, i } };
    try vm.step(); // execute goto.
    try t.expectEqual(5, vm.ip); // we jump 0 forward

}

test "operand stack is bounded to the current frame" {
    const t = @import("std").testing;

    var stack: [8]Value = undefined;
    var frames: [4]Frame = undefined;
    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    stack[0] = .{ .integer = 1 };
    stack[1] = .{ .integer = 2 };
    vm.sp = 2;

    // Callee: no args, no locals, room for one operand.
    try vm.pushFrame(0, 1, 0, 0, 0);

    // The callee's operand area is empty.
    // It must not see the caller's values.
    try t.expectError(VmTrapError.StackUnderflow, vm.handleBinary(.add));

    // Fill the single slot so the second value can't fit.
    stack[2] = .{ .integer = 3 };
    vm.sp = 3;
    var ops = try vm.frameOperands(try vm.activeFrame());
    try t.expectError(error.StackOverflow, ops.push(.{ .integer = 4 }));

    // sp outside the frame's operand area is a broken invariant.
    vm.sp = 1;
    try t.expectError(VmTrapError.IllegalFrameState, vm.handleBinary(.add));
}

test "pushFrame clears non-argument locals" {
    const t = @import("std").testing;

    var stack: [8]Value = undefined;
    var frames: [4]Frame = undefined;
    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    // Leftovers from an earlier frame.
    for (&stack) |*slot| slot.* = .{ .integer = 99 };

    // Caller pushed two arguments.
    stack[0] = .{ .integer = 1 };
    stack[1] = .{ .integer = 2 };
    vm.sp = 2;

    // Callee: 2 args, 4 locals in total.
    try vm.pushFrame(4, 1, 2, 0, 0);

    try t.expectEqual(1, stack[0].integer); // args untouched
    try t.expectEqual(2, stack[1].integer);
    try t.expect(stack[2] == .nil); // extra locals cleared
    try t.expect(stack[3] == .nil);
    try t.expectEqual(99, stack[4].integer); // operand area not touched
    try t.expectEqual(4, vm.sp);
}

test "ret from the entry frame finishes the run" {
    const t = @import("std").testing;

    var stack: [8]Value = undefined;
    var frames: [2]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };

    // Entry frame: 1 local, room for 4 operands, returns 2 values.
    try vm.pushFrame(1, 4, 0, 2, 0);
    vm.state = .running;
    vm.program = .{ .code = &.{.{ .simple = .{ .op = .ret } }} };

    // The local sits at stack[0]; the results are pushed above it.
    stack[1] = .{ .integer = 30 };
    stack[2] = .{ .integer = 40 };
    vm.sp = 3;

    try t.expect(vm.results() == null); // not finished yet
    try vm.step();

    try t.expectEqual(.finished, vm.state);
    try t.expectEqual(0, vm.fp);
    const r = vm.results().?;
    try t.expectEqual(2, r.len);
    try t.expectEqual(30, r[0].integer); // moved down to stack[0..2]
    try t.expectEqual(40, r[1].integer);
}

test "handlers never run without a frame" {
    const t = @import("std").testing;

    var stack: [4]Value = undefined;
    var frames: [1]Frame = undefined;
    var vm = Vm{ .stack = &stack, .frames = &frames };

    stack[0] = .{ .integer = 1 };
    stack[1] = .{ .integer = 2 };
    vm.sp = 2;
    vm.program = .{ .code = &.{.{ .simple = .{ .op = .add } }} };

    try t.expectError(VmTrapError.IllegalFrameState, vm.step());
}

test "raw frames" {
    const t = @import("std").testing;

    var stack: [256]Value = undefined;
    var frames: [32]Frame = undefined;
    const vm: *Vm = try createTestVm(&stack, &frames);
    defer destroyTestVm(vm);

    // Basically a main function
    stack[0] = Value{ .integer = 10 }; // Local 0
    try vm.pushFrame(1, 3, 0, 0, 0);
    stack[1] = Value{ .integer = 20 }; // Stack 0
    stack[2] = Value{ .integer = 30 }; // Stack 1
    vm.sp += 2;
    try t.expectEqual(3, vm.sp);
    try vm.pushFrame(3, 3, 2, 1, 0); // add(a,b) -> a+b
    try t.expectEqual(4, vm.sp);
    // call add
    var ops: OperandStack = .{
        .sp = 2,
        .storage = stack[1..3],
    };
    try executeBinary(&ops, .add);
    const result = ops.storage[0];
    try t.expect(result.equal(Value{ .integer = 50 }));
}

/// Test VMs start inside a root frame whose operand area spans the whole
/// stack, the way the entry function will.
fn createTestVm(stack: []Value, frames: []Frame) !*Vm {
    const allocator = @import("std").heap.page_allocator;

    const vm = try allocator.create(Vm);
    errdefer allocator.destroy(vm);
    vm.* = .{
        .stack = stack,
        .frames = frames,
    };
    const max_operands = @import("std").math.cast(u16, stack.len) orelse
        return error.TestStackTooLarge;
    try vm.pushFrame(0, max_operands, 0, 0, 0);
    vm.state = .running;
    return vm;
}

fn destroyTestVm(vm: *Vm) void {
    const allocator = @import("std").heap.page_allocator;
    allocator.destroy(vm);
}
