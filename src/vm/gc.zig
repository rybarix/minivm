//! Mark & sweep garbage collector. Only the mark phase so far.
//!
//! Tri-color marking over heap blocks:
//! - white: not reached (yet). Every block starts white (`Heap.alloc`).
//! - gray: reached, but the blocks it points to haven't been shaded yet.
//! - black: reached, and everything it points to is shaded.
//! After `mark`, black blocks are live and white blocks are garbage. Sweep
//! (not implemented yet) must free the white blocks and turn the black ones
//! back to white, or the next mark would skip them and miss their children.
//!
//! Gray blocks wait in a fixed-size worklist the caller provides. When it's
//! full, a block is still turned gray but not queued, and `overflowed` is
//! set. Once the worklist is empty, a walk over the heap scans every gray
//! block it finds. So any worklist size is correct, even 0... A small one only
//! costs extra heap walks.

const heap_mod = @import("./heap.zig");
const value_mod = @import("./value.zig");
const array = @import("./array.zig");

const Heap = heap_mod.Heap;
const Header = heap_mod.Header;
const Ref = heap_mod.Ref;
const Value = value_mod.Value;
const Slot = value_mod.Slot;

pub const MarkError = error{
    /// A ref, header or slot that no real object can have. Refs are
    /// VM-internal, so this means a VM bug, caught before any bad access.
    IllegalRef,
};

/// Gray blocks waiting to be scanned.
pub const Worklist = struct {
    items: []Ref,
    len: usize = 0,
    /// A gray block didn't fit, so the worklist doesn't hold every gray block.
    overflowed: bool = false,

    pub fn init(items: []Ref) Worklist {
        return .{ .items = items };
    }

    fn push(wl: *Worklist, ref: Ref) void {
        if (wl.len == wl.items.len) {
            wl.overflowed = true;
            return;
        }
        wl.items[wl.len] = ref;
        wl.len += 1;
    }

    fn pop(wl: *Worklist) ?Ref {
        if (wl.len == 0) return null;
        wl.len -= 1;
        return wl.items[wl.len];
    }
};

/// Marks every block reachable from `roots` black. Blocks must be white or
/// black on entry (fresh, or after a sweep); `wl` may hold anything, it's
/// reset first.
pub fn mark(heap: *const Heap, roots: []const Value, wl: *Worklist) MarkError!void {
    wl.len = 0;
    wl.overflowed = false;

    for (roots) |root| {
        try shadeValue(heap, wl, root);
    }

    while (true) {
        while (wl.pop()) |ref| {
            try scan(heap, wl, ref);
        }
        if (!wl.overflowed) return;
        // Some gray blocks never made it into the worklist: find them.
        wl.overflowed = false;
        try scanGrayBlocks(heap, wl);
    }
}

fn header(heap: *const Heap, ref: Ref) MarkError!*Header {
    return heap.header(ref) catch MarkError.IllegalRef;
}

/// Turns a white block gray and queues it. Gray and black blocks are
/// already known, which is what stops cycles and self-references.
fn shade(heap: *const Heap, wl: *Worklist, ref: Ref) MarkError!void {
    const h = try header(heap, ref);
    if (h.color == .white) {
        h.color = .gray;
        wl.push(ref);
    }
}

fn shadeValue(heap: *const Heap, wl: *Worklist, value: Value) MarkError!void {
    switch (value) {
        .array => |ref| try shade(heap, wl, ref),
        .nil, .integer, .float, .boolean => {},
    }
}

/// Shades every block `ref`'s block points to, then turns it black.
fn scan(heap: *const Heap, wl: *Worklist, ref: Ref) MarkError!void {
    const h = try header(heap, ref);
    switch (h.kind) {
        // An array object points to its storage block (if it has one).
        .array => {
            const storage = array.storageOf(heap, ref) catch return MarkError.IllegalRef;
            if (storage) |s| {
                try shade(heap, wl, s);
            }
        },
        // Storage points to whatever its Slots hold. All of them, not just
        // 0..len: slots past len are nil (zeroed, or cleared by pop).
        .values => {
            const bytes = heap.payload(ref) catch return MarkError.IllegalRef;
            const slots: []const Slot = @ptrCast(bytes[0 .. bytes.len - bytes.len % @sizeOf(Slot)]);
            for (slots) |slot| {
                const value = slot.decode() catch return MarkError.IllegalRef;
                try shadeValue(heap, wl, value);
            }
        },
        _ => return MarkError.IllegalRef,
    }
    h.color = .black;
}

/// Walks the heap from start to end and scans every gray block. Each walk
/// turns at least one gray block black, so `mark` terminates.
fn scanGrayBlocks(heap: *const Heap, wl: *Worklist) MarkError!void {
    var start: u32 = 0;
    while (start < heap.top) {
        // Can't overflow: start < top <= capacity, all multiples of 8, and
        // capacity <= maxInt(u32) rounded down. header() rejects a ref past top.
        const ref = Ref.toRef(start + heap_mod.header_len);
        const h = try header(heap, ref);
        if (h.color == .gray) {
            try scan(heap, wl, ref);
        }
        start += h.len; // header() checked h.len <= top - start
    }
}
