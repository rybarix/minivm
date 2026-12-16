#include "minivm.h"
#include <stdio.h>

int main(void) {
  MiniVm *vm = minivm_create();
  if (vm == NULL) {
    fprintf(stderr, "Failed to create VM\n");
    return 1;
  }

  puts("VM created successfully");

  minivm_set_fuel(vm, 1000);
  if (minivm_get_fuel(vm) != 1000) {
    fprintf(stderr, "Fuel not set\n");
    minivm_destroy(vm);
    return 1;
  }
  puts("Fuel set successfully");

  minivm_destroy(vm);
  puts("VM destroyed successfully");

  return 0;
}
