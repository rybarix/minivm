//! Strings in the guest heap: immutable, always valid UTF-8.
//!
//! A string is one `string` block: a StringObject (byte length and code
//! point count), then the bytes. Text from outside the VM (program strings,
//! the host) is validated once, when it becomes a string. Everything the VM
//! builds from valid strings (concatenation, slices on code point
//! boundaries) is valid by construction, so nothing checks again.
//!
//! Lengths and indexes count code points, like Python. When the code point
//! count equals the byte length, the string is ASCII and indexing is O(1).
//!
//! Every operation re-checks what it reads from heap memory, like array.zig,
//! so a corrupted object traps with IllegalRef and every access stays
//! inside the heap.

const std = @import("std");
const heap_mod = @import("./heap.zig");

const Heap = heap_mod.Heap;
const Ref = heap_mod.Ref;
const HeapError = heap_mod.HeapError;

pub const StringError = heap_mod.HeapError || error{
    /// Bytes from outside the VM that aren't valid UTF-8.
    InvalidUtf8,
};

/// The start of a `string` block's payload. Plain integers: any bytes are
/// a valid StringObject, and `object` checks the invariants.
const StringObject = extern struct {
    /// Bytes of text after this header.
    byte_len: u32,
    /// Code points in them. `cp_len <= byte_len`, equal for ASCII.
    cp_len: u32,
};

/// Longest string, in bytes. Lengths are u32, and the block must fit too.
pub const max_bytes = std.math.maxInt(u32) - @sizeOf(StringObject) - heap_mod.header_len - heap_mod.alignment;

/// Allocates a string of `byte_len` bytes holding `cp_len` code points,
/// for the caller to fill with `bytesMut`. Only for VM code that knows the
/// counts are right (it builds valid UTF-8 from valid strings). Doesn't
/// collect: call it through `Vm.allocString`, the GC safepoint.
pub fn alloc(heap: *Heap, byte_len: u32, cp_len: u32) HeapError!Ref {
    if (byte_len > max_bytes or cp_len > byte_len) return HeapError.HeapExhausted;
    const ref = try heap.alloc(.string, @sizeOf(StringObject) + byte_len);
    const obj = try object(heap, ref);
    obj.byte_len = byte_len;
    obj.cp_len = cp_len;
    return ref;
}

/// Code points in `text`, or InvalidUtf8. For text from outside the VM.
pub fn validate(text: []const u8) StringError!u32 {
    if (text.len > max_bytes) return StringError.HeapExhausted;
    if (!std.unicode.utf8ValidateSlice(text)) return StringError.InvalidUtf8;
    return countCodepoints(text);
}

/// Code points in `text`, which must be valid UTF-8: every byte that
/// isn't a continuation byte (10xxxxxx) starts one.
pub fn countCodepoints(text: []const u8) u32 {
    var n: u32 = 0;
    for (text) |b| {
        n += @intFromBool(b & 0xc0 != 0x80);
    }
    return n;
}

/// Code points in the string.
pub fn len(heap: *const Heap, ref: Ref) HeapError!u32 {
    return (try object(heap, ref)).cp_len;
}

/// The string's UTF-8 bytes. Valid until the next allocation could reuse
/// the block, i.e. as long as the string is reachable.
pub fn bytes(heap: *const Heap, ref: Ref) HeapError![]const u8 {
    return bytesMut(heap, ref);
}

/// The bytes of a string being built. Only between `alloc` and handing the
/// string to anyone: strings are immutable after that.
pub fn bytesMut(heap: *const Heap, ref: Ref) HeapError![]u8 {
    const obj = try object(heap, ref);
    const payload = try heap.payload(ref);
    return payload[@sizeOf(StringObject)..][0..obj.byte_len];
}

/// The bytes of string `ref`, which a caller measured as `byte_len` before
/// allocating `out`, read again for copying into `out`. Any change means a
/// VM bug (a source the GC freed, its block reused, maybe as `out` itself):
/// IllegalRef, instead of a copy with mismatched slices. A forged ref into
/// the middle of `out` isn't caught here, so callers copy with @memmove.
pub fn bytesAfterAlloc(heap: *const Heap, ref: Ref, byte_len: usize, out: Ref) HeapError![]const u8 {
    if (ref.eql(out)) return HeapError.IllegalRef;
    const text = try bytes(heap, ref);
    if (text.len != byte_len) return HeapError.IllegalRef;
    return text;
}

/// The string is ASCII: code point i is byte i.
pub fn isAscii(heap: *const Heap, ref: Ref) HeapError!bool {
    const obj = try object(heap, ref);
    return obj.cp_len == obj.byte_len;
}

/// Byte offset of code point `cp_index` (at most the code point count) in
/// the valid UTF-8 `text`. O(1) for ASCII, a walk otherwise.
pub fn byteOffset(text: []const u8, cp_len: u32, cp_index: u32) usize {
    if (cp_len == text.len) return cp_index;
    var seen: u32 = 0;
    for (text, 0..) |b, i| {
        if (b & 0xc0 != 0x80) {
            if (seen == cp_index) return i;
            seen += 1;
        }
    }
    return text.len;
}

/// The checked StringObject behind `ref`: a `string` block big enough for
/// its byte length, with no more code points than bytes.
fn object(heap: *const Heap, ref: Ref) HeapError!*StringObject {
    const h = try heap.header(ref);
    if (h.kind != .string) return HeapError.IllegalRef;
    const payload = try heap.payload(ref);
    if (payload.len < @sizeOf(StringObject)) return HeapError.IllegalRef;
    const obj: *StringObject = @ptrCast(payload.ptr);
    if (obj.byte_len > payload.len - @sizeOf(StringObject)) return HeapError.IllegalRef;
    if (obj.cp_len > obj.byte_len) return HeapError.IllegalRef;
    return obj;
}

comptime {
    std.debug.assert(heap_mod.alignment % @alignOf(StringObject) == 0);
}
