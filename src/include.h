#include <stdint.h>

typedef struct MiniVm MiniVm;

MiniVm *minivm_create(void);
void minivm_destroy(MiniVm *vm);

/* Instructions the guest may still execute; each costs 1. When it reaches
 * 0, the run traps with OutOfFuel. Not refilled by the VM: what's left
 * carries over to the next run. Defaults to UINT64_MAX (no limit).
 * `vm` must not be NULL. */
void minivm_set_fuel(MiniVm *vm, uint64_t fuel);
uint64_t minivm_get_fuel(const MiniVm *vm);
