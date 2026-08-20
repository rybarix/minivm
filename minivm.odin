package minivm

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:testing"

I64_MAX :: 1 << 63 - 1
I64_MIN :: -1 << 63
F2I_MIN :: -9223372036854775808.0 // -2^63, exact in f64
F2I_MAX :: 9223372036854775808.0 // 2^63, exact in f64; i64 range is [F2I_MIN, F2I_MAX)
VM_CONST_POOL_MAX_SIZE :: 512
VM_OPERAND_STACK_MAX_SIZE :: 128
VM_CALL_STACK_MAX_SIZE :: 1024

Op :: enum u8 {
	Halt,
	Load_Const,
	Neg,
	Add,
	Sub,
	If_False_Goto,
	Goto,
	Less,
	Eq,
	Load_One,
	Set_Local,
	Get_Local,
	Call,
	Return,
	I2F,
	F2I, // (truncates toward zero)
	// Calls a builtin from the fixed Intrinsic_Id table (immediate operand).
	// Unlike .Call to a Native_Function, intrinsics are part of minivm's
	// own trusted/audited code.
	Intrinsic,
	New_Array, // pops the top `imm` stack values, builds an array from them
	Array_Get, // pop index (top), array; push element
	Array_Set, // pop value (top), index, array; push (possibly new) array ref
	New_Object, // pops `imm` (key, value) pairs (2*imm stack values)
	Get_Field, // pop key (top), object; push field value
	Set_Field, // pop value (top), key, object; push (possibly new) object ref
	Bit_And,
	Bit_Or,
	Bit_Xor,
	Shl,
	Shr,
}

Intrinsic_Id :: enum i16 {
	Abs,
	Min,
	Max,
	Len, // String.length, Object.count, or Array.length
}


// TODO: this instruction set is still in progress. We don't really need the r variant for now.
// I have some ideas how to pack multiple instructions together were this can be useful.
Instruction :: struct #raw_union {
	raw: u32,

	// Variant 1: Packed struct (1 + 1 + 1 + 1 = 4 bytes)
	r:   struct #packed {
		op:           Op,
		rd, rs1, rs2: u8,
	},

	// Variant 2: Packed struct (1 + 1 + 2 = 4 bytes)
	i:   struct #packed {
		op:  Op,
		rd:  u8,
		imm: i16,
	},

	// Variant 3: Bit-field (8 bits + 24 bits = 32 bits / 4 bytes)
	j:   bit_field u32 {
		op:     Op  | 8, // First 8 bits
		offset: i32 | 24, // Next 24 bits (Odin handles sign extension automatically!)
	},
}

Mini_Vm_Error :: enum {
	None,
	Unknown_Error,
	Illegal_Access,
	Runtime_Error,
	Integer_Overflow,
	System_Error,
	Cpu_Limit_Exceeded,
	Illegal_Instruction,
}

Value_Tag :: enum {
	Uninitialized,
	Integer,
	Boolean,
	String,
	Function,
	Native_Function,
	Object,
	Float,
	Array,
}

Mini_Vm_String :: struct {
	data:   ^byte,
	length: int,
}

Mini_Vm_Function :: struct {
	arity:  int,
	offset: u32,
}

// Separate-chaining hash map, adapted from ../vm/vm.odin's Vm_Object.
Mini_Vm_Object_Entry :: struct {
	key:   ^Mini_Vm_String,
	value: Value,
	next:  ^Mini_Vm_Object_Entry,
}

Mini_Vm_Object :: struct {
	immutable: bool,
	count:     int,
	buckets:   []^Mini_Vm_Object_Entry,
}

// Fixed-length, contiguous. length == len(data) since arrays don't grow
// in this iteration; kept as a separate field so a future push/append
// can grow `data`'s capacity ahead of `length` without a struct change.
Mini_Vm_Array :: struct {
	immutable: bool,
	length:    int,
	data:      []Value,
}

OBJECT_INITIAL_BUCKETS :: 8
// Shared depth budget for Object and Array recursive clone/traversal, so
// a mixed graph (array of objects of arrays...) is bounded once, not
// double-budgeted per composite type. Also what stops a cyclic value
// (obj.self = obj, arr[0] = arr) from overflowing the host's call stack.
COMPOSITE_CLONE_MAX_DEPTH :: 32

// FNV-1a.
mini_vm_string_hash :: proc(s: ^Mini_Vm_String) -> u64 {
	h: u64 = 0xcbf29ce484222325
	if s.data != nil && s.length > 0 {
		bytes := mem.slice_ptr(s.data, s.length)
		for b in bytes {
			h ~= u64(b)
			h *= 0x100000001b3
		}
	}
	return h
}

NATIVE_CALL_ARENA_MAX :: 64 * mem.Kilobyte

Limited_Writer :: struct {
	target:  io.Stream,
	limit:   int,
	written: int,
}

limited_write :: proc(stream_data: rawptr, byte_slice: []u8) -> (n: int, err: io.Error) {
	lw := (^Limited_Writer)(stream_data)

	if lw.written >= lw.limit {
		return 0, .EOF
	}

	available := lw.limit - lw.written
	to_write := len(byte_slice)

	if to_write > available {
		to_write = available
		err = .EOF
	}

	written_now, target_err := io.write(lw.target, byte_slice[:to_write])
	lw.written += written_now

	if target_err != .None do return written_now, target_err
	return written_now, err
}

make_limited_stream :: proc(lw: ^Limited_Writer) -> io.Stream {
	s: io.Stream
	s.data = lw
	s.procedure = proc(
		stream_data: rawptr,
		mode: io.Stream_Mode,
		p: []u8,
		offset: i64,
		whence: io.Seek_From,
	) -> (
		n: i64,
		err: io.Error,
	) {
		if mode == .Write {
			bytes_written, write_err := limited_write(stream_data, p)
			return i64(bytes_written), write_err
		}
		return 0, .Empty
	}
	return s
}

// Passed to a native function for the duration of a single call. It has
// no reference to Mini_Vm.
//
// `allocator` is backed by Mini_Vm.native_arena, a single fixed-size
// arena allocated once in vm_init and reset (never reallocated) before
// every native call.
//
// `stdout` is always the VM's stdout_limiter stream, never the raw
// stdout the host configured.
Native_Context :: struct {
	allocator: mem.Allocator,
	stdout:    io.Stream,
}

Native_Proc :: #type proc(ctx: ^Native_Context, args: []Value) -> (result: Value, ok: bool)

Mini_Vm_Native_Function :: struct {
	arity:    int,
	// index:    u32, // we can standardize to either int or u32
	proc_ptr: Native_Proc,
}

Value :: struct {
	tag:   Value_Tag,
	value: struct #raw_union {
		boolean:   bool,
		float:     f64,
		integer:   i64,
		string:    ^Mini_Vm_String,
		fn:        Mini_Vm_Function,
		native_fn: ^Mini_Vm_Native_Function,
		object:    ^Mini_Vm_Object,
		array:     ^Mini_Vm_Array,
	},
}

Stack_Frame :: struct {
	operand_stack:  [VM_OPERAND_STACK_MAX_SIZE]Value,
	osp:            int,
	locals:         [VM_OPERAND_STACK_MAX_SIZE]Value,
	prev:           ^Stack_Frame,
	return_address: int,
}

Mini_Vm :: struct {
	ip:                int,
	ic:                int, // total number of instructions executed
	cpu_max:           int, // execute_step traps once ic reaches this
	bytecode:          []Instruction,
	constpool:         []Value,
	// Fixed pool of VM_CALL_STACK_MAX_SIZE+1 frames (indices 0..depth),
	// allocated once at vm_init. Call/Return index into it by
	// stack_depth instead of allocating a fresh frame per call.
	frames:            []Stack_Frame,
	current_frame:     ^Stack_Frame,
	stack_depth:       int,
	halted:            bool,
	exit_code:         int,
	error:             Mini_Vm_Error,
	error_location:    runtime.Source_Code_Location,
	allocator:         mem.Allocator,
	debug_tracing:     bool,
	debug_log:         [dynamic]Instruction,
	// Wrapped by stdout_limiter
	stdout:            io.Stream,
	stdout_limiter:    Limited_Writer,
	arena:             mem.Arena,
	native_arena:      mem.Arena,
	// Allocator used to obtain both arenas' backing buffers. Only used by
	// vm_destroy to release them in one go.
	backing_allocator: mem.Allocator,
}

Mini_Vm_Config :: struct {
	mem_max:         u32,
	cpu_max:         u32,
	// Size of the reusable native-call scratch arena (Native_Context).
	native_call_max: u32,
	// Cumulative byte cap on everything written to stdout for the whole
	// life of the VM (see stdout_limiter). Enforced VM-side, so no native
	// function can write past it regardless of how it writes.
	stdout_max:      u32,
	// we could potentialy limit stack size here too, but leave it for now.
}

DEFAULT_VM_MEM_MAX :: 1 * mem.Megabyte
DEFAULT_VM_STDOUT_MAX :: 64 * mem.Kilobyte
DEFAULT_VM_CPU_MAX :: 1_000_000

vm_init :: proc(
	v: ^Mini_Vm,
	conf: Mini_Vm_Config,
	backing_allocator := context.allocator,
) -> bool {
	mem_max := conf.mem_max
	if mem_max == 0 {
		mem_max = DEFAULT_VM_MEM_MAX
	}
	native_call_max := conf.native_call_max
	if native_call_max == 0 {
		native_call_max = NATIVE_CALL_ARENA_MAX
	}
	stdout_max := conf.stdout_max
	if stdout_max == 0 {
		stdout_max = DEFAULT_VM_STDOUT_MAX
	}
	cpu_max := conf.cpu_max
	if cpu_max == 0 {
		cpu_max = DEFAULT_VM_CPU_MAX
	}

	buf := make([]byte, int(mem_max), backing_allocator)
	if buf == nil {
		return false
	}

	native_buf := make([]byte, int(native_call_max), backing_allocator)
	if native_buf == nil {
		delete(buf, backing_allocator)
		return false
	}

	frames := make([]Stack_Frame, VM_CALL_STACK_MAX_SIZE + 1, backing_allocator)
	if frames == nil {
		delete(buf, backing_allocator)
		delete(native_buf, backing_allocator)
		return false
	}

	mem.arena_init(&v.arena, buf)
	v.allocator = mem.arena_allocator(&v.arena)
	mem.arena_init(&v.native_arena, native_buf)
	v.backing_allocator = backing_allocator
	v.stdout_limiter = Limited_Writer {
		limit = int(stdout_max),
	}
	v.cpu_max = int(cpu_max)
	v.frames = frames
	v.current_frame = &v.frames[0]

	return true
}

// Releases both VM arenas in one shot. This is the only place any
// VM-owned memory (including native-call scratch memory) is ever freed.
// Every pointer/value obtained from this VM (frames, strings, native
// function records, ...) becomes invalid the instant this returns; none
// of them may be freed individually before or instead of this call.
vm_destroy :: proc(v: ^Mini_Vm) {
	if v.arena.data == nil {
		return
	}
	delete(v.arena.data, v.backing_allocator)
	delete(v.native_arena.data, v.backing_allocator)
	delete(v.frames, v.backing_allocator)
	v.arena = {}
	v.native_arena = {}
	v.frames = nil
	v.allocator = {}
	v.current_frame = nil
}

// The single, centralized allocation entry point used everywhere.
// Callers must never free the returned
// pointer individually: it lives exactly as long as the arena backing
// `allocator` does.
vm_alloc :: proc(allocator: mem.Allocator, $T: typeid) -> (^T, bool) {
	ptr, err := new(T, allocator)
	if err != .None || ptr == nil {
		return nil, false
	}
	return ptr, true
}

vm_alloc_bytes :: proc(allocator: mem.Allocator, size: int) -> ([]byte, bool) {
	if size < 0 {
		return nil, false
	}
	if size == 0 {
		return {}, true
	}

	data, err := mem.alloc_bytes(size, mem.DEFAULT_ALIGNMENT, allocator)
	if err != .None || data == nil {
		return nil, false
	}
	return data, true
}

// Same as vm_alloc/vm_alloc_bytes, for typed slices.
vm_alloc_slice :: proc(allocator: mem.Allocator, $T: typeid, count: int) -> ([]T, bool) {
	if count < 0 {
		return nil, false
	}
	if count == 0 {
		return {}, true
	}

	data, err := make([]T, count, allocator)
	if err != .None || data == nil {
		return nil, false
	}
	return data, true
}


// Deep clone for moving values across boundaries. We never allow guest VM code
// access memory from host. This happens mainly where we move values from native
// code to guest and vice versa.
clone_value :: proc(value: Value, allocator: mem.Allocator, depth := 0) -> (Value, bool) {
	switch value.tag {
	case .Uninitialized:
		return Value{}, true
	case .Integer:
		return Value{.Integer, {integer = value.value.integer}}, true
	case .Float:
		return Value{.Float, {float = value.value.float}}, true
	case .Boolean:
		return Value{.Boolean, {boolean = value.value.boolean}}, true
	case .String:
		str_cpy, ok := clone_raw_string(value.value.string, allocator)
		if !ok do return Value{}, false
		return Value{.String, {string = str_cpy}}, true
	case .Function:
		return Value{.Function, {fn = value.value.fn}}, true
	case .Native_Function:
		return Value{}, false
	case .Object:
		obj_cpy, ok := vm_object_clone(value.value.object, allocator, depth + 1)
		if !ok do return Value{}, false
		return Value{.Object, {object = obj_cpy}}, true
	case .Array:
		arr_cpy, ok := vm_array_clone(value.value.array, allocator, depth + 1)
		if !ok do return Value{}, false
		return Value{.Array, {array = arr_cpy}}, true
	}

	return Value{}, false
}

// Convenience wrapper for the common case of copying a value into the
// VM's own long-lived arena.
deep_copy_value :: proc(v: ^Mini_Vm, value_to_copy: Value) -> (Value, bool) {
	return clone_value(value_to_copy, v.allocator)
}


// Builtins
vm_print :: proc(ctx: ^Native_Context, args: []Value) -> (Value, bool) {
	for arg, i in args {
		#partial switch arg.tag {
		case .Integer:
			fmt.wprintf(ctx.stdout, "%d", arg.value.integer)
		case .Float:
			fmt.wprintf(ctx.stdout, "%f", arg.value.float)
		case .Boolean:
			fmt.wprintf(ctx.stdout, "%t", arg.value.boolean)
		case .String:
			fmt.wprintf(ctx.stdout, "%s", mini_vm_string_to_string(arg.value.string))
		}

		if i < len(args) - 1 {
			fmt.wprint(ctx.stdout, " ")
		}
	}
	fmt.wprintln(ctx.stdout)
	return {tag = .Uninitialized}, true
}

vm_i64 :: proc(v: i64) -> Value {
	return {tag = .Integer, value = {integer = v}}
}
vm_f64 :: proc(v: f64) -> Value {
	return {tag = .Float, value = {float = v}}
}
vm_bool :: proc(v: bool) -> Value {
	return {tag = .Boolean, value = {boolean = v}}
}

// Every complex value below is allocated exclusively through
// vm_alloc/vm_alloc_bytes. None of them have (or need) a matching free
// function: they live until whichever arena backs their allocator is
// torn down as a whole (vm_destroy for VM-owned values, the end of a
// native call for Native_Context-owned ones).

// The single place a Mini_Vm_String (header + bytes) is ever
// constructed, parameterized by allocator so it works identically for
// VM-owned strings and Native_Context scratch strings.
alloc_string :: proc(s: string, allocator: mem.Allocator) -> (^Mini_Vm_String, bool) {
	mvs, ok := vm_alloc(allocator, Mini_Vm_String)
	if !ok do return nil, false

	mvs.length = len(s)

	if mvs.length > 0 {
		data, ok2 := vm_alloc_bytes(allocator, mvs.length)
		if !ok2 do return nil, false
		mvs.data = raw_data(data)
		mem.copy(mvs.data, raw_data(s), mvs.length)
	}

	return mvs, true
}
clone_raw_string :: proc(
	src: ^Mini_Vm_String,
	allocator: mem.Allocator,
) -> (
	^Mini_Vm_String,
	bool,
) {
	return alloc_string(mini_vm_string_to_string(src), allocator)
}

vm_raw_string :: proc(v: ^Mini_Vm, s: string) -> (^Mini_Vm_String, bool) {
	return alloc_string(s, v.allocator)
}
vm_raw_string_copy :: proc(v: ^Mini_Vm, src: ^Mini_Vm_String) -> (^Mini_Vm_String, bool) {
	return clone_raw_string(src, v.allocator)
}

vm_string :: proc(v: ^Mini_Vm, s: string) -> (Value, bool) {
	mvs, ok := alloc_string(s, v.allocator)
	if !ok do return {}, false
	return {.String, {string = mvs}}, true
}
mini_vm_string_to_string :: proc(s: ^Mini_Vm_String) -> string {
	if s.data == nil || s.length <= 0 do return ""
	return string(mem.slice_ptr(s.data, s.length))
}
mini_vm_string_equal :: proc(a: ^Mini_Vm_String, b: ^Mini_Vm_String) -> bool {
	if a == nil || b == nil do return false
	if a.length != b.length do return false
	if a.length == 0 do return true
	return mem.compare_byte_ptrs(a.data, b.data, a.length) == 0
}

// --- Object: separate-chaining hash map ---------------------------------

vm_object_new :: proc(allocator: mem.Allocator) -> (^Mini_Vm_Object, bool) {
	o, ok := vm_alloc(allocator, Mini_Vm_Object)
	if !ok do return nil, false

	buckets, ok2 := vm_alloc_slice(allocator, ^Mini_Vm_Object_Entry, OBJECT_INITIAL_BUCKETS)
	if !ok2 do return nil, false
	o.buckets = buckets

	return o, true
}

// Deep-clones an object, including every key and value, so the clone
// never shares a pointer with the source.
vm_object_clone :: proc(
	obj: ^Mini_Vm_Object,
	allocator: mem.Allocator,
	depth := 0,
) -> (
	^Mini_Vm_Object,
	bool,
) {
	if obj == nil || depth > COMPOSITE_CLONE_MAX_DEPTH {
		return nil, false
	}

	cl, ok := vm_alloc(allocator, Mini_Vm_Object)
	if !ok do return nil, false
	cl.immutable = false

	new_buckets, ok2 := vm_alloc_slice(allocator, ^Mini_Vm_Object_Entry, len(obj.buckets))
	if !ok2 do return nil, false

	for head in obj.buckets {
		for entry := head; entry != nil; entry = entry.next {
			key_cpy, ok3 := clone_raw_string(entry.key, allocator)
			if !ok3 do return nil, false
			val_cpy, ok4 := clone_value(entry.value, allocator, depth)
			if !ok4 do return nil, false

			node, ok5 := vm_alloc(allocator, Mini_Vm_Object_Entry)
			if !ok5 do return nil, false
			node.key = key_cpy
			node.value = val_cpy

			idx := int(mini_vm_string_hash(key_cpy) % u64(len(new_buckets)))
			node.next = new_buckets[idx]
			new_buckets[idx] = node
			cl.count += 1
		}
	}

	cl.buckets = new_buckets
	return cl, true
}

vm_object_find_entry :: proc(
	obj: ^Mini_Vm_Object,
	key: ^Mini_Vm_String,
) -> (
	^Mini_Vm_Object_Entry,
	bool,
) {
	if len(obj.buckets) == 0 do return nil, false

	idx := int(mini_vm_string_hash(key) % u64(len(obj.buckets)))
	entry := obj.buckets[idx]
	for entry != nil {
		if mini_vm_string_equal(entry.key, key) {
			return entry, true
		}
		entry = entry.next
	}
	return nil, false
}

// Doubles the bucket index and re-links existing entries by pointer.
vm_object_grow :: proc(o: ^Mini_Vm_Object, allocator: mem.Allocator) -> bool {
	new_buckets, ok := vm_alloc_slice(allocator, ^Mini_Vm_Object_Entry, len(o.buckets) * 2)
	if !ok do return false

	for head in o.buckets {
		entry := head
		for entry != nil {
			next := entry.next // save before relinking entry.next below
			idx := int(mini_vm_string_hash(entry.key) % u64(len(new_buckets)))
			entry.next = new_buckets[idx]
			new_buckets[idx] = entry
			entry = next
		}
	}

	o.buckets = new_buckets
	return true
}

// obj is a pointer to the slot holding the object pointer, so COW can
// repoint just that slot at the clone.
vm_object_set :: proc(
	obj: ^^Mini_Vm_Object,
	key: ^Mini_Vm_String,
	value: Value,
	allocator: mem.Allocator,
) -> bool {
	if obj == nil || obj^ == nil || key == nil do return false

	o := obj^
	publish := false

	// Immutable literal: mutate a local clone, publish only on success.
	if o.immutable {
		clone, ok := vm_object_clone(o, allocator)
		if !ok do return false
		o = clone
		publish = true
	}

	if entry, found := vm_object_find_entry(o, key); found {
		entry.value = value
		if publish do obj^ = o
		return true
	}

	// Grow before inserting so the new entry is never placed into an
	// index that immediately needs to be rehashed again.
	if o.count + 1 > len(o.buckets) {
		if !vm_object_grow(o, allocator) do return false
	}

	node, ok := vm_alloc(allocator, Mini_Vm_Object_Entry)
	if !ok do return false
	node.key = key
	node.value = value

	idx := int(mini_vm_string_hash(key) % u64(len(o.buckets)))
	node.next = o.buckets[idx]
	o.buckets[idx] = node
	o.count += 1

	if publish do obj^ = o
	return true
}

vm_object_value :: proc(o: ^Mini_Vm_Object) -> Value {
	return {tag = .Object, value = {object = o}}
}

// --- Array: fixed-length, contiguous ------------------------------------

vm_array_new :: proc(allocator: mem.Allocator, length: int) -> (^Mini_Vm_Array, bool) {
	if length < 0 do return nil, false

	a, ok := vm_alloc(allocator, Mini_Vm_Array)
	if !ok do return nil, false

	data, ok2 := vm_alloc_slice(allocator, Value, length)
	if !ok2 do return nil, false

	a.length = length
	a.data = data
	return a, true
}

// Deep-clones an array, including every element, so the clone never
// shares a pointer with the source.
vm_array_clone :: proc(
	arr: ^Mini_Vm_Array,
	allocator: mem.Allocator,
	depth := 0,
) -> (
	^Mini_Vm_Array,
	bool,
) {
	if arr == nil || depth > COMPOSITE_CLONE_MAX_DEPTH {
		return nil, false
	}

	cl, ok := vm_array_new(allocator, arr.length)
	if !ok do return nil, false

	for i in 0 ..< arr.length {
		val_cpy, ok2 := clone_value(arr.data[i], allocator, depth)
		if !ok2 do return nil, false
		cl.data[i] = val_cpy
	}

	return cl, true
}

vm_array_get :: proc(arr: ^Mini_Vm_Array, index: int) -> (Value, bool) {
	if arr == nil || index < 0 || index >= arr.length {
		return Value{}, false
	}
	return arr.data[index], true
}

vm_array_set :: proc(
	arr: ^^Mini_Vm_Array,
	index: int,
	value: Value,
	allocator: mem.Allocator,
) -> bool {
	if arr == nil || arr^ == nil do return false

	a := arr^
	if index < 0 || index >= a.length do return false

	if a.immutable {
		clone, ok := vm_array_clone(a, allocator)
		if !ok do return false
		a = clone
		arr^ = a
	}

	a.data[index] = value
	return true
}

vm_array_value :: proc(a: ^Mini_Vm_Array) -> Value {
	return {tag = .Array, value = {array = a}}
}

vm_fn :: proc(arity: int, offset: u32) -> Value {
	return {tag = .Function, value = {fn = {arity, offset}}}
}
vm_native_fn :: proc(v: ^Mini_Vm, arity: int, proc_ptr: Native_Proc) -> (Value, bool) {
	f, ok := vm_alloc(v.allocator, Mini_Vm_Native_Function)
	if !ok do return {}, false
	f.arity = arity
	f.proc_ptr = proc_ptr
	return {tag = .Native_Function, value = {native_fn = f}}, true
}

// --- Native_Context API -----------------------------------------------
// The only operations a native function has available. Neither touches
// the VM: both allocate from / write to whatever ctx already holds.

// The only way for a native function to build a new string value. It is
// allocated in ctx's disposable scratch arena; if it ends up in the
// return value, the interpreter clones it into the VM's own arena on the
// way out (see the Call opcode), so the native function never needs to
// know about, or touch, v.allocator.
native_new_string :: proc(ctx: ^Native_Context, s: string) -> (Value, bool) {
	mvs, ok := alloc_string(s, ctx.allocator)
	if !ok do return {}, false
	return {.String, {string = mvs}}, true
}

// The only sanctioned way for a native function to produce output. Always
// goes through ctx.stdout, never the process's real stdout.
native_write :: proc(ctx: ^Native_Context, data: []byte) -> bool {
	n, err := io.write(ctx.stdout, data)
	return err == .None && n == len(data)
}

compile_halt :: proc() -> Instruction {
	return Instruction{r = {op = .Halt}}
}
compile_lc :: proc(idx: i16) -> Instruction {
	return Instruction{i = {op = .Load_Const, imm = idx}}
}
compile_neg :: proc() -> Instruction {
	return Instruction{r = {op = .Neg}}
}
compile_add :: proc() -> Instruction {
	return Instruction{r = {op = .Add}}
}
compile_sub :: proc() -> Instruction {
	return Instruction{r = {op = .Sub}}
}
compile_i2f :: proc() -> Instruction {
	return Instruction{r = {op = .I2F}}
}
compile_f2i :: proc() -> Instruction {
	return Instruction{r = {op = .F2I}}
}
compile_intrinsic :: proc(id: Intrinsic_Id) -> Instruction {
	return Instruction{i = {op = .Intrinsic, imm = i16(id)}}
}
compile_new_array :: proc(n: i16) -> Instruction {
	return Instruction{i = {op = .New_Array, imm = n}}
}
compile_array_get :: proc() -> Instruction {
	return Instruction{r = {op = .Array_Get}}
}
compile_array_set :: proc() -> Instruction {
	return Instruction{r = {op = .Array_Set}}
}
compile_new_object :: proc(n_pairs: i16) -> Instruction {
	return Instruction{i = {op = .New_Object, imm = n_pairs}}
}
compile_get_field :: proc() -> Instruction {
	return Instruction{r = {op = .Get_Field}}
}
compile_set_field :: proc() -> Instruction {
	return Instruction{r = {op = .Set_Field}}
}
compile_bit_and :: proc() -> Instruction {
	return Instruction{r = {op = .Bit_And}}
}
compile_bit_or :: proc() -> Instruction {
	return Instruction{r = {op = .Bit_Or}}
}
compile_bit_xor :: proc() -> Instruction {
	return Instruction{r = {op = .Bit_Xor}}
}
compile_shl :: proc() -> Instruction {
	return Instruction{r = {op = .Shl}}
}
compile_shr :: proc() -> Instruction {
	return Instruction{r = {op = .Shr}}
}
compile_less :: proc() -> Instruction {
	return Instruction{r = {op = .Less}}
}
compile_eq :: proc() -> Instruction {
	return Instruction{r = {op = .Eq}}
}
compile_ifg :: proc(offset: i32) -> Instruction {
	return {j = {op = Op.If_False_Goto, offset = offset}}
}
compile_goto :: proc(offset: i32) -> Instruction {
	return {j = {op = Op.Goto, offset = offset}}
}
compile_setl :: proc(idx: i16) -> Instruction {
	return {i = {op = .Set_Local, imm = idx}}
}
compile_getl :: proc(idx: i16) -> Instruction {
	return {i = {op = .Get_Local, imm = idx}}
}
compile_call :: proc() -> Instruction {
	return {i = {op = .Call}}
}
compile_ret :: proc() -> Instruction {
	return Instruction{i = {op = .Return}}
}
trap :: proc(v: ^Mini_Vm, reason: Mini_Vm_Error, exit_code: int, location := #caller_location) {
	v.halted = true
	v.error = reason
	v.exit_code = exit_code
	v.error_location = location
}
push_operand_stack :: proc(v: ^Stack_Frame, value: Value) -> bool {
	if v.osp >= VM_OPERAND_STACK_MAX_SIZE || v.osp < 0 {
		return false
	}
	v.operand_stack[v.osp] = value
	v.osp += 1
	return true
}
pop_operand_stack :: proc(v: ^Stack_Frame) -> (Value, bool) {
	if v.osp >= VM_OPERAND_STACK_MAX_SIZE || v.osp <= 0 {
		return {}, false
	}
	v.osp -= 1
	return v.operand_stack[v.osp], true
}

print_debug_log :: proc(v: ^Mini_Vm) {
	for i in v.debug_log {
		e, _ := fmt.enum_value_to_string(i.i.op)
		fmt.println(e)
	}
}

execute_step :: proc(v: ^Mini_Vm) {
	if v.ip >= len(v.bytecode) {
		trap(v, .Illegal_Access, -127)
		return
	}

	// Every opcode costs exactly 1 unit of fuel; once ic reaches cpu_max,
	// no further instruction is executed.
	if v.ic >= v.cpu_max {
		trap(v, .Cpu_Limit_Exceeded, -127)
		return
	}

	ins := v.bytecode[v.ip]
	if v.debug_tracing {
		append(&v.debug_log, ins)
	}
	v.ip += 1
	v.ic += 1

	#partial switch ins.i.op {
	case .Halt:
		v.halted = true
	case .Load_Const:
		idx := ins.i.imm

		if idx < 0 || int(idx) >= len(v.constpool) {
			trap(v, .Illegal_Access, -127)
			return
		}

		if !push_operand_stack(v.current_frame, v.constpool[idx]) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Add:
		o2, e2 := pop_operand_stack(v.current_frame) // Right operand (top of stack)
		o1, e1 := pop_operand_stack(v.current_frame) // Left operand

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}

		result: Value
		switch {
		case o1.tag == .Integer && o2.tag == .Integer:
			result = Value{.Integer, {integer = o1.value.integer + o2.value.integer}}
		case o1.tag == .Float && o2.tag == .Float:
			result = Value{.Float, {float = o1.value.float + o2.value.float}}
		case:
			trap(v, .Runtime_Error, -127)
			return
		}

		if !push_operand_stack(v.current_frame, result) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Sub:
		o2, e2 := pop_operand_stack(v.current_frame) // Right operand (top of stack)
		o1, e1 := pop_operand_stack(v.current_frame) // Left operand

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}

		result: Value
		switch {
		case o1.tag == .Integer && o2.tag == .Integer:
			result = Value{.Integer, {integer = o1.value.integer - o2.value.integer}}
		case o1.tag == .Float && o2.tag == .Float:
			result = Value{.Float, {float = o1.value.float - o2.value.float}}
		case:
			trap(v, .Runtime_Error, -127)
			return
		}

		if !push_operand_stack(v.current_frame, result) {
			trap(v, .Runtime_Error, -127)
			return
		}

	case .Neg:
		o, e := pop_operand_stack(v.current_frame)
		if !e {
			trap(v, .Illegal_Access, -127)
			return
		}
		result: Value
		switch {
		case o.tag == .Integer:
			// Negating I64_MIN overflows i64.
			if o.value.integer == I64_MIN {
				trap(v, .Integer_Overflow, -127)
				return
			}
			result = Value{.Integer, {integer = -o.value.integer}}
		case o.tag == .Float:
			result = Value{.Float, {float = -o.value.float}}
		case:
			trap(v, .Runtime_Error, -127)
			return
		}
		if !push_operand_stack(v.current_frame, result) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .I2F:
		o, e := pop_operand_stack(v.current_frame)
		if !e {
			trap(v, .Illegal_Access, -127)
			return
		}
		if o.tag != .Integer {
			trap(v, .Runtime_Error, -127)
			return
		}
		if !push_operand_stack(v.current_frame, Value{.Float, {float = f64(o.value.integer)}}) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .F2I:
		o, e := pop_operand_stack(v.current_frame)
		if !e {
			trap(v, .Illegal_Access, -127)
			return
		}
		if o.tag != .Float {
			trap(v, .Runtime_Error, -127)
			return
		}

		f := o.value.float
		// f != f catches NaN. Bounds are checked explicitly (rather than
		// relying on whatever the f64->i64 conversion does out-of-range)
		// so untrusted bytecode can't turn a cast into undefined behavior.
		if f != f || f < F2I_MIN || f >= F2I_MAX {
			trap(v, .Runtime_Error, -127)
			return
		}
		if !push_operand_stack(v.current_frame, Value{.Integer, {integer = i64(f)}}) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Intrinsic:
		id := ins.i.imm
		if id < 0 || int(id) >= len(Intrinsic_Id) {
			trap(v, .Illegal_Access, -127)
			return
		}

		switch Intrinsic_Id(id) {
		case .Abs:
			o, e := pop_operand_stack(v.current_frame)
			if !e {
				trap(v, .Illegal_Access, -127)
				return
			}

			result: Value
			switch {
			case o.tag == .Integer:
				// I64_MIN has no positive i64 counterpart
				if o.value.integer == I64_MIN {
					trap(v, .Integer_Overflow, -127)
					return
				}
				n := o.value.integer
				if n < 0 {
					n = -n
				}
				result = Value{.Integer, {integer = n}}
			case o.tag == .Float:
				f := o.value.float
				if f < 0 {
					f = -f
				}
				result = Value{.Float, {float = f}}
			case:
				trap(v, .Runtime_Error, -127)
				return
			}

			if !push_operand_stack(v.current_frame, result) {
				trap(v, .Runtime_Error, -127)
				return
			}
		case .Min, .Max:
			o2, e2 := pop_operand_stack(v.current_frame)
			o1, e1 := pop_operand_stack(v.current_frame)
			if !e1 || !e2 {
				trap(v, .Illegal_Access, -127)
				return
			}

			result: Value
			want_min := Intrinsic_Id(id) == .Min
			switch {
			case o1.tag == .Integer && o2.tag == .Integer:
				a, b := o1.value.integer, o2.value.integer
				if (want_min && a < b) || (!want_min && a > b) {
					result = o1
				} else {
					result = o2
				}
			case o1.tag == .Float && o2.tag == .Float:
				a, b := o1.value.float, o2.value.float
				if (want_min && a < b) || (!want_min && a > b) {
					result = o1
				} else {
					result = o2
				}
			case:
				trap(v, .Runtime_Error, -127)
				return
			}

			if !push_operand_stack(v.current_frame, result) {
				trap(v, .Runtime_Error, -127)
				return
			}
		case .Len:
			o, e := pop_operand_stack(v.current_frame)
			if !e {
				trap(v, .Illegal_Access, -127)
				return
			}

			n: i64
			#partial switch o.tag {
			case .String:
				n = i64(o.value.string.length)
			case .Object:
				n = i64(o.value.object.count)
			case .Array:
				n = i64(o.value.array.length)
			case:
				trap(v, .Runtime_Error, -127)
				return
			}

			if !push_operand_stack(v.current_frame, vm_i64(n)) {
				trap(v, .Runtime_Error, -127)
				return
			}
		}
	case .New_Array:
		n := int(ins.i.imm)
		if n < 0 || n > v.current_frame.osp {
			trap(v, .Runtime_Error, -127)
			return
		}

		arr, ok := vm_array_new(v.allocator, n)
		if !ok {
			trap(v, .Runtime_Error, -127)
			return
		}

		start := v.current_frame.osp - n
		for i in 0 ..< n {
			arr.data[i] = v.current_frame.operand_stack[start + i]
		}
		v.current_frame.osp -= n

		if !push_operand_stack(v.current_frame, vm_array_value(arr)) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Array_Get:
		idx_v, e2 := pop_operand_stack(v.current_frame) // index (top of stack)
		arr_v, e1 := pop_operand_stack(v.current_frame) // array

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if arr_v.tag != .Array || idx_v.tag != .Integer {
			trap(v, .Runtime_Error, -127)
			return
		}

		elem, ok := vm_array_get(arr_v.value.array, int(idx_v.value.integer))
		if !ok {
			trap(v, .Illegal_Access, -127)
			return
		}

		if !push_operand_stack(v.current_frame, elem) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Array_Set:
		val, e3 := pop_operand_stack(v.current_frame) // value (top of stack)
		idx_v, e2 := pop_operand_stack(v.current_frame) // index
		arr_v, e1 := pop_operand_stack(v.current_frame) // array

		if !e1 || !e2 || !e3 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if arr_v.tag != .Array || idx_v.tag != .Integer {
			trap(v, .Runtime_Error, -127)
			return
		}

		arr := arr_v.value.array
		if !vm_array_set(&arr, int(idx_v.value.integer), val, v.allocator) {
			trap(v, .Illegal_Access, -127)
			return
		}

		// Push the (possibly cloned, if the array was immutable) array
		// reference back so the compiler can re-store it into whatever
		// variable held the original reference.
		if !push_operand_stack(v.current_frame, vm_array_value(arr)) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .New_Object:
		n := int(ins.i.imm) // number of (key, value) pairs
		total := n * 2
		if n < 0 || total > v.current_frame.osp {
			trap(v, .Runtime_Error, -127)
			return
		}

		obj, ok := vm_object_new(v.allocator)
		if !ok {
			trap(v, .Runtime_Error, -127)
			return
		}

		start := v.current_frame.osp - total
		for i in 0 ..< n {
			key_v := v.current_frame.operand_stack[start + i * 2]
			val_v := v.current_frame.operand_stack[start + i * 2 + 1]
			if key_v.tag != .String {
				trap(v, .Runtime_Error, -127)
				return
			}
			if !vm_object_set(&obj, key_v.value.string, val_v, v.allocator) {
				trap(v, .Runtime_Error, -127)
				return
			}
		}
		v.current_frame.osp -= total

		if !push_operand_stack(v.current_frame, vm_object_value(obj)) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Get_Field:
		key_v, e2 := pop_operand_stack(v.current_frame) // key (top of stack)
		obj_v, e1 := pop_operand_stack(v.current_frame) // object

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if obj_v.tag != .Object || key_v.tag != .String {
			trap(v, .Runtime_Error, -127)
			return
		}

		entry, found := vm_object_find_entry(obj_v.value.object, key_v.value.string)
		if !found {
			trap(v, .Illegal_Access, -127)
			return
		}

		if !push_operand_stack(v.current_frame, entry.value) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Set_Field:
		val, e3 := pop_operand_stack(v.current_frame) // value (top of stack)
		key_v, e2 := pop_operand_stack(v.current_frame) // key
		obj_v, e1 := pop_operand_stack(v.current_frame) // object

		if !e1 || !e2 || !e3 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if obj_v.tag != .Object || key_v.tag != .String {
			trap(v, .Runtime_Error, -127)
			return
		}

		obj := obj_v.value.object
		if !vm_object_set(&obj, key_v.value.string, val, v.allocator) {
			trap(v, .Runtime_Error, -127)
			return
		}

		// Push the (possibly cloned, if the object was immutable) object
		// reference back, same reasoning as Array_Set.
		if !push_operand_stack(v.current_frame, vm_object_value(obj)) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Bit_And:
		b, e2 := pop_operand_stack(v.current_frame) // Right operand
		a, e1 := pop_operand_stack(v.current_frame) // Left operand

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if a.tag != .Integer || b.tag != .Integer {
			trap(v, .Runtime_Error, -127)
			return
		}

		if !push_operand_stack(
			v.current_frame,
			Value{.Integer, {integer = a.value.integer & b.value.integer}},
		) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Bit_Or:
		b, e2 := pop_operand_stack(v.current_frame) // Right operand
		a, e1 := pop_operand_stack(v.current_frame) // Left operand

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if a.tag != .Integer || b.tag != .Integer {
			trap(v, .Runtime_Error, -127)
			return
		}

		if !push_operand_stack(
			v.current_frame,
			Value{.Integer, {integer = a.value.integer | b.value.integer}},
		) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Bit_Xor:
		b, e2 := pop_operand_stack(v.current_frame) // Right operand
		a, e1 := pop_operand_stack(v.current_frame) // Left operand

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if a.tag != .Integer || b.tag != .Integer {
			trap(v, .Runtime_Error, -127)
			return
		}

		if !push_operand_stack(
			v.current_frame,
			Value{.Integer, {integer = a.value.integer ~ b.value.integer}},
		) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Shl:
		b, e2 := pop_operand_stack(v.current_frame) // shift amount (top of stack)
		a, e1 := pop_operand_stack(v.current_frame) // value

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if a.tag != .Integer || b.tag != .Integer {
			trap(v, .Runtime_Error, -127)
			return
		}

		if b.value.integer < 0 || b.value.integer >= 64 {
			trap(v, .Runtime_Error, -127)
			return
		}

		if !push_operand_stack(
			v.current_frame,
			Value{.Integer, {integer = a.value.integer << u64(b.value.integer)}},
		) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Shr:
		b, e2 := pop_operand_stack(v.current_frame) // shift amount (top of stack)
		a, e1 := pop_operand_stack(v.current_frame) // value

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}
		if a.tag != .Integer || b.tag != .Integer {
			trap(v, .Runtime_Error, -127)
			return
		}
		if b.value.integer < 0 || b.value.integer >= 64 {
			trap(v, .Runtime_Error, -127)
			return
		}

		// Unsigned/logical shift: shifts the full 64-bit pattern as
		// unsigned, so it never sign-extends regardless of how the
		// operand's top bit looks as a signed i64.
		result := i64(u64(a.value.integer) >> u64(b.value.integer))
		if !push_operand_stack(v.current_frame, Value{.Integer, {integer = result}}) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Less:
		// Generic like Add: dispatches on operand tag, no implicit
		// int<->float promotion. Mismatched/unsupported tag combos trap.
		b, e2 := pop_operand_stack(v.current_frame) // Right operand
		a, e1 := pop_operand_stack(v.current_frame) // Left operand

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}

		result: bool
		switch {
		case a.tag == .Integer && b.tag == .Integer:
			result = a.value.integer < b.value.integer
		case a.tag == .Float && b.tag == .Float:
			result = a.value.float < b.value.float
		case:
			trap(v, .Runtime_Error, -127)
			return
		}

		if !push_operand_stack(v.current_frame, {.Boolean, {boolean = result}}) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Eq:
		// Generic like Add: dispatches on operand tag, no implicit
		// int<->float promotion. Mismatched/unsupported tag combos trap.
		b, e2 := pop_operand_stack(v.current_frame) // Right operand
		a, e1 := pop_operand_stack(v.current_frame) // Left operand

		if !e1 || !e2 {
			trap(v, .Illegal_Access, -127)
			return
		}

		result: bool
		switch {
		case a.tag == .Integer && b.tag == .Integer:
			result = a.value.integer == b.value.integer
		case a.tag == .Float && b.tag == .Float:
			result = a.value.float == b.value.float
		case:
			trap(v, .Runtime_Error, -127)
			return
		}

		if !push_operand_stack(v.current_frame, {.Boolean, {boolean = result}}) {
			trap(v, .Runtime_Error, -127)
			return
		}

	case .If_False_Goto:
		value, ok := pop_operand_stack(v.current_frame)
		if !ok {
			trap(v, .Illegal_Access, -127)
			return
		}
		if value.tag != .Boolean {
			trap(v, .Runtime_Error, -127)
			return
		}

		// If false, jump relative to the ALREADY ADVANCED v.ip.
		// when offset is 0, we'll simply fetch next instruction.
		if !value.value.boolean {
			target := v.ip + int(ins.j.offset)

			if target < 0 || target >= len(v.bytecode) {
				trap(v, .Illegal_Access, -127)
				return
			}

			v.ip = target
		}
	case .Goto:
		target := v.ip + int(ins.j.offset)

		if target < 0 || target >= len(v.bytecode) {
			trap(v, .Illegal_Access, -127)
			return
		}

		v.ip = target
	case .Set_Local:
		idx := ins.i.imm

		if idx < 0 || int(idx) >= len(v.current_frame.locals) {
			trap(v, .Illegal_Access, -127)
			return
		}

		value, ok := pop_operand_stack(v.current_frame)

		if !ok {
			trap(v, .Runtime_Error, -127)
			return
		}

		v.current_frame.locals[idx] = value
	case .Get_Local:
		idx := ins.i.imm

		if idx < 0 || int(idx) >= len(v.current_frame.locals) {
			trap(v, .Illegal_Access, -127); return
		}

		if !push_operand_stack(v.current_frame, v.current_frame.locals[idx]) {
			trap(v, .Runtime_Error, -127)
			return
		}
	case .Call:
		f_val, ok_f := pop_operand_stack(v.current_frame)
		if !ok_f || f_val.tag != .Function && f_val.tag != .Native_Function {
			trap(v, .Runtime_Error, -127)
			return
		}

		// Guards also host calls.
		if v.stack_depth >= VM_CALL_STACK_MAX_SIZE {
			trap(v, .Runtime_Error, -127)
			return
		}

		if f_val.tag == .Native_Function {
			arity := f_val.value.native_fn.arity

			if arity < 0 || arity > v.current_frame.osp || arity > VM_OPERAND_STACK_MAX_SIZE {
				trap(v, .Runtime_Error, -127)
				return
			}

			// Reuse the VM's single, fixed-size native-call scratch arena.
			mem.arena_free_all(&v.native_arena)

			// ctx.stdout is always the limiter's stream, never v.stdout
			v.stdout_limiter.target = v.stdout

			ctx: Native_Context
			ctx.allocator = mem.arena_allocator(&v.native_arena)
			ctx.stdout = make_limited_stream(&v.stdout_limiter)

			// clone each argument out of the VM's arena into the scratch arena
			args: [VM_OPERAND_STACK_MAX_SIZE]Value
			arg_start_idx := v.current_frame.osp - arity
			for i in 0 ..< arity {
				copied_value, ok := clone_value(
					v.current_frame.operand_stack[arg_start_idx + i],
					ctx.allocator,
				)
				if !ok {
					trap(v, .Runtime_Error, -127)
					return
				}
				args[i] = copied_value
			}

			ret, ok := f_val.value.native_fn.proc_ptr(&ctx, args[:arity])
			if !ok {
				trap(v, .Runtime_Error, -127)
				return
			}

			// clone the result into VM-owned memory before the
			// claim 100% ownership of whatever ends up on the guest-visible operand stack
			vm_ret, ok2 := clone_value(ret, v.allocator)
			if !ok2 {
				trap(v, .Runtime_Error, -127)
				return
			}

			v.current_frame.osp -= arity
			if !push_operand_stack(v.current_frame, vm_ret) {
				trap(v, .Runtime_Error, -127)
			}
			return
		}

		arity := f_val.value.fn.arity
		offset := f_val.value.fn.offset

		if (offset >= u32(len(v.bytecode))) {
			trap(v, .Illegal_Access, -127)
			return
		}

		// Not enough arguments provided on the stack
		if arity > v.current_frame.osp {
			trap(v, .Runtime_Error, -127)
			return
		}

		new_frame := &v.frames[v.stack_depth + 1]
		new_frame^ = Stack_Frame{} // clear any left-over data
		new_frame.prev = v.current_frame
		new_frame.return_address = v.ip


		arg_start_idx := v.current_frame.osp - arity

		for i in 0 ..< arity {
			copied_value, ok_cpy := deep_copy_value(
				v,
				v.current_frame.operand_stack[arg_start_idx + i],
			)
			if !ok_cpy {
				trap(v, .Runtime_Error, -127)
				return
			}
			new_frame.operand_stack[i] = copied_value
		}
		new_frame.osp = arity
		v.current_frame.osp -= arity

		v.current_frame = new_frame
		v.ip = int(offset) // we can fix this, by changing v.ip to u32
		v.stack_depth += 1
	case .Return:
		// Copy the return value back to the caller frame, then resume
		// execution there. The callee frame is intentionally never freed:
		// it stays allocated (and unreachable) inside the VM arena until
		// vm_destroy.
		caller := v.current_frame.prev
		callee := v.current_frame

		value, ok := pop_operand_stack(callee)
		if !ok {
			trap(v, .Runtime_Error, -127)
			return
		}

		if caller == nil {
			// Top level frame.
			// For now, let's dissalow top-level return
			trap(v, .Illegal_Access, -127)
			return
		}

		ok = push_operand_stack(caller, value)

		if !ok {
			trap(v, .Runtime_Error, -127)
			return
		}

		v.current_frame = caller
		v.ip = callee.return_address
		v.stack_depth -= 1
	case:
		trap(v, .Illegal_Instruction, -127)
	}
}

run_until_halt :: proc(v: ^Mini_Vm, max_instructions: int = 0) {
	if max_instructions != 0 {
		steps: int = 0
		for {
			if steps > max_instructions {
				return
			}
			execute_step(v)
			if v.halted {
				return
			}
			steps += 1
		}
	}

	for {
		execute_step(v)
		if v.halted {
			return
		}
	}
}

was_run_successful :: proc(v: ^Mini_Vm) -> bool {
	return v.halted && v.error == .None
}

// needs to be called immediately after the instruction
prev_instruction_offset :: proc(bytecode: []Instruction) -> int {
	return len(bytecode) - 1
}
next_instruction_offset :: proc(bytecode: []Instruction) -> int {
	return len(bytecode)
}

calc_offset_jump :: proc(target, start: int) -> i32 {
	// the -1 is here because v.ip is moved by one after we fetch
	// if false goto instruction, we need to correct that
	return i32(target - start - 1)
}
