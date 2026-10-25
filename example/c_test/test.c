#include "minivm.h"
#include <stdio.h>

int main(void) {
  MiniVm *vm = minivm_create();
  if (vm == NULL) {
    fprintf(stderr, "Failed to create VM\n");
    return 1;
  }

  puts("VM created successfully");

  minivm_destroy(vm);
  puts("VM destroyed successfully");

  return 0;
}
