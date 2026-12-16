//! Closures and cells in the guest heap.
//!
//! A closure is a function plus the values it captured when it was made,
//! by copy. A cell is a heap box holding one value. Together they give a
//! compiler both capture semantics: a variable the closure only reads is
//! captured by value, and one that's shared and changed lives in a cell,
//! whose ref the closure captures (copying the ref shares the box). That's
//! how Python compiles closures, and it keeps the VM free of pointers into
//! the stack.
//!
//! A closure is called with itself as local 0 (`call_closure`), which is how
//! its function reads the captures (`load_capture`), and what keeps the
//! closure alive while it runs: local 0 is on the stack, a GC root.
//!
//! Every operation re-checks what it reads from heap memory, like array.zig,
//! so a corrupted object traps with IllegalRef and every access stays
//! inside the heap.

const std = @import("std");
const heap_mod = @import("./heap.zig");
const value_mod = @import("./value.zig");

const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const HeapError = heap_mod.HeapError;
const Value = value_mod.Value;
const Slot = value_mod.Slot;

/// The start of a `closure` block's payload, followed by `count` Slots.
/// Plain integers: any bytes are valid, and `object` checks them.
const ClosureObject = extern struct {
    /// Index into the program's functions. Checked when called, like `call`.
    function: u32,
    /// Captured values after this header.
    count: u32,
};

/// Most values a closure can capture: what a function's capture count
/// (u16) can ask for.
pub const max_captures = std.math.maxInt(u16);

/// A closure of `function` capturing a copy of `captures`. Doesn't collect:
/// call it through `Vm.allocClosure`, the GC safepoint.
pub fn new(heap: *Heap, function_index: u32, captures: []const Value) HeapError!Ref {
    if (captures.len > max_captures) return HeapError.HeapExhausted;
    const n: u32 = @intCast(captures.len);
    const ref = try heap.alloc(.closure, @sizeOf(ClosureObject) + n * @sizeOf(Slot));
    const obj = try object(heap, ref);
    obj.function = function_index;
    obj.count = n;
    const slots = try capturesOf(heap, ref);
    for (slots, captures) |*slot, value| {
        slot.* = Slot.encode(value);
    }
    return ref;
}

/// The function the closure runs.
pub fn functionOf(heap: *const Heap, ref: Ref) HeapError!u32 {
    return (try object(heap, ref)).function;
}

/// Captured value `i`, or null if the closure has fewer.
pub fn capture(heap: *const Heap, ref: Ref, i: u32) HeapError!?Value {
    const slots = try capturesOf(heap, ref);
    if (i >= slots.len) return null;
    return slots[i].decode() catch return HeapError.IllegalRef;
}

/// The checked captured Slots, for reading and for the GC.
pub fn capturesOf(heap: *const Heap, ref: Ref) HeapError![]Slot {
    const obj = try object(heap, ref);
    const payload = try heap.payload(ref);
    const slots: [*]Slot = @ptrCast(payload[@sizeOf(ClosureObject)..].ptr);
    return slots[0..obj.count];
}

fn object(heap: *const Heap, ref: Ref) HeapError!*ClosureObject {
    const h = try heap.header(ref);
    if (h.kind != .closure) return HeapError.IllegalRef;
    const payload = try heap.payload(ref);
    if (payload.len < @sizeOf(ClosureObject)) return HeapError.IllegalRef;
    const obj: *ClosureObject = @ptrCast(payload.ptr);
    if (obj.count > max_captures) return HeapError.IllegalRef;
    if (@as(usize, obj.count) * @sizeOf(Slot) > payload.len - @sizeOf(ClosureObject)) return HeapError.IllegalRef;
    return obj;
}

// --- cells ---

/// A new cell holding `value`. Doesn't collect: call it through
/// `Vm.allocCell`, the GC safepoint.
pub fn newCell(heap: *Heap, value: Value) HeapError!Ref {
    const ref = try heap.alloc(.cell, @sizeOf(Slot));
    (try cellSlot(heap, ref)).* = Slot.encode(value);
    return ref;
}

pub fn cellGet(heap: *const Heap, ref: Ref) HeapError!Value {
    return (try cellSlot(heap, ref)).decode() catch return HeapError.IllegalRef;
}

pub fn cellSet(heap: *const Heap, ref: Ref, value: Value) HeapError!void {
    (try cellSlot(heap, ref)).* = Slot.encode(value);
}

/// The checked Slot of a cell, for reading, writing and the GC.
pub fn cellSlot(heap: *const Heap, ref: Ref) HeapError!*Slot {
    const h = try heap.header(ref);
    if (h.kind != .cell) return HeapError.IllegalRef;
    const payload = try heap.payload(ref);
    if (payload.len < @sizeOf(Slot)) return HeapError.IllegalRef;
    return @ptrCast(payload.ptr);
}

comptime {
    std.debug.assert(heap_mod.alignment % @alignOf(ClosureObject) == 0);
    std.debug.assert(@sizeOf(ClosureObject) % @alignOf(Slot) == 0);
    // max_captures Slots and the header fit a u32 payload length.
    std.debug.assert(@as(u64, max_captures) * @sizeOf(Slot) + @sizeOf(ClosureObject) < std.math.maxInt(u32));
}
