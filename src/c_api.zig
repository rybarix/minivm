//! The C API: how a C program, or JavaScript through WebAssembly, embeds
//! minivm. include.h is the contract for embedders, this file implements it.
//!
//! The VM never allocates: the host gives each VM one buffer, and every
//! byte the VM uses comes from it.
//!
//!   ┌──────────┬───────┬────────┬──────────┬──────┬─────────┬─────────────────┐
//!   │ Instance │ stack │ frames │ worklist │ pins │ program │ heap (the rest) │
//!   └──────────┴───────┴────────┴──────────┴──────┴─────────┴─────────────────┘
//!     laid out by minivm_create                     laid out by each minivm_load
//!
//! Loading empties the heap anyway, so the program and the heap share the
//! last region: a bigger program just leaves a smaller heap.
//!
//! Host functions reach the embedder through one dispatcher per VM, called
//! with the import's index. In a WebAssembly build the dispatcher defaults
//! to the imported function `env.minivm_host_call`, which JavaScript provides.

const std = @import("std");
const builtin = @import("builtin");
const api = @import("root.zig");

const internals = api.vm.internals;
const module_mod = api.vm.module;
const heap_mod = api.vm.heap;
const Vm = internals.Vm;
const Frame = internals.Frame;
const HostResult = internals.HostResult;
const Value = api.vm.value.Value;
const Slot = api.vm.value.Slot;
const Ref = heap_mod.Ref;

const is_wasm = builtin.cpu.arch.isWasm();
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

/// Sizes of the VM's fixed parts. A field left 0 takes its default. The
/// heap is whatever the buffer has left, so it has no size here.
const Config = extern struct {
    /// Values on the VM stack (locals and operands of every frame).
    stack_size: u32,
    /// Call depth.
    frame_count: u32,
    /// Entries in the GC's worklist (any size works, see gc.zig).
    gc_worklist_size: u32,
    /// Heap values the host can pin at once (see minivm_pin).
    pin_count: u32,
};

const default_config: Config = .{
    .stack_size = 1024,
    .frame_count = 256,
    .gc_worklist_size = 256,
    .pin_count = 64,
};

fn withDefaults(config: ?*const Config) Config {
    var c = if (config) |c| c.* else default_config;
    inline for (@typeInfo(Config).@"struct".field_names) |name| {
        if (@field(c, name) == 0) @field(c, name) = @field(default_config, name);
    }
    return c;
}

/// What a host dispatcher returns.
const host_returned: i32 = 0;
const host_suspended: i32 = 1;
const host_failed: i32 = 2;

const HostDispatcher = *const fn (
    ctx: ?*anyopaque,
    vm: *Instance,
    index: u32,
    args: [*]const Slot,
    nargs: u32,
    results: [*]Slot,
    nresults: u32,
) callconv(.c) i32;

/// In a WebAssembly build, JavaScript provides this as `env.minivm_host_call`.
extern "env" fn minivm_host_call(
    ctx: ?*anyopaque,
    vm: *Instance,
    index: u32,
    args: [*]const Slot,
    nargs: u32,
    results: [*]Slot,
    nresults: u32,
) i32;

const Instance = struct {
    vm: Vm,
    /// The buffer's last part: the loaded program, then the heap.
    region: []u8,

    dispatcher: ?HostDispatcher = null,
    dispatcher_ctx: ?*anyopaque = null,
    /// Error code of the last call (0: none). See `error_names`.
    last_error: i32 = 0,

    /// No program, and the whole region as heap.
    fn unload(inst: *Instance) void {
        inst.vm.program = .{};
        inst.vm.bindings = &.{};
        inst.vm.heap = heap_mod.Heap.init(alignedRest(inst.region, 0));
        inst.vm.reset();
    }
};

/// `region[used..]`, starting at the heap's alignment (empty if nothing fits).
fn alignedRest(region: []u8, used: usize) []align(heap_mod.alignment) u8 {
    const rest = region[used..];
    const start = std.mem.alignForward(usize, @intFromPtr(rest.ptr), heap_mod.alignment);
    const pad = start - @intFromPtr(rest.ptr);
    if (pad > rest.len) return &.{};
    return @alignCast(rest[pad..]);
}

/// Tells `hostTrampoline` which instance and import a call is for.
const HostEntry = struct {
    instance: *Instance,
    index: u32,
};

// --- error codes ---

/// Stable error codes: an error's code is its position here, plus 1 (0
/// means no error). Append only, never reorder: embedders store these.
const error_names = [_][:0]const u8{
    // creating and loading
    "OutOfMemory",
    "BadMagic",
    "UnsupportedVersion",
    "Truncated",
    "TrailingBytes",
    "ReservedNotZero",
    "InvalidConstant",
    "ProgramTooLarge",
    "InvalidFunction",
    "InvalidImport",
    "UnknownBuiltin",
    "InvalidUtf8",
    // calls rejected before anything ran
    "NotReady",
    "NotSuspended",
    "ArityMismatch",
    "ImportMismatch",
    // traps
    "IllegalInstruction",
    "IllegalJump",
    "IllegalIp",
    "IllegalFunction",
    "IllegalConstant",
    "IllegalLocal",
    "IllegalFrameState",
    "ArithmeticError",
    "StackOverflow",
    "StackUnderflow",
    "FrameOverflow",
    "FrameUnderflow",
    "InvalidFrameLayout",
    "ReturnCountMismatch",
    "TypeMismatch",
    "HeapExhausted",
    "IllegalRef",
    "IndexOutOfBounds",
    "Trapped",
    "OutOfFuel",
    "IllegalImport",
    "HostError",
    "IllegalCapture",
    // pins
    "PinsFull",
    "InvalidPin",
};

/// Every error the API can report. The build fails if one has no code.
const ApiError = module_mod.ModuleError || internals.LoadError || internals.RunError || internals.PinError ||
    api.vm.value.SlotError || @import("vm/array.zig").ArrayError || @import("vm/string.zig").StringError ||
    @import("vm/map.zig").MapError;

comptime {
    @setEvalBranchQuota(100_000);
    for (@typeInfo(ApiError).error_set.error_names.?) |e| {
        var found = false;
        for (error_names) |name| {
            if (std.mem.eql(u8, name, e)) found = true;
        }
        if (!found) @compileError("no error code for " ++ e);
    }
}

fn errorCode(err: anyerror) i32 {
    const name = @errorName(err);
    for (error_names, 1..) |n, code| {
        if (std.mem.eql(u8, n, name)) return @intCast(code);
    }
    unreachable; // the comptime check covers every error the API returns
}

/// Runs `result` through the instance's error code and returns it.
fn report(inst: *Instance, result: ApiError!void) i32 {
    result catch |err| {
        inst.last_error = errorCode(err);
        return inst.last_error;
    };
    inst.last_error = 0;
    return 0;
}

// --- lifecycle ---

/// Bytes a buffer needs for `config` (NULL: defaults) with `region_size`
/// bytes left over for the program and the heap. Includes room for
/// aligning each part, so any buffer address works.
export fn minivm_buffer_size(config: ?*const Config, region_size: usize) usize {
    const c = withDefaults(config);
    // Saturating: a size too big for the address space comes out as the
    // largest usize, which no buffer can have.
    return padded(Instance, 1) +|
        padded(Value, c.stack_size) +|
        padded(Frame, c.frame_count) +|
        padded(Ref, c.gc_worklist_size) +|
        padded(Value, c.pin_count) +|
        region_size;
}

/// `n` T's plus the most an allocation of them can lose to alignment.
fn padded(comptime T: type, n: usize) usize {
    return n *| @sizeOf(T) +| (@alignOf(T) - 1);
}

/// Sets up a VM in `buffer`, which the host owns and must keep until it's
/// done with the VM (then it just frees the buffer). NULL if the fixed
/// parts don't fit. Whatever is left becomes the program and heap region.
export fn minivm_create(buffer: [*]u8, len: usize, config: ?*const Config) ?*Instance {
    const c = withDefaults(config);
    var fba = FixedBufferAllocator.init(buffer[0..len]);
    const a = fba.allocator();

    const inst = a.create(Instance) catch return null;
    const stack = a.alloc(Value, c.stack_size) catch return null;
    const frames = a.alloc(Frame, c.frame_count) catch return null;
    const worklist = a.alloc(Ref, c.gc_worklist_size) catch return null;
    const pins = a.alloc(Value, c.pin_count) catch return null;
    // The buffer's bytes are whatever the host left there, and a Value with
    // a garbage tag is undefined behaviour. The VM never reads the stack
    // above sp, but one stray read must find a valid value.
    @memset(stack, Value.nilValue());
    @memset(pins, Value.nilValue());

    inst.* = .{
        .vm = .{ .stack = stack, .frames = frames, .gc_worklist = worklist, .pins = pins },
        .region = buffer[fba.end_index..len],
    };
    inst.unload();
    return inst;
}

/// Parses and checks a module into the buffer's region, and makes it the
/// VM's program. The heap gets the rest of the region. The VM is reset: a
/// run in progress is dropped and the heap is emptied. The module's bytes
/// aren't kept. The new program takes the old one's place, so a failed load
/// leaves no program loaded.
export fn minivm_load(inst: *Instance, bytes: [*]const u8, len: usize) i32 {
    return report(inst, load(inst, bytes[0..len]));
}

fn load(inst: *Instance, bytes: []const u8) ApiError!void {
    // From inside a host function the run is still on the stack.
    if (inst.vm.state == .running) return error.NotReady;
    inst.unload();
    errdefer inst.unload();

    var fba = FixedBufferAllocator.init(inst.region);
    const a = fba.allocator();
    const m = try module_mod.parse(a, bytes);
    const program = try internals.loadProgram(m.program());

    // std. imports are the VM's builtins (loadProgram checked they exist).
    // Every other import goes to the dispatcher.
    const entries = try a.alloc(HostEntry, m.imports.len);
    const bindings = try a.alloc(internals.Binding, m.imports.len);
    for (m.imports, entries, bindings, 0..) |import, *entry, *b, i| {
        entry.* = .{ .instance = inst, .index = @intCast(i) };
        b.* = internals.Binding.forBuiltin(import.name) orelse .{ .host = .{
            .arity = import.arity,
            .return_count = import.return_count,
            .func = hostTrampoline,
            .ctx = entry,
        } };
    }

    inst.vm.program = program;
    inst.vm.bindings = bindings;
    inst.vm.heap = heap_mod.Heap.init(alignedRest(inst.region, fba.end_index));
    inst.vm.reset();
}

/// Bytes of heap the loaded program left (all of the region if none).
export fn minivm_heap_size(inst: *const Instance) u32 {
    return inst.vm.heap.capacity;
}

// In a WebAssembly build JavaScript can't reserve wasm memory on its own:
// these hand it a buffer for minivm_create. The VM itself never calls them.
comptime {
    if (is_wasm) {
        @export(&wasmAlloc, .{ .name = "minivm_alloc" });
        @export(&wasmFree, .{ .name = "minivm_free" });
    }
}

fn wasmAlloc(len: usize) callconv(.c) ?[*]u8 {
    const buf = std.heap.wasm_allocator.alloc(u8, len) catch return null;
    return buf.ptr;
}

fn wasmFree(ptr: [*]u8, len: usize) callconv(.c) void {
    std.heap.wasm_allocator.free(ptr[0..len]);
}

/// Refused from inside a host function: the run is still on the stack.
export fn minivm_reset(inst: *Instance) i32 {
    if (inst.vm.state == .running) return report(inst, error.NotReady);
    inst.vm.reset();
    return report(inst, {});
}

/// Sets the function the guest's host calls go to. NULL: none (in a
/// WebAssembly build, the imported `env.minivm_host_call`).
export fn minivm_set_host(inst: *Instance, dispatcher: ?HostDispatcher, ctx: ?*anyopaque) void {
    inst.dispatcher = dispatcher;
    inst.dispatcher_ctx = ctx;
}

/// Imports of the loaded program, for binding host functions by name.
export fn minivm_import_count(inst: *const Instance) u32 {
    return @intCast(inst.vm.program.imports.len);
}

/// Import `index`: its name (0-terminated, owned by the VM until the next
/// load) and signature. NULL if there's no such import. `arity` and
/// `return_count` may be NULL.
export fn minivm_import(inst: *const Instance, index: u32, arity: ?*u32, return_count: ?*u32) ?[*:0]const u8 {
    const imports = inst.vm.program.imports;
    if (index >= imports.len) return null;
    const import = imports[index];
    if (arity) |p| p.* = import.arity;
    if (return_count) |p| p.* = import.return_count;
    // module.parse put a 0 after every name.
    return @ptrCast(import.name.ptr);
}

// --- running ---

const state_ready: i32 = 0;
const state_running: i32 = 1;
const state_suspended: i32 = 2;
const state_finished: i32 = 3;
const state_trapped: i32 = 4;

export fn minivm_state(inst: *const Instance) i32 {
    return switch (inst.vm.state) {
        .ready => state_ready,
        .running => state_running,
        .suspended => state_suspended,
        .finished => state_finished,
        .trapped => state_trapped,
    };
}

export fn minivm_error(inst: *const Instance) i32 {
    return inst.last_error;
}

/// The error's name ("OutOfFuel", ...), or "" for 0 and unknown codes.
export fn minivm_error_name(code: i32) [*:0]const u8 {
    if (code < 1 or code > error_names.len) return "";
    return error_names[@intCast(code - 1)].ptr;
}

/// Starts function `entry` with `args`. Returns the state afterwards:
/// FINISHED, SUSPENDED, TRAPPED, or unchanged if the call was rejected
/// (then `minivm_error` says why).
export fn minivm_run(inst: *Instance, entry: u32, args: ?[*]const Slot, nargs: u32) i32 {
    _ = report(inst, run(inst, entry, slots(args, nargs)));
    return minivm_state(inst);
}

fn run(inst: *Instance, entry: u32, args: []const Slot) ApiError!void {
    var values: [std.math.maxInt(u8)]Value = undefined;
    if (args.len > values.len) return error.ArityMismatch;
    for (args, values[0..args.len]) |slot, *value| {
        value.* = try slot.decode();
    }
    try inst.vm.run(entry, values[0..args.len]);
}

/// Calls the guest closure `closure` with `args`, like minivm_run calls an
/// entry function. Returns the state afterwards, like `minivm_run`.
export fn minivm_call_closure(inst: *Instance, closure: *const Slot, args: ?[*]const Slot, nargs: u32) i32 {
    _ = report(inst, callClosure(inst, closure.*, slots(args, nargs)));
    return minivm_state(inst);
}

fn callClosure(inst: *Instance, closure: Slot, args: []const Slot) ApiError!void {
    var values: [std.math.maxInt(u8)]Value = undefined;
    if (args.len > values.len) return error.ArityMismatch;
    for (args, values[0..args.len]) |slot, *value| {
        value.* = try slot.decode();
    }
    try inst.vm.callClosure(try closure.decode(), values[0..args.len]);
}

/// Finishes a suspended host call with `results`. Returns the state
/// afterwards, like `minivm_run`.
export fn minivm_resume(inst: *Instance, results: ?[*]const Slot, nresults: u32) i32 {
    _ = report(inst, resumeWith(inst, slots(results, nresults)));
    return minivm_state(inst);
}

fn resumeWith(inst: *Instance, results: []const Slot) ApiError!void {
    var values: [internals.max_host_results]Value = undefined;
    if (results.len > values.len) return error.ReturnCountMismatch;
    for (results, values[0..results.len]) |slot, *value| {
        value.* = try slot.decode();
    }
    try inst.vm.resumeWith(values[0..results.len]);
}

/// Ends a suspended run: the guest traps with HostError.
export fn minivm_abort_host_call(inst: *Instance) i32 {
    _ = report(inst, inst.vm.abortHostCall());
    return minivm_state(inst);
}

/// Where the run trapped. Only meaningful when TRAPPED.
export fn minivm_trap_ip(inst: *const Instance) u32 {
    return inst.vm.trapIp() orelse 0;
}

export fn minivm_result_count(inst: *const Instance) u32 {
    const r = inst.vm.results() orelse return 0;
    return @intCast(r.len);
}

export fn minivm_result(inst: *Instance, index: u32, out: *Slot) i32 {
    const r = inst.vm.results() orelse return report(inst, error.NotReady);
    if (index >= r.len) return report(inst, error.IndexOutOfBounds);
    out.* = Slot.encode(r[index]);
    return report(inst, {});
}

// --- limits and the GC ---

export fn minivm_set_fuel(inst: *Instance, fuel: u64) void {
    inst.vm.fuel = fuel;
}

export fn minivm_get_fuel(inst: *const Instance) u64 {
    return inst.vm.fuel;
}

/// Testing aid: collect before every allocating instruction.
export fn minivm_set_gc_stress(inst: *Instance, on: i32) void {
    inst.vm.gc_stress = on != 0;
}

export fn minivm_gc_runs(inst: *const Instance) u64 {
    return inst.vm.gc_runs;
}

/// Collects garbage between runs (READY or FINISHED). Only pinned values
/// and a finished run's results survive.
export fn minivm_collect(inst: *Instance) i32 {
    return report(inst, inst.vm.collect());
}

/// Keeps a heap value alive across runs and collections, until
/// minivm_unpin or a reset. Writes the pin's handle to `handle`.
export fn minivm_pin(inst: *Instance, value: *const Slot, handle: *u32) i32 {
    const v = value.decode() catch |err| return report(inst, err);
    handle.* = inst.vm.pin(v) catch |err| return report(inst, err);
    return report(inst, {});
}

export fn minivm_unpin(inst: *Instance, handle: u32) i32 {
    return report(inst, inst.vm.unpin(handle));
}

/// Takes `amount` fuel for a host function's work. OutOfFuel if there
/// wasn't that much: the run then traps before its next instruction.
export fn minivm_charge_fuel(inst: *Instance, amount: u64) i32 {
    return report(inst, inst.vm.chargeFuel(amount));
}

// --- host calls ---

/// The VM's host function for every import: hands the call to the
/// embedder's dispatcher, converting Values to and from Slots.
fn hostTrampoline(ctx: ?*anyopaque, _: *Vm, args: []const Value, results: []Value) anyerror!HostResult {
    const entry: *const HostEntry = @ptrCast(@alignCast(ctx.?));
    const inst = entry.instance;

    var c_args: [std.math.maxInt(u8)]Slot = undefined;
    for (args, c_args[0..args.len]) |value, *slot| {
        slot.* = Slot.encode(value);
    }
    var c_results: [internals.max_host_results]Slot = @splat(Slot.encode(Value.nilValue()));

    const outcome = dispatch(inst, entry.index, c_args[0..args.len], c_results[0..results.len]);
    switch (outcome) {
        host_returned => {
            for (c_results[0..results.len], results) |slot, *value| {
                value.* = try slot.decode();
            }
            return .returned;
        },
        host_suspended => return .suspended,
        else => return error.HostFailed,
    }
}

fn dispatch(inst: *Instance, index: u32, args: []const Slot, results: []Slot) i32 {
    const nargs: u32 = @intCast(args.len);
    const nresults: u32 = @intCast(results.len);
    if (inst.dispatcher) |d| {
        return d(inst.dispatcher_ctx, inst, index, args.ptr, nargs, results.ptr, nresults);
    }
    if (is_wasm) {
        return minivm_host_call(inst.dispatcher_ctx, inst, index, args.ptr, nargs, results.ptr, nresults);
    }
    return host_failed; // no dispatcher: the guest traps with HostError
}

// --- host API: arrays ---
//
// For host functions, for the host while the VM is suspended, to build a
// run's arguments and to read its results (until the next run). Arrays are passed as their handle (`MiniVmValue.as.raw` of an array value).
// Each returns an error code (0: done).

export fn minivm_array_new(inst: *Instance, capacity: u32, out: *Slot) i32 {
    const ref = inst.vm.arrayNew(capacity) catch |err| return report(inst, err);
    out.* = Slot.encode(.{ .array = ref });
    return report(inst, {});
}

export fn minivm_array_len(inst: *Instance, array: u32, out: *u32) i32 {
    out.* = inst.vm.arrayLen(Ref.toRef(array)) catch |err| return report(inst, err);
    return report(inst, {});
}

export fn minivm_array_get(inst: *Instance, array: u32, index: u32, out: *Slot) i32 {
    const value = inst.vm.arrayGet(Ref.toRef(array), index) catch |err| return report(inst, err);
    out.* = Slot.encode(value);
    return report(inst, {});
}

export fn minivm_array_set(inst: *Instance, array: u32, index: u32, value: *const Slot) i32 {
    return report(inst, arraySet(inst, array, index, value.*));
}

fn arraySet(inst: *Instance, array: u32, index: u32, slot: Slot) ApiError!void {
    try inst.vm.arraySet(Ref.toRef(array), index, try slot.decode());
}

export fn minivm_array_push(inst: *Instance, array: u32, value: *const Slot) i32 {
    return report(inst, arrayPush(inst, array, value.*));
}

fn arrayPush(inst: *Instance, array: u32, slot: Slot) ApiError!void {
    try inst.vm.arrayPush(Ref.toRef(array), try slot.decode());
}

export fn minivm_array_pop(inst: *Instance, array: u32, out: *Slot) i32 {
    const value = inst.vm.arrayPop(Ref.toRef(array)) catch |err| return report(inst, err);
    out.* = Slot.encode(value);
    return report(inst, {});
}

// --- host API: maps ---

export fn minivm_map_new(inst: *Instance, out: *Slot) i32 {
    const ref = inst.vm.mapNew() catch |err| return report(inst, err);
    out.* = Slot.encode(.{ .map = ref });
    return report(inst, {});
}

export fn minivm_map_len(inst: *Instance, map: u32, out: *u32) i32 {
    out.* = inst.vm.mapLen(Ref.toRef(map)) catch |err| return report(inst, err);
    return report(inst, {});
}

/// The value for `key`: `found.*` is 1 and `out.*` the value, or `found.*`
/// is 0 and `out.*` nil.
export fn minivm_map_get(inst: *Instance, map: u32, key: *const Slot, out: *Slot, found: *i32) i32 {
    const k = key.decode() catch |err| return report(inst, err);
    const value = inst.vm.mapGet(Ref.toRef(map), k) catch |err| return report(inst, err);
    found.* = @intFromBool(value != null);
    out.* = Slot.encode(value orelse Value.nilValue());
    return report(inst, {});
}

export fn minivm_map_set(inst: *Instance, map: u32, key: *const Slot, value: *const Slot) i32 {
    const k = key.decode() catch |err| return report(inst, err);
    const v = value.decode() catch |err| return report(inst, err);
    return report(inst, inst.vm.mapSet(Ref.toRef(map), k, v));
}

/// The next entry from `cursor.*` on (start at 0), in insertion order:
/// `found.*` is 1 with the entry in `key.*` and `value.*`, or 0 at the end.
/// On an error nothing is written, the cursor included.
export fn minivm_map_next(inst: *Instance, map: u32, cursor: *u32, key: *Slot, value: *Slot, found: *i32) i32 {
    var at = cursor.*;
    const entry = inst.vm.mapNext(Ref.toRef(map), &at) catch |err| return report(inst, err);
    cursor.* = at;
    found.* = @intFromBool(entry != null);
    key.* = Slot.encode(if (entry) |e| e.key else Value.nilValue());
    value.* = Slot.encode(if (entry) |e| e.value else Value.nilValue());
    return report(inst, {});
}

// --- host API: strings ---

/// A new string holding a copy of `bytes`, which must be valid UTF-8
/// (InvalidUtf8 otherwise). `bytes` may be NULL when `len` is 0.
export fn minivm_string_new(inst: *Instance, bytes: ?[*]const u8, len: u32, out: *Slot) i32 {
    if (bytes == null and len != 0) return report(inst, error.IllegalRef);
    const text: []const u8 = if (bytes) |b| b[0..len] else &.{};
    const ref = inst.vm.stringNew(text) catch |err| return report(inst, err);
    out.* = Slot.encode(.{ .string = ref });
    return report(inst, {});
}

/// The string's UTF-8 bytes: a pointer into the heap, valid until the
/// string could be collected (the next run, resume, reset or load). Not
/// 0-terminated.
export fn minivm_string_bytes(inst: *Instance, string: u32, bytes: *[*]const u8, len: *u32) i32 {
    const text = inst.vm.stringBytes(Ref.toRef(string)) catch |err| return report(inst, err);
    bytes.* = text.ptr;
    len.* = @intCast(text.len);
    return report(inst, {});
}

/// A C pointer and count as a slice. NULL with a count of 0 is empty.
fn slots(ptr: ?[*]const Slot, n: u32) []const Slot {
    const p = ptr orelse return &.{};
    return p[0..n];
}
