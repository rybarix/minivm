//! Maps in the guest heap: keys to values, in insertion order.
//!
//! The layout is Python's compact dict. A map is three blocks:
//!
//!   map    MapObject: counts, capacities and refs to the other two
//!   values 2 * cap Slots: entry i's key and value, in insertion order
//!   table  cap u32 hashes (entry i's, or `deleted`), then index_cap u32
//!          index slots (0: empty, i + 1: entry i), open addressing
//!
//! Deleting an entry sets its hash to `deleted` and its slots to nil (so
//! the GC lets go of them), and leaves its index slot in place as a
//! tombstone. Growing rebuilds both blocks from the live entries, in
//! order, from the stored hashes: keys are never hashed twice.
//!
//! Key equality: strings by content, floats like JavaScript's SameValueZero
//! (NaN matches NaN, -0 matches 0), arrays, maps, closures and cells by
//! identity (safe: the GC never moves blocks), and integer 1 is not float
//! 1.0.
//!
//! Hashing is deterministic, so runs are reproducible. A guest that crafts
//! colliding keys only burns its own fuel: every probe, and every byte
//! hashed or compared, is charged through the Meter.
//!
//! Every operation re-checks what it reads from heap memory, like
//! array.zig, so a corrupted map traps with IllegalRef and every access
//! stays inside the heap.

const std = @import("std");
const heap_mod = @import("./heap.zig");
const value_mod = @import("./value.zig");
const string = @import("./string.zig");

const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const HeapError = heap_mod.HeapError;
const Value = value_mod.Value;
const Slot = value_mod.Slot;

pub const MapError = HeapError || error{OutOfFuel};

/// Where map operations pay for their work.
pub const Meter = struct {
    fuel: *u64,

    pub fn charge(m: Meter, n: u64) error{OutOfFuel}!void {
        if (n > m.fuel.*) {
            m.fuel.* = 0;
            return error.OutOfFuel;
        }
        m.fuel.* -= n;
    }
};

/// The payload of a `map` block. Plain integers: any bytes are a valid
/// MapObject, and `object` checks the invariants. All zeros is an empty map.
const MapObject = extern struct {
    /// Live entries.
    count: u32,
    /// Entries written, deleted ones included. `count <= used <= cap`.
    used: u32,
    /// Entries the storage has room for.
    cap: u32,
    /// Index slots: a power of two, at least 2 * cap, or 0 when cap is 0.
    /// Then at least half the slots are empty, so every probe ends.
    index_cap: u32,
    /// Ref offsets of the `values` and `table` blocks, 0 when cap is 0.
    slots: u32,
    table: u32, // Ref to table
    _reserved: [2]u32,
};

/// The hash of a deleted entry. No key hashes to it.
const deleted: u32 = std.math.maxInt(u32);

/// Most entries a map can have room for, so every size fits a u32.
pub const max_cap = 1 << 24;

/// A new empty map. It has no storage until the first `set`.
pub fn new(heap: *Heap) HeapError!Ref {
    return heap.alloc(.map, @sizeOf(MapObject));
}

/// Live entries.
pub fn len(heap: *const Heap, ref: Ref) HeapError!u32 {
    return (try object(heap, ref)).count;
}

/// Entries `next` walks to iterate the map: live and deleted ones. What
/// iterating costs, since deleted entries stay until the map grows.
pub fn walkLen(heap: *const Heap, ref: Ref) HeapError!u32 {
    return (try object(heap, ref)).used;
}

/// The value for `key`, or null.
pub fn get(heap: *const Heap, ref: Ref, key: Value, meter: Meter) MapError!?Value {
    const obj = try object(heap, ref);
    if (obj.cap == 0) return null;
    const st = try storage(heap, obj);
    const found = try find(heap, obj, st, key, try hash(heap, key, meter), meter);
    const i = found.entry orelse return null;
    return st.slots[2 * i + 1].decode() catch return HeapError.IllegalRef;
}

/// The map has no room for another entry: grow it before `set`.
pub fn isFull(heap: *const Heap, ref: Ref) HeapError!bool {
    const obj = try object(heap, ref);
    return obj.used == obj.cap;
}

/// Sets `key` to `value`: overwrites an existing entry, or appends one.
/// The map must not be full (`isFull`), even to overwrite: callers grow
/// first, which keeps this from ever allocating.
pub fn set(heap: *const Heap, ref: Ref, key: Value, value: Value, meter: Meter) MapError!void {
    const obj = try object(heap, ref);
    if (obj.used == obj.cap) return HeapError.IllegalRef; // the caller didn't grow it
    const st = try storage(heap, obj);
    const h = try hash(heap, key, meter);
    const found = try find(heap, obj, st, key, h, meter);
    if (found.entry) |i| {
        st.slots[2 * i + 1] = Slot.encode(value);
        return;
    }
    // Counts from before the writes. The storage never overlaps the
    // object in a valid heap, and if a corrupted one does, the writes
    // changed them: IllegalRef rather than counts that don't add up.
    const i = obj.used;
    const count = obj.count;
    st.slots[2 * i] = Slot.encode(key);
    st.slots[2 * i + 1] = Slot.encode(value);
    st.hashes[i] = h;
    st.index[found.index_slot] = i + 1;
    if (obj.used != i or obj.count != count) return HeapError.IllegalRef;
    // No overflow: count <= used < cap <= max_cap.
    obj.used = i + 1;
    obj.count = count + 1;
}

/// Removes `key`. False if it wasn't there.
pub fn delete(heap: *const Heap, ref: Ref, key: Value, meter: Meter) MapError!bool {
    const obj = try object(heap, ref);
    if (obj.cap == 0) return false;
    const st = try storage(heap, obj);
    const found = try find(heap, obj, st, key, try hash(heap, key, meter), meter);
    const i = found.entry orelse return false;
    // A live entry means count >= 1, unless the map is corrupted.
    const count = obj.count;
    if (count == 0) return HeapError.IllegalRef;
    st.slots[2 * i] = Slot.encode(Value.nilValue());
    st.slots[2 * i + 1] = Slot.encode(Value.nilValue());
    st.hashes[i] = deleted; // its index slot stays, as a tombstone
    if (obj.count != count) return HeapError.IllegalRef;
    obj.count = count - 1;
    return true;
}

pub const Entry = struct { key: Value, value: Value };

/// The next live entry from `cursor.*` on (start at 0), in insertion
/// order, advancing the cursor past it. Null at the end.
pub fn next(heap: *const Heap, ref: Ref, cursor: *u32) HeapError!?Entry {
    const obj = try object(heap, ref);
    if (obj.cap == 0) return null;
    const st = try storage(heap, obj);
    while (cursor.* < obj.used) {
        const i = cursor.*;
        cursor.* += 1;
        if (st.hashes[i] == deleted) continue;
        return .{
            .key = st.slots[2 * i].decode() catch return HeapError.IllegalRef,
            .value = st.slots[2 * i + 1].decode() catch return HeapError.IllegalRef,
        };
    }
    return null;
}

/// Sizes of the storage a full map grows into: room for twice its live
/// entries (at least 4), so a map that had many deletions also shrinks.
pub const Growth = struct {
    cap: u32,
    index_cap: u32,

    pub fn slotsBytes(g: Growth) u32 {
        return g.cap * 2 * @sizeOf(Slot);
    }

    pub fn tableBytes(g: Growth) u32 {
        return (g.cap + g.index_cap) * @sizeOf(u32);
    }
};

pub fn growth(heap: *const Heap, ref: Ref) HeapError!Growth {
    const obj = try object(heap, ref);
    const cap = @max(4, @as(u64, obj.count) * 2);
    if (cap > max_cap) return HeapError.HeapExhausted;
    return .{ .cap = @intCast(cap), .index_cap = @intCast(std.math.ceilPowerOfTwoAssert(u64, cap * 2)) };
}

/// Moves the live entries into new storage (a `values` and a `table` block
/// of `g`'s sizes, freshly allocated, so all zeros) and makes it the map's.
/// Charges one per entry walked, deleted ones included, plus the probes.
/// All or nothing: the map only changes at the end.
pub fn rebuild(heap: *const Heap, ref: Ref, g: Growth, new_slots: Ref, new_table: Ref, meter: Meter) MapError!void {
    const obj = try object(heap, ref);
    if (g.cap > max_cap or g.cap <= obj.count or g.index_cap < 2 * g.cap or !std.math.isPowerOfTwo(g.index_cap))
        return HeapError.IllegalRef;
    const fresh: MapObject = .{
        .count = obj.count,
        .used = 0,
        .cap = g.cap,
        .index_cap = g.index_cap,
        .slots = new_slots.offset(),
        .table = new_table.offset(),
        ._reserved = @splat(0),
    };
    const dst = try storage(heap, &fresh);
    const mask = g.index_cap - 1;

    var used: u32 = 0;
    if (obj.cap > 0) {
        const src = try storage(heap, obj);
        try meter.charge(obj.used);
        for (0..obj.used) |i| {
            const h = src.hashes[i];
            if (h == deleted) continue;
            // More live entries than `count` means a corrupted map: stop
            // before writing past the new storage (sized from `count`), and
            // while more than half the new index is still empty.
            if (used == obj.count) return HeapError.IllegalRef;
            dst.slots[2 * used] = src.slots[2 * i];
            dst.slots[2 * used + 1] = src.slots[2 * i + 1];
            dst.hashes[used] = h;
            // Keys are distinct, so only an empty slot is needed. More than
            // half the slots are empty, so this ends.
            var at = h & mask;
            while (dst.index[at] != 0) {
                try meter.charge(1);
                at = (at + 1) & mask;
            }
            dst.index[at] = used + 1;
            used += 1;
        }
    }
    if (used != obj.count) return HeapError.IllegalRef;
    obj.* = fresh;
    obj.used = used;
}

/// Refs to the map's storage blocks, for the GC.
pub fn storageRefs(heap: *const Heap, ref: Ref) HeapError![2]?Ref {
    const obj = try object(heap, ref);
    if (obj.cap == 0) return .{ null, null };
    return .{ Ref.toRef(obj.slots), Ref.toRef(obj.table) };
}

// --- hashing and equality ---

/// A key's hash, never `deleted`. Strings cost a fuel per byte.
pub fn hash(heap: *const Heap, key: Value, meter: Meter) MapError!u32 {
    const h64: u64 = switch (key) {
        .nil => mix(0, 0),
        .integer => |i| mix(1, @bitCast(i)),
        .float => |f| mix(2, canonicalBits(f)),
        .boolean => |b| mix(3, @intFromBool(b)),
        .array => |r| mix(4, r.offset()),
        .string => |r| blk: {
            const text = try string.bytes(heap, r);
            try meter.charge(text.len);
            break :blk std.hash.Wyhash.hash(5, text);
        },
        .map => |r| mix(6, r.offset()),
        .closure => |r| mix(7, r.offset()),
        .cell => |r| mix(8, r.offset()),
    };
    const h: u32 = @truncate(h64 ^ (h64 >> 32));
    return if (h == deleted) deleted - 1 else h;
}

fn mix(tag: u64, x: u64) u64 {
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u64, x));
    return std.hash.Wyhash.hash(tag, &bytes);
}

/// Equal floats (SameValueZero) have equal bits: one NaN, one zero.
fn canonicalBits(f: f64) u64 {
    if (std.math.isNan(f)) return 0x7ff8_0000_0000_0000;
    if (f == 0) return 0;
    return @bitCast(f);
}

/// The map's notion of the same key. Strings cost a fuel per byte compared.
pub fn keysEqual(heap: *const Heap, a: Value, b: Value, meter: Meter) MapError!bool {
    switch (a) {
        .string => |x| switch (b) {
            .string => |y| {
                if (x.eql(y)) return true;
                const xs = try string.bytes(heap, x);
                const ys = try string.bytes(heap, y);
                if (xs.len != ys.len) return false;
                try meter.charge(xs.len);
                return std.mem.eql(u8, xs, ys);
            },
            else => return false,
        },
        .float => |x| switch (b) {
            .float => |y| return x == y or (std.math.isNan(x) and std.math.isNan(y)),
            else => return false,
        },
        else => return a.equal(b),
    }
}

// --- checked access ---

const Storage = struct {
    slots: []Slot,
    hashes: []u32,
    index: []u32,
};

const Found = struct {
    entry: ?u32,
    /// Where the probe stopped: the entry's index slot, or the empty one
    /// a new entry for this key goes in.
    index_slot: u32,
};

/// Probes for `key` (hash `h`). Charges one per index slot looked at.
fn find(heap: *const Heap, obj: *const MapObject, st: Storage, key: Value, h: u32, meter: Meter) MapError!Found {
    const mask = obj.index_cap - 1;
    var at = h & mask;
    // At most index_cap probes: a valid table always has an empty slot,
    // and a corrupted one must not loop forever.
    for (0..obj.index_cap) |_| {
        try meter.charge(1);
        const e = st.index[at];
        if (e == 0) return .{ .entry = null, .index_slot = at };
        const i = e - 1;
        if (i >= obj.used) return HeapError.IllegalRef;
        if (st.hashes[i] == h) {
            const k = st.slots[2 * i].decode() catch return HeapError.IllegalRef;
            if (try keysEqual(heap, key, k, meter)) return .{ .entry = i, .index_slot = at };
        }
        at = (at + 1) & mask;
    }
    return HeapError.IllegalRef;
}

/// The checked MapObject behind `ref`.
fn object(heap: *const Heap, ref: Ref) HeapError!*MapObject {
    const h = try heap.header(ref);
    if (h.kind != .map) return HeapError.IllegalRef;
    const payload = try heap.payload(ref);
    if (payload.len < @sizeOf(MapObject)) return HeapError.IllegalRef;
    const obj: *MapObject = @ptrCast(payload.ptr);
    if (obj.count > obj.used or obj.used > obj.cap or obj.cap > max_cap) return HeapError.IllegalRef;
    if (obj.cap == 0) {
        if (obj.index_cap != 0 or obj.slots != 0 or obj.table != 0) return HeapError.IllegalRef;
    } else if (obj.index_cap < 2 * obj.cap or !std.math.isPowerOfTwo(obj.index_cap)) {
        return HeapError.IllegalRef;
    }
    return obj;
}

/// The checked storage of a map with `cap > 0`: blocks of the right kinds,
/// big enough for its capacities.
fn storage(heap: *const Heap, obj: *const MapObject) HeapError!Storage {
    const slots_ref = Ref.toRef(obj.slots);
    if ((try heap.header(slots_ref)).kind != .values) return HeapError.IllegalRef;
    const slot_bytes = try heap.payload(slots_ref);
    const n_slots = @as(usize, obj.cap) * 2;
    if (slot_bytes.len < n_slots * @sizeOf(Slot)) return HeapError.IllegalRef;

    const table_ref = Ref.toRef(obj.table);
    if ((try heap.header(table_ref)).kind != .table) return HeapError.IllegalRef;
    const table_bytes = try heap.payload(table_ref);
    const n_u32 = @as(usize, obj.cap) + obj.index_cap;
    if (table_bytes.len < n_u32 * @sizeOf(u32)) return HeapError.IllegalRef;

    const slots: [*]Slot = @ptrCast(slot_bytes.ptr);
    const table: [*]u32 = @ptrCast(table_bytes.ptr);
    return .{
        .slots = slots[0..n_slots],
        .hashes = table[0..obj.cap],
        .index = table[obj.cap..n_u32],
    };
}

comptime {
    std.debug.assert(heap_mod.alignment % @alignOf(MapObject) == 0);
    std.debug.assert(heap_mod.alignment % @alignOf(Slot) == 0);
    // max_cap keeps every size in a u32: 32 bytes of slots per entry, and
    // 4 + 4 * 4 bytes of table (index_cap <= 4 * cap after rounding up).
    std.debug.assert(@as(u64, max_cap) * 2 * @sizeOf(Slot) <= std.math.maxInt(u32));
    std.debug.assert(@as(u64, max_cap) * 5 * @sizeOf(u32) <= std.math.maxInt(u32));
}
