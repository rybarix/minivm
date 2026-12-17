#include "minivm.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Exercises the C API the way an embedder would: build a module as bytes,
 * register host functions, run, suspend, resume, read results and errors. */

static int failures = 0;
#define CHECK(cond)                                                            \
  do {                                                                         \
    if (!(cond)) {                                                             \
      fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
      failures++;                                                              \
    }                                                                          \
  } while (0)

/* --- a tiny module writer (the format is in src/vm/module.zig) --- */

typedef struct {
  uint8_t bytes[1024];
  size_t len;
} Buf;

static void put_u8(Buf *b, uint8_t v) { b->bytes[b->len++] = v; }
static void put_u16(Buf *b, uint16_t v) {
  put_u8(b, v & 0xff);
  put_u8(b, v >> 8);
}
static void put_u32(Buf *b, uint32_t v) {
  put_u16(b, v & 0xffff);
  put_u16(b, v >> 16);
}
static void put_u64(Buf *b, uint64_t v) {
  put_u32(b, (uint32_t)v);
  put_u32(b, (uint32_t)(v >> 32));
}
static void put_import(Buf *b, const char *name, uint8_t arity, uint8_t return_count) {
  put_u8(b, arity);
  put_u8(b, return_count);
  put_u8(b, (uint8_t)strlen(name));
  for (const char *c = name; *c; c++) put_u8(b, (uint8_t)*c);
}

/* Instructions: the opcode in the low byte, a 24-bit operand above it. */
enum {
  OP_ADD = 0x02, OP_RET = 0x0d, OP_PUSH_CONST = 0x0e, OP_LOAD_LOCAL = 0x0f,
  OP_STORE_LOCAL = 0x10, OP_ARRAY_NEW = 0x17, OP_ARRAY_GET = 0x19,
  OP_ARRAY_PUSH = 0x1b, OP_DUP = 0x1d, OP_CALL_HOST = 0x20,
  OP_MAKE_CLOSURE = 0x27, OP_CALL_CLOSURE = 0x28, OP_LOAD_CAPTURE = 0x29,
  OP_CELL_NEW = 0x2a,
};
#define ins(op, imm) ((uint32_t)(op) | ((uint32_t)(imm) << 8))

/* fn 0, no arguments:
 *   r = fetch([7])          import 0, "app.fetch" (1 -> 1), the host suspends
 *   return add(r[0], r[1])  import 1, "app.add" (2 -> 1), the host answers at once
 * `fetch_name` lets a test swap in another name for import 0.
 */
static Buf fetch_module(const char *fetch_name) {
  static const uint32_t code[] = {
      ins(OP_ARRAY_NEW, 1), ins(OP_DUP, 0), ins(OP_PUSH_CONST, 0),
      ins(OP_ARRAY_PUSH, 0), ins(OP_CALL_HOST, 0),               /* r = fetch([7]) */
      ins(OP_STORE_LOCAL, 0), ins(OP_LOAD_LOCAL, 0), ins(OP_PUSH_CONST, 1),
      ins(OP_ARRAY_GET, 0), ins(OP_LOAD_LOCAL, 0), ins(OP_PUSH_CONST, 2),
      ins(OP_ARRAY_GET, 0), ins(OP_CALL_HOST, 1), ins(OP_RET, 0), /* add(r[0], r[1]) */
  };
  static const int64_t constants[] = {7, 0, 1};
  const uint32_t ncode = sizeof code / sizeof code[0];

  Buf b = {.len = 0};
  memcpy(b.bytes, "MVM\0", 4);
  b.len = 4;
  put_u16(&b, 1); /* version */
  put_u16(&b, 0);
  put_u32(&b, 2); /* imports */
  put_u32(&b, 1); /* functions */
  put_u32(&b, 3); /* constants */
  put_u32(&b, ncode);
  put_u32(&b, 0); /* strings */
  put_import(&b, fetch_name, 1, 1);
  put_import(&b, "app.add", 2, 1);
  /* entry_ip, arity, return_count, locals_count, max_operands, capture_count */
  put_u32(&b, 0), put_u8(&b, 0), put_u8(&b, 1), put_u16(&b, 1), put_u16(&b, 3), put_u16(&b, 0);
  for (int i = 0; i < 3; i++) {
    put_u8(&b, MINIVM_INTEGER);
    for (int j = 0; j < 7; j++) put_u8(&b, 0);
    put_u64(&b, (uint64_t)constants[i]);
  }
  for (uint32_t i = 0; i < ncode; i++) put_u32(&b, code[i]);
  return b;
}

/* fn 0 (a): return a */
static Buf identity_module(void) {
  Buf b = {.len = 0};
  memcpy(b.bytes, "MVM\0", 4);
  b.len = 4;
  put_u16(&b, 1); /* version */
  put_u16(&b, 0);
  put_u32(&b, 0); /* imports */
  put_u32(&b, 1); /* functions */
  put_u32(&b, 0); /* constants */
  put_u32(&b, 2); /* code */
  put_u32(&b, 0); /* strings */
  put_u32(&b, 0), put_u8(&b, 1), put_u8(&b, 1), put_u16(&b, 1), put_u16(&b, 1), put_u16(&b, 0);
  put_u32(&b, ins(OP_LOAD_LOCAL, 0));
  put_u32(&b, ins(OP_RET, 0));
  return b;
}

/* fn 0: f = closure(g, [cell(0)]), return f, f()
 * fn 1, g(self): return capture 0, the cell */
static Buf closure_module(void) {
  static const uint32_t code[] = {
      ins(OP_PUSH_CONST, 0), ins(OP_CELL_NEW, 0), ins(OP_MAKE_CLOSURE, 1),
      ins(OP_DUP, 0), ins(OP_CALL_CLOSURE, 0), ins(OP_RET, 0),
      ins(OP_LOAD_CAPTURE, 0), ins(OP_RET, 0), /* g, at 6 */
  };
  const uint32_t ncode = sizeof code / sizeof code[0];
  Buf b = {.len = 0};
  memcpy(b.bytes, "MVM\0", 4);
  b.len = 4;
  put_u16(&b, 1); /* version */
  put_u16(&b, 0);
  put_u32(&b, 0); /* imports */
  put_u32(&b, 2); /* functions */
  put_u32(&b, 1); /* constants */
  put_u32(&b, ncode);
  put_u32(&b, 0); /* strings */
  put_u32(&b, 0), put_u8(&b, 0), put_u8(&b, 2), put_u16(&b, 0), put_u16(&b, 2), put_u16(&b, 0);
  put_u32(&b, 6), put_u8(&b, 1), put_u8(&b, 1), put_u16(&b, 1), put_u16(&b, 1), put_u16(&b, 1);
  put_u8(&b, MINIVM_INTEGER);
  for (int j = 0; j < 7; j++) put_u8(&b, 0);
  put_u64(&b, 0);
  for (uint32_t i = 0; i < ncode; i++) put_u32(&b, code[i]);
  return b;
}

/* --- the host --- */

/* The host's functions, and which import index each one got. */
enum { FN_NONE, FN_FETCH, FN_ADD };
static const char *const fn_names[] = {[FN_FETCH] = "app.fetch", [FN_ADD] = "app.add"};

typedef struct {
  int bound[16]; /* import index -> FN_* */
  int fetch_calls;
  int fail;     /* answer every call with MINIVM_HOST_FAILED */
  uint64_t add_cost; /* fuel add charges */
  MiniVmValue request;
  const char *reset_error; /* what minivm_reset said from inside add */
} Host;

/* After a load: look up each import by name. 0 if one has no function. */
static int bind(Host *host, MiniVm *vm) {
  uint32_t n = minivm_import_count(vm);
  if (n > 16) return 0;
  for (uint32_t i = 0; i < n; i++) {
    const char *name = minivm_import(vm, i, NULL, NULL);
    host->bound[i] = FN_NONE;
    if (strncmp(name, "std.", 4) == 0) continue; /* the VM's builtins */
    for (int f = FN_FETCH; f <= FN_ADD; f++) {
      if (strcmp(name, fn_names[f]) == 0) host->bound[i] = f;
    }
    if (host->bound[i] == FN_NONE) return 0;
  }
  return 1;
}

static int32_t dispatch(void *ctx, MiniVm *vm, uint32_t index,
                        const MiniVmValue *args, uint32_t nargs,
                        MiniVmValue *results, uint32_t nresults) {
  Host *host = ctx;
  if (host->fail) return MINIVM_HOST_FAILED;
  switch (host->bound[index]) {
  case FN_FETCH: /* fetch(request): answered later */
    host->fetch_calls++;
    host->request = args[0];
    return MINIVM_HOST_SUSPENDED;
  case FN_ADD: /* add(a, b) */
    if (nargs != 2 || nresults != 1) return MINIVM_HOST_FAILED;
    minivm_charge_fuel(vm, host->add_cost); /* out of fuel: the run traps next */
    host->reset_error = minivm_error_name(minivm_reset(vm)); /* refused: the run is still going */
    results[0].tag = MINIVM_INTEGER;
    results[0].as.integer = args[0].as.integer + args[1].as.integer;
    return MINIVM_HOST_RETURNED;
  }
  return MINIVM_HOST_FAILED;
}

static MiniVmValue integer(int64_t i) {
  MiniVmValue v = {.tag = MINIVM_INTEGER};
  v.as.integer = i;
  return v;
}

static const char *last_error(MiniVm *vm) { return minivm_error_name(minivm_error(vm)); }

int main(void) {
  Buf module = fetch_module("app.fetch");
  Host host = {0};

  /* One buffer is all the memory the VM gets. */
  size_t size = minivm_buffer_size(NULL, 64 * 1024);
  void *buffer = malloc(size);
  CHECK(minivm_create(buffer, 64, NULL) == NULL); /* the fixed parts don't fit */
  MiniVm *vm = minivm_create(buffer, size, NULL);
  CHECK(vm != NULL);
  CHECK(minivm_heap_size(vm) >= 64 * 1024 - 8); /* no program yet: the whole region */
  CHECK(minivm_load(vm, module.bytes, module.len) == 0);
  CHECK(minivm_heap_size(vm) < 64 * 1024 - 8);  /* the program took its share */
  uint32_t arity = 0, return_count = 0;
  CHECK(minivm_import_count(vm) == 2);
  CHECK(strcmp(minivm_import(vm, 1, &arity, &return_count), "app.add") == 0);
  CHECK(arity == 2 && return_count == 1);
  CHECK(minivm_import(vm, 2, NULL, NULL) == NULL);
  CHECK(bind(&host, vm));
  minivm_set_host(vm, dispatch, &host);

  /* The run suspends in fetch. */
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_SUSPENDED);
  CHECK(host.fetch_calls == 1);
  CHECK(host.request.tag == MINIVM_ARRAY);

  /* While suspended: build the response [request[0], 100]. */
  uint32_t request = (uint32_t)host.request.as.raw;
  MiniVmValue response, first;
  CHECK(minivm_array_new(vm, 2, &response) == 0);
  CHECK(minivm_array_get(vm, request, 0, &first) == 0);
  CHECK(first.as.integer == 7);
  MiniVmValue hundred = integer(100);
  CHECK(minivm_array_push(vm, (uint32_t)response.as.raw, &first) == 0);
  CHECK(minivm_array_push(vm, (uint32_t)response.as.raw, &hundred) == 0);

  /* Resume: the guest adds both elements through the host's add. */
  CHECK(minivm_resume(vm, &response, 1) == MINIVM_FINISHED);
  CHECK(minivm_result_count(vm) == 1);
  MiniVmValue result;
  CHECK(minivm_result(vm, 0, &result) == 0);
  CHECK(result.tag == MINIVM_INTEGER && result.as.integer == 107);
  printf("fetch + add through the host: %lld\n", (long long)result.as.integer);
  CHECK(host.reset_error != NULL && strcmp(host.reset_error, "NotReady") == 0);

  /* Rejected calls change nothing and say why. */
  CHECK(minivm_run(vm, 99, NULL, 0) == MINIVM_FINISHED);
  CHECK(strcmp(last_error(vm), "IllegalFunction") == 0);
  CHECK(minivm_resume(vm, NULL, 0) == MINIVM_FINISHED);
  CHECK(strcmp(last_error(vm), "NotSuspended") == 0);

  /* Run again after a reset. This time give up on the fetch. */
  minivm_reset(vm);
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_SUSPENDED);
  MiniVmValue forged = {.tag = MINIVM_ARRAY};
  forged.as.raw = 12;
  CHECK(minivm_resume(vm, &forged, 1) == MINIVM_SUSPENDED); /* a made-up handle */
  CHECK(strcmp(last_error(vm), "IllegalRef") == 0);
  CHECK(minivm_abort_host_call(vm) == MINIVM_TRAPPED);
  CHECK(strcmp(last_error(vm), "HostError") == 0);
  CHECK(minivm_trap_ip(vm) == 4); /* the call_import */

  /* A host function that fails ends the run. */
  minivm_reset(vm);
  host.fail = 1;
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_TRAPPED);
  CHECK(strcmp(last_error(vm), "HostError") == 0);
  host.fail = 0;

  /* Fuel: 3 instructions aren't enough. */
  minivm_reset(vm);
  minivm_set_fuel(vm, 3);
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_TRAPPED);
  CHECK(strcmp(last_error(vm), "OutOfFuel") == 0);
  CHECK(minivm_get_fuel(vm) == 0);

  /* add charges 1000 fuel: with less, the run traps right after it. */
  minivm_reset(vm);
  host.add_cost = 1000;
  minivm_set_fuel(vm, 1000);
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_SUSPENDED);
  CHECK(minivm_array_new(vm, 2, &response) == 0);
  CHECK(minivm_array_push(vm, (uint32_t)response.as.raw, &hundred) == 0);
  CHECK(minivm_array_push(vm, (uint32_t)response.as.raw, &hundred) == 0);
  CHECK(minivm_resume(vm, &response, 1) == MINIVM_TRAPPED);
  CHECK(strcmp(last_error(vm), "OutOfFuel") == 0);
  CHECK(minivm_trap_ip(vm) == 13); /* the ret after the call */
  CHECK(minivm_charge_fuel(vm, 1) != 0);
  host.add_cost = 0;
  minivm_set_fuel(vm, UINT64_MAX);

  /* std. names are the VM's builtins: only real ones load. */
  Buf builtin = fetch_module("std.fetch");
  CHECK(strcmp(minivm_error_name(minivm_load(vm, builtin.bytes, builtin.len)), "UnknownBuiltin") == 0);
  /* std.math.abs has fetch's signature, so it loads, and runs without the
   * dispatcher: abs of an array is the guest's own TypeMismatch. */
  Buf abs_module = fetch_module("std.math.abs");
  CHECK(minivm_load(vm, abs_module.bytes, abs_module.len) == 0);
  CHECK(bind(&host, vm));
  int calls_before = host.fetch_calls;
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_TRAPPED);
  CHECK(strcmp(last_error(vm), "TypeMismatch") == 0);
  CHECK(minivm_trap_ip(vm) == 4);
  CHECK(host.fetch_calls == calls_before);
  Buf bad_name = fetch_module("fetch");
  CHECK(strcmp(minivm_error_name(minivm_load(vm, bad_name.bytes, bad_name.len)), "InvalidImport") == 0);
  CHECK(minivm_load(vm, module.bytes, module.len) == 0);
  CHECK(bind(&host, vm)); /* after every load: indexes may differ */

  /* A malformed module is rejected and leaves no program. */
  module.bytes[0] = 'X';
  CHECK(strcmp(minivm_error_name(minivm_load(vm, module.bytes, module.len)), "BadMagic") == 0);
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_READY); /* nothing to run */
  CHECK(strcmp(last_error(vm), "IllegalFunction") == 0);
  module.bytes[0] = 'M';
  CHECK(strcmp(minivm_error_name(minivm_load(vm, module.bytes, module.len - 1)), "Truncated") == 0);
  CHECK(minivm_load(vm, module.bytes, module.len) == 0); /* a good one loads again */
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_SUSPENDED);

  /* Arrays as a run's argument and result: built while ready, read after. */
  Buf identity = identity_module();
  CHECK(minivm_load(vm, identity.bytes, identity.len) == 0);
  MiniVmValue arg, seven = integer(7), got;
  CHECK(minivm_array_new(vm, 1, &arg) == 0);
  CHECK(minivm_array_push(vm, (uint32_t)arg.as.raw, &seven) == 0);
  CHECK(minivm_run(vm, 0, &arg, 1) == MINIVM_FINISHED);
  CHECK(minivm_result(vm, 0, &result) == 0);
  CHECK(result.tag == MINIVM_ARRAY && result.as.raw == arg.as.raw);
  CHECK(minivm_array_get(vm, (uint32_t)result.as.raw, 0, &got) == 0);
  CHECK(got.as.integer == 7);
  minivm_reset(vm);
  CHECK(minivm_run(vm, 0, &arg, 1) == MINIVM_READY); /* the reset emptied the heap */
  CHECK(strcmp(last_error(vm), "IllegalRef") == 0);

  /* Strings: UTF-8 in, the same bytes out. */
  const char *cafe = "caf\xc3\xa9"; /* café */
  MiniVmValue text;
  CHECK(minivm_string_new(vm, (const uint8_t *)cafe, 5, &text) == 0);
  CHECK(text.tag == MINIVM_STRING);
  CHECK(minivm_run(vm, 0, &text, 1) == MINIVM_FINISHED);
  CHECK(minivm_result(vm, 0, &result) == 0);
  const uint8_t *bytes = NULL;
  uint32_t nbytes = 0;
  CHECK(minivm_string_bytes(vm, (uint32_t)result.as.raw, &bytes, &nbytes) == 0);
  CHECK(nbytes == 5 && memcmp(bytes, cafe, 5) == 0);
  CHECK(strcmp(minivm_error_name(minivm_string_new(vm, (const uint8_t *)"caf\xe9", 4, &text)), "InvalidUtf8") == 0);
  MiniVmValue not_a_string;
  CHECK(minivm_array_new(vm, 0, &not_a_string) == 0);
  CHECK(strcmp(minivm_error_name(minivm_string_bytes(vm, (uint32_t)not_a_string.as.raw, &bytes, &nbytes)), "IllegalRef") == 0);
  CHECK(minivm_string_new(vm, NULL, 0, &text) == 0); /* the empty string */
  minivm_reset(vm);

  /* Maps: {"caf\xc3\xa9": 1, 2: 20}, through a run and back, in order. */
  MiniVmValue map, key, value, got_key, got_value;
  int32_t found = 0;
  CHECK(minivm_map_new(vm, &map) == 0 && map.tag == MINIVM_MAP);
  CHECK(minivm_string_new(vm, (const uint8_t *)cafe, 5, &key) == 0);
  value = integer(1);
  CHECK(minivm_map_set(vm, (uint32_t)map.as.raw, &key, &value) == 0);
  key = integer(2);
  value = integer(20);
  CHECK(minivm_map_set(vm, (uint32_t)map.as.raw, &key, &value) == 0);
  CHECK(minivm_run(vm, 0, &map, 1) == MINIVM_FINISHED);
  CHECK(minivm_result(vm, 0, &result) == 0 && result.tag == MINIVM_MAP);
  uint32_t n = 0;
  CHECK(minivm_map_len(vm, (uint32_t)result.as.raw, &n) == 0 && n == 2);

  /* A fresh string with the same text finds the entry. */
  CHECK(minivm_string_new(vm, (const uint8_t *)cafe, 5, &key) == 0);
  CHECK(minivm_map_get(vm, (uint32_t)result.as.raw, &key, &got_value, &found) == 0);
  CHECK(found == 1 && got_value.as.integer == 1);
  key = integer(3);
  CHECK(minivm_map_get(vm, (uint32_t)result.as.raw, &key, &got_value, &found) == 0);
  CHECK(found == 0 && got_value.tag == MINIVM_NIL);

  uint32_t cursor = 0;
  CHECK(minivm_map_next(vm, (uint32_t)result.as.raw, &cursor, &got_key, &got_value, &found) == 0);
  CHECK(found == 1 && got_key.tag == MINIVM_STRING);
  CHECK(minivm_map_next(vm, (uint32_t)result.as.raw, &cursor, &got_key, &got_value, &found) == 0);
  CHECK(found == 1 && got_key.as.integer == 2 && got_value.as.integer == 20);
  CHECK(minivm_map_next(vm, (uint32_t)result.as.raw, &cursor, &got_key, &got_value, &found) == 0);
  CHECK(found == 0);
  /* Growing through the host: 20 entries, past several capacities, in order. */
  MiniVmValue big;
  CHECK(minivm_map_new(vm, &big) == 0);
  for (int i = 0; i < 20; i++) {
    MiniVmValue k = integer(i), v = integer(i * i);
    CHECK(minivm_map_set(vm, (uint32_t)big.as.raw, &k, &v) == 0);
  }
  CHECK(minivm_map_len(vm, (uint32_t)big.as.raw, &n) == 0 && n == 20);
  cursor = 0;
  for (int i = 0; i < 20; i++) {
    CHECK(minivm_map_next(vm, (uint32_t)big.as.raw, &cursor, &got_key, &got_value, &found) == 0);
    CHECK(found == 1 && got_key.as.integer == i && got_value.as.integer == (int64_t)i * i);
  }
  CHECK(minivm_map_next(vm, (uint32_t)big.as.raw, &cursor, &got_key, &got_value, &found) == 0 && found == 0);

  MiniVmValue not_a_map;
  CHECK(minivm_array_new(vm, 0, &not_a_map) == 0);
  CHECK(strcmp(minivm_error_name(minivm_map_len(vm, (uint32_t)not_a_map.as.raw, &n)), "IllegalRef") == 0);
  minivm_reset(vm);

  /* Closures and cells reach the host as opaque handles, usable as map keys
   * (by identity). */
  Buf closures = closure_module();
  CHECK(minivm_load(vm, closures.bytes, closures.len) == 0);
  CHECK(minivm_run(vm, 0, NULL, 0) == MINIVM_FINISHED);
  MiniVmValue fn, cell;
  CHECK(minivm_result(vm, 0, &fn) == 0 && fn.tag == MINIVM_CLOSURE);
  CHECK(minivm_result(vm, 1, &cell) == 0 && cell.tag == MINIVM_CELL);
  MiniVmValue handles;
  CHECK(minivm_map_new(vm, &handles) == 0);
  value = integer(1);
  CHECK(minivm_map_set(vm, (uint32_t)handles.as.raw, &fn, &value) == 0);
  CHECK(minivm_map_get(vm, (uint32_t)handles.as.raw, &fn, &got_value, &found) == 0);
  CHECK(found == 1 && got_value.as.integer == 1);
  CHECK(minivm_map_get(vm, (uint32_t)handles.as.raw, &cell, &got_value, &found) == 0 && found == 0);

  /* The host keeps the closure and calls it later. Pinned, it survives a
   * collection, and so does the cell it captured. */
  uint32_t pin;
  CHECK(minivm_pin(vm, &fn, &pin) == 0);
  CHECK(minivm_collect(vm) == 0);
  CHECK(minivm_call_closure(vm, &fn, NULL, 0) == MINIVM_FINISHED);
  CHECK(minivm_result(vm, 0, &result) == 0);
  CHECK(result.tag == MINIVM_CELL && result.as.raw == cell.as.raw);
  CHECK(minivm_call_closure(vm, &fn, &value, 1) == MINIVM_FINISHED); /* g takes no arguments */
  CHECK(strcmp(last_error(vm), "ArityMismatch") == 0);
  CHECK(minivm_call_closure(vm, &value, NULL, 0) == MINIVM_FINISHED); /* not a closure */
  CHECK(strcmp(last_error(vm), "TypeMismatch") == 0);
  CHECK(strcmp(minivm_error_name(minivm_pin(vm, &value, &pin)), "TypeMismatch") == 0); /* scalars need no pin */
  CHECK(minivm_unpin(vm, pin) == 0);
  CHECK(strcmp(minivm_error_name(minivm_unpin(vm, pin)), "InvalidPin") == 0);
  /* Unpinned, it's garbage after the next collection. */
  CHECK(minivm_collect(vm) == 0);
  CHECK(minivm_call_closure(vm, &fn, NULL, 0) == MINIVM_FINISHED);
  CHECK(strcmp(last_error(vm), "IllegalRef") == 0);
  minivm_reset(vm);

  /* The smallest region the program fits in: below it the load fails, and
   * at it the heap is too small for the guest's first array. */
  size_t region = 0;
  int32_t err;
  void *small = NULL;
  MiniVm *tiny = NULL;
  do {
    free(small);
    region += 8;
    small = malloc(minivm_buffer_size(NULL, region));
    tiny = minivm_create(small, minivm_buffer_size(NULL, region), NULL);
    err = minivm_load(tiny, module.bytes, module.len);
    CHECK(err == 0 || strcmp(minivm_error_name(err), "OutOfMemory") == 0);
  } while (err != 0 && region < 4096);
  printf("program fits in a %zu-byte region, leaving %u bytes of heap\n", region, minivm_heap_size(tiny));
  minivm_set_host(tiny, dispatch, &host);
  CHECK(minivm_run(tiny, 0, NULL, 0) == MINIVM_TRAPPED);
  CHECK(strcmp(last_error(tiny), "HeapExhausted") == 0);
  free(small);

  free(buffer); /* the VM is gone with its buffer */

  if (failures) {
    fprintf(stderr, "%d check(s) failed\n", failures);
    return 1;
  }
  puts("all C API checks passed");
  return 0;
}
