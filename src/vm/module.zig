//! The binary module format: a Program as bytes, the way it comes from a
//! file, a compiler or JavaScript.
//!
//! Every integer is little-endian. The layout:
//!
//!   header, 28 bytes:
//!     magic           "MVM\x00"
//!     version         u16 (1)
//!     reserved        u16 (0)
//!     import_count    u32
//!     function_count  u32
//!     constant_count  u32
//!     code_count      u32
//!     string_count    u32
//!   imports,   3 bytes each:  arity u8, return_count u8, name_len u8,
//!                             then name_len bytes of name (see Import.name)
//!   functions, 12 bytes each: entry_ip u32, arity u8, return_count u8,
//!                             locals_count u16, max_operands u16, reserved u16 (0)
//!   constants, 16 bytes each: a Slot (value.zig): tag u8, 7 zero bytes, payload u64
//!   strings,   4 bytes each:  byte_len u32, then byte_len bytes of UTF-8
//!   code,      4 bytes each:  one instruction
//!
//! Nothing may follow the code. The bytes are untrusted: `parse` checks the
//! layout and every reserved field, and `loadProgram` then checks what the
//! interpreter relies on (the two are separate so a Program built in Zig
//! gets the same checks).

const std = @import("std");
const internals = @import("./internals.zig");
const value_mod = @import("./value.zig");

const Program = internals.Program;
const Import = internals.Import;
const FnProto = internals.FnProto;
const Instruction = internals.Instruction;
const Value = value_mod.Value;
const Slot = value_mod.Slot;

pub const magic = "MVM\x00";
pub const version: u16 = 1;

const header_len = 28;
const import_len = 3; // plus the name
const function_len = 12;
const constant_len = @sizeOf(Slot);
const instruction_len = 4;
const string_len = 4; // plus the bytes

comptime {
    std.debug.assert(constant_len == 16);
}

pub const ModuleError = error{
    /// The bytes don't start with "MVM\x00".
    BadMagic,
    /// A format version this VM doesn't read.
    UnsupportedVersion,
    /// The bytes end before the counts in the header say they should.
    Truncated,
    /// Bytes left over after the code.
    TrailingBytes,
    /// A reserved field isn't 0.
    ReservedNotZero,
    /// A constant's bytes aren't a valid Slot.
    InvalidConstant,
    OutOfMemory,
};

/// A parsed module. Owns its arrays: `program()` borrows them, so the
/// Module must outlive every VM that runs the program.
pub const Module = struct {
    imports: []Import,
    /// Every import name, each followed by a 0 byte (for C hosts).
    /// `imports[i].name` slices into it.
    names: []u8,
    /// Program strings, slicing into `string_bytes`.
    strings: [][]const u8,
    string_bytes: []u8,
    functions: []FnProto,
    constants: []Value,
    code: []Instruction,

    pub fn program(m: *const Module) Program {
        return .{
            .code = m.code,
            .functions = m.functions,
            .constants = m.constants,
            .imports = m.imports,
            .strings = m.strings,
        };
    }

    pub fn deinit(m: *Module, allocator: std.mem.Allocator) void {
        allocator.free(m.imports);
        allocator.free(m.names);
        allocator.free(m.strings);
        allocator.free(m.string_bytes);
        allocator.free(m.functions);
        allocator.free(m.constants);
        allocator.free(m.code);
        m.* = undefined;
    }
};

/// Reads a module from `bytes`. The sizes are checked against `bytes.len`
/// before anything is allocated, so huge counts in a short input can't make
/// the VM allocate much.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) ModuleError!Module {
    var r: Reader = .{ .bytes = bytes };

    if (!std.mem.eql(u8, try r.take(magic.len), magic)) return ModuleError.BadMagic;
    if (try r.int(u16) != version) return ModuleError.UnsupportedVersion;
    if (try r.int(u16) != 0) return ModuleError.ReservedNotZero;
    const import_count = try r.int(u32);
    const function_count = try r.int(u32);
    const constant_count = try r.int(u32);
    const code_count = try r.int(u32);
    const string_count = try r.int(u32);

    // A first walk over the imports finds the names' total length. Each
    // import takes at least import_len bytes, so a huge count in a short
    // input stops early with Truncated.
    const imports_start = r.at;
    var names_len: usize = 0;
    for (0..import_count) |_| {
        const name_len = (try r.take(import_len))[2];
        _ = try r.take(name_len);
        names_len += @as(usize, name_len) + 1; // in usize: 255 + 1 doesn't fit a u8
    }

    // The same for the strings, after the functions and constants.
    // u64 can't overflow: two u32 counts times at most 16.
    const fixed_len = @as(u64, function_count) * function_len + @as(u64, constant_count) * constant_len;
    if (fixed_len > bytes.len - r.at) return ModuleError.Truncated;
    const after_imports = r.at;
    r.at += @intCast(fixed_len);
    var string_bytes_len: usize = 0;
    for (0..string_count) |_| {
        const n = try r.int(u32);
        _ = try r.take(n);
        string_bytes_len += n;
    }
    const code_len = @as(u64, code_count) * instruction_len;
    if (code_len > bytes.len - r.at) return ModuleError.Truncated;
    if (code_len < bytes.len - r.at) return ModuleError.TrailingBytes;

    const imports = try allocator.alloc(Import, import_count);
    errdefer allocator.free(imports);
    const names = try allocator.alloc(u8, names_len);
    errdefer allocator.free(names);
    const strings = try allocator.alloc([]const u8, string_count);
    errdefer allocator.free(strings);
    const string_bytes = try allocator.alloc(u8, string_bytes_len);
    errdefer allocator.free(string_bytes);
    const functions = try allocator.alloc(FnProto, function_count);
    errdefer allocator.free(functions);
    const constants = try allocator.alloc(Value, constant_count);
    errdefer allocator.free(constants);
    const code = try allocator.alloc(Instruction, code_count);
    errdefer allocator.free(code);

    // From here every take() succeeds: the lengths were checked above.
    r.at = imports_start;
    var names_at: usize = 0;
    for (imports) |*import| {
        const arity = try r.int(u8);
        const return_count = try r.int(u8);
        const name = try r.take(try r.int(u8));
        @memcpy(names[names_at..][0..name.len], name);
        names[names_at + name.len] = 0;
        import.* = .{ .name = names[names_at..][0..name.len], .arity = arity, .return_count = return_count };
        names_at += name.len + 1;
    }
    std.debug.assert(r.at == after_imports);
    for (functions) |*f| {
        f.* = .{
            .entry_ip = try r.int(u32),
            .arity = try r.int(u8),
            .return_count = try r.int(u8),
            .locals_count = try r.int(u16),
            .max_operands = try r.int(u16),
        };
        if (try r.int(u16) != 0) return ModuleError.ReservedNotZero;
    }
    for (constants) |*c| {
        const b = try r.take(constant_len);
        const slot: Slot = .{
            .tag = @fromBackingInt(b[0]),
            ._reserved = b[1..8].*,
            .as = .{ .raw = std.mem.readInt(u64, b[8..16], .little) },
        };
        c.* = slot.decode() catch return ModuleError.InvalidConstant;
    }
    var string_at: usize = 0;
    for (strings) |*text| {
        const b = try r.take(try r.int(u32));
        @memcpy(string_bytes[string_at..][0..b.len], b);
        text.* = string_bytes[string_at..][0..b.len];
        string_at += b.len;
    }
    for (code) |*instr| {
        instr.* = .{ .raw = try r.int(u32) };
    }

    return .{
        .imports = imports,
        .names = names,
        .strings = strings,
        .string_bytes = string_bytes,
        .functions = functions,
        .constants = constants,
        .code = code,
    };
}

pub const EncodeError = error{
    /// A count doesn't fit the header's u32, or an import name is longer
    /// than `max_import_name`.
    TooLarge,
    /// Constants must be scalars (an array ref means nothing outside a run).
    InvalidConstant,
    OutOfMemory,
};

/// Writes `program` in the module format. For tests and Zig-side tools:
/// the result is what `parse` reads back. The caller frees it.
pub fn encode(allocator: std.mem.Allocator, program: Program) EncodeError![]u8 {
    const counts = [_]usize{ program.imports.len, program.functions.len, program.constants.len, program.code.len, program.strings.len };
    for (counts) |n| {
        if (n > std.math.maxInt(u32)) return EncodeError.TooLarge;
    }
    var names_len: usize = 0;
    for (program.imports) |import| {
        if (import.name.len > internals.max_import_name) return EncodeError.TooLarge;
        names_len += import.name.len;
    }
    var strings_len: usize = 0;
    for (program.strings) |text| {
        if (text.len > std.math.maxInt(u32)) return EncodeError.TooLarge;
        strings_len += string_len + text.len;
    }
    const len = header_len + program.imports.len * import_len + names_len + strings_len + program.functions.len * function_len +
        program.constants.len * constant_len + program.code.len * instruction_len;

    const out = try allocator.alloc(u8, len);
    errdefer allocator.free(out);
    var w: Writer = .{ .bytes = out };

    w.put(magic);
    w.int(u16, version);
    w.int(u16, 0);
    for (counts) |n| {
        w.int(u32, @intCast(n));
    }
    for (program.imports) |import| {
        w.int(u8, import.arity);
        w.int(u8, import.return_count);
        w.int(u8, @intCast(import.name.len));
        w.put(import.name);
    }
    for (program.functions) |f| {
        w.int(u32, f.entry_ip);
        w.int(u8, f.arity);
        w.int(u8, f.return_count);
        w.int(u16, f.locals_count);
        w.int(u16, f.max_operands);
        w.int(u16, 0);
    }
    for (program.constants) |c| {
        if (c == .array or c == .string) return EncodeError.InvalidConstant;
        const slot = Slot.encode(c);
        w.int(u8, @backingInt(slot.tag));
        w.put(&slot._reserved);
        w.int(u64, slot.as.raw);
    }
    for (program.strings) |text| {
        w.int(u32, @intCast(text.len));
        w.put(text);
    }
    for (program.code) |instr| {
        w.int(u32, instr.raw);
    }
    std.debug.assert(w.at == out.len);
    return out;
}

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(r: *Reader, n: usize) ModuleError![]const u8 {
        if (n > r.bytes.len - r.at) return ModuleError.Truncated;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }

    fn int(r: *Reader, comptime T: type) ModuleError!T {
        const b = try r.take(@sizeOf(T));
        return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
    }
};

/// Writes into a buffer sized up front, so it can't run out.
const Writer = struct {
    bytes: []u8,
    at: usize = 0,

    fn put(w: *Writer, b: []const u8) void {
        @memcpy(w.bytes[w.at..][0..b.len], b);
        w.at += b.len;
    }

    fn int(w: *Writer, comptime T: type, v: T) void {
        std.mem.writeInt(T, w.bytes[w.at..][0..@sizeOf(T)], v, .little);
        w.at += @sizeOf(T);
    }
};
