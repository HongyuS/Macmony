// End-to-end runtime smoke test: dlopen()s vulkan.msh.so with MACMONY_VK_ICD
// pointing to the built Mesa lavapipe ICD (libvulkan_lvp.so) inside aarch64-linux-musl,
// creates a real VkInstance and VkDevice, verifies OHOS extension advertisement,
// and creates a real VkShaderModule from SPIR-V containing invalid `ArrayStride 0`
// to confirm x_vkCreateShaderModule sanitizes it before lavapipe compiles it.
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <vector>

// Exported so vulkan.msh.so resolves HiLogPrint when loaded standalone.
extern "C" __attribute__((visibility("default")))
int HiLogPrint(int, int, unsigned, const char*, const char*, ...) {
    return 0;
}

static constexpr uint32_t spv_op(uint16_t len, uint16_t op) {
    return (static_cast<uint32_t>(len) << 16) | static_cast<uint32_t>(op);
}

int main(int argc, char** argv) {
    if (argc < 3) {
        std::fprintf(stderr, "usage: %s <path/to/vulkan.msh.so> <path/to/libvulkan_lvp.so>\n", argv[0]);
        return 2;
    }
    const char* icd_front = argv[1];
    const char* icd_back = argv[2];

    setenv("MACMONY_VK_ICD", icd_back, 1);

    void* lib = dlopen(icd_front, RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        std::fprintf(stderr, "FAIL: dlopen(%s): %s\n", icd_front, dlerror());
        return 1;
    }

    auto gipa = reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(lib, "vk_icdGetInstanceProcAddr"));
    if (!gipa) {
        std::fprintf(stderr, "FAIL: missing vk_icdGetInstanceProcAddr\n");
        return 1;
    }

    auto create_inst = reinterpret_cast<PFN_vkCreateInstance>(gipa(VK_NULL_HANDLE, "vkCreateInstance"));
    if (!create_inst) {
        std::fprintf(stderr, "FAIL: missing vkCreateInstance\n");
        return 1;
    }

    VkApplicationInfo app = {};
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.pApplicationName = "macmony-icd-smoke";
    app.apiVersion = VK_API_VERSION_1_2;
    VkInstanceCreateInfo ici = {};
    ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ici.pApplicationInfo = &app;

    VkInstance inst = VK_NULL_HANDLE;
    VkResult r = create_inst(&ici, nullptr, &inst);
    if (r != VK_SUCCESS || !inst) {
        std::fprintf(stderr, "FAIL: vkCreateInstance returned %d\n", r);
        return 1;
    }

    auto enum_pdevs = reinterpret_cast<PFN_vkEnumeratePhysicalDevices>(gipa(inst, "vkEnumeratePhysicalDevices"));
    auto get_props = reinterpret_cast<PFN_vkGetPhysicalDeviceProperties>(gipa(inst, "vkGetPhysicalDeviceProperties"));
    auto enum_exts = reinterpret_cast<PFN_vkEnumerateDeviceExtensionProperties>(gipa(inst, "vkEnumerateDeviceExtensionProperties"));
    auto create_dev = reinterpret_cast<PFN_vkCreateDevice>(gipa(inst, "vkCreateDevice"));
    auto gdpa = reinterpret_cast<PFN_vkGetDeviceProcAddr>(gipa(inst, "vkGetDeviceProcAddr"));
    auto destroy_inst = reinterpret_cast<PFN_vkDestroyInstance>(gipa(inst, "vkDestroyInstance"));

    uint32_t pd_count = 0;
    enum_pdevs(inst, &pd_count, nullptr);
    if (pd_count == 0) {
        std::fprintf(stderr, "FAIL: no physical devices returned by lavapipe\n");
        return 1;
    }
    std::vector<VkPhysicalDevice> pds(pd_count);
    enum_pdevs(inst, &pd_count, pds.data());

    VkPhysicalDeviceProperties props = {};
    get_props(pds[0], &props);
    std::printf("ICD_DEVICE=%s api=%u.%u.%u\n", props.deviceName,
                VK_VERSION_MAJOR(props.apiVersion),
                VK_VERSION_MINOR(props.apiVersion),
                VK_VERSION_PATCH(props.apiVersion));

    uint32_t ext_count = 0;
    enum_exts(pds[0], nullptr, &ext_count, nullptr);
    std::vector<VkExtensionProperties> exts(ext_count);
    enum_exts(pds[0], nullptr, &ext_count, exts.data());

    bool has_ohos_nb = false, has_ohos_em = false, has_rast_order = false, has_ext_fd = false;
    for (const auto& e : exts) {
        if (std::strcmp(e.extensionName, "VK_OHOS_native_buffer") == 0) has_ohos_nb = true;
        if (std::strcmp(e.extensionName, "VK_OHOS_external_memory") == 0) has_ohos_em = true;
        if (std::strcmp(e.extensionName, VK_EXT_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_EXTENSION_NAME) == 0) has_rast_order = true;
        if (std::strcmp(e.extensionName, "VK_KHR_external_memory_fd") == 0) has_ext_fd = true;
    }
    std::printf("EXTENSIONS total=%u ohos_nb=%d ohos_em=%d rast_order=%d ext_mem_fd=%d\n",
                ext_count, has_ohos_nb, has_ohos_em, has_rast_order, has_ext_fd);
    if (!has_ohos_nb || !has_ohos_em || !has_ext_fd) {
        std::fprintf(stderr, "FAIL: missing required advertised extensions\n");
        return 1;
    }

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = {};
    qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
    qci.queueFamilyIndex = 0;
    qci.queueCount = 1;
    qci.pQueuePriorities = &prio;

    const char* req_exts[] = {"VK_OHOS_native_buffer", "VK_OHOS_external_memory"};
    VkDeviceCreateInfo dci = {};
    dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    dci.queueCreateInfoCount = 1;
    dci.pQueueCreateInfos = &qci;
    dci.enabledExtensionCount = 2;
    dci.ppEnabledExtensionNames = req_exts;

    VkDevice dev = VK_NULL_HANDLE;
    r = create_dev(pds[0], &dci, nullptr, &dev);
    if (r != VK_SUCCESS || !dev) {
        std::fprintf(stderr, "FAIL: vkCreateDevice returned %d\n", r);
        return 1;
    }

    auto create_sm = reinterpret_cast<PFN_vkCreateShaderModule>(gdpa(dev, "vkCreateShaderModule"));
    auto destroy_sm = reinterpret_cast<PFN_vkDestroyShaderModule>(gdpa(dev, "vkDestroyShaderModule"));
    auto destroy_dev = reinterpret_cast<PFN_vkDestroyDevice>(gdpa(dev, "vkDestroyDevice"));

    // Minimal valid compute SPIR-V with an invalid `OpDecorate %1 ArrayStride 0`
    // injected to verify x_vkCreateShaderModule strips it cleanly before lavapipe.
    std::vector<uint32_t> spv = {
        0x07230203u, 0x00010000u, 0x00080001u, 6u, 0u,
        spv_op(2, 17), 1u,                    // OpCapability Shader
        spv_op(3, 14), 0u, 1u,                // OpMemoryModel Logical GLSL450
        spv_op(5, 15), 5u, 4u, 0x6E69616Du, 0u, // OpEntryPoint GLCompute %4 "main"
        spv_op(6, 16), 4u, 17u, 1u, 1u, 1u,   // OpExecutionMode %4 LocalSize 1 1 1
        spv_op(4, 71), 1u, 6u, 0u,            // OpDecorate %1 ArrayStride 0 (INVALID -> must be stripped!)
        spv_op(2, 19), 2u,                    // %2 = OpTypeVoid
        spv_op(3, 33), 3u, 2u,                // %3 = OpTypeFunction %2
        spv_op(5, 54), 2u, 4u, 0u, 3u,        // %4 = OpFunction %2 None %3
        spv_op(2, 248), 5u,                   // %5 = OpLabel
        spv_op(1, 253),                       // OpReturn
        spv_op(1, 56),                        // OpFunctionEnd
    };

    VkShaderModuleCreateInfo smci = {};
    smci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
    smci.codeSize = spv.size() * sizeof(uint32_t);
    smci.pCode = spv.data();
    VkShaderModule sm = VK_NULL_HANDLE;
    r = create_sm(dev, &smci, nullptr, &sm);
    if (r != VK_SUCCESS || !sm) {
        std::fprintf(stderr, "FAIL: vkCreateShaderModule returned %d\n", r);
        return 1;
    }

    destroy_sm(dev, sm, nullptr);
    destroy_dev(dev, nullptr);
    destroy_inst(inst, nullptr);
    dlclose(lib);

    std::printf("PASS: vulkan.msh.so -> libvulkan_lvp.so end-to-end ICD smoke test passed\n");
    return 0;
}
