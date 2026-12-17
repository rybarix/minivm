//! Arrays in the guest heap.
//!
//! An array is two blocks: a fixed `array` block holding its length,
//! capacity and a ref to a `values` block of Slots. The array keeps its
//! identity (its ref) when it grows; only the storage block is replaced.
//! The old storage becomes garbage for the GC.
//!
//! Every operation re-checks what it reads from heap memory (kind,
//! len <= cap, storage size), so a corrupted object traps with IllegalRef
//! and every access stays inside the heap.

const std = @import("std");
const heap_mod = @import("./heap.zig");
const value_mod = @import("./value.zig");

const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const Value = value_mod.Value;
const Slot = value_mod.Slot;

pub const ArrayError = heap_mod.HeapError || value_mod.SlotError || error{
    /// An index outside 0..len, or pop on an empty array.
    IndexOutOfBounds,
};

/// The payload of an `array` block. Plain integers: any bytes are a valid
/// ArrayObject, and `object` checks the invariants.
const ArrayObject = extern struct {
    /// Elements the guest can see. `len <= cap`.
    len: u32,
    /// Slots in the storage block.
    cap: u32,
    /// The `values` block's ref offset; 0 when `cap == 0` (no storage yet).
    storage: u32,
    _reserved: u32,
};

/// Capacity of the first storage block when an empty array grows.
const first_capacity = 4;

/// A new empty array with room for `capacity` elements. All-zero memory is
/// a valid empty array, so the object is valid before its storage exists.
/// Not all-or-nothing: if the storage doesn't fit, the object block stays
/// allocated. Harmless while traps are terminal (the run ends anyway).
pub fn new(heap: *Heap, capacity: u32) ArrayError!Ref {
    const ref = try heap.alloc(.array, @sizeOf(ArrayObject));
    if (capacity > 0) {
        const storage = try allocStorage(heap, capacity);
        const obj = try object(heap, ref);
        obj.storage = storage.offset();
        obj.cap = capacity;
    }
    return ref;
}

pub fn len(heap: *const Heap, ref: Ref) ArrayError!u32 {
    return (try object(heap, ref)).len;
}

pub fn get(heap: *const Heap, ref: Ref, index: i64) ArrayError!Value {
    const obj = try object(heap, ref);
    const i = try checkedIndex(obj, index);
    return (try slots(heap, obj))[i].decode();
}

pub fn set(heap: *const Heap, ref: Ref, index: i64, value: Value) ArrayError!void {
    const slot = Slot.encode(value);
    const obj = try object(heap, ref);
    const i = try checkedIndex(obj, index);
    (try slots(heap, obj))[i] = slot;
}

/// Appends `value`, growing the storage when it's full. A failed push
/// (e.g. HeapExhausted) leaves the array unchanged.
pub fn push(heap: *Heap, ref: Ref, value: Value) ArrayError!void {
    const slot = Slot.encode(value);
    const obj = try object(heap, ref);

    if (obj.len == obj.cap) {
        // Checked before allocating: checked after, a corrupted storage ref
        // could name the new block itself. The alloc writes only into free
        // space, so `obj` and `old_slots` stay valid across it. A real
        // array's storage never overlaps the new block, but the copy is a
        // move anyway: refs are checked at block granularity only (see
        // `Heap.header`), so a forged layout could make them overlap.
        const old_slots = try slots(heap, obj);
        const new_cap: u64 = if (obj.cap == 0) first_capacity else @as(u64, obj.cap) * 2;
        const storage = try allocStorage(heap, std.math.cast(u32, new_cap) orelse
            return ArrayError.HeapExhausted);

        const new_slots = try storageSlots(heap, storage.offset(), @intCast(new_cap));
        @memmove(new_slots[0..obj.len], old_slots[0..obj.len]);
        obj.storage = storage.offset();
        obj.cap = @intCast(new_cap);
    }

    (try slots(heap, obj))[obj.len] = slot;
    obj.len += 1; // len < cap here, so no overflow
}

/// The array's storage block, or null while it has none (`cap == 0`).
/// For the GC, which traces the storage block's Slots itself.
pub fn storageOf(heap: *const Heap, ref: Ref) ArrayError!?Ref {
    const obj = try object(heap, ref);
    if (obj.cap == 0) return null;
    return Ref.toRef(obj.storage);
}

/// Removes and returns the last element.
pub fn pop(heap: *const Heap, ref: Ref) ArrayError!Value {
    const obj = try object(heap, ref);
    if (obj.len == 0) return ArrayError.IndexOutOfBounds;

    const s = try slots(heap, obj);
    const value = try s[obj.len - 1].decode();
    // Not observable to the guest (only 0..len is ever read). The GC traces
    // the whole storage block, so this also drops the popped value's ref. Storage abandoned by a
    // grow still holds old elements, refs included, until the GC frees it.
    s[obj.len - 1] = .{ .tag = .nil, .as = .{ .raw = 0 } };
    obj.len -= 1;
    return value;
}

/// A `values` block for `capacity` Slots, all nil (zeroed by alloc).
fn allocStorage(heap: *Heap, capacity: u32) ArrayError!Ref {
    const bytes = std.math.cast(u32, @as(u64, capacity) * @sizeOf(Slot)) orelse
        return ArrayError.HeapExhausted;
    return heap.alloc(.values, bytes);
}

/// The array object behind `ref`, checked: an `array` block, with
/// `len <= cap` and a storage ref only when `cap > 0`.
fn object(heap: *const Heap, ref: Ref) ArrayError!*ArrayObject {
    if ((try heap.header(ref)).kind != .array) return ArrayError.IllegalRef;
    const bytes = try heap.payload(ref);
    if (bytes.len < @sizeOf(ArrayObject)) return ArrayError.IllegalRef;

    const obj: *ArrayObject = @ptrCast(bytes.ptr);
    if (obj.len > obj.cap) return ArrayError.IllegalRef;
    if ((obj.cap == 0) != (obj.storage == 0)) return ArrayError.IllegalRef;
    return obj;
}

/// The array's `cap` Slots.
fn slots(heap: *const Heap, obj: *const ArrayObject) ArrayError![]Slot {
    if (obj.cap == 0) return &.{};
    return storageSlots(heap, obj.storage, obj.cap);
}

/// The first `count` Slots of the `values` block at `offset`, checked.
fn storageSlots(heap: *const Heap, offset: u32, count: u32) ArrayError![]Slot {
    const ref = Ref.toRef(offset);
    if ((try heap.header(ref)).kind != .values) return ArrayError.IllegalRef;
    const bytes = try heap.payload(ref);
    if (bytes.len / @sizeOf(Slot) < count) return ArrayError.IllegalRef;
    const all: []Slot = @ptrCast(bytes[0 .. bytes.len - bytes.len % @sizeOf(Slot)]);
    return all[0..count];
}

/// `index` as a slot index: 0 <= index < len, else IndexOutOfBounds.
fn checkedIndex(obj: *const ArrayObject, index: i64) ArrayError!u32 {
    if (index < 0 or index >= obj.len) return ArrayError.IndexOutOfBounds;
    return @intCast(index);
}
