//! Mark & sweep garbage collector. Stop-the-world and non-moving: the guest
//! is paused for a whole collection, and live blocks keep their offsets.
//!
//! Tri-color marking over heap blocks:
//! - white: not reached (yet). Every block starts white (`Heap.alloc`).
//! - gray: reached, but the blocks it points to haven't been shaded yet.
//! - black: reached, and everything it points to is shaded.
//! After `mark`, black blocks are live and white blocks are garbage. `sweep`
//! frees the white blocks and turns the black ones back to white, or the
//! next mark would skip them and miss their children.
//!
//! Gray blocks wait in a fixed-size worklist the caller provides. When it's
//! full, a block is still turned gray but not queued, and `overflowed` is
//! set. Once the worklist is empty, a walk over the heap scans every gray
//! block it finds. So any worklist size is correct, even 0... A small one only
//! costs extra heap walks.
//!
//! Those walks make one mark O(blocks^2 / worklist size) at worst: a list
//! whose links point to lower addresses, with enough fresh children per
//! node to fill the worklist, advances one node per walk. So the caller
//! gives the mark a work budget (`Worklist.budget`), and the mark stops with
//! OutOfFuel when it runs out. Then the heap is half-marked: `unmark` it,
//! never sweep it.

const heap_mod = @import("./heap.zig");
const value_mod = @import("./value.zig");
const array = @import("./array.zig");
const map = @import("./map.zig");
const closure = @import("./closure.zig");

const Heap = heap_mod.Heap;
const Header = heap_mod.Header;
const Ref = heap_mod.Ref;
const Value = value_mod.Value;
const Slot = value_mod.Slot;

pub const GcError = error{
    /// A ref, header or slot that no real object can have. Refs are
    /// VM-internal, so this means a VM bug, caught before any bad access.
    IllegalRef,
    /// The mark's work went past `Worklist.budget`. The heap is half-marked
    /// until `unmark`.
    OutOfFuel,
};

/// Gray blocks waiting to be scanned.
pub const Worklist = struct {
    items: []Ref,
    len: usize = 0,
    /// A gray block didn't fit, so the worklist doesn't hold every gray block.
    overflowed: bool = false,
    /// Work `mark` did, in `Heap.work` units: a root, block or slot visited.
    /// It can't add to `heap.work` itself, since it only reads the heap.
    work: u64 = 0,
    /// Most work the mark may do. Each piece (the roots, a block, a block's
    /// slots) is counted before it's done, and the mark stops instead of
    /// doing one that takes `work` past this. So `work` can end up above the
    /// budget by the piece it refused, but the work done never does.
    budget: u64 = @import("std").math.maxInt(u64),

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

    /// Counts `n` units of work, then fails if that's past the budget.
    /// Saturating, so no amount of work wraps back under it.
    fn charge(wl: *Worklist, n: u64) GcError!void {
        wl.work +|= n;
        if (wl.work > wl.budget) return GcError.OutOfFuel;
    }
};

/// Marks every block reachable from `roots` black. Blocks must be white or
/// black on entry (fresh, or after a sweep); `wl` may hold anything, it's
/// reset first, except `work` and `budget`. OutOfFuel leaves the heap
/// half-marked, gray blocks included: `unmark` it, don't sweep it.
pub fn mark(heap: *const Heap, roots: []const Value, wl: *Worklist) GcError!void {
    return markAll(heap, &.{roots}, wl);
}

/// `mark` with roots in several places, like the VM stack and the host's pins.
pub fn markAll(heap: *const Heap, root_sets: []const []const Value, wl: *Worklist) GcError!void {
    wl.len = 0;
    wl.overflowed = false;

    for (root_sets) |roots| {
        try wl.charge(roots.len);
        for (roots) |root| {
            try shadeValue(heap, wl, root);
        }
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

fn header(heap: *const Heap, ref: Ref) GcError!*Header {
    return heap.header(ref) catch GcError.IllegalRef;
}

/// Turns a white block gray and queues it. Gray and black blocks are
/// already known, which is what stops cycles and self-references.
fn shade(heap: *const Heap, wl: *Worklist, ref: Ref) GcError!void {
    const h = try header(heap, ref);
    if (h.color == .white) {
        h.color = .gray;
        wl.push(ref);
    }
}

fn shadeValue(heap: *const Heap, wl: *Worklist, value: Value) GcError!void {
    switch (value) {
        .array, .string, .map, .closure, .cell => |ref| try shade(heap, wl, ref),
        .nil, .integer, .float, .boolean => {},
    }
}

/// Shades every block `ref`'s block points to, then turns it black.
fn scan(heap: *const Heap, wl: *Worklist, ref: Ref) GcError!void {
    try wl.charge(1);
    const h = try header(heap, ref);
    switch (h.kind) {
        // An array object points to its storage block (if it has one).
        .array => {
            const storage = array.storageOf(heap, ref) catch return GcError.IllegalRef;
            if (storage) |s| {
                try shade(heap, wl, s);
            }
        },
        // Storage points to whatever its Slots hold. All of them, not just
        // 0..len: slots past len are nil (zeroed, or cleared by pop).
        .values => {
            const bytes = heap.payload(ref) catch return GcError.IllegalRef;
            const slots: []const Slot = @ptrCast(bytes[0 .. bytes.len - bytes.len % @sizeOf(Slot)]);
            try wl.charge(slots.len);
            for (slots) |slot| {
                const value = slot.decode() catch return GcError.IllegalRef;
                try shadeValue(heap, wl, value);
            }
        },
        // Nothing points into free space.
        // A map object points to its entries (a `values` block, traced like
        // array storage) and its table.
        .map => {
            const refs = map.storageRefs(heap, ref) catch return GcError.IllegalRef;
            for (refs) |r| {
                if (r) |storage_ref| try shade(heap, wl, storage_ref);
            }
        },
        // A closure points to whatever it captured, a cell to its value.
        .closure => {
            const slots = closure.capturesOf(heap, ref) catch return GcError.IllegalRef;
            try wl.charge(slots.len);
            for (slots) |slot| {
                const value = slot.decode() catch return GcError.IllegalRef;
                try shadeValue(heap, wl, value);
            }
        },
        .cell => {
            const slot = closure.cellSlot(heap, ref) catch return GcError.IllegalRef;
            const value = slot.decode() catch return GcError.IllegalRef;
            try shadeValue(heap, wl, value);
        },
        // Bytes and u32s only: nothing to trace.
        .string, .table => {},
        .free, _ => return GcError.IllegalRef,
    }
    h.color = .black;
}

/// Walks the heap from start to end and scans every gray block. Each walk
/// turns at least one gray block black, so `mark` terminates.
fn scanGrayBlocks(heap: *const Heap, wl: *Worklist) GcError!void {
    var start: u32 = 0;
    while (start < heap.top) {
        try wl.charge(1);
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

/// Turns every block white again after a mark that stopped early
/// (OutOfFuel), so the heap is as it was before the mark. One walk.
pub fn unmark(heap: *Heap) GcError!void {
    var start: u32 = 0;
    while (start < heap.top) {
        heap.work +%= 1;
        // Can't overflow: see scanGrayBlocks.
        const h = try header(heap, Ref.toRef(start + heap_mod.header_len));
        h.color = .white;
        start += h.len; // header() checked h.len <= top - start
    }
}

/// Frees every white block and turns every black one back to white. Walks
/// the heap once; a free block right after another free block is merged
/// into it, so free space never sits in pieces next to itself. A free run
/// at the end of the heap is given back to `top`. Run after `mark`.
pub fn sweep(heap: *Heap) GcError!void {
    var start: u32 = 0;
    // The free block the current run of free blocks is merged into.
    var run: ?*Header = null;
    var run_start: u32 = 0;

    while (start < heap.top) {
        heap.work +%= 1;
        // Can't overflow: see scanGrayBlocks.
        const h = try header(heap, Ref.toRef(start + heap_mod.header_len));
        const len = h.len;

        if (h.kind == .free or h.color == .white) {
            // Dead (or already free). Marked free even when merged, so a
            // stale ref to it is rejected until the space is reused.
            h.kind = .free;
            h.color = .white;
            if (run) |r| {
                r.len += len; // can't overflow: the run lies within top
            } else {
                run = h;
                run_start = start;
            }
        } else if (h.color == .black) {
            h.color = .white; // live: ready for the next mark
            run = null;
        } else {
            return GcError.IllegalRef; // gray: mark didn't finish
        }
        start += len; // header() checked len <= top - start
    }

    if (run != null) heap.top = run_start;
}
