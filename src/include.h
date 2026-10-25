typedef struct MiniVm MiniVm;

MiniVm *minivm_create(void);
void minivm_destroy(MiniVm *vm);
