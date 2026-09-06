package minivm

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:testing"

@(test)
deep_copy_value_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	v_nil := Value{}
	v_int := vm_i64(100)
	v_bool := vm_bool(true)
	v_str, ok_str := vm_string(&mvm, "Hello world!")
	testing.expect(t, ok_str)
	v_fn := vm_fn(0, 0)
	nat :: proc(ctx: ^Native_Context, args: []Value) -> (result: Value, ok: bool) {
		return Value{}, true
	}
	v_nfn, ok_nfn := vm_native_fn(&mvm, 0, nat)
	testing.expect(t, ok_nfn)

	x_key, ok_xk := alloc_string("x", mvm.allocator)
	testing.expect(t, ok_xk)
	obj, ok_obj := vm_object_new(mvm.allocator)
	testing.expect(t, ok_obj)
	testing.expect(t, vm_object_set(&obj, x_key, vm_i64(42), mvm.allocator))
	v_obj := vm_object_value(obj)

	arr, ok_arr := vm_array_new(mvm.allocator, 2)
	testing.expect(t, ok_arr)
	arr.data[0] = vm_i64(1)
	arr.data[1] = vm_i64(2)
	v_arr := vm_array_value(arr)
	// ---

	v_nil_copy, ok1 := deep_copy_value(&mvm, v_nil)
	v_int_copy, ok2 := deep_copy_value(&mvm, v_int)
	v_bool_copy, ok3 := deep_copy_value(&mvm, v_bool)
	v_str_copy, ok4 := deep_copy_value(&mvm, v_str)
	v_fn_copy, ok5 := deep_copy_value(&mvm, v_fn)
	_, ok6 := deep_copy_value(&mvm, v_nfn)
	v_obj_copy, ok7 := deep_copy_value(&mvm, v_obj)
	v_arr_copy, ok8 := deep_copy_value(&mvm, v_arr)

	testing.expect(t, ok1 && v_nil_copy.value.integer == 0)
	testing.expect(t, ok2 && v_int_copy.value.integer == 100)
	testing.expect(t, ok3 && v_bool_copy.value.boolean == true)
	testing.expect(t, ok4 && mini_vm_string_to_string(v_str_copy.value.string) == "Hello world!")
	testing.expect(
		t,
		ok5 &&
		v_fn_copy.value.fn.arity == v_fn.value.fn.arity &&
		v_fn_copy.value.fn.offset == v_fn.value.fn.offset,
	)
	testing.expect(t, !ok6)

	// Object: deep clone, not a shared pointer
	// Mutating the copy must never be observable through the original.
	testing.expect(t, ok7 && v_obj_copy.tag == .Object)
	obj_copy := v_obj_copy.value.object
	testing.expect(t, obj_copy != obj)
	copy_entry, copy_found := vm_object_find_entry(obj_copy, x_key)
	testing.expect(t, copy_found && copy_entry.value.value.integer == 42)
	testing.expect(t, vm_object_set(&obj_copy, x_key, vm_i64(999), mvm.allocator))
	orig_entry, orig_found := vm_object_find_entry(obj, x_key)
	testing.expect(t, orig_found && orig_entry.value.value.integer == 42)

	// Array: deep clone, not a shared pointer.
	// Mutating the copy must never be observable through the original.
	testing.expect(t, ok8 && v_arr_copy.tag == .Array)
	arr_copy := v_arr_copy.value.array
	testing.expect(t, arr_copy != arr)
	testing.expect(t, arr_copy.data[0].value.integer == 1)
	testing.expect(t, arr_copy.data[1].value.integer == 2)
	arr_copy.data[0] = vm_i64(999)
	testing.expect(t, arr.data[0].value.integer == 1)
}

@(test)
execute_step_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_add(), compile_halt()}
	mvm.constpool = {
		0 = vm_i64(10),
		1 = vm_i64(20),
	}

	run_until_halt(&mvm)
	testing.expect(t, was_run_successful(&mvm))
	v, ok := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok && v.value.integer == 30)
}

@(test)
if_false_goto_test :: proc(t: ^testing.T) {
	// pseudocode
	// let x = 0
	// let steps = 0
	// while steps < 10 {
	//     x--
	//     steps++
	// }

	bytecode: [dynamic]Instruction
	defer delete(bytecode)

	append(&bytecode, compile_lc(0)) // 0
	append(&bytecode, compile_setl(0)) // x = 0                        // 1
	append(&bytecode, compile_lc(0)) // 2
	append(&bytecode, compile_setl(1)) // steps = 0                    // 3

	// Push variable first, then constant (evaluates steps < 10)
	append(&bytecode, compile_getl(1)) // push steps                   // 4

	while_start_idx := prev_instruction_offset(bytecode[:])

	append(&bytecode, compile_lc(1)) // push 10                        // 5
	append(&bytecode, compile_less()) // steps < 10                    // 6

	append(&bytecode, compile_ifg(0)) // 7
	to_patch_idx := prev_instruction_offset(bytecode[:]) //=7

	append(&bytecode, compile_getl(0)) // 8
	append(&bytecode, compile_lc(2)) // -1                             // 9
	append(&bytecode, compile_add()) // 10
	append(&bytecode, compile_setl(0)) // x--                          // 11

	append(&bytecode, compile_getl(1)) // 12
	append(&bytecode, compile_lc(3)) // 1                              // 13
	append(&bytecode, compile_add()) // 14
	append(&bytecode, compile_setl(1)) // steps++                      // 15

	goto_idx := next_instruction_offset(bytecode[:]) //=16
	append(&bytecode, compile_goto(calc_offset_jump(while_start_idx, goto_idx))) // 16
	append(&bytecode, compile_halt()) // 17
	end_idx := prev_instruction_offset(bytecode[:])

	// Forward patch the if_false_goto
	bytecode[to_patch_idx].j.offset = calc_offset_jump(end_idx, to_patch_idx)

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = bytecode[:]
	mvm.constpool = {vm_i64(0), vm_i64(10), vm_i64(-1), vm_i64(1)}

	run_until_halt(&mvm, 256)

	testing.expectf(
		t,
		was_run_successful(&mvm) == true,
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)

}

@(test)
call_test :: proc(t: ^testing.T) {
	bytecode: [dynamic]Instruction
	defer delete(bytecode)

	compiled_fn_offset := 0

	// fn depth(a) {
	// 	if a == 0 { return 0 }
	// 	return depth(a - 1) + 1
	// }
	//
	// x = 2
	// depth(x)

	append(&bytecode, compile_setl(0)) // a

	// if a == 0
	append(&bytecode, compile_getl(0)) // load a
	append(&bytecode, compile_lc(2)) // load 0 (constpool[2])
	append(&bytecode, compile_eq()) // a == 0

	// if a != 0, jump to recursive case
	append(&bytecode, compile_ifg(0))
	to_patch_ifg := prev_instruction_offset(bytecode[:])

	// Base case
	// handle success case a == 0
	append(&bytecode, compile_lc(2))
	append(&bytecode, compile_ret())

	label_recurisve := next_instruction_offset(bytecode[:])
	bytecode[to_patch_ifg].j.offset = calc_offset_jump(label_recurisve, to_patch_ifg)


	append(&bytecode, compile_getl(0)) // load a
	append(&bytecode, compile_lc(1)) // load -1
	append(&bytecode, compile_add()) // a - 1
	append(&bytecode, compile_lc(3)) // load fn
	append(&bytecode, compile_call()) // call fn
	append(&bytecode, compile_lc(4)) // load 1
	append(&bytecode, compile_add()) // depth(a - 1) + 1
	append(&bytecode, compile_ret()) // return depth(a - 1) + 1

	entry_point := next_instruction_offset(bytecode[:])
	// bytecode entrypoint:
	append(&bytecode, compile_lc(0)) // load 0 (2)
	append(&bytecode, compile_lc(3))
	append(&bytecode, compile_call())
	append(&bytecode, compile_halt())
	// append(&bytecode, compile_)

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = bytecode[:]
	mvm.constpool = {
		vm_i64(2),
		vm_i64(-1),
		vm_i64(0),
		vm_fn(1, u32(compiled_fn_offset)),
		vm_i64(1),
	}
	mvm.ip = entry_point
	defer delete(mvm.debug_log)

	run_until_halt(&mvm, 128)


	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)

	value, ok := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok && value.value.integer == 2)
}

@(test)
hello_world_test :: proc(t: ^testing.T) {
	bytecode: [dynamic]Instruction
	entry_point := 0
	defer delete(bytecode)

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	hello_str, ok_str := vm_string(&mvm, "Hello, world!")
	testing.expect(t, ok_str)
	print_fn, ok_fn := vm_native_fn(&mvm, 1, vm_print)
	testing.expect(t, ok_fn)

	append(&bytecode, compile_lc(0))
	append(&bytecode, compile_lc(1))
	append(&bytecode, compile_call())
	append(&bytecode, compile_halt())

	stdout_buffer := bytes.Buffer{}
	defer bytes.buffer_destroy(&stdout_buffer)

	mvm.bytecode = bytecode[:]
	mvm.constpool = {hello_str, print_fn}
	mvm.ip = entry_point
	mvm.stdout = bytes.buffer_to_stream(&stdout_buffer)
	defer delete(mvm.debug_log)

	run_until_halt(&mvm, 128)

	testing.expect(t, was_run_successful(&mvm))
	// vm_print now writes exclusively through ctx.stdout (never the real
	// process stdout), so the trailing newline it emits is correctly
	// captured here too.
	testing.expect(t, bytes.buffer_to_string(&stdout_buffer) == "Hello, world!\n")
}

// Boundary test
// value must still be valid on the guest's operand stack after that scratch
// arena has been destroyed.
@(test)
native_return_value_test :: proc(t: ^testing.T) {
	bytecode: [dynamic]Instruction
	defer delete(bytecode)

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	make_greeting :: proc(ctx: ^Native_Context, args: []Value) -> (Value, bool) {
		return native_new_string(ctx, "hello from native")
	}
	make_fn, ok_fn := vm_native_fn(&mvm, 0, make_greeting)
	testing.expect(t, ok_fn)

	append(&bytecode, compile_lc(0))
	append(&bytecode, compile_call())
	append(&bytecode, compile_halt())

	mvm.bytecode = bytecode[:]
	mvm.constpool = {make_fn}

	run_until_halt(&mvm, 16)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)

	value, ok := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok && value.tag == .String)
	testing.expect(t, mini_vm_string_to_string(value.value.string) == "hello from native")
}

// Native-call scratch arena is actually reset before each
// call rather than accumulating
@(test)
native_call_arena_reuse_test :: proc(t: ^testing.T) {
	bytecode: [dynamic]Instruction
	defer delete(bytecode)

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {native_call_max = 128}))
	defer vm_destroy(&mvm)

	make_greeting :: proc(ctx: ^Native_Context, args: []Value) -> (Value, bool) {
		return native_new_string(ctx, "hello from native")
	}
	make_fn, ok_fn := vm_native_fn(&mvm, 0, make_greeting)
	testing.expect(t, ok_fn)

	CALL_COUNT :: 10
	for _ in 0 ..< CALL_COUNT {
		append(&bytecode, compile_lc(0))
		append(&bytecode, compile_call())
		append(&bytecode, compile_setl(0)) // discard the result, reuse local 0
	}
	append(&bytecode, compile_halt())

	mvm.bytecode = bytecode[:]
	mvm.constpool = {make_fn}

	run_until_halt(&mvm, 128)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(
		t,
		mini_vm_string_to_string(mvm.current_frame.locals[0].value.string) == "hello from native",
	)
}

// stdout cap is enforced VM-side
@(test)
stdout_limiter_test :: proc(t: ^testing.T) {
	bytecode: [dynamic]Instruction
	defer delete(bytecode)

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {stdout_max = 5}))
	defer vm_destroy(&mvm)

	native_echo :: proc(ctx: ^Native_Context, args: []Value) -> (Value, bool) {
		if len(args) != 1 || args[0].tag != .String {
			return {}, false
		}
		s := mini_vm_string_to_string(args[0].value.string)
		wrote_all := native_write(ctx, transmute([]byte)s)
		return vm_bool(wrote_all), true
	}
	echo_fn, ok_fn := vm_native_fn(&mvm, 1, native_echo)
	testing.expect(t, ok_fn)

	hello, ok_str := vm_string(&mvm, "Hello, world!") // 13 bytes, over the 5 byte cap
	testing.expect(t, ok_str)

	stdout_buffer := bytes.Buffer{}
	defer bytes.buffer_destroy(&stdout_buffer)
	mvm.stdout = bytes.buffer_to_stream(&stdout_buffer)

	// First call: already exceeds the whole-run cap on its own.
	append(&bytecode, compile_lc(0))
	append(&bytecode, compile_lc(1))
	append(&bytecode, compile_call())
	append(&bytecode, compile_setl(0))
	// Second call: on its own it would fit easily, but the cumulative
	// budget from the first call is already spent.
	append(&bytecode, compile_lc(0))
	append(&bytecode, compile_lc(1))
	append(&bytecode, compile_call())
	append(&bytecode, compile_setl(1))
	append(&bytecode, compile_halt())

	mvm.bytecode = bytecode[:]
	mvm.constpool = {hello, echo_fn}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)

	testing.expect(t, mvm.current_frame.locals[0].value.boolean == false)
	testing.expect(t, mvm.current_frame.locals[1].value.boolean == false)
	// Exactly stdout_max bytes made it through the limiter, cumulatively
	// across both calls, no matter how each native function itself wrote.
	testing.expect(t, len(bytes.buffer_to_string(&stdout_buffer)) == 5)
}

// --- Object tests --------------------------------------------------------

@(test)
vm_object_set_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	o, ok_new := vm_object_new(a)
	testing.expect(t, ok_new)
	k1, ok_k1 := alloc_string("a", a)
	k2, ok_k2 := alloc_string("b", a)
	testing.expect(t, ok_k1 && ok_k2)

	testing.expect(t, vm_object_set(&o, k1, vm_i64(1), a))
	testing.expect(t, vm_object_set(&o, k2, vm_i64(2), a))
	testing.expect(t, o.count == 2)

	// Update of an existing key does not grow the object.
	testing.expect(t, vm_object_set(&o, k1, vm_i64(10), a))
	testing.expect(t, o.count == 2)

	entry1, ok1 := vm_object_find_entry(o, k1)
	entry2, ok2 := vm_object_find_entry(o, k2)
	testing.expect(t, ok1 && ok2)
	testing.expect(t, entry1.value.value.integer == 10)
	testing.expect(t, entry2.value.value.integer == 2)
}

@(test)
vm_object_set_cow_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	original, ok_new := vm_object_new(a)
	testing.expect(t, ok_new)
	k, ok_k := alloc_string("x", a)
	testing.expect(t, ok_k)
	testing.expect(t, vm_object_set(&original, k, vm_i64(1), a))
	original.immutable = true

	o := original
	testing.expect(t, vm_object_set(&o, k, vm_i64(2), a))

	testing.expect(t, o != original)
	testing.expect(t, !o.immutable)
	testing.expect(t, original.immutable)

	orig_entry, orig_found := vm_object_find_entry(original, k)
	o_entry, o_found := vm_object_find_entry(o, k)
	testing.expect(t, orig_found && o_found)
	testing.expect(t, orig_entry.value.value.integer == 1)
	testing.expect(t, o_entry.value.value.integer == 2)
}

@(test)
vm_object_clone_nested_isolation_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	child_key, ok_ck := alloc_string("n", a)
	x_key, ok_xk := alloc_string("x", a)
	testing.expect(t, ok_ck && ok_xk)

	inner, ok_inner := vm_object_new(a)
	testing.expect(t, ok_inner)
	testing.expect(t, vm_object_set(&inner, x_key, vm_i64(1), a))

	original, ok_orig := vm_object_new(a)
	testing.expect(t, ok_orig)
	testing.expect(t, vm_object_set(&original, child_key, vm_object_value(inner), a))
	original.immutable = true

	o := original
	// Trigger COW on the outer object.
	y_key, ok_yk := alloc_string("y", a)
	testing.expect(t, ok_yk)
	testing.expect(t, vm_object_set(&o, y_key, vm_i64(0), a))
	testing.expect(t, o != original)

	child_entry, child_ok := vm_object_find_entry(o, child_key)
	testing.expect(t, child_ok)
	child := child_entry.value.value.object
	testing.expect(t, child != nil && child != inner)
	testing.expect(t, vm_object_set(&child, x_key, vm_i64(999), a))

	// Shallow COW would mutate `inner` / `original`'s child too.
	inner_x_entry, inner_x_ok := vm_object_find_entry(inner, x_key)
	testing.expect(t, inner_x_ok && inner_x_entry.value.value.integer == 1)

	orig_child_entry, orig_child_ok := vm_object_find_entry(original, child_key)
	testing.expect(t, orig_child_ok)
	orig_child_x_entry, orig_child_x_ok := vm_object_find_entry(
		orig_child_entry.value.value.object,
		x_key,
	)
	testing.expect(t, orig_child_x_ok && orig_child_x_entry.value.value.integer == 1)

	child_x_entry, child_x_ok := vm_object_find_entry(child, x_key)
	testing.expect(t, child_x_ok && child_x_entry.value.value.integer == 999)
}

// Rehashing across multiple growths shouldn't drop or corrupt entries.
@(test)
vm_object_grow_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	o, ok_new := vm_object_new(a)
	testing.expect(t, ok_new)
	testing.expect(t, len(o.buckets) == OBJECT_INITIAL_BUCKETS)

	KEY_COUNT :: 100 // several multiples of OBJECT_INITIAL_BUCKETS (8)
	keys: [KEY_COUNT]^Mini_Vm_String
	for i in 0 ..< KEY_COUNT {
		buf: [8]byte
		key_str := fmt.bprintf(buf[:], "k%d", i)
		key, ok_key := alloc_string(key_str, a)
		testing.expect(t, ok_key)
		keys[i] = key
		testing.expect(t, vm_object_set(&o, key, vm_i64(i64(i)), a))
	}

	testing.expect(t, o.count == KEY_COUNT)
	testing.expect(t, len(o.buckets) > OBJECT_INITIAL_BUCKETS)

	for i in 0 ..< KEY_COUNT {
		entry, found := vm_object_find_entry(o, keys[i])
		testing.expect(t, found)
		testing.expect(t, entry.value.value.integer == i64(i))
	}
}

// A cyclic object (obj.self = obj) used to overflow the host's call
// stack when cloned. It must now fail cleanly instead.
@(test)
vm_object_clone_cyclic_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	outer, ok_new := vm_object_new(a)
	testing.expect(t, ok_new)
	self_key, ok_key := alloc_string("self", a)
	testing.expect(t, ok_key)
	testing.expect(t, vm_object_set(&outer, self_key, vm_object_value(outer), a))
	outer.immutable = true

	o := outer
	trigger_key, ok_tk := alloc_string("t", a)
	testing.expect(t, ok_tk)
	testing.expect(t, !vm_object_set(&o, trigger_key, vm_i64(1), a))
}

// An object argument must be independently cloned into the
// native call's scratch arena, keys included, before the native
// function ever sees it.
@(test)
native_object_argument_test :: proc(t: ^testing.T) {
	bytecode: [dynamic]Instruction
	defer delete(bytecode)

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	read_x :: proc(ctx: ^Native_Context, args: []Value) -> (Value, bool) {
		if len(args) != 1 || args[0].tag != .Object do return {}, false
		x_key, ok := alloc_string("x", ctx.allocator)
		if !ok do return {}, false
		entry, found := vm_object_find_entry(args[0].value.object, x_key)
		if !found do return {}, false
		return entry.value, true
	}
	read_fn, ok_fn := vm_native_fn(&mvm, 1, read_x)
	testing.expect(t, ok_fn)

	point, ok_new := vm_object_new(mvm.allocator)
	testing.expect(t, ok_new)
	x_key, ok_key := alloc_string("x", mvm.allocator)
	testing.expect(t, ok_key)
	testing.expect(t, vm_object_set(&point, x_key, vm_i64(42), mvm.allocator))

	append(&bytecode, compile_lc(0))
	append(&bytecode, compile_lc(1))
	append(&bytecode, compile_call())
	append(&bytecode, compile_halt())

	mvm.bytecode = bytecode[:]
	mvm.constpool = {vm_object_value(point), read_fn}

	run_until_halt(&mvm, 16)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)

	value, ok := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok && value.tag == .Integer && value.value.integer == 42)
}


@(test)
native_object_return_test :: proc(t: ^testing.T) {
	bytecode: [dynamic]Instruction
	defer delete(bytecode)

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	make_point :: proc(ctx: ^Native_Context, args: []Value) -> (Value, bool) {
		obj, ok := vm_object_new(ctx.allocator)
		if !ok do return {}, false
		x_key, ok2 := alloc_string("x", ctx.allocator)
		if !ok2 do return {}, false
		if !vm_object_set(&obj, x_key, vm_i64(7), ctx.allocator) do return {}, false
		return vm_object_value(obj), true
	}
	make_fn, ok_fn := vm_native_fn(&mvm, 0, make_point)
	testing.expect(t, ok_fn)

	append(&bytecode, compile_lc(0))
	append(&bytecode, compile_call())
	append(&bytecode, compile_setl(0)) // save the first call's result
	append(&bytecode, compile_lc(0))
	append(&bytecode, compile_call()) // second call resets native_arena
	append(&bytecode, compile_setl(1))
	append(&bytecode, compile_halt())

	mvm.bytecode = bytecode[:]
	mvm.constpool = {make_fn}

	run_until_halt(&mvm, 16)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)

	first := mvm.current_frame.locals[0]
	testing.expect(t, first.tag == .Object)

	x_key_check, ok_key := alloc_string("x", mvm.allocator)
	testing.expect(t, ok_key)
	entry, found := vm_object_find_entry(first.value.object, x_key_check)
	testing.expect(t, found && entry.value.value.integer == 7)
}

@(test)
cpu_max_test :: proc(t: ^testing.T) {
	bytecode := []Instruction{compile_goto(-1)} // jumps to itself forever

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {cpu_max = 100}))
	defer vm_destroy(&mvm)

	mvm.bytecode = bytecode

	run_until_halt(&mvm)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Cpu_Limit_Exceeded)
	testing.expect(t, mvm.ic == 100)
}

@(test)
call_does_not_leak_frames_test :: proc(t: ^testing.T) {
	bytecode: [dynamic]Instruction
	defer delete(bytecode)

	identity_offset := 0
	append(&bytecode, compile_setl(0)) // a = arg
	append(&bytecode, compile_getl(0)) // push a
	append(&bytecode, compile_ret()) // return a

	entry_point := next_instruction_offset(bytecode[:])
	append(&bytecode, compile_lc(0)) // 0
	append(&bytecode, compile_setl(0)) // counter = 0

	loop_start := next_instruction_offset(bytecode[:])
	append(&bytecode, compile_getl(0)) // counter
	append(&bytecode, compile_lc(1)) // CALL_COUNT
	append(&bytecode, compile_less()) // counter < CALL_COUNT
	append(&bytecode, compile_ifg(0))
	to_patch := prev_instruction_offset(bytecode[:])

	append(&bytecode, compile_lc(2)) // arg value
	append(&bytecode, compile_lc(3)) // identity fn
	append(&bytecode, compile_call())
	append(&bytecode, compile_setl(1)) // discard result

	append(&bytecode, compile_getl(0)) // counter
	append(&bytecode, compile_lc(4)) // 1
	append(&bytecode, compile_add())
	append(&bytecode, compile_setl(0)) // counter++

	goto_idx := next_instruction_offset(bytecode[:])
	append(&bytecode, compile_goto(calc_offset_jump(loop_start, goto_idx)))

	end_idx := next_instruction_offset(bytecode[:])
	bytecode[to_patch].j.offset = calc_offset_jump(end_idx, to_patch)
	append(&bytecode, compile_halt())

	CALL_COUNT :: 5000

	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {mem_max = 64})) // enough for zero heap allocations
	defer vm_destroy(&mvm)

	mvm.bytecode = bytecode[:]
	mvm.constpool = {
		vm_i64(0),
		vm_i64(CALL_COUNT),
		vm_i64(7),
		vm_fn(1, u32(identity_offset)),
		vm_i64(1),
	}
	mvm.ip = entry_point

	run_until_halt(&mvm, CALL_COUNT * 20)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[0].value.integer == CALL_COUNT)
}

@(test)
add_float_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_add(), compile_halt()}
	mvm.constpool = {vm_f64(1.5), vm_f64(2.25)}

	run_until_halt(&mvm, 16)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)

	value, ok := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok && value.tag == .Float && value.value.float == 3.75)
}

@(test)
sub_float_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_sub(), compile_halt()}
	mvm.constpool = {vm_f64(1.5), vm_f64(2.25)}

	run_until_halt(&mvm, 16)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)

	value, ok := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok && value.tag == .Float && value.value.float == -0.75)
}

@(test)
add_float_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_add(), compile_halt()}
	mvm.constpool = {vm_i64(1), vm_f64(2.25)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
add_integer_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_add(), compile_halt()}
	mvm.constpool = {vm_bool(true), vm_bool(false)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
less_float_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_lc(1),
		compile_less(),
		compile_setl(0),
		compile_lc(1),
		compile_lc(0),
		compile_less(),
		compile_setl(1),
		compile_halt(),
	}
	mvm.constpool = {vm_f64(1.5), vm_f64(2.25)}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[0].value.boolean == true) // 1.5 < 2.25
	testing.expect(t, mvm.current_frame.locals[1].value.boolean == false) // 2.25 < 1.5
}

// Less is generic like Add: it doesn't implicitly promote across tags,
// Integer < Float must trap rather than compare bit patterns.
@(test)
less_float_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_less(), compile_halt()}
	mvm.constpool = {vm_i64(1), vm_f64(2.25)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
eq_float_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_lc(0),
		compile_eq(),
		compile_setl(0),
		compile_lc(0),
		compile_lc(1),
		compile_eq(),
		compile_setl(1),
		compile_halt(),
	}
	mvm.constpool = {vm_f64(1.5), vm_f64(2.25)}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[0].value.boolean == true) // 1.5 == 1.5
	testing.expect(t, mvm.current_frame.locals[1].value.boolean == false) // 1.5 == 2.25
}

// Eq is generic like Add: it doesn't implicitly promote across tags,
// Integer == Float must trap rather than compare bit patterns.
@(test)
eq_float_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_eq(), compile_halt()}
	mvm.constpool = {vm_i64(1), vm_f64(1.0)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

// Bit_And/Bit_Or/Bit_Xor/Shl/Shr are Integer-only.
@(test)
bitwise_ops_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_lc(1),
		compile_bit_and(),
		compile_setl(0), // 0b1100 & 0b1010 = 0b1000
		compile_lc(0),
		compile_lc(1),
		compile_bit_or(),
		compile_setl(1), // 0b1100 | 0b1010 = 0b1110
		compile_lc(0),
		compile_lc(1),
		compile_bit_xor(),
		compile_setl(2), // 0b1100 ~ 0b1010 = 0b0110
		compile_lc(2),
		compile_lc(3),
		compile_shl(),
		compile_setl(3), // 1 << 4 = 16
		compile_lc(4),
		compile_lc(3),
		compile_shr(),
		compile_setl(4), // 256 >> 4 = 16
		compile_lc(5),
		compile_lc(6),
		compile_shr(),
		compile_setl(5), // logical shift, see below
		compile_halt(),
	}
	mvm.constpool = {
		vm_i64(0b1100),
		vm_i64(0b1010),
		vm_i64(1),
		vm_i64(4),
		vm_i64(256),
		vm_i64(-1), // all 64 bits set
		vm_i64(60),
	}

	run_until_halt(&mvm, 64)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[0].value.integer == 0b1000)
	testing.expect(t, mvm.current_frame.locals[1].value.integer == 0b1110)
	testing.expect(t, mvm.current_frame.locals[2].value.integer == 0b0110)
	testing.expect(t, mvm.current_frame.locals[3].value.integer == 16)
	testing.expect(t, mvm.current_frame.locals[4].value.integer == 16)
	// Shr is logical, not arithmetic: -1 (all bits set) >> 60 must zero-fill
	// down to 0b1111, never sign-extend and stay negative.
	testing.expect(t, mvm.current_frame.locals[5].value.integer == 0b1111)

	// Out-of-range shift amount traps rather than trusting whatever the
	// underlying shift does with it.
	mvm2: Mini_Vm
	testing.expect(t, vm_init(&mvm2, {}))
	defer vm_destroy(&mvm2)
	mvm2.bytecode = {compile_lc(0), compile_lc(1), compile_shl(), compile_halt()}
	mvm2.constpool = {vm_i64(1), vm_i64(64)}
	run_until_halt(&mvm2, 16)
	testing.expect(t, mvm2.halted)
	testing.expect(t, mvm2.error == .Runtime_Error)

	// Type mismatch: Boolean isn't Integer.
	mvm3: Mini_Vm
	testing.expect(t, vm_init(&mvm3, {}))
	defer vm_destroy(&mvm3)
	mvm3.bytecode = {compile_lc(0), compile_lc(1), compile_bit_and(), compile_halt()}
	mvm3.constpool = {vm_bool(true), vm_i64(1)}
	run_until_halt(&mvm3, 16)
	testing.expect(t, mvm3.halted)
	testing.expect(t, mvm3.error == .Runtime_Error)
}

@(test)
i2f_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_i2f(), compile_halt()}
	mvm.constpool = {vm_i64(7)}

	run_until_halt(&mvm, 16)

	testing.expect(t, was_run_successful(&mvm))
	value, ok := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok && value.tag == .Float && value.value.float == 7.0)
}

@(test)
i2f_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_i2f(), compile_halt()}
	mvm.constpool = {vm_f64(1.0)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
f2i_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_f2i(), compile_lc(1), compile_f2i(), compile_halt()}
	mvm.constpool = {vm_f64(3.9), vm_f64(-3.9)}

	run_until_halt(&mvm, 16)

	testing.expect(t, was_run_successful(&mvm))
	v2, ok2 := pop_operand_stack(mvm.current_frame)
	v1, ok1 := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok1 && v1.tag == .Integer && v1.value.integer == 3)
	testing.expect(t, ok2 && v2.tag == .Integer && v2.value.integer == -3)
}

@(test)
f2i_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_f2i(), compile_halt()}
	mvm.constpool = {vm_i64(1)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

// F2I must trap on values that don't fit in an i64 (including NaN/Inf)
@(test)
f2i_out_of_range_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	zero: f64 = 0.0
	nan := zero / zero

	mvm.bytecode = {compile_lc(0), compile_f2i(), compile_halt()}
	mvm.constpool = {vm_f64(1e19)}

	run_until_halt(&mvm, 16)
	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)

	mvm2: Mini_Vm
	testing.expect(t, vm_init(&mvm2, {}))
	defer vm_destroy(&mvm2)
	mvm2.bytecode = {compile_lc(0), compile_f2i(), compile_halt()}
	mvm2.constpool = {vm_f64(nan)}

	run_until_halt(&mvm2, 16)
	testing.expect(t, mvm2.halted)
	testing.expect(t, mvm2.error == .Runtime_Error)
}

@(test)
intrinsic_abs_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_intrinsic(.Abs),
		compile_lc(1),
		compile_intrinsic(.Abs),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(-5), vm_f64(-2.5)}

	run_until_halt(&mvm, 16)

	testing.expect(t, was_run_successful(&mvm))
	v2, ok2 := pop_operand_stack(mvm.current_frame)
	v1, ok1 := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok1 && v1.tag == .Integer && v1.value.integer == 5)
	testing.expect(t, ok2 && v2.tag == .Float && v2.value.float == 2.5)
}

// abs(I64_MIN) has no representable positive i64 counterpart.
@(test)
intrinsic_abs_overflow_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_intrinsic(.Abs), compile_halt()}
	mvm.constpool = {vm_i64(I64_MIN)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Integer_Overflow)
}

@(test)
intrinsic_abs_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_intrinsic(.Abs), compile_halt()}
	mvm.constpool = {vm_bool(true)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
intrinsic_min_max_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_lc(1),
		compile_intrinsic(.Min),
		compile_lc(0),
		compile_lc(1),
		compile_intrinsic(.Max),
		compile_lc(2),
		compile_lc(3),
		compile_intrinsic(.Min),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(3), vm_i64(7), vm_f64(1.5), vm_f64(-2.5)}

	run_until_halt(&mvm, 32)

	testing.expect(t, was_run_successful(&mvm))
	v3, ok3 := pop_operand_stack(mvm.current_frame)
	v2, ok2 := pop_operand_stack(mvm.current_frame)
	v1, ok1 := pop_operand_stack(mvm.current_frame)
	testing.expect(t, ok1 && v1.tag == .Integer && v1.value.integer == 3)
	testing.expect(t, ok2 && v2.tag == .Integer && v2.value.integer == 7)
	testing.expect(t, ok3 && v3.tag == .Float && v3.value.float == -2.5)
}

@(test)
intrinsic_min_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_intrinsic(.Min), compile_halt()}
	mvm.constpool = {vm_i64(1), vm_f64(1.0)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
intrinsic_unknown_id_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {Instruction{i = {op = .Intrinsic, imm = 999}}, compile_halt()}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Illegal_Access)
}

// --- Array tests ---------------------------------------------------------

@(test)
new_array_literal_and_get_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0), // 7
		compile_lc(1), // 8
		compile_lc(2), // 9
		compile_new_array(3), // [7, 8, 9]
		compile_setl(0),
		compile_getl(0),
		compile_lc(3), // index 0
		compile_array_get(),
		compile_setl(1),
		compile_getl(0),
		compile_lc(4), // index 2
		compile_array_get(),
		compile_setl(2),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(7), vm_i64(8), vm_i64(9), vm_i64(0), vm_i64(2)}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[1].value.integer == 7)
	testing.expect(t, mvm.current_frame.locals[2].value.integer == 9)
}

@(test)
new_array_stack_underflow_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	// Only 1 value on the stack, but New_Array asks for 3.
	mvm.bytecode = {compile_lc(0), compile_new_array(3), compile_halt()}
	mvm.constpool = {vm_i64(1)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
array_get_bounds_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_lc(1),
		compile_new_array(2), // [10, 20]
		compile_lc(2), // index 5, out of bounds
		compile_array_get(),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(10), vm_i64(20), vm_i64(5)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Illegal_Access)
}

@(test)
array_get_negative_index_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_new_array(1),
		compile_lc(1), // index -1
		compile_array_get(),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(10), vm_i64(-1)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Illegal_Access)
}

@(test)
array_get_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	// Not an array at all.
	mvm.bytecode = {compile_lc(0), compile_lc(1), compile_array_get(), compile_halt()}
	mvm.constpool = {vm_i64(1), vm_i64(0)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
array_get_index_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_new_array(1),
		compile_lc(1), // Float, not Integer
		compile_array_get(),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(10), vm_f64(0.0)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
array_set_bounds_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_lc(1),
		compile_new_array(2), // [10, 20]
		compile_lc(2), // index 5, out of bounds
		compile_lc(3), // value
		compile_array_set(),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(10), vm_i64(20), vm_i64(5), vm_i64(99)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Illegal_Access)
}

@(test)
array_set_mutates_and_returns_ref_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0),
		compile_lc(1),
		compile_new_array(2), // [10, 20]
		compile_setl(0),
		compile_getl(0),
		compile_lc(2), // index 0
		compile_lc(3), // value 111
		compile_array_set(),
		compile_setl(0), // re-store the returned array reference
		compile_getl(0),
		compile_lc(2), // index 0
		compile_array_get(),
		compile_setl(1),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(10), vm_i64(20), vm_i64(0), vm_i64(111)}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[1].value.integer == 111)
}

@(test)
vm_array_set_cow_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	original, ok_new := vm_array_new(a, 2)
	testing.expect(t, ok_new)
	original.data[0] = vm_i64(1)
	original.data[1] = vm_i64(2)
	original.immutable = true

	arr := original
	testing.expect(t, vm_array_set(&arr, 0, vm_i64(999), a))

	testing.expect(t, arr != original)
	testing.expect(t, !arr.immutable)
	testing.expect(t, original.immutable)
	testing.expect(t, original.data[0].value.integer == 1)
	testing.expect(t, arr.data[0].value.integer == 999)
}

@(test)
vm_array_set_in_place_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	arr, ok_new := vm_array_new(a, 2)
	testing.expect(t, ok_new)
	arr.data[0] = vm_i64(1)

	before := arr
	testing.expect(t, vm_array_set(&arr, 0, vm_i64(42), a))

	testing.expect(t, arr == before) // mutated in place without cloning
	testing.expect(t, arr.data[0].value.integer == 42)
}

// Object containing an array: COW-cloning the outer object must deep-clone
// the array too, not just re-share the pointer.
@(test)
object_containing_array_clone_isolation_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	inner_arr, ok_ia := vm_array_new(a, 1)
	testing.expect(t, ok_ia)
	inner_arr.data[0] = vm_i64(1)

	arr_key, ok_ak := alloc_string("arr", a)
	testing.expect(t, ok_ak)
	obj, ok_obj := vm_object_new(a)
	testing.expect(t, ok_obj)
	testing.expect(t, vm_object_set(&obj, arr_key, vm_array_value(inner_arr), a))
	obj.immutable = true

	o := obj
	y_key, ok_yk := alloc_string("y", a)
	testing.expect(t, ok_yk)
	testing.expect(t, vm_object_set(&o, y_key, vm_i64(0), a)) // trigger COW on obj
	testing.expect(t, o != obj)

	arr_entry, arr_found := vm_object_find_entry(o, arr_key)
	testing.expect(t, arr_found)
	cloned_arr := arr_entry.value.value.array
	testing.expect(t, cloned_arr != nil && cloned_arr != inner_arr)
	cloned_arr.data[0] = vm_i64(999)

	// Shallow clone would have mutated inner_arr / obj's array too.
	testing.expect(t, inner_arr.data[0].value.integer == 1)
	orig_entry, orig_found := vm_object_find_entry(obj, arr_key)
	testing.expect(t, orig_found && orig_entry.value.value.array.data[0].value.integer == 1)
}

// Array containing an object: COW-cloning the outer array must deep-clone
// the object too, not just re-share the pointer.
@(test)
array_containing_object_clone_isolation_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	x_key, ok_xk := alloc_string("x", a)
	testing.expect(t, ok_xk)
	inner_obj, ok_io := vm_object_new(a)
	testing.expect(t, ok_io)
	testing.expect(t, vm_object_set(&inner_obj, x_key, vm_i64(1), a))

	arr, ok_arr := vm_array_new(a, 2)
	testing.expect(t, ok_arr)
	arr.data[0] = vm_object_value(inner_obj)
	arr.data[1] = vm_i64(0)
	arr.immutable = true

	cl := arr
	testing.expect(t, vm_array_set(&cl, 1, vm_i64(999), a)) // trigger COW on arr
	testing.expect(t, cl != arr)

	cloned_obj := cl.data[0].value.object
	testing.expect(t, cloned_obj != nil && cloned_obj != inner_obj)
	testing.expect(t, vm_object_set(&cloned_obj, x_key, vm_i64(777), a))

	inner_entry, inner_found := vm_object_find_entry(inner_obj, x_key)
	testing.expect(t, inner_found && inner_entry.value.value.integer == 1)

	orig_entry, orig_found := vm_object_find_entry(arr.data[0].value.object, x_key)
	testing.expect(t, orig_found && orig_entry.value.value.integer == 1)
}

// A cyclic array (arr[0] = arr) used to risk overflowing the host's call
// stack when cloned. It must fail cleanly instead, same as objects.
@(test)
vm_array_clone_cyclic_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	arr, ok_arr := vm_array_new(a, 1)
	testing.expect(t, ok_arr)
	arr.data[0] = vm_array_value(arr)
	arr.immutable = true

	cl := arr
	testing.expect(t, !vm_array_set(&cl, 0, vm_i64(1), a))
}

@(test)
intrinsic_len_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)
	a := mvm.allocator

	hello, ok_str := vm_string(&mvm, "hello")
	testing.expect(t, ok_str)

	obj, ok_obj := vm_object_new(a)
	testing.expect(t, ok_obj)
	k1, ok_k1 := alloc_string("a", a)
	k2, ok_k2 := alloc_string("b", a)
	testing.expect(t, ok_k1 && ok_k2)
	testing.expect(t, vm_object_set(&obj, k1, vm_i64(1), a))
	testing.expect(t, vm_object_set(&obj, k2, vm_i64(2), a))

	arr, ok_arr := vm_array_new(a, 3)
	testing.expect(t, ok_arr)

	mvm.bytecode = {
		compile_lc(0),
		compile_intrinsic(.Len),
		compile_setl(0),
		compile_lc(1),
		compile_intrinsic(.Len),
		compile_setl(1),
		compile_lc(2),
		compile_intrinsic(.Len),
		compile_setl(2),
		compile_halt(),
	}
	mvm.constpool = {hello, vm_object_value(obj), vm_array_value(arr)}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[0].value.integer == 5)
	testing.expect(t, mvm.current_frame.locals[1].value.integer == 2)
	testing.expect(t, mvm.current_frame.locals[2].value.integer == 3)
}

@(test)
intrinsic_len_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {compile_lc(0), compile_intrinsic(.Len), compile_halt()}
	mvm.constpool = {vm_i64(5)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

// --- Object opcode tests -------------------------------------------------

// New_Object builds an object directly from (key, value) pairs already on
// the stack (literal pattern, same as New_Array); Get_Field reads a field
// back by key.
@(test)
new_object_literal_and_get_field_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	x_key, ok_xk := vm_string(&mvm, "x")
	y_key, ok_yk := vm_string(&mvm, "y")
	testing.expect(t, ok_xk && ok_yk)

	mvm.bytecode = {
		compile_lc(0), // "x"
		compile_lc(2), // 7
		compile_lc(1), // "y"
		compile_lc(3), // 8
		compile_new_object(2), // {x: 7, y: 8}
		compile_setl(0),
		compile_getl(0),
		compile_lc(0), // "x"
		compile_get_field(),
		compile_setl(1),
		compile_getl(0),
		compile_lc(1), // "y"
		compile_get_field(),
		compile_setl(2),
		compile_halt(),
	}
	mvm.constpool = {x_key, y_key, vm_i64(7), vm_i64(8)}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[1].value.integer == 7)
	testing.expect(t, mvm.current_frame.locals[2].value.integer == 8)
}

@(test)
new_object_stack_underflow_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	key, ok_key := vm_string(&mvm, "x")
	testing.expect(t, ok_key)

	// Only 1 value on the stack, but New_Object(1) needs a (key, value)
	mvm.bytecode = {compile_lc(0), compile_new_object(1), compile_halt()}
	mvm.constpool = {key}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
new_object_non_string_key_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	mvm.bytecode = {
		compile_lc(0), // key should be a String but is an Integer
		compile_lc(1), // value
		compile_new_object(1),
		compile_halt(),
	}
	mvm.constpool = {vm_i64(1), vm_i64(2)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
get_field_missing_key_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	x_key, ok_xk := vm_string(&mvm, "x")
	missing_key, ok_mk := vm_string(&mvm, "missing")
	testing.expect(t, ok_xk && ok_mk)

	mvm.bytecode = {
		compile_lc(0), // "x"
		compile_lc(2), // 1
		compile_new_object(1), // {x: 1}
		compile_lc(1), // "missing"
		compile_get_field(),
		compile_halt(),
	}
	mvm.constpool = {x_key, missing_key, vm_i64(1)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Illegal_Access)
}

@(test)
get_field_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	key, ok_key := vm_string(&mvm, "x")
	testing.expect(t, ok_key)

	// Not an object at all.
	mvm.bytecode = {compile_lc(1), compile_lc(0), compile_get_field(), compile_halt()}
	mvm.constpool = {key, vm_i64(1)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
get_field_key_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	x_key, ok_xk := vm_string(&mvm, "x")
	testing.expect(t, ok_xk)

	mvm.bytecode = {
		compile_lc(0), // "x"
		compile_lc(1), // 1
		compile_new_object(1), // {x: 1}
		compile_lc(2), // key should be a String but is an Integer
		compile_get_field(),
		compile_halt(),
	}
	mvm.constpool = {x_key, vm_i64(1), vm_i64(42)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
set_field_mutates_and_returns_ref_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	x_key, ok_xk := vm_string(&mvm, "x")
	testing.expect(t, ok_xk)

	mvm.bytecode = {
		compile_lc(0), // "x"
		compile_lc(1), // 1
		compile_new_object(1), // {x: 1}
		compile_setl(0),
		compile_getl(0),
		compile_lc(0), // "x"
		compile_lc(2), // 111
		compile_set_field(),
		compile_setl(0), // re-store the returned object reference
		compile_getl(0),
		compile_lc(0), // "x"
		compile_get_field(),
		compile_setl(1),
		compile_halt(),
	}
	mvm.constpool = {x_key, vm_i64(1), vm_i64(111)}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[1].value.integer == 111)
}

@(test)
set_field_adds_new_key_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	x_key, ok_xk := vm_string(&mvm, "x")
	y_key, ok_yk := vm_string(&mvm, "y")
	testing.expect(t, ok_xk && ok_yk)

	mvm.bytecode = {
		compile_lc(0), // "x"
		compile_lc(2), // 1
		compile_new_object(1), // {x: 1}
		compile_setl(0),
		compile_getl(0),
		compile_lc(1), // "y"
		compile_lc(3), // 2
		compile_set_field(), // {x: 1, y: 2}
		compile_setl(0),
		compile_getl(0),
		compile_lc(1), // "y"
		compile_get_field(),
		compile_setl(1),
		compile_halt(),
	}
	mvm.constpool = {x_key, y_key, vm_i64(1), vm_i64(2)}

	run_until_halt(&mvm, 32)

	testing.expectf(
		t,
		was_run_successful(&mvm),
		"Expected None but got %s at %s",
		mvm.error,
		mvm.error_location,
	)
	testing.expect(t, mvm.current_frame.locals[1].value.integer == 2)
}

@(test)
set_field_type_mismatch_test :: proc(t: ^testing.T) {
	mvm: Mini_Vm
	testing.expect(t, vm_init(&mvm, {}))
	defer vm_destroy(&mvm)

	key, ok_key := vm_string(&mvm, "x")
	testing.expect(t, ok_key)

	// Not an object at all.
	mvm.bytecode = {
		compile_lc(1), // fake "object" (Integer)
		compile_lc(0), // key
		compile_lc(2), // value
		compile_set_field(),
		compile_halt(),
	}
	mvm.constpool = {key, vm_i64(1), vm_i64(2)}

	run_until_halt(&mvm, 16)

	testing.expect(t, mvm.halted)
	testing.expect(t, mvm.error == .Runtime_Error)
}

@(test)
bytecode_verify_test :: proc(t: ^testing.T) {
	bytecode_1: []Instruction = {compile_lc(0), compile_lc(1), compile_goto(1000)}
	bytecode_2: []Instruction = {compile_lc(0), compile_lc(1), compile_ifg(1000)}
	ok_1 := bytecode_verify(bytecode_1)
	ok_2 := bytecode_verify(bytecode_2)
	testing.expect(t, !ok_1 && !ok_2)
}
