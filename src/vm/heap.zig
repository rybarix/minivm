//! The guest heap: one host-provided memory region, carved into blocks.
//!
//! Every block starts with a `Header` that records its total length, so
//! blocks sit back to back and the heap can be walked from start to end
//! (the GC's sweep will do that). Objects never move.
//!
//! References are `u32` offsets into the region, never native pointers, so
//! VM state doesn't depend on where the host's buffer sits in memory.
//!
//! Allocation bumps `top` while there's room, then reuses the first free
//! block that fits. The collector (gc.zig) turns dead blocks into free
//! blocks and merges neighbouring ones.

const std = @import("std");

/// A heap object: the offset of a block's payload. Never 0 for a real
/// object, since every payload comes after its block's header. A distinct
/// type, so an ip, an index or an integer can't be passed as a ref by mistake.
/// Extern, so heap objects can hold one: any 4 bytes are a Ref, and every use
/// checks it (see `header`).
pub const Ref = extern struct {
    i: u32,

    /// No object. A heap object stores it where it has no block yet.
    pub const none: Ref = .{ .i = 0 };

    pub fn toRef(i: u32) Ref {
        return .{ .i = i };
    }

    pub fn offset(self: Ref) u32 {
        return self.i;
    }

    pub fn eql(a: Ref, b: Ref) bool {
        return a.i == b.i;
    }
};

/// What a block holds. Separate from `ValueTag`: one value can own several
/// blocks (an array is an `array` block plus a `values` block), and scalars
/// never get a block. Non-exhaustive: a kind byte read from memory is always
/// a valid value, and unknown ones are rejected explicitly (never UB).
pub const Kind = enum(u8) {
    /// An array object: length, capacity and a ref to its storage.
    array,
    /// Storage for an array's elements: a run of Slots.
    values,
    /// Space freed by the GC, reusable by `alloc`. Its payload is garbage.
    free,
    /// A string: its lengths, then its UTF-8 bytes (string.zig).
    string,
    /// A map object: counts and refs to its entries and table (map.zig).
    map,
    /// Raw u32s a map keeps next to its entries: hashes and its index.
    /// Holds no refs, so the GC doesn't look inside.
    table,
    /// A closure: its function, then its captured values (closure.zig).
    closure,
    /// A cell: one value (closure.zig).
    cell,
    _,
};

/// Mark & sweep tri-color state. Non-exhaustive for the same reason as Kind.
pub const Color = enum(u8) {
    white,
    gray,
    black,
    _,
};

pub const Header = extern struct {
    /// Whole block, header included. A multiple of `alignment`.
    len: u32,
    kind: Kind,
    /// Mark state. Every block starts white (see gc.zig).
    color: Color = .white,
    _reserved: u16 = 0,
};

/// Blocks start at multiples of this. Enough for any 8-byte-aligned payload;
/// value.zig asserts it fits a Slot.
pub const alignment = @max(8, @alignOf(Header));
pub const header_len = std.mem.alignForward(u32, @sizeOf(Header), alignment);

comptime {
    std.debug.assert(header_len % alignment == 0);
}

pub const HeapError = error{
    /// The guest's heap is full. A trap, unlike a host allocator failure.
    HeapExhausted,
    /// A ref that doesn't point at a block, as far as the checks can tell.
    /// Refs are VM-internal (the guest can never make one), so this means
    /// a VM bug. The checks keep every access inside the used heap and never
    /// load an invalid enum or bool. A ref into the middle of a block whose
    /// payload happens to look like a valid header is NOT detected; a
    /// block-start bitmap (planned with the GC) would close that.
    IllegalRef,
};

/// Build with `init` (or `empty`); the fields have no defaults so a struct
/// literal can't skip the invariants:
/// `top <= capacity <= memory.len`, both multiples of `alignment`.
pub const Heap = struct {
    memory: []align(alignment) u8,
    /// Usable bytes: `memory.len`, capped so every offset fits a u32 and
    /// rounded down to `alignment`.
    capacity: u32,
    /// Offset of the first byte no block uses yet.
    top: u32,
    /// Work done so far, in units: one per `alignment` bytes an allocation
    /// zeroes, and one per block a search or a collection visits. Its cost
    /// grows with the heap, not with the instructions that cause it, so the
    /// VM charges it as fuel (`Vm.chargeHeapWork`). Only ever grows.
    work: u64 = 0,

    /// A heap with no memory: every allocation fails.
    pub const empty: Heap = .{ .memory = &.{}, .capacity = 0, .top = 0 };

    pub fn init(memory: []align(alignment) u8) Heap {
        const usable = @min(memory.len, std.math.maxInt(u32));
        return .{
            .memory = memory,
            .capacity = @intCast(usable - usable % alignment),
            .top = 0,
        };
    }

    /// Allocates a block with room for `payload_len` bytes and returns a
    /// ref to its payload. The whole payload is zeroed, padding included:
    /// hosts reuse buffers, and nothing from earlier use may show through.
    pub fn alloc(heap: *Heap, kind: Kind, payload_len: u32) HeapError!Ref {
        // u64 can't overflow: header_len + maxInt(u32) + alignment.
        const wanted: u64 = std.mem.alignForward(u64, @as(u64, header_len) + payload_len, alignment);
        if (wanted > heap.capacity) return HeapError.HeapExhausted;
        const block_len: u32 = @intCast(wanted); // <= capacity, so it fits

        var start: u32 = undefined;
        if (block_len <= heap.capacity - heap.top) {
            start = heap.top;
            heap.top += block_len;
        } else {
            start = try heap.takeFree(block_len) orelse return HeapError.HeapExhausted;
        }
        heap.work +%= block_len / alignment;
        const block: *Header = @ptrCast(@alignCast(&heap.memory[start]));
        block.* = .{ .len = block_len, .kind = kind };
        @memset(heap.memory[start + header_len .. start + block_len], 0);
        return Ref.toRef(start + header_len);
    }

    /// Finds the first free block of at least `block_len` bytes, splits off
    /// what it doesn't need as a smaller free block, and returns its start.
    /// Lengths are multiples of `alignment`, so the rest is either nothing
    /// or room for at least a header.
    fn takeFree(heap: *Heap, block_len: u32) HeapError!?u32 {
        var start: u32 = 0;
        while (start < heap.top) {
            heap.work +%= 1;
            // Can't overflow: start < top <= capacity <= maxInt(u32) rounded down.
            const h = try heap.header(Ref.toRef(start + header_len));
            if (h.kind == .free and h.len >= block_len) {
                const rest = h.len - block_len;
                if (rest > 0) {
                    const tail: *Header = @ptrCast(@alignCast(&heap.memory[start + block_len]));
                    tail.* = .{ .len = rest, .kind = .free };
                }
                return start;
            }
            start += h.len; // header() checked h.len <= top - start
        }
        return null;
    }

    /// The header of `ref`'s block, checked: the block lies inside the used
    /// heap and every header field holds a value a real header can have.
    pub fn header(heap: *const Heap, ref: Ref) HeapError!*Header {
        const at = ref.offset();
        if (at < header_len or at > heap.top or at % alignment != 0) return HeapError.IllegalRef;

        const start = at - header_len;
        const h: *Header = @ptrCast(@alignCast(&heap.memory[start]));
        // top - start >= header_len, since at <= top.
        if (h.len < header_len or h.len > heap.top - start or h.len % alignment != 0)
            return HeapError.IllegalRef;
        switch (h.kind) {
            .array, .values, .free, .string, .map, .table, .closure, .cell => {},
            _ => return HeapError.IllegalRef,
        }
        switch (h.color) {
            .white, .gray, .black => {},
            _ => return HeapError.IllegalRef,
        }
        if (h._reserved != 0) return HeapError.IllegalRef;
        return h;
    }

    /// The payload of `ref`'s block: everything after the header.
    pub fn payload(heap: *const Heap, ref: Ref) HeapError![]align(alignment) u8 {
        const h = try heap.header(ref);
        const start = ref.offset() - header_len;
        return @alignCast(heap.memory[ref.offset() .. start + h.len]);
    }
};
