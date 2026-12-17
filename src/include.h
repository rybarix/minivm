#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * minivm C API.
 *
 * Lifecycle:
 *   size = minivm_buffer_size(NULL, 1 << 20)  room for 1 MiB of program and heap
 *   buffer = malloc(size)                     or static, or an arena
 *   vm = minivm_create(buffer, size, NULL)    defaults, or a MiniVmConfig
 *   minivm_load(vm, bytes, len)               a module (see src/vm/module.zig)
 *   minivm_set_host(vm, dispatcher, ctx)      if the module imports host functions
 *   state = minivm_run(vm, 0, args, nargs)
 *   while (state == MINIVM_SUSPENDED) state = minivm_resume(vm, results, n)
 *   minivm_result(vm, 0, &value)              when MINIVM_FINISHED
 *   free(buffer)                              the VM is gone with it
 *
 * Memory: the VM never allocates. Everything it uses comes from the buffer
 * the host passes to minivm_create, which bounds what a guest can ever use.
 * The buffer holds the VM's fixed parts (sized by MiniVmConfig), and the
 * rest is shared by the loaded program and the heap.
 *
 * Errors: calls return an error code (0: none) or the VM's state. In both
 * cases minivm_error(vm) is the last call's code and minivm_error_name()
 * turns it into a name. Codes are stable across versions.
 *
 * Pointers must not be NULL unless stated. The VM trusts its host: it
 * checks everything the guest does, and every value and ref the host hands
 * in, but not that the host respects these rules.
 */

typedef struct MiniVm MiniVm;

/* Sizes of a VM's fixed parts. A field left 0 takes its default. The heap
 * is whatever the buffer has left after these and the program. */
typedef struct {
  uint32_t stack_size;       /* Values for locals and operands (1024) */
  uint32_t frame_count;      /* call depth (256) */
  uint32_t gc_worklist_size; /* GC worklist entries (256), any size works */
  uint32_t pin_count;        /* values the host can pin at once (64), see minivm_pin */
} MiniVmConfig;

/* A guest value, 16 bytes. `tag` says how to read `as`. */
enum {
  MINIVM_NIL = 0,     /* as.raw is 0 */
  MINIVM_INTEGER = 1, /* as.integer */
  MINIVM_FLOAT = 2,   /* as.number */
  MINIVM_BOOLEAN = 3, /* as.raw is 0 or 1 */
  MINIVM_ARRAY = 4,   /* as.raw is the array's handle, see the array API */
  MINIVM_STRING = 5,  /* as.raw is the string's handle, see the string API */
  MINIVM_MAP = 6,     /* as.raw is the map's handle, see the map API */
  MINIVM_CLOSURE = 7, /* as.raw is the closure's handle: a function and its captures */
  MINIVM_CELL = 8,    /* as.raw is the cell's handle: a box closures share */
};

typedef struct {
  uint8_t tag;
  uint8_t _reserved[7]; /* must be 0 */
  union {
    int64_t integer;
    double number;
    uint64_t raw;
  } as;
} MiniVmValue;

/* VM states, as minivm_run, minivm_resume and minivm_state return them. */
enum {
  MINIVM_READY = 0,     /* loaded or reset, waiting for a run */
  MINIVM_RUNNING = 1,   /* only seen from inside a host function */
  MINIVM_SUSPENDED = 2, /* waiting for minivm_resume or minivm_abort_host_call */
  MINIVM_FINISHED = 3,  /* results are ready, and the next run can start */
  MINIVM_TRAPPED = 4,   /* the guest trapped, see minivm_error and minivm_trap_ip */
};

/* Bytes a buffer needs for `config` (may be NULL) with `region_size` bytes
 * left for the program and the heap. Any buffer address works. SIZE_MAX
 * if that doesn't fit in a size_t. */
size_t minivm_buffer_size(const MiniVmConfig *config, size_t region_size);

/* Sets up a VM in `buffer`. The host owns the buffer and keeps it while it
 * uses the VM. There's no destroy: freeing the buffer ends the VM. NULL if
 * the fixed parts don't fit. config may be NULL. */
MiniVm *minivm_create(void *buffer, size_t len, const MiniVmConfig *config);

/* Parses, checks and installs a module, then gives the heap the rest of the
 * region. Resets the VM: a run in progress is dropped and the heap is
 * emptied. The bytes aren't kept. The new program takes the old one's
 * place, so a failed load leaves no program. Returns an error code. */
int32_t minivm_load(MiniVm *vm, const uint8_t *bytes, size_t len);

/* Bytes of heap left by the loaded program (the whole region if none). */
uint32_t minivm_heap_size(const MiniVm *vm);

/* Back to MINIVM_READY with an empty heap and no pins, keeping program and
 * fuel. Needed before running again after a trap. Returns an error code:
 * NotReady from inside a host function, where the run is still going. */
int32_t minivm_reset(MiniVm *vm);

int32_t minivm_state(const MiniVm *vm);
int32_t minivm_error(const MiniVm *vm);
const char *minivm_error_name(int32_t code); /* "" for 0 */

/* Runs function `entry`, from MINIVM_READY or MINIVM_FINISHED. args may be
 * NULL when nargs is 0. Runs share one heap until a reset, so a run can
 * use what earlier runs built. A heap argument must be live: built with the
 * host API since the last run, or pinned (see minivm_pin). Returns the state
 * afterwards, or the unchanged state when the call was rejected (see
 * minivm_error). */
int32_t minivm_run(MiniVm *vm, uint32_t entry, const MiniVmValue *args, uint32_t nargs);

/* Calls a guest closure, like minivm_run calls a function: the closure the
 * guest returned or passed to a host function, pinned since. Its function
 * gets the closure as local 0 and `args` after it, as with call_closure, so
 * nargs is its arity minus 1. Returns the state like minivm_run. */
int32_t minivm_call_closure(MiniVm *vm, const MiniVmValue *closure, const MiniVmValue *args, uint32_t nargs);

/* Finishes the host call a suspended VM waits on, with its results, and
 * continues the run. Returns the state afterwards, like minivm_run. A wrong
 * count or a bad array handle is rejected and the VM stays suspended. */
int32_t minivm_resume(MiniVm *vm, const MiniVmValue *results, uint32_t nresults);

/* Ends a suspended run: the guest traps with HostError. For when the guest
 * can't continue (shutdown, a time limit). A failure the guest should
 * handle is a value, passed with minivm_resume. Returns the state. */
int32_t minivm_abort_host_call(MiniVm *vm);

uint32_t minivm_trap_ip(const MiniVm *vm); /* when MINIVM_TRAPPED */
/* Results of a finished run. Heap results stay readable with the host API
 * until the next run, minivm_collect, reset or load. Pin one to keep it. */
uint32_t minivm_result_count(const MiniVm *vm);
int32_t minivm_result(MiniVm *vm, uint32_t index, MiniVmValue *out);

/* Instructions the guest may still execute. Each costs 1, and at 0 the run
 * traps with OutOfFuel. The VM never refills it, so what's left carries
 * over to the next run. Defaults to UINT64_MAX (no limit). */
void minivm_set_fuel(MiniVm *vm, uint64_t fuel);
uint64_t minivm_get_fuel(const MiniVm *vm);

/* For host functions: takes `amount` fuel for work done on the guest's
 * behalf, so an expensive call costs like the instructions it replaces.
 * Returns OutOfFuel if there wasn't that much. The fuel is then 0 and the
 * run traps before its next instruction (after the resume, if the call
 * suspends), so the host may stop its work early. */
int32_t minivm_charge_fuel(MiniVm *vm, uint64_t amount);

/*
 * Pins: heap values the host keeps across runs. A run collects garbage, and
 * the only roots outside it are pins, so a handle the host keeps without a
 * pin may later name a freed or different object. A pin's handle is a small
 * number, valid until minivm_unpin or a reset. Each returns an error code:
 * PinsFull, InvalidPin, TypeMismatch for a scalar (it needs no pin), or
 * IllegalRef. Pinning works in any state, so a host function can pin a
 * closure the guest passes it.
 */
int32_t minivm_pin(MiniVm *vm, const MiniVmValue *value, uint32_t *handle);
int32_t minivm_unpin(MiniVm *vm, uint32_t handle);

/* Collects garbage between runs (MINIVM_READY or MINIVM_FINISHED), for when
 * the host API runs out of heap: those never collect. Only pins and a
 * finished run's results survive. Returns an error code. */
int32_t minivm_collect(MiniVm *vm);

/* Testing aid: collect garbage before every allocating instruction. */
void minivm_set_gc_stress(MiniVm *vm, int32_t on);
uint64_t minivm_gc_runs(const MiniVm *vm);

/*
 * Host functions.
 *
 * A module imports functions by name, like "app.fetch" (dot-separated
 * segments of letters, digits and `_`). Names starting with "std." are the
 * VM's builtins (see src/vm/builtins.zig): a module can only import ones
 * that exist, with their signature, and the VM runs them itself. After
 * minivm_load, the host looks up the imports with minivm_import to see which
 * index is which, skipping std. ones.
 *
 * The guest calls the other imports by index. They go to one dispatcher per VM,
 * which writes exactly `nresults` values into `results` (all nil on entry)
 * and returns one of the MINIVM_HOST_* codes. `args` stay valid, and every
 * array handle the host holds stays valid, until the call completes: no GC
 * runs while host code runs or the VM is suspended.
 *
 * Returning MINIVM_HOST_SUSPENDED makes minivm_run (or minivm_resume)
 * return MINIVM_SUSPENDED. Finish later with minivm_resume.
 * MINIVM_HOST_FAILED ends the run: the guest traps with HostError.
 *
 * In a WebAssembly build without a dispatcher, calls go to the imported
 * function env.minivm_host_call, which has the same signature.
 */
enum {
  MINIVM_HOST_RETURNED = 0,
  MINIVM_HOST_SUSPENDED = 1,
  MINIVM_HOST_FAILED = 2,
};

typedef int32_t (*MiniVmHostFn)(void *ctx, MiniVm *vm, uint32_t index,
                                const MiniVmValue *args, uint32_t nargs,
                                MiniVmValue *results, uint32_t nresults);

void minivm_set_host(MiniVm *vm, MiniVmHostFn dispatcher, void *ctx); /* dispatcher may be NULL */

/* The loaded program's imports. minivm_import returns import `index`'s
 * name (0-terminated, valid until the next minivm_load) and stores its
 * signature, or returns NULL if there's no such import. arity and
 * return_count may be NULL. */
uint32_t minivm_import_count(const MiniVm *vm);
const char *minivm_import(const MiniVm *vm, uint32_t index, uint32_t *arity, uint32_t *return_count);

/*
 * Arrays, for host functions, for the host while the VM is suspended, for
 * a run's arguments and for its results (see minivm_run and minivm_result).
 * No GC runs outside a run (except minivm_collect), so handles stay valid
 * until the next run, collect, reset or load, or longer if pinned. During a
 * run, only those the guest can reach or the host pinned stay valid.
 * An array is passed as its handle: `as.raw` of a MINIVM_ARRAY value. Every
 * call is checked like the guest's own instructions, so a bad handle fails
 * with IllegalRef. Each returns an error code. These never collect garbage,
 * so they can fail with HeapExhausted even when the heap holds garbage.
 */
int32_t minivm_array_new(MiniVm *vm, uint32_t capacity, MiniVmValue *out);
int32_t minivm_array_len(MiniVm *vm, uint32_t array, uint32_t *out);
int32_t minivm_array_get(MiniVm *vm, uint32_t array, uint32_t index, MiniVmValue *out);
int32_t minivm_array_set(MiniVm *vm, uint32_t array, uint32_t index, const MiniVmValue *value);
int32_t minivm_array_push(MiniVm *vm, uint32_t array, const MiniVmValue *value);
int32_t minivm_array_pop(MiniVm *vm, uint32_t array, MiniVmValue *out);

/*
 * Maps: keys to values, in insertion order. Any value is a key: strings
 * match by content, arrays, maps, closures and cells by identity, integer 1
 * isn't float 1.0, NaN matches NaN and -0 matches 0. Handles follow the array rules, and
 * these never collect garbage either.
 */
int32_t minivm_map_new(MiniVm *vm, MiniVmValue *out);
int32_t minivm_map_len(MiniVm *vm, uint32_t map, uint32_t *out);

/* *found is 1 and *out the value, or *found is 0 and *out nil. */
int32_t minivm_map_get(MiniVm *vm, uint32_t map, const MiniVmValue *key, MiniVmValue *out, int32_t *found);
int32_t minivm_map_set(MiniVm *vm, uint32_t map, const MiniVmValue *key, const MiniVmValue *value);

/* Iterates in insertion order: start with *cursor = 0 and call until *found
 * is 0. Each call stores the next entry and advances *cursor. Don't change
 * the map while iterating. */
int32_t minivm_map_next(MiniVm *vm, uint32_t map, uint32_t *cursor, MiniVmValue *key,
                        MiniVmValue *value, int32_t *found);

/*
 * Strings: immutable UTF-8, passed as their handle (`as.raw` of a
 * MINIVM_STRING value). Handles follow the same rules as array handles.
 */

/* A new string holding a copy of `bytes`. InvalidUtf8 unless they're valid
 * UTF-8. bytes may be NULL when len is 0. Never collects garbage, like the
 * array API. */
int32_t minivm_string_new(MiniVm *vm, const uint8_t *bytes, uint32_t len, MiniVmValue *out);

/* The string's bytes, inside the VM's buffer, not 0-terminated. Valid until
 * the string could be collected: the next run, resume, reset or load. */
int32_t minivm_string_bytes(MiniVm *vm, uint32_t string, const uint8_t **bytes, uint32_t *len);

#ifdef __cplusplus
}
#endif
