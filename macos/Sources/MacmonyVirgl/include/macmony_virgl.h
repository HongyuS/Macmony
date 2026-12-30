#ifndef MACMONY_VIRGL_H
#define MACMONY_VIRGL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/uio.h>

#ifdef __cplusplus
extern "C" {
#endif

// Virtio-GPU / virglrenderer capset IDs.
#define MACMONY_VIRGL_CAPSET_VENUS 4u

// Virtio-GPU blob memory types (matching VIRGL_RENDERER_BLOB_MEM_*).
#define MACMONY_VIRGL_BLOB_MEM_GUEST        0x0001u
#define MACMONY_VIRGL_BLOB_MEM_HOST3D       0x0002u
#define MACMONY_VIRGL_BLOB_MEM_HOST3D_GUEST 0x0003u

// Virtio-GPU blob flags (matching VIRGL_RENDERER_BLOB_FLAG_*).
#define MACMONY_VIRGL_BLOB_FLAG_USE_MAPPABLE     0x0001u
#define MACMONY_VIRGL_BLOB_FLAG_USE_SHAREABLE    0x0002u
#define MACMONY_VIRGL_BLOB_FLAG_USE_CROSS_DEVICE 0x0004u
#define MACMONY_VIRGL_BLOB_FLAG_USE_READONLY     0x0008u

// Virtio-GPU map cache attributes (matching VIRTIO_GPU_MAP_CACHE_*).
#define MACMONY_VIRGL_MAP_CACHE_NONE     0x00u
#define MACMONY_VIRGL_MAP_CACHE_CACHED   0x01u
#define MACMONY_VIRGL_MAP_CACHE_UNCACHED 0x02u
#define MACMONY_VIRGL_MAP_CACHE_WC       0x03u

// Virtio-GPU 2D formats (subset matching virtio_gpu_formats).
#define MACMONY_VIRGL_FORMAT_B8G8R8A8_UNORM 1u
#define MACMONY_VIRGL_FORMAT_B8G8R8X8_UNORM 2u
#define MACMONY_VIRGL_FORMAT_A8R8G8B8_UNORM 3u
#define MACMONY_VIRGL_FORMAT_X8R8G8B8_UNORM 4u
#define MACMONY_VIRGL_FORMAT_R8G8B8A8_UNORM 67u
#define MACMONY_VIRGL_FORMAT_X8B8G8R8_UNORM 68u
#define MACMONY_VIRGL_FORMAT_A8B8G8R8_UNORM 121u
#define MACMONY_VIRGL_FORMAT_R8G8B8X8_UNORM 134u

typedef enum macmony_vulkan_backend {
    // Resolve from MACMONY_VULKAN_BACKEND env ("kosmickrisp" | "moltenvk"),
    // defaulting to KosmicKrisp.
    MACMONY_VULKAN_BACKEND_AUTO = 0,
    MACMONY_VULKAN_BACKEND_KOSMICKRISP = 1,
    MACMONY_VULKAN_BACKEND_MOLTENVK = 2,
} macmony_vulkan_backend_t;

typedef struct macmony_virgl_callbacks {
    void *opaque;
    // Called for synchronous ctx 0 / legacy fences.
    void (*write_fence)(void *opaque, uint64_t fence_id);
    // Called asynchronously from virglrenderer's per-context sync thread when a
    // Venus context fence retires. Implementations must be thread-safe.
    void (*write_context_fence)(void *opaque, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);
    // Optional log sink (level: 0=debug, 1=info, 2=warning, 3=error).
    void (*log_message)(void *opaque, int level, const char *message);
} macmony_virgl_callbacks_t;

typedef struct macmony_virgl_init_options {
    macmony_vulkan_backend_t backend;
    // Optional explicit path to libvirglrenderer.1.dylib. When NULL, standard
    // environment and sibling build/install paths are searched.
    const char *virgl_library_path;
    // Enable host VK_LAYER_KHRONOS_validation via virglrenderer Venus. Also
    // enabled automatically when MACMONY_VK_VALIDATION=1 is set in the env.
    bool enable_validation;
} macmony_virgl_init_options_t;

typedef struct macmony_virgl_resource_create_args {
    uint32_t handle;
    uint32_t target;
    uint32_t format;
    uint32_t bind;
    uint32_t width;
    uint32_t height;
    uint32_t depth;
    uint32_t array_size;
    uint32_t last_level;
    uint32_t nr_samples;
    uint32_t flags;
} macmony_virgl_resource_create_args_t;

typedef struct macmony_virgl_blob_args {
    uint32_t res_id;
    uint32_t ctx_id;
    uint32_t blob_mem;
    uint32_t blob_flags;
    uint64_t blob_id;
    uint64_t size;
    const struct iovec *iovecs;
    uint32_t num_iovs;
} macmony_virgl_blob_args_t;

typedef struct macmony_virgl_box {
    uint32_t x;
    uint32_t y;
    uint32_t z;
    uint32_t w;
    uint32_t h;
    uint32_t d;
} macmony_virgl_box_t;

typedef struct macmony_virgl_profile_stats {
    bool profiling_enabled;
    uint64_t submit_cmd_count;
    uint64_t submit_cmd_dwords;
    uint64_t submit_cmd_total_ns;
    uint64_t submit_cmd_max_ns;
    uint64_t create_fence_count;
    uint64_t export_tex_count;
    uint64_t export_tex_total_ns;
    uint64_t export_tex_max_ns;
    uint64_t scanout_cache_hits;
    uint64_t scanout_cache_misses;
    uint64_t metal_heap_scanout_exports;
    uint64_t nv12_gpu_blit_count;
    uint64_t nv12_gpu_blit_total_ns;
    uint64_t nv12_gpu_blit_max_ns;
} macmony_virgl_profile_stats_t;

// Resolve backend ICD JSON path for the requested backend (or AUTO env lookup).
// Writes NUL-terminated path into out_path (returns true if found on disk).
bool macmony_virgl_resolve_icd_path(macmony_vulkan_backend_t backend,
                                    char *out_path,
                                    size_t out_capacity,
                                    macmony_vulkan_backend_t *out_resolved_backend);

// Lifecycle.
int macmony_virgl_init(const macmony_virgl_callbacks_t *callbacks,
                       const macmony_virgl_init_options_t *options);
void macmony_virgl_destroy(void);
void macmony_virgl_reset(void);
bool macmony_virgl_is_initialized(void);
macmony_vulkan_backend_t macmony_virgl_active_backend(void);
bool macmony_virgl_validation_enabled(void);
uint64_t macmony_virgl_validation_error_count(void);
void macmony_virgl_scanout_cache_stats(uint64_t *out_hits, uint64_t *out_misses);
void macmony_virgl_set_profiling_enabled(bool enabled);
bool macmony_virgl_profiling_enabled(void);
void macmony_virgl_get_profile_stats(macmony_virgl_profile_stats_t *out_stats);
void macmony_virgl_reset_profile_stats(void);
const char *macmony_virgl_last_error(void);

// Polling (safe no-op when async fence callbacks are active; poll fd is -1).
int macmony_virgl_get_poll_fd(void);
void macmony_virgl_poll(void);

// Capset enumeration (exposes Venus capset ID 4).
uint32_t macmony_virgl_get_num_capsets(void);
int macmony_virgl_get_capset_info(uint32_t index,
                                  uint32_t *out_capset_id,
                                  uint32_t *out_max_version,
                                  uint32_t *out_max_size);
int macmony_virgl_fill_caps(uint32_t capset_id,
                            uint32_t version,
                            void *caps_buf,
                            uint32_t caps_size);

// Context management.
int macmony_virgl_context_create_with_flags(uint32_t ctx_id,
                                            uint32_t ctx_init,
                                            const char *name,
                                            uint32_t name_len);
void macmony_virgl_context_destroy(uint32_t ctx_id);
void macmony_virgl_ctx_attach_resource(uint32_t ctx_id, uint32_t res_id);
void macmony_virgl_ctx_detach_resource(uint32_t ctx_id, uint32_t res_id);

// Resource management.
int macmony_virgl_resource_create_2d(uint32_t res_id,
                                     uint32_t format,
                                     uint32_t width,
                                     uint32_t height);
int macmony_virgl_resource_create_3d(const macmony_virgl_resource_create_args_t *args);
int macmony_virgl_resource_create_blob(const macmony_virgl_blob_args_t *args);
void macmony_virgl_resource_unref(uint32_t res_id);

// Copies iovecs internally so callers do not need to keep the struct iovec array alive.
int macmony_virgl_resource_attach_iov(uint32_t res_id,
                                      const struct iovec *iovs,
                                      uint32_t num_iovs);
void macmony_virgl_resource_detach_iov(uint32_t res_id);

// Maps a host-visible blob resource. Returned pointer and size are aligned to
// the 16 KiB Apple Silicon host page size for VZVirtioSharedMemoryRegion.
// out_map_info returns MACMONY_VIRGL_MAP_CACHE_CACHED (1) for ARM64 MT_NORMAL.
int macmony_virgl_resource_map(uint32_t res_id,
                               void **out_ptr,
                               uint64_t *out_size,
                               uint32_t *out_map_info);
int macmony_virgl_resource_unmap(uint32_t res_id);

// Command submission, transfers, and fences.
int macmony_virgl_submit_cmd(const void *cmd_buf, uint32_t ctx_id, uint32_t ndw);
int macmony_virgl_create_fence(uint64_t fence_id,
                               uint32_t ctx_id,
                               uint32_t ring_idx,
                               bool has_ring_idx);

int macmony_virgl_transfer_to_host_2d(uint32_t res_id,
                                      uint32_t x,
                                      uint32_t y,
                                      uint32_t width,
                                      uint32_t height,
                                      uint64_t offset);
int macmony_virgl_transfer_read_iov(uint32_t res_id,
                                    uint32_t ctx_id,
                                    uint32_t level,
                                    uint32_t stride,
                                    uint32_t layer_stride,
                                    const macmony_virgl_box_t *box,
                                    uint64_t offset,
                                    const struct iovec *iovs,
                                    uint32_t num_iovs);
int macmony_virgl_transfer_write_iov(uint32_t res_id,
                                     uint32_t ctx_id,
                                     uint32_t level,
                                     uint32_t stride,
                                     uint32_t layer_stride,
                                     const macmony_virgl_box_t *box,
                                     uint64_t offset,
                                     const struct iovec *iovs,
                                     uint32_t num_iovs);

// Scanout metadata & export (zero-copy Metal texture + headless RGBA readback).
// format accepts either Virtio-GPU 2D format IDs or DRM FourCC values.
int macmony_virgl_set_scanout_info(uint32_t res_id,
                                   uint32_t width,
                                   uint32_t height,
                                   uint32_t format,
                                   uint32_t stride,
                                   uint32_t offset);

// Copies scanout pixels as tightly-packed RGBA8888 (4 bytes/pixel) into out_rgba.
// If out_rgba is NULL, populates out_width/out_height/out_stride and returns 0.
int macmony_virgl_export_scanout_rgba(uint32_t res_id,
                                      uint8_t *out_rgba,
                                      size_t out_capacity,
                                      uint32_t *out_width,
                                      uint32_t *out_height,
                                      uint32_t *out_stride);

// Exports a retained id<MTLTexture> (CFBridgingRetain; Swift takes ownership via
// Unmanaged<MTLTexture>.fromOpaque(ptr).takeRetainedValue()).
// Prefers true GPU-side MTLHeap-aliased OPTIMAL textures when backed by an
// exported Vulkan MTLHeap, falling back transparently to zero-copy linear SHM
// MTLBuffer(bytesNoCopy) textures or CPU upload for 2D resources.
// mtl_device_ptr is a bridged id<MTLDevice> (may be NULL to use default device).
void *macmony_virgl_export_scanout_mtl_texture(uint32_t res_id, void *mtl_device_ptr);

// GPU-to-GPU blit from two source id<MTLTexture> planes (Y + interleaved UV,
// e.g. zero-copy CVMetalTexture views over a VideoToolbox IOSurface) directly
// into two virglrenderer MTLHeap-backed Venus resources (plane 0 = Y, plane 1 = UV).
// Returns 0 on success, or negative errno if resources are unavailable / not MTLHeap-backed.
int macmony_virgl_blit_mtl_textures_to_nv12_resources(uint32_t y_res_id,
                                                      uint32_t uv_res_id,
                                                      void *src_y_mtl_texture,
                                                      void *src_uv_mtl_texture,
                                                      uint32_t width,
                                                      uint32_t height,
                                                      bool is_10bit);

// Extended variant supporting NV21 / YCRCB_P010 (swap_uv = true swaps U/V on GPU
// in the same Metal command buffer before blitting into the destination UV MTLHeap).
int macmony_virgl_blit_mtl_textures_to_nv12_resources_ex(uint32_t y_res_id,
                                                         uint32_t uv_res_id,
                                                         void *src_y_mtl_texture,
                                                         void *src_uv_mtl_texture,
                                                         uint32_t width,
                                                         uint32_t height,
                                                         bool is_10bit,
                                                         bool swap_uv);

// Completion callback for asynchronous GPU-to-GPU NV12/P010 blit.
// Invoked on Metal's completion queue once the GPU finishes writing both Y and UV
// planes into the destination MTLHeap resources (status == 0 on success, <0 on error).
typedef void (*macmony_virgl_blit_completion_fn)(void *user_data, int status);

// Asynchronous variant of macmony_virgl_blit_mtl_textures_to_nv12_resources_ex.
// Encodes and commits the Metal blit (and optional NV21 UV-swap compute pass)
// without blocking on [MTLCommandBuffer waitUntilCompleted]. Retains source and
// destination Metal textures until GPU completion, then invokes completion(user_data, status).
// Returns 0 if committed (completion WILL be invoked exactly once), or negative errno
// if submission failed synchronously (completion will NOT be invoked).
int macmony_virgl_blit_mtl_textures_to_nv12_resources_async(
    uint32_t y_res_id,
    uint32_t uv_res_id,
    void *src_y_mtl_texture,
    void *src_uv_mtl_texture,
    uint32_t width,
    uint32_t height,
    bool is_10bit,
    bool swap_uv,
    macmony_virgl_blit_completion_fn completion,
    void *user_data);

#ifdef __cplusplus
}
#endif

#endif // MACMONY_VIRGL_H
