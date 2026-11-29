//! The guest heap: one host-provided memory region, carved into blocks.
//!
//! Every block starts with a `Header` that records its total length, so
//! blocks sit back to back and the heap can be walked from start to end
//! (the GC's sweep will do that). Objects never move.
//!
//! References are `u32` offsets into the region, never native pointers, so
//! VM state doesn't depend on where the host's buffer sits in memory.
//!
//! For now allocation only bumps `top`; nothing is freed. The mark & sweep
//! collector will turn dead blocks into free blocks and add a free list.

const std = @import("std");

/// A heap object: the offset of a block's payload. Never 0, since every
/// payload comes after its block's header. A distinct type, so an ip, an
/// index or an integer can't be passed as a ref by mistake.
pub const Ref = enum(u32) {
    _,

    pub fn offset(ref: Ref) u32 {
        return @backingInt(ref);
    }
};

/// Non-exhaustive: a header byte read from memory is always a valid value,
/// and unknown ones are rejected explicitly (never UB).
pub const Kind = enum(u8) {
    /// An array object: length, capacity and a ref to its storage.
    array,
    /// Storage for an array's elements: a run of Values.
    values,
    _,
};

pub const Header = extern struct {
    /// Whole block, header included. A multiple of `alignment`.
    len: u32,
    kind: Kind,
    /// Reserved for the GC. 0 or 1; a u8, not a bool, so any byte read
    /// from memory is a defined value.
    marked: u8 = 0,
    _reserved: u16 = 0,
};

/// Blocks start at multiples of this, so payloads can hold Values.
pub const alignment = 8;
pub const header_len = @sizeOf(Header);

comptime {
    std.debug.assert(header_len % alignment == 0);
    std.debug.assert(@alignOf(Header) <= alignment);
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
        if (wanted > heap.capacity - heap.top) return HeapError.HeapExhausted;
        const block_len: u32 = @intCast(wanted); // <= capacity - top, so it fits

        const start = heap.top;
        heap.top += block_len;
        const block: *Header = @ptrCast(@alignCast(&heap.memory[start]));
        block.* = .{ .len = block_len, .kind = kind };
        @memset(heap.memory[start + header_len .. start + block_len], 0);
        return @fromBackingInt(@intCast(start + header_len));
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
            .array, .values => {},
            _ => return HeapError.IllegalRef,
        }
        if (h.marked > 1 or h._reserved != 0) return HeapError.IllegalRef;
        return h;
    }

    /// The payload of `ref`'s block: everything after the header.
    pub fn payload(heap: *const Heap, ref: Ref) HeapError![]align(alignment) u8 {
        const h = try heap.header(ref);
        const start = ref.offset() - header_len;
        return @alignCast(heap.memory[ref.offset() .. start + h.len]);
    }
};
