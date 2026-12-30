// Standalone guest aarch64-linux-musl Vulkan smoke test for Mesa Venus
// (libvulkan_virtio.so), lavapipe (libvulkan_lvp.so), and vulkan.msh.so.
//
// Exercises:
//  1. ICD load + VkInstance / VkPhysicalDevice / VkDevice enumeration & caps
//  2. Compute shader dispatch (1024 uint32 elements: out[i] = in[i] * 3 + 7)
//  3. Graphics render pass (64x64 RGBA8 clear + triangle) + pixel readback
//  4. DDGR 16x overlapping-triangle subpassLoad input-attachment self-read
//     (exact R=16, G=32 across all 4096 pixels)
//  5. SPIR-V OpDecorate ArrayStride 0 sanitization (when routed via vulkan.msh.so)
//
// Zero libstdc++ dependencies: links only against musl libc.so so it runs both
// inside HarmonyOS userland (under msh) and directly from BusyBox initramfs.
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include "smoke_comp.h"
#include "smoke_tri_vert.h"
#include "smoke_tri_frag.h"
#include "smoke_ddgr_frag.h"

extern "C" __attribute__((visibility("default")))
int HiLogPrint(int, int, unsigned, const char*, const char*, ...) {
    return 0;
}

struct VkCtx {
    void* lib = nullptr;
    PFN_vkGetInstanceProcAddr gipa = nullptr;
    PFN_vkGetDeviceProcAddr gdpa = nullptr;
    VkInstance inst = VK_NULL_HANDLE;
    VkPhysicalDevice pd = VK_NULL_HANDLE;
    VkDevice dev = VK_NULL_HANDLE;
    VkQueue queue = VK_NULL_HANDLE;
    uint32_t qfam = 0;
    VkCommandPool pool = VK_NULL_HANDLE;
    VkPhysicalDeviceProperties props = {};
    VkPhysicalDeviceMemoryProperties mem_props = {};
    bool has_rast_order = false;
    bool has_feedback_loop = false;
    bool has_dma_buf = false;
    bool has_ohos_nb = false;
};

#define INST_FN(ctx, name) reinterpret_cast<PFN_##name>((ctx).gipa((ctx).inst, #name))
#define DEV_FN(ctx, name) reinterpret_cast<PFN_##name>((ctx).gdpa((ctx).dev, #name))

static uint32_t find_mem_type(const VkCtx& c, uint32_t bits, VkMemoryPropertyFlags req) {
    for (uint32_t i = 0; i < c.mem_props.memoryTypeCount; i++) {
        if ((bits & (1u << i)) && (c.mem_props.memoryTypes[i].propertyFlags & req) == req)
            return i;
    }
    for (uint32_t i = 0; i < c.mem_props.memoryTypeCount; i++) {
        if (bits & (1u << i)) return i;
    }
    return UINT32_MAX;
}

static bool submit_and_wait(const VkCtx& c, VkCommandBuffer cmd) {
    auto create_fence = DEV_FN(c, vkCreateFence);
    auto destroy_fence = DEV_FN(c, vkDestroyFence);
    auto queue_submit = DEV_FN(c, vkQueueSubmit);
    auto wait_fences = DEV_FN(c, vkWaitForFences);

    VkFenceCreateInfo fci = {VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, nullptr, 0};
    VkFence fence = VK_NULL_HANDLE;
    if (create_fence(c.dev, &fci, nullptr, &fence) != VK_SUCCESS) return false;
    VkSubmitInfo si = {VK_STRUCTURE_TYPE_SUBMIT_INFO, nullptr, 0, nullptr, nullptr, 1, &cmd, 0, nullptr};
    VkResult r = queue_submit(c.queue, 1, &si, fence);
    if (r == VK_SUCCESS) r = wait_fences(c.dev, 1, &fence, VK_TRUE, 10000000000ull);
    destroy_fence(c.dev, fence, nullptr);
    return r == VK_SUCCESS;
}

static bool run_compute_test(const VkCtx& c, const uint32_t* spv, size_t spv_bytes, const char* label) {
    constexpr uint32_t N = 1024;
    constexpr VkDeviceSize BYTES = N * sizeof(uint32_t);

    auto create_buf = DEV_FN(c, vkCreateBuffer);
    auto destroy_buf = DEV_FN(c, vkDestroyBuffer);
    auto get_buf_mr = DEV_FN(c, vkGetBufferMemoryRequirements);
    auto alloc_mem = DEV_FN(c, vkAllocateMemory);
    auto free_mem = DEV_FN(c, vkFreeMemory);
    auto bind_buf = DEV_FN(c, vkBindBufferMemory);
    auto map_mem = DEV_FN(c, vkMapMemory);
    auto unmap_mem = DEV_FN(c, vkUnmapMemory);
    auto create_sm = DEV_FN(c, vkCreateShaderModule);
    auto destroy_sm = DEV_FN(c, vkDestroyShaderModule);
    auto create_dsl = DEV_FN(c, vkCreateDescriptorSetLayout);
    auto destroy_dsl = DEV_FN(c, vkDestroyDescriptorSetLayout);
    auto create_pl = DEV_FN(c, vkCreatePipelineLayout);
    auto destroy_pl = DEV_FN(c, vkDestroyPipelineLayout);
    auto create_cp = DEV_FN(c, vkCreateComputePipelines);
    auto destroy_pipe = DEV_FN(c, vkDestroyPipeline);
    auto create_dp = DEV_FN(c, vkCreateDescriptorPool);
    auto destroy_dp = DEV_FN(c, vkDestroyDescriptorPool);
    auto alloc_ds = DEV_FN(c, vkAllocateDescriptorSets);
    auto update_ds = DEV_FN(c, vkUpdateDescriptorSets);
    auto alloc_cb = DEV_FN(c, vkAllocateCommandBuffers);
    auto free_cb = DEV_FN(c, vkFreeCommandBuffers);
    auto begin_cb = DEV_FN(c, vkBeginCommandBuffer);
    auto end_cb = DEV_FN(c, vkEndCommandBuffer);
    auto cmd_bind_pipe = DEV_FN(c, vkCmdBindPipeline);
    auto cmd_bind_ds = DEV_FN(c, vkCmdBindDescriptorSets);
    auto cmd_dispatch = DEV_FN(c, vkCmdDispatch);

    VkBuffer bufs[2] = {};
    VkDeviceMemory mems[2] = {};
    for (int i = 0; i < 2; i++) {
        VkBufferCreateInfo bci = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, nullptr, 0, BYTES,
                                  VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, nullptr};
        if (create_buf(c.dev, &bci, nullptr, &bufs[i]) != VK_SUCCESS) {
            fprintf(stderr, "FAIL[%s]: vkCreateBuffer(%d)\n", label, i);
            return false;
        }
        VkMemoryRequirements mr = {};
        get_buf_mr(c.dev, bufs[i], &mr);
        uint32_t mt = find_mem_type(c, mr.memoryTypeBits,
                                    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        if (mt == UINT32_MAX) {
            fprintf(stderr, "FAIL[%s]: no host-coherent memory type\n", label);
            return false;
        }
        VkMemoryAllocateInfo mai = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, mr.size, mt};
        if (alloc_mem(c.dev, &mai, nullptr, &mems[i]) != VK_SUCCESS ||
            bind_buf(c.dev, bufs[i], mems[i], 0) != VK_SUCCESS) {
            fprintf(stderr, "FAIL[%s]: alloc/bind buffer %d\n", label, i);
            return false;
        }
    }

    uint32_t* in_ptr = nullptr;
    uint32_t* out_ptr = nullptr;
    if (map_mem(c.dev, mems[0], 0, BYTES, 0, reinterpret_cast<void**>(&in_ptr)) != VK_SUCCESS ||
        map_mem(c.dev, mems[1], 0, BYTES, 0, reinterpret_cast<void**>(&out_ptr)) != VK_SUCCESS) {
        fprintf(stderr, "FAIL[%s]: vkMapMemory\n", label);
        return false;
    }
    for (uint32_t i = 0; i < N; i++) {
        in_ptr[i] = i + 100u;
        out_ptr[i] = 0xDEADBEEFu;
    }

    VkShaderModuleCreateInfo smci = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, nullptr, 0, spv_bytes, spv};
    VkShaderModule sm = VK_NULL_HANDLE;
    VkResult r = create_sm(c.dev, &smci, nullptr, &sm);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "FAIL[%s]: vkCreateShaderModule r=%d\n", label, r);
        return false;
    }

    VkDescriptorSetLayoutBinding bindings[2] = {
        {0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr},
        {1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr},
    };
    VkDescriptorSetLayoutCreateInfo dslci = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, nullptr, 0, 2, bindings};
    VkDescriptorSetLayout dsl = VK_NULL_HANDLE;
    create_dsl(c.dev, &dslci, nullptr, &dsl);

    VkPipelineLayoutCreateInfo plci = {VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, nullptr, 0, 1, &dsl, 0, nullptr};
    VkPipelineLayout pl = VK_NULL_HANDLE;
    create_pl(c.dev, &plci, nullptr, &pl);

    VkComputePipelineCreateInfo cpci = {VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO};
    cpci.stage = {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, nullptr, 0,
                  VK_SHADER_STAGE_COMPUTE_BIT, sm, "main", nullptr};
    cpci.layout = pl;
    VkPipeline pipe = VK_NULL_HANDLE;
    r = create_cp(c.dev, VK_NULL_HANDLE, 1, &cpci, nullptr, &pipe);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "FAIL[%s]: vkCreateComputePipelines r=%d\n", label, r);
        return false;
    }

    VkDescriptorPoolSize dps = {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 2};
    VkDescriptorPoolCreateInfo dpci = {VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, nullptr, 0, 1, 1, &dps};
    VkDescriptorPool dpool = VK_NULL_HANDLE;
    create_dp(c.dev, &dpci, nullptr, &dpool);

    VkDescriptorSetAllocateInfo dsai = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, nullptr, dpool, 1, &dsl};
    VkDescriptorSet ds = VK_NULL_HANDLE;
    alloc_ds(c.dev, &dsai, &ds);

    VkDescriptorBufferInfo dbis[2] = {{bufs[0], 0, BYTES}, {bufs[1], 0, BYTES}};
    VkWriteDescriptorSet writes[2] = {
        {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, ds, 0, 0, 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, nullptr, &dbis[0], nullptr},
        {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, ds, 1, 0, 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, nullptr, &dbis[1], nullptr},
    };
    update_ds(c.dev, 2, writes, 0, nullptr);

    VkCommandBufferAllocateInfo cbai = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, nullptr, c.pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1};
    VkCommandBuffer cmd = VK_NULL_HANDLE;
    alloc_cb(c.dev, &cbai, &cmd);
    VkCommandBufferBeginInfo cbbi = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, nullptr, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, nullptr};
    begin_cb(cmd, &cbbi);
    cmd_bind_pipe(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
    cmd_bind_ds(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, nullptr);
    cmd_dispatch(cmd, N / 64, 1, 1);
    end_cb(cmd);

    bool ok = submit_and_wait(c, cmd);
    uint32_t mismatches = 0;
    if (ok) {
        for (uint32_t i = 0; i < N; i++) {
            uint32_t expected = (i + 100u) * 3u + 7u;
            if (out_ptr[i] != expected) {
                if (mismatches < 4)
                    fprintf(stderr, "FAIL[%s]: idx %u got %u expected %u\n", label, i, out_ptr[i], expected);
                mismatches++;
            }
        }
        ok = (mismatches == 0);
    }

    free_cb(c.dev, c.pool, 1, &cmd);
    destroy_dp(c.dev, dpool, nullptr);
    destroy_pipe(c.dev, pipe, nullptr);
    destroy_pl(c.dev, pl, nullptr);
    destroy_dsl(c.dev, dsl, nullptr);
    destroy_sm(c.dev, sm, nullptr);
    for (int i = 0; i < 2; i++) {
        unmap_mem(c.dev, mems[i]);
        destroy_buf(c.dev, bufs[i], nullptr);
        free_mem(c.dev, mems[i], nullptr);
    }

    printf("VENUS_SMOKE_%s=%s checked=%u mismatches=%u\n", label, ok ? "PASS" : "FAIL", N, mismatches);
    return ok;
}

static bool run_render_test(const VkCtx& c, bool ddgr_self_read, bool force_feedback_loop) {
    constexpr uint32_t W = 64, H = 64;
    constexpr uint32_t OVERLAPS = 16;
    const char* label = ddgr_self_read ? "DDGR_SELF_READ" : "RENDER";

    auto create_img = DEV_FN(c, vkCreateImage);
    auto destroy_img = DEV_FN(c, vkDestroyImage);
    auto get_img_mr = DEV_FN(c, vkGetImageMemoryRequirements);
    auto alloc_mem = DEV_FN(c, vkAllocateMemory);
    auto free_mem = DEV_FN(c, vkFreeMemory);
    auto bind_img = DEV_FN(c, vkBindImageMemory);
    auto create_iv = DEV_FN(c, vkCreateImageView);
    auto destroy_iv = DEV_FN(c, vkDestroyImageView);
    auto create_rp = DEV_FN(c, vkCreateRenderPass);
    auto destroy_rp = DEV_FN(c, vkDestroyRenderPass);
    auto create_fb = DEV_FN(c, vkCreateFramebuffer);
    auto destroy_fb = DEV_FN(c, vkDestroyFramebuffer);
    auto create_sm = DEV_FN(c, vkCreateShaderModule);
    auto destroy_sm = DEV_FN(c, vkDestroyShaderModule);
    auto create_dsl = DEV_FN(c, vkCreateDescriptorSetLayout);
    auto destroy_dsl = DEV_FN(c, vkDestroyDescriptorSetLayout);
    auto create_dp = DEV_FN(c, vkCreateDescriptorPool);
    auto destroy_dp = DEV_FN(c, vkDestroyDescriptorPool);
    auto alloc_ds = DEV_FN(c, vkAllocateDescriptorSets);
    auto update_ds = DEV_FN(c, vkUpdateDescriptorSets);
    auto create_pl = DEV_FN(c, vkCreatePipelineLayout);
    auto destroy_pl = DEV_FN(c, vkDestroyPipelineLayout);
    auto create_gp = DEV_FN(c, vkCreateGraphicsPipelines);
    auto destroy_pipe = DEV_FN(c, vkDestroyPipeline);
    auto create_buf = DEV_FN(c, vkCreateBuffer);
    auto destroy_buf = DEV_FN(c, vkDestroyBuffer);
    auto get_buf_mr = DEV_FN(c, vkGetBufferMemoryRequirements);
    auto bind_buf = DEV_FN(c, vkBindBufferMemory);
    auto map_mem = DEV_FN(c, vkMapMemory);
    auto unmap_mem = DEV_FN(c, vkUnmapMemory);
    auto alloc_cb = DEV_FN(c, vkAllocateCommandBuffers);
    auto free_cb = DEV_FN(c, vkFreeCommandBuffers);
    auto begin_cb = DEV_FN(c, vkBeginCommandBuffer);
    auto end_cb = DEV_FN(c, vkEndCommandBuffer);
    auto cmd_begin_rp = DEV_FN(c, vkCmdBeginRenderPass);
    auto cmd_end_rp = DEV_FN(c, vkCmdEndRenderPass);
    auto cmd_bind_pipe = DEV_FN(c, vkCmdBindPipeline);
    auto cmd_bind_ds = DEV_FN(c, vkCmdBindDescriptorSets);
    auto cmd_draw = DEV_FN(c, vkCmdDraw);
    auto cmd_copy_img_buf = DEV_FN(c, vkCmdCopyImageToBuffer);

    bool use_fb = ddgr_self_read && c.has_feedback_loop && (force_feedback_loop || !c.has_rast_order);
    bool use_rast = ddgr_self_read && c.has_rast_order && !use_fb;

    VkImageCreateInfo ici = {VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    ici.imageType = VK_IMAGE_TYPE_2D;
    ici.format = VK_FORMAT_R8G8B8A8_UNORM;
    ici.extent = {W, H, 1};
    ici.mipLevels = 1;
    ici.arrayLayers = 1;
    ici.samples = VK_SAMPLE_COUNT_1_BIT;
    ici.tiling = VK_IMAGE_TILING_OPTIMAL;
    ici.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
                (ddgr_self_read ? VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT : 0u) |
                (use_fb ? VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT : 0u);
    VkImage img = VK_NULL_HANDLE;
    VkResult r = create_img(c.dev, &ici, nullptr, &img);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "FAIL[%s]: vkCreateImage r=%d\n", label, r);
        return false;
    }

    VkMemoryRequirements imr = {};
    get_img_mr(c.dev, img, &imr);
    uint32_t imt = find_mem_type(c, imr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    VkMemoryAllocateInfo imai = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, imr.size, imt};
    VkDeviceMemory imem = VK_NULL_HANDLE;
    if (alloc_mem(c.dev, &imai, nullptr, &imem) != VK_SUCCESS || bind_img(c.dev, img, imem, 0) != VK_SUCCESS) {
        fprintf(stderr, "FAIL[%s]: image alloc/bind\n", label);
        return false;
    }

    VkImageViewCreateInfo ivci = {VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    ivci.image = img;
    ivci.viewType = VK_IMAGE_VIEW_TYPE_2D;
    ivci.format = VK_FORMAT_R8G8B8A8_UNORM;
    ivci.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    VkImageView iv = VK_NULL_HANDLE;
    create_iv(c.dev, &ivci, nullptr, &iv);

    VkImageLayout att_layout = ddgr_self_read
        ? (use_fb ? VK_IMAGE_LAYOUT_ATTACHMENT_FEEDBACK_LOOP_OPTIMAL_EXT : VK_IMAGE_LAYOUT_GENERAL)
        : VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;

    VkAttachmentDescription att = {};
    att.format = VK_FORMAT_R8G8B8A8_UNORM;
    att.samples = VK_SAMPLE_COUNT_1_BIT;
    att.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
    att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    att.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    att.finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;

    VkAttachmentReference ref = {0, att_layout};
    VkSubpassDescription sp = {};
    sp.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
    sp.colorAttachmentCount = 1;
    sp.pColorAttachments = &ref;
    if (ddgr_self_read) {
        sp.inputAttachmentCount = 1;
        sp.pInputAttachments = &ref;
    }

    VkSubpassDependency dep = {};
    dep.srcSubpass = 0;
    dep.dstSubpass = 0;
    dep.srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    dep.dstStageMask = VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
    dep.srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
    dep.dstAccessMask = VK_ACCESS_INPUT_ATTACHMENT_READ_BIT;
    dep.dependencyFlags = VK_DEPENDENCY_BY_REGION_BIT | (use_fb ? VK_DEPENDENCY_FEEDBACK_LOOP_BIT_EXT : 0u);

    VkRenderPassCreateInfo rpci = {VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO};
    rpci.attachmentCount = 1;
    rpci.pAttachments = &att;
    rpci.subpassCount = 1;
    rpci.pSubpasses = &sp;
    if (ddgr_self_read) {
        rpci.dependencyCount = 1;
        rpci.pDependencies = &dep;
    }
    VkRenderPass rp = VK_NULL_HANDLE;
    r = create_rp(c.dev, &rpci, nullptr, &rp);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "FAIL[%s]: vkCreateRenderPass r=%d\n", label, r);
        return false;
    }

    VkFramebufferCreateInfo fbci = {VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, nullptr, 0, rp, 1, &iv, W, H, 1};
    VkFramebuffer fb = VK_NULL_HANDLE;
    create_fb(c.dev, &fbci, nullptr, &fb);

    VkDescriptorSetLayout dsl = VK_NULL_HANDLE;
    VkDescriptorPool dpool = VK_NULL_HANDLE;
    VkDescriptorSet ds = VK_NULL_HANDLE;
    if (ddgr_self_read) {
        VkDescriptorSetLayoutBinding dlb = {0, VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT, 1, VK_SHADER_STAGE_FRAGMENT_BIT, nullptr};
        VkDescriptorSetLayoutCreateInfo dslci = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, nullptr, 0, 1, &dlb};
        create_dsl(c.dev, &dslci, nullptr, &dsl);
        VkDescriptorPoolSize dps = {VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT, 1};
        VkDescriptorPoolCreateInfo dpci = {VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, nullptr, 0, 1, 1, &dps};
        create_dp(c.dev, &dpci, nullptr, &dpool);
        VkDescriptorSetAllocateInfo dsai = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, nullptr, dpool, 1, &dsl};
        alloc_ds(c.dev, &dsai, &ds);
        VkDescriptorImageInfo dii = {VK_NULL_HANDLE, iv, att_layout};
        VkWriteDescriptorSet wds = {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, ds, 0, 0, 1,
                                    VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT, &dii, nullptr, nullptr};
        update_ds(c.dev, 1, &wds, 0, nullptr);
    }

    VkShaderModuleCreateInfo vsi = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, nullptr, 0, sizeof(sh_smoke_tri_vert), sh_smoke_tri_vert};
    VkShaderModuleCreateInfo fsi = {
        VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, nullptr, 0,
        ddgr_self_read ? sizeof(sh_smoke_ddgr_frag) : sizeof(sh_smoke_tri_frag),
        ddgr_self_read ? sh_smoke_ddgr_frag : sh_smoke_tri_frag,
    };
    VkShaderModule vs = VK_NULL_HANDLE, fs = VK_NULL_HANDLE;
    create_sm(c.dev, &vsi, nullptr, &vs);
    create_sm(c.dev, &fsi, nullptr, &fs);

    VkPipelineLayoutCreateInfo plci = {VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, nullptr, 0,
                                       ddgr_self_read ? 1u : 0u, ddgr_self_read ? &dsl : nullptr, 0, nullptr};
    VkPipelineLayout pl = VK_NULL_HANDLE;
    create_pl(c.dev, &plci, nullptr, &pl);

    VkPipelineShaderStageCreateInfo stages[2] = {
        {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, nullptr, 0, VK_SHADER_STAGE_VERTEX_BIT, vs, "main", nullptr},
        {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, nullptr, 0, VK_SHADER_STAGE_FRAGMENT_BIT, fs, "main", nullptr},
    };
    VkPipelineVertexInputStateCreateInfo vis = {VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
    VkPipelineInputAssemblyStateCreateInfo ias = {VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, nullptr, 0, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, VK_FALSE};
    VkViewport vp = {0, 0, (float)W, (float)H, 0.0f, 1.0f};
    VkRect2D sc = {{0, 0}, {W, H}};
    VkPipelineViewportStateCreateInfo vps = {VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, nullptr, 0, 1, &vp, 1, &sc};
    VkPipelineRasterizationStateCreateInfo rs = {VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO};
    rs.polygonMode = VK_POLYGON_MODE_FILL;
    rs.cullMode = VK_CULL_MODE_NONE;
    rs.lineWidth = 1.0f;
    VkPipelineMultisampleStateCreateInfo ms = {VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO};
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
    VkPipelineColorBlendAttachmentState cba = {};
    cba.colorWriteMask = 0xFu;
    VkPipelineColorBlendStateCreateInfo cb = {VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO};
    cb.flags = use_rast ? VK_PIPELINE_COLOR_BLEND_STATE_CREATE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_BIT_EXT : 0u;
    cb.attachmentCount = 1;
    cb.pAttachments = &cba;

    VkGraphicsPipelineCreateInfo gpci = {VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO};
    gpci.flags = use_fb ? VK_PIPELINE_CREATE_COLOR_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT : 0u;
    gpci.stageCount = 2;
    gpci.pStages = stages;
    gpci.pVertexInputState = &vis;
    gpci.pInputAssemblyState = &ias;
    gpci.pViewportState = &vps;
    gpci.pRasterizationState = &rs;
    gpci.pMultisampleState = &ms;
    gpci.pColorBlendState = &cb;
    gpci.layout = pl;
    gpci.renderPass = rp;
    VkPipeline pipe = VK_NULL_HANDLE;
    r = create_gp(c.dev, VK_NULL_HANDLE, 1, &gpci, nullptr, &pipe);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "FAIL[%s]: vkCreateGraphicsPipelines r=%d\n", label, r);
        return false;
    }

    VkDeviceSize pix_bytes = W * H * 4;
    VkBufferCreateInfo bci = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, nullptr, 0, pix_bytes,
                              VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, nullptr};
    VkBuffer staging = VK_NULL_HANDLE;
    create_buf(c.dev, &bci, nullptr, &staging);
    VkMemoryRequirements bmr = {};
    get_buf_mr(c.dev, staging, &bmr);
    uint32_t bmt = find_mem_type(c, bmr.memoryTypeBits,
                                 VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    VkMemoryAllocateInfo bmai = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, bmr.size, bmt};
    VkDeviceMemory bmem = VK_NULL_HANDLE;
    alloc_mem(c.dev, &bmai, nullptr, &bmem);
    bind_buf(c.dev, staging, bmem, 0);

    VkCommandBufferAllocateInfo cbai = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, nullptr, c.pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1};
    VkCommandBuffer cmd = VK_NULL_HANDLE;
    alloc_cb(c.dev, &cbai, &cmd);
    VkCommandBufferBeginInfo cbbi = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, nullptr, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, nullptr};
    begin_cb(cmd, &cbbi);

    VkClearValue clear = {};
    clear.color.float32[3] = 1.0f;
    VkRenderPassBeginInfo rpbi = {VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, nullptr, rp, fb, {{0, 0}, {W, H}}, 1, &clear};
    cmd_begin_rp(cmd, &rpbi, VK_SUBPASS_CONTENTS_INLINE);
    cmd_bind_pipe(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe);
    if (ddgr_self_read) cmd_bind_ds(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pl, 0, 1, &ds, 0, nullptr);
    cmd_draw(cmd, ddgr_self_read ? (3u * OVERLAPS) : 3u, 1, 0, 0);
    cmd_end_rp(cmd);

    VkBufferImageCopy bic = {};
    bic.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
    bic.imageExtent = {W, H, 1};
    cmd_copy_img_buf(cmd, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, staging, 1, &bic);
    end_cb(cmd);

    bool ok = submit_and_wait(c, cmd);
    uint8_t* px = nullptr;
    uint32_t matched = 0;
    uint8_t sample[4] = {};
    if (ok && map_mem(c.dev, bmem, 0, pix_bytes, 0, reinterpret_cast<void**>(&px)) == VK_SUCCESS) {
        memcpy(sample, px, 4);
        for (uint32_t i = 0; i < W * H; i++) {
            const uint8_t* p = px + i * 4;
            if (ddgr_self_read) {
                if (p[0] == OVERLAPS && p[1] == (OVERLAPS * 2) && p[3] == 255) matched++;
            } else {
                if (p[0] >= 50 && p[0] <= 52 && p[1] >= 152 && p[1] <= 154 &&
                    p[2] >= 203 && p[2] <= 205 && p[3] == 255) matched++;
            }
        }
        unmap_mem(c.dev, bmem);
        ok = (matched == W * H);
    } else {
        ok = false;
    }

    free_cb(c.dev, c.pool, 1, &cmd);
    destroy_buf(c.dev, staging, nullptr);
    free_mem(c.dev, bmem, nullptr);
    destroy_pipe(c.dev, pipe, nullptr);
    destroy_pl(c.dev, pl, nullptr);
    destroy_sm(c.dev, vs, nullptr);
    destroy_sm(c.dev, fs, nullptr);
    if (dpool) destroy_dp(c.dev, dpool, nullptr);
    if (dsl) destroy_dsl(c.dev, dsl, nullptr);
    destroy_fb(c.dev, fb, nullptr);
    destroy_rp(c.dev, rp, nullptr);
    destroy_iv(c.dev, iv, nullptr);
    destroy_img(c.dev, img, nullptr);
    free_mem(c.dev, imem, nullptr);

    printf("VENUS_SMOKE_%s=%s matched=%u/%u sample_rgba=(%u,%u,%u,%u) mode=%s\n",
           label, ok ? "PASS" : "FAIL", matched, W * H,
           sample[0], sample[1], sample[2], sample[3],
           use_rast ? "rast_order" : (use_fb ? "feedback_loop" : "plain"));
    return ok;
}

static bool run_array_stride_zero_test(const VkCtx& c) {
    // Inject invalid `OpDecorate %1 ArrayStride 0` right before the first OpType* instruction.
    const size_t base_words = sizeof(sh_smoke_comp) / sizeof(uint32_t);
    size_t insert_at = 5;
    while (insert_at < base_words) {
        uint32_t w = sh_smoke_comp[insert_at];
        uint16_t len = static_cast<uint16_t>(w >> 16);
        uint16_t op = static_cast<uint16_t>(w & 0xFFFFu);
        if (len == 0) break;
        if (op == 19 || op == 20 || op == 21 || op == 22 || op == 23 || op == 28 || op == 30) break;
        insert_at += len;
    }
    uint32_t* patched = static_cast<uint32_t*>(malloc((base_words + 4) * sizeof(uint32_t)));
    if (!patched) return false;
    memcpy(patched, sh_smoke_comp, insert_at * sizeof(uint32_t));
    patched[insert_at + 0] = (4u << 16) | 71u; // OpDecorate
    patched[insert_at + 1] = 1u;               // target id
    patched[insert_at + 2] = 6u;               // Decoration::ArrayStride
    patched[insert_at + 3] = 0u;               // invalid stride 0
    memcpy(patched + insert_at + 4, sh_smoke_comp + insert_at, (base_words - insert_at) * sizeof(uint32_t));

    bool ok = run_compute_test(c, patched, (base_words + 4) * sizeof(uint32_t), "ARRAY_STRIDE_ZERO");
    free(patched);
    return ok;
}

// HarmonyOS HPS frosted-glass Gaussian blur structs matching drivers/vulkan/blur.h.
struct SmokeHpsInfo {
    uint32_t sType;
    const void* pNext;
    VkImageView src;
    uint32_t flip;
    VkRect2D from;
    VkRect2D to;
    float m[9];
};
struct SmokeHpsGauss {
    uint32_t sType;
    const void* pNext;
    float sigma;
    const uint32_t* mask;
    const float* look;
};
struct SmokeHpsSize {
    uint32_t sType;
    const void* pNext;
    float sigma;
    uint32_t more;
    VkRect2D from;
    VkRect2D to;
    VkImageView src;
};
using PFN_vkQueryHpsEffectTypeHUAWEI = VkResult (*)(VkDevice, uint32_t*, uint32_t*);
using PFN_vkGetBlurImageSizeHUAWEI = void (*)(VkDevice, const SmokeHpsSize*, VkRect2D*);
using PFN_vkCmdDrawImageEffectHUAWEI = void (*)(VkCommandBuffer, const SmokeHpsInfo*);

static bool run_hps_blur_test(const VkCtx& c) {
    auto query_hps = reinterpret_cast<PFN_vkQueryHpsEffectTypeHUAWEI>(c.gdpa(c.dev, "vkQueryHpsEffectTypeHUAWEI"));
    auto get_blur_sz = reinterpret_cast<PFN_vkGetBlurImageSizeHUAWEI>(c.gdpa(c.dev, "vkGetBlurImageSizeHUAWEI"));
    auto cmd_hps = reinterpret_cast<PFN_vkCmdDrawImageEffectHUAWEI>(c.gdpa(c.dev, "vkCmdDrawImageEffectHUAWEI"));
    if (!query_hps || !get_blur_sz || !cmd_hps) {
        return true; // Direct backend ICD does not expose Huawei HPS entrypoints
    }

    uint32_t n_eff = 4, effs[4] = {};
    if (query_hps(c.dev, &n_eff, effs) != VK_SUCCESS || n_eff == 0 || effs[0] != 0x7fffffd2u) {
        printf("VENUS_SMOKE_HPS_BLUR=FAIL reason=query_failed n=%u eff0=0x%x\n", n_eff, effs[0]);
        return false;
    }

    constexpr uint32_t W = 64, H = 64;
    constexpr VkDeviceSize BYTES = W * H * 4;
    SmokeHpsSize sz_req = {};
    sz_req.sigma = 6.0f;
    sz_req.from = {{0, 0}, {W, H}};
    sz_req.to = {{0, 0}, {W, H}};
    VkRect2D blur_rect = {};
    get_blur_sz(c.dev, &sz_req, &blur_rect);
    if (blur_rect.extent.width == 0 || blur_rect.extent.height == 0) {
        printf("VENUS_SMOKE_HPS_BLUR=FAIL reason=zero_blur_size\n");
        return false;
    }

    auto create_img = DEV_FN(c, vkCreateImage);
    auto destroy_img = DEV_FN(c, vkDestroyImage);
    auto get_img_mr = DEV_FN(c, vkGetImageMemoryRequirements);
    auto alloc_mem = DEV_FN(c, vkAllocateMemory);
    auto free_mem = DEV_FN(c, vkFreeMemory);
    auto bind_img = DEV_FN(c, vkBindImageMemory);
    auto create_iv = DEV_FN(c, vkCreateImageView);
    auto destroy_iv = DEV_FN(c, vkDestroyImageView);
    auto create_rp = DEV_FN(c, vkCreateRenderPass);
    auto destroy_rp = DEV_FN(c, vkDestroyRenderPass);
    auto create_fb = DEV_FN(c, vkCreateFramebuffer);
    auto destroy_fb = DEV_FN(c, vkDestroyFramebuffer);
    auto create_buf = DEV_FN(c, vkCreateBuffer);
    auto destroy_buf = DEV_FN(c, vkDestroyBuffer);
    auto get_buf_mr = DEV_FN(c, vkGetBufferMemoryRequirements);
    auto bind_buf = DEV_FN(c, vkBindBufferMemory);
    auto map_mem = DEV_FN(c, vkMapMemory);
    auto unmap_mem = DEV_FN(c, vkUnmapMemory);
    auto alloc_cb = DEV_FN(c, vkAllocateCommandBuffers);
    auto free_cb = DEV_FN(c, vkFreeCommandBuffers);
    auto begin_cb = DEV_FN(c, vkBeginCommandBuffer);
    auto end_cb = DEV_FN(c, vkEndCommandBuffer);
    auto cmd_barrier = DEV_FN(c, vkCmdPipelineBarrier);
    auto cmd_copy_b2i = DEV_FN(c, vkCmdCopyBufferToImage);
    auto cmd_copy_i2b = DEV_FN(c, vkCmdCopyImageToBuffer);
    auto cmd_begin_rp = DEV_FN(c, vkCmdBeginRenderPass);
    auto cmd_end_rp = DEV_FN(c, vkCmdEndRenderPass);

    // Create source and destination RGBA8 images
    VkImage imgs[2] = {};
    VkDeviceMemory imems[2] = {};
    VkImageView ivs[2] = {};
    for (int i = 0; i < 2; i++) {
        VkImageCreateInfo ici = {VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
        ici.imageType = VK_IMAGE_TYPE_2D;
        ici.format = VK_FORMAT_R8G8B8A8_UNORM;
        ici.extent = {W, H, 1};
        ici.mipLevels = 1;
        ici.arrayLayers = 1;
        ici.samples = VK_SAMPLE_COUNT_1_BIT;
        ici.tiling = VK_IMAGE_TILING_OPTIMAL;
        ici.usage = (i == 0)
            ? (VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT)
            : (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT);
        if (create_img(c.dev, &ici, nullptr, &imgs[i]) != VK_SUCCESS) {
            printf("VENUS_SMOKE_HPS_BLUR=FAIL reason=create_image_%d\n", i);
            return false;
        }
        VkMemoryRequirements mr = {};
        get_img_mr(c.dev, imgs[i], &mr);
        uint32_t mt = find_mem_type(c, mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        VkMemoryAllocateInfo mai = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, mr.size, mt};
        if (alloc_mem(c.dev, &mai, nullptr, &imems[i]) != VK_SUCCESS ||
            bind_img(c.dev, imgs[i], imems[i], 0) != VK_SUCCESS) {
            printf("VENUS_SMOKE_HPS_BLUR=FAIL reason=alloc_image_%d\n", i);
            return false;
        }
        VkImageViewCreateInfo ivci = {VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
        ivci.image = imgs[i];
        ivci.viewType = VK_IMAGE_VIEW_TYPE_2D;
        ivci.format = VK_FORMAT_R8G8B8A8_UNORM;
        ivci.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
        create_iv(c.dev, &ivci, nullptr, &ivs[i]);
    }

    // Create upload + readback staging buffers
    VkBuffer bufs[2] = {};
    VkDeviceMemory bmems[2] = {};
    for (int i = 0; i < 2; i++) {
        VkBufferCreateInfo bci = {VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, nullptr, 0, BYTES,
                                  (i == 0) ? VK_BUFFER_USAGE_TRANSFER_SRC_BIT : VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                                  VK_SHARING_MODE_EXCLUSIVE, 0, nullptr};
        create_buf(c.dev, &bci, nullptr, &bufs[i]);
        VkMemoryRequirements mr = {};
        get_buf_mr(c.dev, bufs[i], &mr);
        uint32_t mt = find_mem_type(c, mr.memoryTypeBits,
                                    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        VkMemoryAllocateInfo mai = {VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, nullptr, mr.size, mt};
        alloc_mem(c.dev, &mai, nullptr, &bmems[i]);
        bind_buf(c.dev, bufs[i], bmems[i], 0);
    }

    // Sharp split source image: left half pure cyan (0, 220, 255), right half bright orange (255, 60, 0)
    uint8_t* up = nullptr;
    if (map_mem(c.dev, bmems[0], 0, BYTES, 0, reinterpret_cast<void**>(&up)) == VK_SUCCESS) {
        for (uint32_t y = 0; y < H; y++) {
            for (uint32_t x = 0; x < W; x++) {
                uint8_t* p = up + (y * W + x) * 4;
                if (x < W / 2) { p[0] = 0; p[1] = 220; p[2] = 255; p[3] = 255; }
                else           { p[0] = 255; p[1] = 60; p[2] = 0; p[3] = 255; }
            }
        }
        unmap_mem(c.dev, bmems[0]);
    }

    VkAttachmentDescription att = {};
    att.format = VK_FORMAT_R8G8B8A8_UNORM;
    att.samples = VK_SAMPLE_COUNT_1_BIT;
    att.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
    att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    att.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    att.finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    VkAttachmentReference ref = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkSubpassDescription sp = {};
    sp.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
    sp.colorAttachmentCount = 1;
    sp.pColorAttachments = &ref;
    VkRenderPassCreateInfo rpci = {VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO};
    rpci.attachmentCount = 1;
    rpci.pAttachments = &att;
    rpci.subpassCount = 1;
    rpci.pSubpasses = &sp;
    VkRenderPass rp = VK_NULL_HANDLE;
    create_rp(c.dev, &rpci, nullptr, &rp);

    VkFramebufferCreateInfo fbci = {VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, nullptr, 0, rp, 1, &ivs[1], W, H, 1};
    VkFramebuffer fb = VK_NULL_HANDLE;
    create_fb(c.dev, &fbci, nullptr, &fb);

    VkCommandBufferAllocateInfo cbai = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, nullptr, c.pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1};
    VkCommandBuffer cmd = VK_NULL_HANDLE;
    alloc_cb(c.dev, &cbai, &cmd);
    VkCommandBufferBeginInfo cbbi = {VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, nullptr, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, nullptr};
    begin_cb(cmd, &cbbi);

    // Upload source image and transition to SHADER_READ_ONLY_OPTIMAL
    VkImageSubresourceRange rng = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    VkImageMemoryBarrier b0 = {VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, nullptr, 0, VK_ACCESS_TRANSFER_WRITE_BIT,
                               VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                               VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED, imgs[0], rng};
    cmd_barrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0, nullptr, 1, &b0);
    VkBufferImageCopy bic = {};
    bic.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
    bic.imageExtent = {W, H, 1};
    cmd_copy_b2i(cmd, bufs[0], imgs[0], VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bic);
    VkImageMemoryBarrier b1 = {VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, nullptr, VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT,
                               VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                               VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED, imgs[0], rng};
    cmd_barrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                0, 0, nullptr, 0, nullptr, 1, &b1);

    VkClearValue clear = {};
    clear.color.float32[3] = 1.0f;
    VkRenderPassBeginInfo rpbi = {VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, nullptr, rp, fb, {{0, 0}, {W, H}}, 1, &clear};
    cmd_begin_rp(cmd, &rpbi, VK_SUBPASS_CONTENTS_INLINE);

    uint32_t frosted_tint = 0x20FFFFFFu; // subtle white frosted glass overlay
    float look[2] = {1.0f, 1.0f};
    SmokeHpsGauss gauss = {0x7fffffd2u, nullptr, 6.0f, &frosted_tint, look};
    SmokeHpsInfo info = {};
    info.pNext = &gauss;
    info.src = ivs[0];
    info.from = {{0, 0}, {W, H}};
    info.to = {{0, 0}, {W, H}};
    cmd_hps(cmd, &info);

    cmd_end_rp(cmd);
    cmd_copy_i2b(cmd, imgs[1], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, bufs[1], 1, &bic);
    end_cb(cmd);

    bool ok = submit_and_wait(c, cmd);
    uint8_t left[4] = {}, mid[4] = {}, right[4] = {};
    if (ok) {
        uint8_t* out = nullptr;
        if (map_mem(c.dev, bmems[1], 0, BYTES, 0, reinterpret_cast<void**>(&out)) == VK_SUCCESS) {
            memcpy(left, out + ((H / 2) * W + 4) * 4, 4);
            memcpy(mid, out + ((H / 2) * W + (W / 2)) * 4, 4);
            memcpy(right, out + ((H / 2) * W + (W - 5)) * 4, 4);
            unmap_mem(c.dev, bmems[1]);
            // Far left stays cool/cyan (B > R + 60), far right stays warm/orange (R > B + 60),
            // and the seam pixel is genuinely blurred (both R and B > 40, intermediate between halves).
            bool left_ok = (left[2] > left[0] + 60) && (left[1] > 140);
            bool right_ok = (right[0] > right[2] + 60) && (right[0] > 160);
            bool mid_ok = (mid[0] > 40 && mid[0] < 230) && (mid[2] > 40 && mid[2] < 230);
            ok = left_ok && right_ok && mid_ok;
        } else {
            ok = false;
        }
    }

    free_cb(c.dev, c.pool, 1, &cmd);
    destroy_fb(c.dev, fb, nullptr);
    destroy_rp(c.dev, rp, nullptr);
    for (int i = 0; i < 2; i++) {
        destroy_buf(c.dev, bufs[i], nullptr);
        free_mem(c.dev, bmems[i], nullptr);
        destroy_iv(c.dev, ivs[i], nullptr);
        destroy_img(c.dev, imgs[i], nullptr);
        free_mem(c.dev, imems[i], nullptr);
    }

    printf("VENUS_SMOKE_HPS_BLUR=%s blur_size=%ux%u left=(%u,%u,%u,%u) mid=(%u,%u,%u,%u) right=(%u,%u,%u,%u)\n",
           ok ? "PASS" : "FAIL", blur_rect.extent.width, blur_rect.extent.height,
           left[0], left[1], left[2], left[3],
           mid[0], mid[1], mid[2], mid[3],
           right[0], right[1], right[2], right[3]);
    return ok;
}

static void probe_drm_virtgpu() {
    int fd = open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        printf("VENUS_SMOKE_DRM node=/dev/dri/renderD128 open_errno=%d\n", errno);
        return;
    }
    struct drm_ver {
        int major, minor, patch;
        size_t name_len; char* name;
        size_t date_len; char* date;
        size_t desc_len; char* desc;
    };
    char name[32] = {};
    drm_ver v = {};
    v.name_len = sizeof(name) - 1;
    v.name = name;
    int vr = ioctl(fd, _IOWR('d', 0x00, drm_ver), &v);
    struct virtgpu_gp { uint64_t param; uint64_t value; };
    auto gp = [&](uint64_t p) -> uint64_t {
        uint64_t out = 0;
        virtgpu_gp a = {p, reinterpret_cast<uintptr_t>(&out)};
        return ioctl(fd, _IOWR('d', 0x40 + 0x03, virtgpu_gp), &a) == 0 ? out : 0;
    };
    char uev[128] = {};
    int ufd = open("/sys/dev/char/226:128/device/uevent", O_RDONLY | O_CLOEXEC);
    if (ufd >= 0) {
        ssize_t n = read(ufd, uev, sizeof(uev) - 1);
        close(ufd);
        if (n > 0) {
            for (ssize_t i = 0; i < n; i++) if (uev[i] == '\n') uev[i] = ';';
        }
    }
    printf("VENUS_SMOKE_DRM node=/dev/dri/renderD128 driver=%s(%d.%d.%d) vr=%d 3d=%llu capfix=%llu blob=%llu host_vis=%llu ctx_init=%llu blob_align=%llu sysfs_uevent=\"%s\"\n",
           name[0] ? name : "?", v.major, v.minor, v.patch, vr,
           (unsigned long long)gp(1), (unsigned long long)gp(2),
           (unsigned long long)gp(3), (unsigned long long)gp(4),
           (unsigned long long)gp(6), (unsigned long long)gp(9),
           uev[0] ? uev : "unavailable");
    close(fd);
}

int main(int argc, char** argv) {
    const char* icd_path = "/vendor/lib64/passthrough/libvulkan_virtio.so";
    const char* backend_path = nullptr;
    bool test_array_stride = false;
    bool skip_ddgr = false;
    bool force_feedback_loop = false;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--icd") && i + 1 < argc) icd_path = argv[++i];
        else if (!strcmp(argv[i], "--backend") && i + 1 < argc) { backend_path = argv[++i]; test_array_stride = true; }
        else if (!strcmp(argv[i], "--test-array-stride")) test_array_stride = true;
        else if (!strcmp(argv[i], "--skip-ddgr")) skip_ddgr = true;
        else if (!strcmp(argv[i], "--force-feedback-loop")) force_feedback_loop = true;
    }
    if (backend_path) setenv("MACMONY_VK_ICD", backend_path, 1);
    probe_drm_virtgpu();

    VkCtx c;
    c.lib = dlopen(icd_path, RTLD_NOW | RTLD_LOCAL);
    if (!c.lib) {
        fprintf(stderr, "VENUS_SMOKE_ERR dlopen(%s): %s\n", icd_path, dlerror());
        return 1;
    }
    c.gipa = reinterpret_cast<PFN_vkGetInstanceProcAddr>(dlsym(c.lib, "vk_icdGetInstanceProcAddr"));
    if (!c.gipa) {
        fprintf(stderr, "VENUS_SMOKE_ERR missing vk_icdGetInstanceProcAddr in %s\n", icd_path);
        return 1;
    }
    auto neg = reinterpret_cast<VkResult(*)(uint32_t*)>(dlsym(c.lib, "vk_icdNegotiateLoaderICDInterfaceVersion"));
    uint32_t ver = 5;
    if (neg) neg(&ver);

    auto create_inst = reinterpret_cast<PFN_vkCreateInstance>(c.gipa(VK_NULL_HANDLE, "vkCreateInstance"));
    VkApplicationInfo app = {VK_STRUCTURE_TYPE_APPLICATION_INFO, nullptr, "macmony-venus-smoke", 1, "macmony", 1, VK_API_VERSION_1_2};
    VkInstanceCreateInfo ici = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, nullptr, 0, &app, 0, nullptr, 0, nullptr};
    VkResult r = create_inst ? create_inst(&ici, nullptr, &c.inst) : VK_ERROR_INITIALIZATION_FAILED;
    if (r != VK_SUCCESS || !c.inst) {
        fprintf(stderr, "VENUS_SMOKE_ERR vkCreateInstance r=%d\n", r);
        return 1;
    }

    auto enum_pds = INST_FN(c, vkEnumeratePhysicalDevices);
    auto get_props = INST_FN(c, vkGetPhysicalDeviceProperties);
    auto get_mem_props = INST_FN(c, vkGetPhysicalDeviceMemoryProperties);
    auto get_qf = INST_FN(c, vkGetPhysicalDeviceQueueFamilyProperties);
    auto enum_exts = INST_FN(c, vkEnumerateDeviceExtensionProperties);
    auto create_dev = INST_FN(c, vkCreateDevice);
    c.gdpa = INST_FN(c, vkGetDeviceProcAddr);

    uint32_t pd_cnt = 0;
    enum_pds(c.inst, &pd_cnt, nullptr);
    if (pd_cnt == 0) {
        fprintf(stderr, "VENUS_SMOKE_ERR no physical devices\n");
        return 1;
    }
    VkPhysicalDevice* pds = static_cast<VkPhysicalDevice*>(calloc(pd_cnt, sizeof(VkPhysicalDevice)));
    enum_pds(c.inst, &pd_cnt, pds);
    c.pd = pds[0];
    free(pds);

    get_props(c.pd, &c.props);
    get_mem_props(c.pd, &c.mem_props);

    uint32_t ext_cnt = 0;
    enum_exts(c.pd, nullptr, &ext_cnt, nullptr);
    VkExtensionProperties* exts = static_cast<VkExtensionProperties*>(calloc(ext_cnt ? ext_cnt : 1, sizeof(*exts)));
    if (ext_cnt) enum_exts(c.pd, nullptr, &ext_cnt, exts);
    bool has_ext_fd = false, has_ext_dmabuf = false;
    for (uint32_t i = 0; i < ext_cnt; i++) {
        if (!strcmp(exts[i].extensionName, VK_EXT_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_EXTENSION_NAME)) c.has_rast_order = true;
        if (!strcmp(exts[i].extensionName, VK_EXT_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_EXTENSION_NAME)) c.has_feedback_loop = true;
        if (!strcmp(exts[i].extensionName, "VK_KHR_external_memory_fd")) has_ext_fd = true;
        if (!strcmp(exts[i].extensionName, "VK_EXT_external_memory_dma_buf")) has_ext_dmabuf = true;
        if (!strcmp(exts[i].extensionName, "VK_OHOS_native_buffer")) c.has_ohos_nb = true;
    }
    c.has_dma_buf = has_ext_fd && has_ext_dmabuf;
    free(exts);

    printf("VENUS_SMOKE_DEVICE name=\"%s\" api=%u.%u.%u exts=%u rast_order=%d feedback_loop=%d dma_buf=%d ohos_nb=%d\n",
           c.props.deviceName,
           VK_VERSION_MAJOR(c.props.apiVersion), VK_VERSION_MINOR(c.props.apiVersion), VK_VERSION_PATCH(c.props.apiVersion),
           ext_cnt, (int)c.has_rast_order, (int)c.has_feedback_loop, (int)c.has_dma_buf, (int)c.has_ohos_nb);

    uint32_t qf_cnt = 0;
    get_qf(c.pd, &qf_cnt, nullptr);
    VkQueueFamilyProperties* qfs = static_cast<VkQueueFamilyProperties*>(calloc(qf_cnt ? qf_cnt : 1, sizeof(*qfs)));
    if (qf_cnt) get_qf(c.pd, &qf_cnt, qfs);
    for (uint32_t i = 0; i < qf_cnt; i++) {
        if ((qfs[i].queueFlags & (VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT)) ==
            (VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT)) {
            c.qfam = i;
            break;
        }
    }
    free(qfs);

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, nullptr, 0, c.qfam, 1, &prio};
    const char* dev_exts[4];
    uint32_t n_dev_exts = 0;
    void* dev_pnext = nullptr;
    VkPhysicalDeviceRasterizationOrderAttachmentAccessFeaturesEXT rast_feat = {
        VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_FEATURES_EXT, nullptr, VK_TRUE, VK_FALSE, VK_FALSE
    };
    VkPhysicalDeviceAttachmentFeedbackLoopLayoutFeaturesEXT fb_feat = {
        VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_FEATURES_EXT, nullptr, VK_TRUE
    };
    if (c.has_rast_order && !force_feedback_loop) {
        dev_exts[n_dev_exts++] = VK_EXT_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_EXTENSION_NAME;
        rast_feat.pNext = dev_pnext;
        dev_pnext = &rast_feat;
    } else if (c.has_feedback_loop) {
        dev_exts[n_dev_exts++] = VK_EXT_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_EXTENSION_NAME;
        fb_feat.pNext = dev_pnext;
        dev_pnext = &fb_feat;
    }

    VkDeviceCreateInfo dci = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, dev_pnext, 0, 1, &qci, 0, nullptr, n_dev_exts, dev_exts, nullptr};
    r = create_dev(c.pd, &dci, nullptr, &c.dev);
    if (r != VK_SUCCESS || !c.dev) {
        fprintf(stderr, "VENUS_SMOKE_ERR vkCreateDevice r=%d\n", r);
        return 1;
    }

    DEV_FN(c, vkGetDeviceQueue)(c.dev, c.qfam, 0, &c.queue);
    VkCommandPoolCreateInfo cpci = {VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, nullptr, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, c.qfam};
    if (DEV_FN(c, vkCreateCommandPool)(c.dev, &cpci, nullptr, &c.pool) != VK_SUCCESS) {
        fprintf(stderr, "VENUS_SMOKE_ERR vkCreateCommandPool\n");
        return 1;
    }

    bool ok = true;
    ok &= run_compute_test(c, sh_smoke_comp, sizeof(sh_smoke_comp), "COMPUTE");
    ok &= run_render_test(c, false, false);
    if (!skip_ddgr) ok &= run_render_test(c, true, force_feedback_loop);
    if (test_array_stride) ok &= run_array_stride_zero_test(c);
    ok &= run_hps_blur_test(c);

    DEV_FN(c, vkDestroyCommandPool)(c.dev, c.pool, nullptr);
    DEV_FN(c, vkDestroyDevice)(c.dev, nullptr);
    INST_FN(c, vkDestroyInstance)(c.inst, nullptr);
    dlclose(c.lib);

    printf("VENUS_SMOKE_RESULT=%s\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
