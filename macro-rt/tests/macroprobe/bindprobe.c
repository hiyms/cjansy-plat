// 仅用于验证 G4 的链接与绑定路径：dlopen 宏包，经依赖库找到 macro_shim_hooks。
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: bindprobe MACRO_SO\n");
        return 2;
    }
    void* lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (lib == NULL) {
        fprintf(stderr, "dlopen failed: %s\n", dlerror());
        return 1;
    }
    uint32_t* abi = (uint32_t*)dlsym(lib, "macro_shim_abi_version");
    if (abi == NULL) {
        fprintf(stderr, "macro_shim_abi_version missing: %s\n", dlerror());
        return 1;
    }
    void* hooks = dlsym(lib, "macro_shim_hooks");
    if (hooks == NULL) {
        fprintf(stderr, "macro_shim_hooks missing: %s\n", dlerror());
        return 1;
    }
    printf("bind ok: abi=%u hooks=%p\n", *abi, hooks);
    return 0;
}
