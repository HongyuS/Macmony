// Lightweight libvulkan.so loader shim used ONLY by standalone pre-init
// guest smoke tests (macmony.smoke=zink) when HarmonyOS samgr/param
// services are not booted. Forwards vkGetInstanceProcAddr / vkGetDeviceProcAddr
// directly to /vendor/lib64/passthrough/vulkan.msh.so.
#include <dlfcn.h>
#include <stddef.h>

typedef void (*PFN_vkVoidFunction)(void);
typedef PFN_vkVoidFunction (*PFN_gipa)(void*, const char*);
typedef PFN_vkVoidFunction (*PFN_gdpa)(void*, const char*);

static void* load_icd(void) {
    static void* h = NULL;
    if (!h) {
        h = dlopen("/vendor/lib64/passthrough/vulkan.msh.so", RTLD_NOW | RTLD_LOCAL);
    }
    return h;
}

__attribute__((visibility("default")))
PFN_vkVoidFunction vkGetInstanceProcAddr(void* instance, const char* name) {
    static PFN_gipa fn = NULL;
    if (!fn) {
        void* h = load_icd();
        if (h) fn = (PFN_gipa)dlsym(h, "vk_icdGetInstanceProcAddr");
    }
    return fn ? fn(instance, name) : NULL;
}

__attribute__((visibility("default")))
PFN_vkVoidFunction vkGetDeviceProcAddr(void* device, const char* name) {
    static PFN_gdpa fn = NULL;
    if (!fn) {
        void* h = load_icd();
        if (h) fn = (PFN_gdpa)dlsym(h, "vkGetDeviceProcAddr");
    }
    return fn ? fn(device, name) : NULL;
}
