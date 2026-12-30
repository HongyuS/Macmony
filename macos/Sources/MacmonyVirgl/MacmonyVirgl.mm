#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "macmony_virgl.h"

#include <dlfcn.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

// ---------------------------------------------------------------------------
// virglrenderer dynamic ABI declarations (matching virglrenderer 1.3.0)
// ---------------------------------------------------------------------------

namespace {

constexpr int kVirglRendererThreadSync = 1 << 1;
constexpr int kVirglRendererVenus = 1 << 6;
constexpr int kVirglRendererNoVirgl = 1 << 7;
constexpr int kVirglRendererAsyncFenceCb = 1 << 8;
constexpr int kVirglRendererRenderServer = 1 << 9;

constexpr uint32_t kVirglBlobFdTypeShm = 0x0003u;

struct VirglBox {
    uint32_t x, y, z;
    uint32_t w, h, d;
};

struct VirglCallbacks {
    int version;
    void (*write_fence)(void *cookie, uint32_t fence);
    void *(*create_gl_context)(void *cookie, int scanout_idx, void *param);
    void (*destroy_gl_context)(void *cookie, void *ctx);
    int (*make_current)(void *cookie, int scanout_idx, void *ctx);
    int (*get_drm_fd)(void *cookie);
    void (*write_context_fence)(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);
    int (*get_server_fd)(void *cookie, uint32_t version);
    void *(*get_egl_display)(void *cookie);
};

struct VirglResourceCreateArgs {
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
};

struct VirglBlobArgs {
    uint32_t res_handle;
    uint32_t ctx_id;
    uint32_t blob_mem;
    uint32_t blob_flags;
    uint64_t blob_id;
    uint64_t size;
    const struct iovec *iovecs;
    uint32_t num_iovs;
};

typedef void (*VirglLogCb)(int log_level, const char *message, void *user_data);
typedef void (*VirglFreeCb)(void *user_data);

struct VirglSymTable {
    void *dl = nullptr;
    void *vulkan_dl = nullptr;
    std::string loaded_virgl_path;
    std::string loaded_vulkan_path;
    int (*init)(void *cookie, int flags, VirglCallbacks *cb) = nullptr;
    void (*cleanup)(void *cookie) = nullptr;
    void (*reset)(void) = nullptr;
    void (*poll)(void) = nullptr;
    int (*get_poll_fd)(void) = nullptr;
    void (*set_log_callback)(VirglLogCb cb, void *user_data, VirglFreeCb free_cb) = nullptr;
    void (*get_cap_set)(uint32_t set, uint32_t *max_ver, uint32_t *max_size) = nullptr;
    void (*fill_caps)(uint32_t set, uint32_t version, void *caps) = nullptr;
    int (*context_create)(uint32_t handle, uint32_t nlen, const char *name) = nullptr;
    int (*context_create_with_flags)(uint32_t ctx_id, uint32_t ctx_flags, uint32_t nlen, const char *name) = nullptr;
    void (*context_destroy)(uint32_t handle) = nullptr;
    void (*ctx_attach_resource)(int ctx_id, int res_handle) = nullptr;
    void (*ctx_detach_resource)(int ctx_id, int res_handle) = nullptr;
    int (*resource_create)(VirglResourceCreateArgs *args, struct iovec *iov, uint32_t num_iovs) = nullptr;
    int (*resource_create_blob)(const VirglBlobArgs *args) = nullptr;
    void (*resource_unref)(uint32_t res_handle) = nullptr;
    int (*resource_attach_iov)(int res_handle, struct iovec *iov, int num_iovs) = nullptr;
    void (*resource_detach_iov)(int res_handle, struct iovec **iov, int *num_iovs) = nullptr;
    int (*resource_map)(uint32_t res_handle, void **map, uint64_t *out_size) = nullptr;
    int (*resource_unmap)(uint32_t res_handle) = nullptr;
    int (*resource_get_map_info)(uint32_t res_handle, uint32_t *map_info) = nullptr;
    int (*resource_export_blob)(uint32_t res_id, uint32_t *fd_type, int *fd) = nullptr;
    int (*resource_export_metal_heap)(uint32_t res_id, void **out_mtl_heap, uint64_t *out_size) = nullptr;
    int (*submit_cmd)(void *buffer, int ctx_id, int ndw) = nullptr;
    int (*context_create_fence)(uint32_t ctx_id, uint32_t flags, uint32_t ring_idx, uint64_t fence_id) = nullptr;
    int (*transfer_read_iov)(uint32_t handle, uint32_t ctx_id, uint32_t level, uint32_t stride,
                             uint32_t layer_stride, VirglBox *box, uint64_t offset,
                             struct iovec *iov, int iovec_cnt) = nullptr;
    int (*transfer_write_iov)(uint32_t handle, uint32_t ctx_id, int level, uint32_t stride,
                              uint32_t layer_stride, VirglBox *box, uint64_t offset,
                              struct iovec *iovec, unsigned int iovec_cnt) = nullptr;
};

struct ResourceRecord {
    uint32_t res_id = 0;
    uint64_t generation = 0;
    bool is_blob = false;
    uint32_t blob_mem = 0;
    uint64_t requested_size = 0;
    uint64_t aligned_size = 0;

    // 2D / scanout geometry.
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t format = 0;
    uint32_t stride = 0;
    uint32_t offset = 0;

    // Host-side pixel backing store for 2D resources (BGRA/RGBA native order).
    std::vector<uint8_t> pixels_2d;

    // Heap-owned copy of guest iovecs (virglrenderer stores raw pointer).
    std::vector<struct iovec> owned_iovs;

    // Active virgl_renderer_resource_map state.
    void *mapped_ptr = nullptr;
    uint64_t mapped_size = 0;

    // Cached zero-copy scanout MTLTexture (retained via CFRetain/CFBridgingRetain).
    // Invalidated on scanout geometry/format change, resource_unref, reset, or destroy.
    void *cached_mtl_texture = nullptr;
    void *cached_mtl_device = nullptr;
    uint32_t cached_w = 0;
    uint32_t cached_h = 0;
    uint32_t cached_fmt = 0;
    uint32_t cached_stride = 0;
    uint32_t cached_offset = 0;

    // Cached MTLHeap-aliased plane texture for zero-copy NV12/P010 video GPU blits.
    void *cached_video_plane_texture = nullptr;
    uint32_t cached_video_w = 0;
    uint32_t cached_video_h = 0;
    uint32_t cached_video_fmt = 0;
};

void release_cached_texture(ResourceRecord &rec) {
    if (rec.cached_mtl_texture) {
        CFRelease(rec.cached_mtl_texture);
        rec.cached_mtl_texture = nullptr;
        rec.cached_mtl_device = nullptr;
        rec.cached_w = 0;
        rec.cached_h = 0;
        rec.cached_fmt = 0;
        rec.cached_stride = 0;
        rec.cached_offset = 0;
    }
    if (rec.cached_video_plane_texture) {
        CFRelease(rec.cached_video_plane_texture);
        rec.cached_video_plane_texture = nullptr;
        rec.cached_video_w = 0;
        rec.cached_video_h = 0;
        rec.cached_video_fmt = 0;
    }
}

inline void atomic_update_max(std::atomic<uint64_t> &target, uint64_t value) {
    uint64_t cur = target.load(std::memory_order_relaxed);
    while (value > cur && !target.compare_exchange_weak(cur, value, std::memory_order_relaxed)) {
    }
}

struct ProfileCounters {
    std::atomic<uint64_t> submit_cmd_count{0};
    std::atomic<uint64_t> submit_cmd_dwords{0};
    std::atomic<uint64_t> submit_cmd_total_ns{0};
    std::atomic<uint64_t> submit_cmd_max_ns{0};
    std::atomic<uint64_t> create_fence_count{0};
    std::atomic<uint64_t> export_tex_count{0};
    std::atomic<uint64_t> export_tex_total_ns{0};
    std::atomic<uint64_t> export_tex_max_ns{0};
    std::atomic<uint64_t> metal_heap_scanout_exports{0};
    std::atomic<uint64_t> nv12_gpu_blit_count{0};
    std::atomic<uint64_t> nv12_gpu_blit_total_ns{0};
    std::atomic<uint64_t> nv12_gpu_blit_max_ns{0};

    void reset() {
        submit_cmd_count.store(0, std::memory_order_relaxed);
        submit_cmd_dwords.store(0, std::memory_order_relaxed);
        submit_cmd_total_ns.store(0, std::memory_order_relaxed);
        submit_cmd_max_ns.store(0, std::memory_order_relaxed);
        create_fence_count.store(0, std::memory_order_relaxed);
        export_tex_count.store(0, std::memory_order_relaxed);
        export_tex_total_ns.store(0, std::memory_order_relaxed);
        export_tex_max_ns.store(0, std::memory_order_relaxed);
        metal_heap_scanout_exports.store(0, std::memory_order_relaxed);
        nv12_gpu_blit_count.store(0, std::memory_order_relaxed);
        nv12_gpu_blit_total_ns.store(0, std::memory_order_relaxed);
        nv12_gpu_blit_max_ns.store(0, std::memory_order_relaxed);
    }
};

struct BridgeState {
    // Strict lock ordering (never invert):
    //   1. virgl_mutex     - serializes libvirglrenderer API calls and lifecycle state
    //   2. resources_mutex - leaf lock for s.resources table and cached MTLTexture views
    //   3. blit_mutex      - leaf lock for Metal blit queue, UV-swap PSO/scratch, and commits
    // Fast-path scanout & video plane cache hits only take resources_mutex and never
    // wait on virgl_mutex (submit_cmd / resource_create_blob / context_create).
    std::mutex virgl_mutex;
    std::mutex resources_mutex;
    std::mutex blit_mutex;
    std::mutex inflight_blit_mutex;
    std::condition_variable inflight_blit_cv;
    uint32_t inflight_async_blits = 0;
    std::thread warmup_thread;
    bool initialized = false;
    std::atomic<bool> initialized_atomic{false};
    bool validation_enabled = false;
    std::atomic<bool> profiling_enabled{false};
    std::atomic<uint64_t> validation_errors{0};
    std::atomic<uint64_t> scanout_cache_hits{0};
    std::atomic<uint64_t> scanout_cache_misses{0};
    ProfileCounters profile{};
    void *blit_command_queue = nullptr; // retained id<MTLCommandQueue> for readback & NV12 blits
    void *blit_device_key = nullptr;
    void *uv_swap_pipeline = nullptr;   // retained id<MTLComputePipelineState> for NV21/YCRCB_P010 UV swap
    void *uv_swap_device_key = nullptr;
    void *uv_swap_scratch = nullptr;    // retained id<MTLTexture> (Private scratch for UV swap)
    uint32_t uv_swap_scratch_w = 0;
    uint32_t uv_swap_scratch_h = 0;
    uint32_t uv_swap_scratch_fmt = 0;
    macmony_vulkan_backend_t active_backend = MACMONY_VULKAN_BACKEND_KOSMICKRISP;
    macmony_virgl_callbacks_t user_cbs{};
    VirglCallbacks virgl_cbs{};
    VirglSymTable syms{};
    std::unordered_set<uint32_t> venus_contexts;
    std::unordered_map<uint32_t, ResourceRecord> resources;
    uint64_t next_resource_gen = 1;
    std::string last_error;
    std::mutex init_log_mutex;
    bool capturing_init_log = false;
    std::string init_log_tail;
    bool saved_vk_driver_env = false;
    bool had_prev_vk_driver_files = false;
    std::string prev_vk_driver_files;
    bool had_prev_vk_icd_filenames = false;
    std::string prev_vk_icd_filenames;

    ~BridgeState() {
        if (warmup_thread.joinable()) {
            warmup_thread.join();
        }
    }
};

inline uint64_t monotonic_uptime_ns() {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

BridgeState &state() {
    static BridgeState s;
    return s;
}

void set_error_locked(const std::string &msg) {
    state().last_error = msg;
}

uint64_t host_page_size() {
    long ps = sysconf(_SC_PAGESIZE);
    return ps > 0 ? (uint64_t)ps : 16384u;
}

uint64_t align_up(uint64_t val, uint64_t alignment) {
    return (val + alignment - 1u) & ~(alignment - 1u);
}

bool file_exists(const std::string &path) {
    struct stat st{};
    return !path.empty() && stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

std::string executable_dir() {
    uint32_t sz = 0;
    _NSGetExecutablePath(nullptr, &sz);
    if (sz == 0) return {};
    std::string buf(sz, '\0');
    if (_NSGetExecutablePath(buf.data(), &sz) != 0) return {};
    char resolved[PATH_MAX];
    const char *base = realpath(buf.c_str(), resolved) ? resolved : buf.c_str();
    std::string s(base);
    size_t slash = s.find_last_of('/');
    return (slash == std::string::npos) ? std::string() : s.substr(0, slash);
}

std::string parent_dir(const std::string &path) {
    size_t slash = path.find_last_of('/');
    return (slash == std::string::npos) ? std::string() : path.substr(0, slash);
}

void push_unique(std::vector<std::string> &list, const std::string &value) {
    if (value.empty()) return;
    if (std::find(list.begin(), list.end(), value) == list.end()) {
        list.push_back(value);
    }
}

std::string canonical_path(const std::string &path) {
    char resolved[PATH_MAX];
    if (realpath(path.c_str(), resolved)) {
        return std::string(resolved);
    }
    return path;
}

std::vector<std::string> bundle_frameworks_dirs() {
    std::vector<std::string> dirs;
    std::string exe_dir = executable_dir();
    if (!exe_dir.empty()) {
        std::string contents_dir = parent_dir(exe_dir);
        if (!contents_dir.empty()) {
            push_unique(dirs, canonical_path(contents_dir + "/Frameworks"));
        }
    }
    @autoreleasepool {
        NSString *fwPath = NSBundle.mainBundle.privateFrameworksPath;
        if (fwPath && fwPath.length > 0) {
            const char *utf8 = fwPath.fileSystemRepresentation;
            if (utf8 && utf8[0]) {
                push_unique(dirs, canonical_path(utf8));
            }
        }
    }
    return dirs;
}

std::vector<std::string> bundle_resources_dirs() {
    std::vector<std::string> dirs;
    std::string exe_dir = executable_dir();
    if (!exe_dir.empty()) {
        std::string contents_dir = parent_dir(exe_dir);
        if (!contents_dir.empty()) {
            push_unique(dirs, canonical_path(contents_dir + "/Resources"));
        }
    }
    @autoreleasepool {
        NSString *resPath = NSBundle.mainBundle.resourcePath;
        if (resPath && resPath.length > 0) {
            const char *utf8 = resPath.fileSystemRepresentation;
            if (utf8 && utf8[0]) {
                push_unique(dirs, canonical_path(utf8));
            }
        }
    }
    return dirs;
}

const char *backend_display_name(macmony_vulkan_backend_t backend) {
    return (backend == MACMONY_VULKAN_BACKEND_MOLTENVK) ? "MoltenVK" : "KosmicKrisp";
}

const char *backend_icd_filename(macmony_vulkan_backend_t backend) {
    return (backend == MACMONY_VULKAN_BACKEND_MOLTENVK)
               ? "MoltenVK_icd.json"
               : "libkosmickrisp_icd.json";
}

bool parse_backend_env(macmony_vulkan_backend_t *out) {
    const char *env = getenv("MACMONY_VULKAN_BACKEND");
    if (!env || !env[0]) return false;
    if (strcasecmp(env, "moltenvk") == 0 || strcasecmp(env, "mvk") == 0) {
        *out = MACMONY_VULKAN_BACKEND_MOLTENVK;
        return true;
    }
    if (strcasecmp(env, "kosmickrisp") == 0 || strcasecmp(env, "kk") == 0) {
        *out = MACMONY_VULKAN_BACKEND_KOSMICKRISP;
        return true;
    }
    return false;
}

bool resolve_icd_file(macmony_vulkan_backend_t requested,
                      std::string &out_path,
                      macmony_vulkan_backend_t &out_resolved) {
    macmony_vulkan_backend_t target = requested;
    bool env_override = false;
    if (target == MACMONY_VULKAN_BACKEND_AUTO) {
        env_override = parse_backend_env(&target);
        if (!env_override) {
            const char *existing = getenv("VK_DRIVER_FILES");
            if (existing && existing[0] && file_exists(existing)) {
                out_path = existing;
                if (strstr(existing, "MoltenVK") != nullptr) {
                    out_resolved = MACMONY_VULKAN_BACKEND_MOLTENVK;
                } else {
                    out_resolved = MACMONY_VULKAN_BACKEND_KOSMICKRISP;
                }
                return true;
            }
            target = MACMONY_VULKAN_BACKEND_KOSMICKRISP;
        }
    }

    out_resolved = target;
    const char *icd_name = backend_icd_filename(target);

    std::vector<std::string> candidates;
    // Prefer self-contained ICD manifests bundled inside Macmony.app first.
    for (const auto &res_dir : bundle_resources_dirs()) {
        push_unique(candidates, res_dir + "/vulkan/icd.d/" + icd_name);
    }
    // Fallback to developer/system Vulkan SDK paths (for swift test / macmony-cli).
    if (const char *sdk = getenv("VULKAN_SDK"); sdk && sdk[0]) {
        push_unique(candidates, std::string(sdk) + "/share/vulkan/icd.d/" + icd_name);
    }
    push_unique(candidates, std::string("/usr/local/share/vulkan/icd.d/") + icd_name);
    push_unique(candidates, std::string("/opt/homebrew/share/vulkan/icd.d/") + icd_name);
    push_unique(candidates, std::string("/opt/homebrew/etc/vulkan/icd.d/") + icd_name);

    for (const auto &c : candidates) {
        if (file_exists(c)) {
            out_path = canonical_path(c);
            return true;
        }
    }
    return false;
}

void preload_vulkan_loader(VirglSymTable &syms) {
    if (syms.vulkan_dl) return;

    std::vector<std::string> candidates;
    // 1. Prefer bundled libvulkan.1.dylib inside Macmony.app/Contents/Frameworks/.
    for (const auto &fw_dir : bundle_frameworks_dirs()) {
        push_unique(candidates, fw_dir + "/libvulkan.1.dylib");
    }
    // 2. Sibling of loaded libvirglrenderer.1.dylib.
    if (!syms.loaded_virgl_path.empty()) {
        std::string virgl_dir = parent_dir(syms.loaded_virgl_path);
        if (!virgl_dir.empty()) {
            push_unique(candidates, virgl_dir + "/libvulkan.1.dylib");
        }
    }
    // 3. Developer / system Vulkan SDK fallbacks.
    if (const char *sdk = getenv("VULKAN_SDK"); sdk && sdk[0]) {
        push_unique(candidates, std::string(sdk) + "/lib/libvulkan.1.dylib");
    }
    push_unique(candidates, "/usr/local/lib/libvulkan.1.dylib");
    push_unique(candidates, "/opt/homebrew/lib/libvulkan.1.dylib");

    for (const auto &path : candidates) {
        if (!file_exists(path)) continue;
        void *handle = dlopen(path.c_str(), RTLD_NOW | RTLD_GLOBAL);
        if (handle) {
            syms.vulkan_dl = handle;
            syms.loaded_vulkan_path = path;
            return;
        }
    }
}

template <typename Fn>
bool load_sym(void *dl, const char *name, Fn &out, std::string &err) {
    void *sym = dlsym(dl, name);
    if (!sym) {
        err = std::string("missing virglrenderer symbol: ") + name;
        return false;
    }
    out = reinterpret_cast<Fn>(sym);
    return true;
}

bool load_virgl_library(const char *explicit_path, VirglSymTable &syms, std::string &err) {
    if (syms.dl) {
        preload_vulkan_loader(syms);
        return true;
    }

    std::vector<std::string> candidates;
    // Explicit argument and developer environment overrides take highest priority.
    if (explicit_path && explicit_path[0]) {
        push_unique(candidates, explicit_path);
    }
    if (const char *env_lib = getenv("MACMONY_VIRGL_LIB"); env_lib && env_lib[0]) {
        push_unique(candidates, env_lib);
    }
    if (const char *env_prefix = getenv("MACMONY_VIRGL_PREFIX"); env_prefix && env_prefix[0]) {
        push_unique(candidates, std::string(env_prefix) + "/lib/libvirglrenderer.1.dylib");
    }
    // Self-contained app bundle frameworks come next.
    for (const auto &fw_dir : bundle_frameworks_dirs()) {
        push_unique(candidates, fw_dir + "/libvirglrenderer.1.dylib");
    }
    // Developer build-tree relative fallbacks.
    std::string exe_dir = executable_dir();
    if (!exe_dir.empty()) {
        push_unique(candidates, exe_dir + "/libvirglrenderer.1.dylib");
        push_unique(candidates, exe_dir + "/../lib/libvirglrenderer.1.dylib");
        push_unique(candidates, exe_dir + "/../../vendor/virglrenderer/lib/libvirglrenderer.1.dylib");
        push_unique(candidates, exe_dir + "/../../../vendor/virglrenderer/lib/libvirglrenderer.1.dylib");
    }
    push_unique(candidates, "/usr/local/lib/libvirglrenderer.1.dylib");
    push_unique(candidates, "/opt/homebrew/lib/libvirglrenderer.1.dylib");
    push_unique(candidates, "libvirglrenderer.1.dylib");

    void *dl = nullptr;
    std::string loaded_path;
    std::string last_dl_err;
    for (const auto &path : candidates) {
        dl = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
        if (dl) {
            loaded_path = path;
            break;
        }
        const char *e = dlerror();
        if (e) last_dl_err = e;
    }
    if (!dl) {
        err = "failed to load libvirglrenderer.1.dylib from app bundle or standard paths "
              "(set MACMONY_VIRGL_LIB or run macos/Vendor/build_virglrenderer.sh): " +
              last_dl_err;
        return false;
    }

    syms.dl = dl;
    syms.loaded_virgl_path = loaded_path;
    bool ok =
        load_sym(dl, "virgl_renderer_init", syms.init, err) &&
        load_sym(dl, "virgl_renderer_cleanup", syms.cleanup, err) &&
        load_sym(dl, "virgl_renderer_reset", syms.reset, err) &&
        load_sym(dl, "virgl_renderer_poll", syms.poll, err) &&
        load_sym(dl, "virgl_renderer_get_poll_fd", syms.get_poll_fd, err) &&
        load_sym(dl, "virgl_set_log_callback", syms.set_log_callback, err) &&
        load_sym(dl, "virgl_renderer_get_cap_set", syms.get_cap_set, err) &&
        load_sym(dl, "virgl_renderer_fill_caps", syms.fill_caps, err) &&
        load_sym(dl, "virgl_renderer_context_create", syms.context_create, err) &&
        load_sym(dl, "virgl_renderer_context_create_with_flags", syms.context_create_with_flags, err) &&
        load_sym(dl, "virgl_renderer_context_destroy", syms.context_destroy, err) &&
        load_sym(dl, "virgl_renderer_ctx_attach_resource", syms.ctx_attach_resource, err) &&
        load_sym(dl, "virgl_renderer_ctx_detach_resource", syms.ctx_detach_resource, err) &&
        load_sym(dl, "virgl_renderer_resource_create", syms.resource_create, err) &&
        load_sym(dl, "virgl_renderer_resource_create_blob", syms.resource_create_blob, err) &&
        load_sym(dl, "virgl_renderer_resource_unref", syms.resource_unref, err) &&
        load_sym(dl, "virgl_renderer_resource_attach_iov", syms.resource_attach_iov, err) &&
        load_sym(dl, "virgl_renderer_resource_detach_iov", syms.resource_detach_iov, err) &&
        load_sym(dl, "virgl_renderer_resource_map", syms.resource_map, err) &&
        load_sym(dl, "virgl_renderer_resource_unmap", syms.resource_unmap, err) &&
        load_sym(dl, "virgl_renderer_resource_get_map_info", syms.resource_get_map_info, err) &&
        load_sym(dl, "virgl_renderer_resource_export_blob", syms.resource_export_blob, err) &&
        load_sym(dl, "virgl_renderer_submit_cmd", syms.submit_cmd, err) &&
        load_sym(dl, "virgl_renderer_context_create_fence", syms.context_create_fence, err) &&
        load_sym(dl, "virgl_renderer_transfer_read_iov", syms.transfer_read_iov, err) &&
        load_sym(dl, "virgl_renderer_transfer_write_iov", syms.transfer_write_iov, err);
    if (!ok) {
        dlclose(dl);
        syms = VirglSymTable{};
        return false;
    }
    // Optional symbol (present in patched virglrenderer builds supporting MTLHeap export).
    syms.resource_export_metal_heap =
        reinterpret_cast<int (*)(uint32_t, void **, uint64_t *)>(
            dlsym(dl, "virgl_renderer_resource_export_metal_heap"));
    preload_vulkan_loader(syms);
    return true;
}

// Helper: creates an autoreleased MTLTexture aliased on an exported MTLHeap.
// Dynamically checks heapTextureSizeAndAlignWithDescriptor and disables
// allowGPUOptimizedContents when the heap holds uncompressed tiled storage
// (e.g. KosmicKrisp planar NV12), ensuring zero Metal API Validation assertions.
id<MTLTexture> create_heap_aliased_texture(id<MTLHeap> heap,
                                           MTLPixelFormat mtl_fmt,
                                           uint32_t width,
                                           uint32_t height,
                                           uint64_t offset,
                                           MTLTextureUsage usage,
                                           bool force_opaque_alpha) {
    if (!heap || width == 0 || height == 0 || width > 16384u || height > 16384u) return nil;
    id<MTLDevice> dev = heap.device;
    if (!dev) return nil;

    MTLTextureDescriptor *td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:mtl_fmt
                                                           width:width
                                                          height:height
                                                       mipmapped:NO];
    td.storageMode = heap.storageMode;
    td.cpuCacheMode = heap.cpuCacheMode;
    td.hazardTrackingMode = heap.hazardTrackingMode;
    td.usage = usage;

    MTLSizeAndAlign sa = [dev heapTextureSizeAndAlignWithDescriptor:td];
    if (offset + (uint64_t)sa.size > (uint64_t)heap.size) {
        td.allowGPUOptimizedContents = NO;
        sa = [dev heapTextureSizeAndAlignWithDescriptor:td];
    }
    if (sa.size == 0 || offset + (uint64_t)sa.size > (uint64_t)heap.size) {
        return nil;
    }
    if (sa.align > 1 && (offset % (uint64_t)sa.align) != 0) {
        return nil;
    }

    id<MTLTexture> tex = [heap newTextureWithDescriptor:td offset:(NSUInteger)offset];
    if (!tex) return nil;
#if !__has_feature(objc_arc)
    [tex autorelease];
#endif
    if (force_opaque_alpha) {
        MTLTextureSwizzleChannels swizzle = MTLTextureSwizzleChannelsMake(
            MTLTextureSwizzleRed,
            MTLTextureSwizzleGreen,
            MTLTextureSwizzleBlue,
            MTLTextureSwizzleOne);
        id<MTLTexture> opaque_view =
            [tex newTextureViewWithPixelFormat:mtl_fmt
                                   textureType:MTLTextureType2D
                                        levels:NSMakeRange(0, 1)
                                        slices:NSMakeRange(0, 1)
                                       swizzle:swizzle];
        if (opaque_view) {
#if !__has_feature(objc_arc)
            [opaque_view autorelease];
#endif
            tex = opaque_view;
        }
    }
    return tex;
}

id<MTLCommandQueue> ensure_blit_queue_locked(BridgeState &s, id<MTLDevice> dev) {
    if (!dev) return nil;
#if __has_feature(objc_arc)
    void *dev_key = (__bridge void *)dev;
#else
    void *dev_key = (void *)dev;
#endif
    if (s.blit_command_queue && s.blit_device_key == dev_key) {
#if __has_feature(objc_arc)
        return (__bridge id<MTLCommandQueue>)s.blit_command_queue;
#else
        return (id<MTLCommandQueue>)s.blit_command_queue;
#endif
    }
    if (s.blit_command_queue) {
        CFRelease(s.blit_command_queue);
        s.blit_command_queue = nullptr;
        s.blit_device_key = nullptr;
    }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    if (!q) return nil;
#if __has_feature(objc_arc)
    s.blit_command_queue = (void *)CFBridgingRetain(q);
#else
    s.blit_command_queue = (void *)q; // +1 owned
#endif
    s.blit_device_key = dev_key;
    return q;
}

id<MTLComputePipelineState> ensure_uv_swap_pipeline_locked(BridgeState &s, id<MTLDevice> dev) {
    if (!dev) return nil;
#if __has_feature(objc_arc)
    void *dev_key = (__bridge void *)dev;
#else
    void *dev_key = (void *)dev;
#endif
    if (s.uv_swap_pipeline && s.uv_swap_device_key == dev_key) {
#if __has_feature(objc_arc)
        return (__bridge id<MTLComputePipelineState>)s.uv_swap_pipeline;
#else
        return (id<MTLComputePipelineState>)s.uv_swap_pipeline;
#endif
    }
    if (s.uv_swap_pipeline) {
        CFRelease(s.uv_swap_pipeline);
        s.uv_swap_pipeline = nullptr;
        s.uv_swap_device_key = nullptr;
    }
    NSString *msl = @""
        "#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "kernel void macmony_swap_uv(texture2d<float, access::read> src [[texture(0)]],\n"
        "                            texture2d<float, access::write> dst [[texture(1)]],\n"
        "                            uint2 gid [[thread_position_in_grid]]) {\n"
        "    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;\n"
        "    float4 v = src.read(gid);\n"
        "    dst.write(float4(v.g, v.r, v.b, v.a), gid);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:msl options:nil error:&err];
    if (!lib) return nil;
    id<MTLFunction> fn = [lib newFunctionWithName:@"macmony_swap_uv"];
#if !__has_feature(objc_arc)
    [lib release];
#endif
    if (!fn) return nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
#if !__has_feature(objc_arc)
    [fn release];
#endif
    if (!pso) return nil;
#if __has_feature(objc_arc)
    s.uv_swap_pipeline = (void *)CFBridgingRetain(pso);
#else
    s.uv_swap_pipeline = (void *)pso; // +1 owned
#endif
    s.uv_swap_device_key = dev_key;
    return pso;
}

id<MTLTexture> ensure_uv_swap_scratch_locked(BridgeState &s,
                                             id<MTLDevice> dev,
                                             uint32_t w,
                                             uint32_t h,
                                             MTLPixelFormat fmt) {
    if (!dev || w == 0 || h == 0) return nil;
    const uint32_t fmt_key = (uint32_t)fmt;
#if __has_feature(objc_arc)
    void *dev_key = (__bridge void *)dev;
#else
    void *dev_key = (void *)dev;
#endif
    if (s.uv_swap_scratch &&
        s.uv_swap_device_key == dev_key &&
        s.uv_swap_scratch_w == w &&
        s.uv_swap_scratch_h == h &&
        s.uv_swap_scratch_fmt == fmt_key) {
#if __has_feature(objc_arc)
        return (__bridge id<MTLTexture>)s.uv_swap_scratch;
#else
        return (id<MTLTexture>)s.uv_swap_scratch;
#endif
    }
    if (s.uv_swap_scratch) {
        CFRelease(s.uv_swap_scratch);
        s.uv_swap_scratch = nullptr;
        s.uv_swap_scratch_w = 0;
        s.uv_swap_scratch_h = 0;
        s.uv_swap_scratch_fmt = 0;
    }
    MTLTextureDescriptor *td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderWrite;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) return nil;
#if __has_feature(objc_arc)
    s.uv_swap_scratch = (void *)CFBridgingRetain(tex);
#else
    s.uv_swap_scratch = (void *)tex; // +1 owned
#endif
    s.uv_swap_scratch_w = w;
    s.uv_swap_scratch_h = h;
    s.uv_swap_scratch_fmt = fmt_key;
    return tex;
}

// Callback trampolines invoked by virglrenderer (potentially on sync thread!).
void trampoline_write_fence(void *, uint32_t fence_id) {
    auto cb = state().user_cbs.write_fence;
    void *opaque = state().user_cbs.opaque;
    if (cb) cb(opaque, (uint64_t)fence_id);
}

void trampoline_write_context_fence(void *, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id) {
    auto cb = state().user_cbs.write_context_fence;
    void *opaque = state().user_cbs.opaque;
    if (cb) cb(opaque, ctx_id, ring_idx, fence_id);
}

bool dir_exists(const std::string &path) {
    struct stat st{};
    return !path.empty() && stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

bool env_flag_enabled(const char *name) {
    const char *v = getenv(name);
    if (!v || !v[0]) return false;
    return strcmp(v, "1") == 0 || strcasecmp(v, "true") == 0 || strcasecmp(v, "yes") == 0;
}

void configure_validation_env() {
    if (!getenv("VK_LAYER_PATH")) {
        std::vector<std::string> layer_dirs;
        if (const char *sdk = getenv("VULKAN_SDK"); sdk && sdk[0]) {
            layer_dirs.push_back(std::string(sdk) + "/share/vulkan/explicit_layer.d");
        }
        layer_dirs.emplace_back("/usr/local/share/vulkan/explicit_layer.d");
        layer_dirs.emplace_back("/opt/homebrew/share/vulkan/explicit_layer.d");
        for (const auto &d : layer_dirs) {
            if (dir_exists(d)) {
                setenv("VK_LAYER_PATH", d.c_str(), 1);
                break;
            }
        }
    }

    const char *cur = getenv("VKR_DEBUG");
    if (!cur || !cur[0]) {
        setenv("VKR_DEBUG", "validate", 1);
    } else if (strstr(cur, "validate") == nullptr) {
        std::string next = std::string(cur) + ",validate";
        setenv("VKR_DEBUG", next.c_str(), 1);
    }
}

void trampoline_log(int level, const char *message, void *) {
    if (message) {
        {
            auto &s = state();
            std::lock_guard<std::mutex> lk(s.init_log_mutex);
            if (s.capturing_init_log && level >= 2) {
                std::string line(message);
                while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) {
                    line.pop_back();
                }
                if (!line.empty()) {
                    if (!s.init_log_tail.empty()) s.init_log_tail += "; ";
                    if (s.init_log_tail.size() < 512) {
                        s.init_log_tail += line;
                    }
                }
            }
        }
        if (strstr(message, "VUID-") != nullptr ||
            strstr(message, "Validation Error") != nullptr ||
            strstr(message, "UNASSIGNED-") != nullptr) {
            state().validation_errors.fetch_add(1, std::memory_order_relaxed);
            if (!state().user_cbs.log_message) {
                fprintf(stderr, "[MacmonyVirgl VVL] %s", message);
            }
        }
    }
    auto cb = state().user_cbs.log_message;
    void *opaque = state().user_cbs.opaque;
    if (cb && message) cb(opaque, level, message);
}

// Format helpers: handle both Virtio-GPU 2D format enums and DRM FourCCs.
constexpr uint32_t make_fourcc(char a, char b, char c, char d) {
    return (uint32_t)(uint8_t)a |
           ((uint32_t)(uint8_t)b << 8) |
           ((uint32_t)(uint8_t)c << 16) |
           ((uint32_t)(uint8_t)d << 24);
}

constexpr uint32_t kDrmFormatXRGB8888 = make_fourcc('X', 'R', '2', '4'); // B G R X in LE
constexpr uint32_t kDrmFormatARGB8888 = make_fourcc('A', 'R', '2', '4'); // B G R A in LE
constexpr uint32_t kDrmFormatXBGR8888 = make_fourcc('X', 'B', '2', '4'); // R G B X in LE
constexpr uint32_t kDrmFormatABGR8888 = make_fourcc('A', 'B', '2', '4'); // R G B A in LE
constexpr uint32_t kDrmFormatABGR2101010 = make_fourcc('A', 'B', '3', '0'); // R10 G10 B10 A2 in LE
constexpr uint32_t kDrmFormatABGR16161616F = make_fourcc('A', 'B', '4', 'H'); // R16F G16F B16F A16F in LE

enum class PixelLayout {
    BGRA,
    BGRX,
    RGBA,
    RGBX,
    ARGB,
    XRGB,
    RGBA1010102,
    RGBA16F,
};

PixelLayout classify_format(uint32_t fmt) {
    switch (fmt) {
        case MACMONY_VIRGL_FORMAT_B8G8R8A8_UNORM:
        case kDrmFormatARGB8888:
            return PixelLayout::BGRA;
        case MACMONY_VIRGL_FORMAT_B8G8R8X8_UNORM:
        case kDrmFormatXRGB8888:
            return PixelLayout::BGRX;
        case MACMONY_VIRGL_FORMAT_R8G8B8A8_UNORM:
        case kDrmFormatABGR8888:
            return PixelLayout::RGBA;
        case MACMONY_VIRGL_FORMAT_R8G8B8X8_UNORM:
        case kDrmFormatXBGR8888:
            return PixelLayout::RGBX;
        case MACMONY_VIRGL_FORMAT_A8R8G8B8_UNORM:
            return PixelLayout::ARGB;
        case MACMONY_VIRGL_FORMAT_X8R8G8B8_UNORM:
            return PixelLayout::XRGB;
        case MACMONY_VIRGL_FORMAT_A8B8G8R8_UNORM:
        case MACMONY_VIRGL_FORMAT_X8B8G8R8_UNORM:
            return PixelLayout::RGBA;
        case kDrmFormatABGR2101010:
            return PixelLayout::RGBA1010102;
        case kDrmFormatABGR16161616F:
            return PixelLayout::RGBA16F;
        default:
            return PixelLayout::BGRA;
    }
}

uint32_t bytes_per_pixel(PixelLayout layout) {
    return (layout == PixelLayout::RGBA16F) ? 8u : 4u;
}

MTLPixelFormat metal_format_for_layout(PixelLayout layout) {
    switch (layout) {
        case PixelLayout::RGBA:
        case PixelLayout::RGBX:
            return MTLPixelFormatRGBA8Unorm;
        case PixelLayout::RGBA1010102:
            return MTLPixelFormatRGB10A2Unorm;
        case PixelLayout::RGBA16F:
            return MTLPixelFormatRGBA16Float;
        case PixelLayout::BGRA:
        case PixelLayout::BGRX:
        case PixelLayout::ARGB:
        case PixelLayout::XRGB:
        default:
            return MTLPixelFormatBGRA8Unorm;
    }
}

uint8_t float16_to_unorm8(uint16_t bits) {
    __fp16 h;
    memcpy(&h, &bits, sizeof(h));
    float f = static_cast<float>(h);
    if (!(f > 0.0f)) return 0u;
    if (f >= 1.0f) return 255u;
    return static_cast<uint8_t>(f * 255.0f + 0.5f);
}

void convert_row_to_rgba(const uint8_t *src, uint8_t *dst, uint32_t width, PixelLayout layout) {
    switch (layout) {
        case PixelLayout::RGBA:
            memcpy(dst, src, (size_t)width * 4u);
            break;
        case PixelLayout::RGBX:
            for (uint32_t x = 0; x < width; ++x) {
                dst[x * 4 + 0] = src[x * 4 + 0];
                dst[x * 4 + 1] = src[x * 4 + 1];
                dst[x * 4 + 2] = src[x * 4 + 2];
                dst[x * 4 + 3] = 0xFF;
            }
            break;
        case PixelLayout::BGRA:
            for (uint32_t x = 0; x < width; ++x) {
                dst[x * 4 + 0] = src[x * 4 + 2];
                dst[x * 4 + 1] = src[x * 4 + 1];
                dst[x * 4 + 2] = src[x * 4 + 0];
                dst[x * 4 + 3] = src[x * 4 + 3];
            }
            break;
        case PixelLayout::BGRX:
            for (uint32_t x = 0; x < width; ++x) {
                dst[x * 4 + 0] = src[x * 4 + 2];
                dst[x * 4 + 1] = src[x * 4 + 1];
                dst[x * 4 + 2] = src[x * 4 + 0];
                dst[x * 4 + 3] = 0xFF;
            }
            break;
        case PixelLayout::ARGB:
            for (uint32_t x = 0; x < width; ++x) {
                dst[x * 4 + 0] = src[x * 4 + 1];
                dst[x * 4 + 1] = src[x * 4 + 2];
                dst[x * 4 + 2] = src[x * 4 + 3];
                dst[x * 4 + 3] = src[x * 4 + 0];
            }
            break;
        case PixelLayout::XRGB:
            for (uint32_t x = 0; x < width; ++x) {
                dst[x * 4 + 0] = src[x * 4 + 1];
                dst[x * 4 + 1] = src[x * 4 + 2];
                dst[x * 4 + 2] = src[x * 4 + 3];
                dst[x * 4 + 3] = 0xFF;
            }
            break;
        case PixelLayout::RGBA1010102:
            for (uint32_t x = 0; x < width; ++x) {
                uint32_t p = 0;
                memcpy(&p, src + (size_t)x * 4u, 4u);
                dst[x * 4 + 0] = static_cast<uint8_t>(((p & 0x3FFu) * 255u + 511u) / 1023u);
                dst[x * 4 + 1] = static_cast<uint8_t>((((p >> 10u) & 0x3FFu) * 255u + 511u) / 1023u);
                dst[x * 4 + 2] = static_cast<uint8_t>((((p >> 20u) & 0x3FFu) * 255u + 511u) / 1023u);
                dst[x * 4 + 3] = static_cast<uint8_t>(((p >> 30u) & 0x3u) * 85u);
            }
            break;
        case PixelLayout::RGBA16F:
            for (uint32_t x = 0; x < width; ++x) {
                uint16_t h[4];
                memcpy(h, src + (size_t)x * 8u, 8u);
                dst[x * 4 + 0] = float16_to_unorm8(h[0]);
                dst[x * 4 + 1] = float16_to_unorm8(h[1]);
                dst[x * 4 + 2] = float16_to_unorm8(h[2]);
                dst[x * 4 + 3] = float16_to_unorm8(h[3]);
            }
            break;
    }
}

void copy_from_iovecs(const std::vector<struct iovec> &iovs,
                      uint64_t src_offset,
                      uint8_t *dst,
                      size_t len) {
    uint64_t cursor = 0;
    size_t copied = 0;
    for (const auto &iov : iovs) {
        if (copied >= len) break;
        const uint64_t seg_end = cursor + iov.iov_len;
        if (seg_end > src_offset + copied) {
            const uint64_t seg_off = (src_offset + copied > cursor) ? (src_offset + copied - cursor) : 0;
            const size_t avail = (size_t)(iov.iov_len - seg_off);
            const size_t chunk = std::min(avail, len - copied);
            if (iov.iov_base) {
                memcpy(dst + copied, static_cast<const uint8_t *>(iov.iov_base) + seg_off, chunk);
            }
            copied += chunk;
        }
        cursor = seg_end;
    }
}

void save_and_set_vk_driver_env_locked(BridgeState &s, const std::string &icd_path) {
    if (!s.saved_vk_driver_env) {
        if (const char *cur_driver = getenv("VK_DRIVER_FILES")) {
            s.had_prev_vk_driver_files = true;
            s.prev_vk_driver_files = cur_driver;
        } else {
            s.had_prev_vk_driver_files = false;
            s.prev_vk_driver_files.clear();
        }
        if (const char *cur_icd = getenv("VK_ICD_FILENAMES")) {
            s.had_prev_vk_icd_filenames = true;
            s.prev_vk_icd_filenames = cur_icd;
        } else {
            s.had_prev_vk_icd_filenames = false;
            s.prev_vk_icd_filenames.clear();
        }
        s.saved_vk_driver_env = true;
    }
    setenv("VK_DRIVER_FILES", icd_path.c_str(), 1);
    unsetenv("VK_ICD_FILENAMES");
}

void restore_vk_driver_env_locked(BridgeState &s) {
    if (!s.saved_vk_driver_env) return;
    if (s.had_prev_vk_driver_files) {
        setenv("VK_DRIVER_FILES", s.prev_vk_driver_files.c_str(), 1);
    } else {
        unsetenv("VK_DRIVER_FILES");
    }
    if (s.had_prev_vk_icd_filenames) {
        setenv("VK_ICD_FILENAMES", s.prev_vk_icd_filenames.c_str(), 1);
    } else {
        unsetenv("VK_ICD_FILENAMES");
    }
    s.saved_vk_driver_env = false;
    s.had_prev_vk_driver_files = false;
    s.prev_vk_driver_files.clear();
    s.had_prev_vk_icd_filenames = false;
    s.prev_vk_icd_filenames.clear();
}

void configure_default_pipeline_cache_env(macmony_vulkan_backend_t backend) {
    // Respect explicit user override (including empty string to disable persistence).
    if (getenv("MACMONY_VK_PIPELINE_CACHE_PATH") != nullptr) {
        return;
    }
    @autoreleasepool {
        NSArray<NSString *> *paths =
            NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *cachesDir = paths.firstObject;
        if (!cachesDir || cachesDir.length == 0) {
            return;
        }
        NSString *macmonyCacheDir = [cachesDir stringByAppendingPathComponent:@"Macmony"];
        NSError *err = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:macmonyCacheDir
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:&err]) {
            return;
        }
        NSString *filename = (backend == MACMONY_VULKAN_BACKEND_MOLTENVK)
            ? @"vk_pipeline_cache_moltenvk.bin"
            : @"vk_pipeline_cache_kosmickrisp.bin";
        NSString *fullPath = [macmonyCacheDir stringByAppendingPathComponent:filename];
        const char *utf8 = fullPath.fileSystemRepresentation;
        if (utf8 && utf8[0] != '\0') {
            setenv("MACMONY_VK_PIPELINE_CACHE_PATH", utf8, 0);
        }
    }
}

void join_warmup_thread_locked(BridgeState &s) {
    if (s.warmup_thread.joinable()) {
        s.warmup_thread.join();
    }
}

void start_metal_blit_warmup_locked(BridgeState &s) {
    join_warmup_thread_locked(s);
    s.warmup_thread = std::thread([&s]() {
        @autoreleasepool {
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            if (!dev) return;
            {
                std::lock_guard<std::mutex> blit_lock(s.blit_mutex);
                (void)ensure_blit_queue_locked(s, dev);
                (void)ensure_uv_swap_pipeline_locked(s, dev);
            }
#if !__has_feature(objc_arc)
            [dev release];
#endif
        }
    });
}

} // namespace

// ---------------------------------------------------------------------------
// Public C ABI
// ---------------------------------------------------------------------------

bool macmony_virgl_resolve_icd_path(macmony_vulkan_backend_t backend,
                                    char *out_path,
                                    size_t out_capacity,
                                    macmony_vulkan_backend_t *out_resolved_backend) {
    std::string path;
    macmony_vulkan_backend_t resolved = MACMONY_VULKAN_BACKEND_KOSMICKRISP;
    if (!resolve_icd_file(backend, path, resolved)) return false;
    if (out_resolved_backend) *out_resolved_backend = resolved;
    if (out_path && out_capacity > 0) {
        if (path.size() + 1 > out_capacity) return false;
        memcpy(out_path, path.c_str(), path.size() + 1);
    }
    return true;
}

int macmony_virgl_init(const macmony_virgl_callbacks_t *callbacks,
                       const macmony_virgl_init_options_t *options) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);

    if (s.initialized) {
        set_error_locked("virglrenderer already initialized");
        return -EBUSY;
    }

    macmony_vulkan_backend_t req_backend = options ? options->backend : MACMONY_VULKAN_BACKEND_AUTO;
    std::string icd_path;
    macmony_vulkan_backend_t resolved_backend = MACMONY_VULKAN_BACKEND_KOSMICKRISP;
    if (resolve_icd_file(req_backend, icd_path, resolved_backend)) {
        save_and_set_vk_driver_env_locked(s, icd_path);
    } else {
        std::string msg = std::string(backend_display_name(resolved_backend)) +
                          " Vulkan ICD manifest (" + backend_icd_filename(resolved_backend) +
                          ") was not found in Macmony.app bundle or Vulkan SDK paths.";
        if (resolved_backend == MACMONY_VULKAN_BACKEND_KOSMICKRISP) {
            msg += " Try switching the Vulkan backend to MoltenVK fallback.";
        }
        set_error_locked(msg);
        return -ENOENT;
    }

    configure_default_pipeline_cache_env(resolved_backend);

    const bool want_validation =
        (options && options->enable_validation) || env_flag_enabled("MACMONY_VK_VALIDATION");
    if (want_validation) {
        configure_validation_env();
    }

    std::string err;
    if (!load_virgl_library(options ? options->virgl_library_path : nullptr, s.syms, err)) {
        restore_vk_driver_env_locked(s);
        set_error_locked(err);
        return -ENOENT;
    }

    s.user_cbs = callbacks ? *callbacks : macmony_virgl_callbacks_t{};
    s.virgl_cbs = VirglCallbacks{};
    s.virgl_cbs.version = 3;
    s.virgl_cbs.write_fence = trampoline_write_fence;
    s.virgl_cbs.write_context_fence = trampoline_write_context_fence;
    s.validation_enabled = want_validation;
    s.profiling_enabled.store(env_flag_enabled("MACMONY_FRAME_PROFILE"), std::memory_order_relaxed);
    s.validation_errors.store(0, std::memory_order_relaxed);
    s.scanout_cache_hits.store(0, std::memory_order_relaxed);
    s.scanout_cache_misses.store(0, std::memory_order_relaxed);
    s.profile.reset();

    {
        std::lock_guard<std::mutex> lk(s.init_log_mutex);
        s.init_log_tail.clear();
        s.capturing_init_log = true;
    }
    s.syms.set_log_callback(trampoline_log, nullptr, nullptr);

    const int flags = kVirglRendererVenus |
                      kVirglRendererNoVirgl |
                      kVirglRendererRenderServer |
                      kVirglRendererThreadSync |
                      kVirglRendererAsyncFenceCb;

    int rc = s.syms.init((void *)0x1, flags, &s.virgl_cbs);
    std::string init_diag;
    {
        std::lock_guard<std::mutex> lk(s.init_log_mutex);
        s.capturing_init_log = false;
        init_diag = s.init_log_tail;
    }
    if (rc != 0) {
        restore_vk_driver_env_locked(s);
        std::string msg = std::string(backend_display_name(resolved_backend)) +
                          " Vulkan backend failed to initialize (rc=" + std::to_string(rc) +
                          ", icd=" + icd_path + ")";
        if (!init_diag.empty()) {
            msg += ": " + init_diag;
        }
        if (resolved_backend == MACMONY_VULKAN_BACKEND_KOSMICKRISP) {
            msg += ". You can retry using the MoltenVK fallback backend.";
        }
        set_error_locked(msg);
        return rc < 0 ? rc : -rc;
    }

    s.initialized = true;
    s.active_backend = resolved_backend;
    s.venus_contexts.clear();
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        s.resources.clear();
        s.next_resource_gen = 1;
    }
    s.initialized_atomic.store(true, std::memory_order_release);
    start_metal_blit_warmup_locked(s);
    s.last_error.clear();
    return 0;
}

void macmony_virgl_destroy(void) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return;

    s.initialized_atomic.store(false, std::memory_order_release);
    join_warmup_thread_locked(s);
    {
        std::unique_lock<std::mutex> ilock(s.inflight_blit_mutex);
        s.inflight_blit_cv.wait_for(ilock, std::chrono::seconds(2), [&s] {
            return s.inflight_async_blits == 0;
        });
    }
    std::vector<uint32_t> mapped_ids;
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        for (auto &kv : s.resources) {
            release_cached_texture(kv.second);
            if (kv.second.mapped_ptr) {
                mapped_ids.push_back(kv.first);
                kv.second.mapped_ptr = nullptr;
                kv.second.mapped_size = 0;
            }
        }
        s.resources.clear();
    }
    for (uint32_t res_id : mapped_ids) {
        s.syms.resource_unmap(res_id);
    }
    s.venus_contexts.clear();
    {
        std::lock_guard<std::mutex> blit_lock(s.blit_mutex);
        if (s.blit_command_queue) {
            CFRelease(s.blit_command_queue);
            s.blit_command_queue = nullptr;
            s.blit_device_key = nullptr;
        }
        if (s.uv_swap_pipeline) {
            CFRelease(s.uv_swap_pipeline);
            s.uv_swap_pipeline = nullptr;
            s.uv_swap_device_key = nullptr;
        }
        if (s.uv_swap_scratch) {
            CFRelease(s.uv_swap_scratch);
            s.uv_swap_scratch = nullptr;
            s.uv_swap_scratch_w = 0;
            s.uv_swap_scratch_h = 0;
            s.uv_swap_scratch_fmt = 0;
        }
    }

    s.syms.cleanup((void *)0x1);
    restore_vk_driver_env_locked(s);
    s.initialized = false;
    s.validation_enabled = false;
}

void macmony_virgl_reset(void) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return;

    {
        std::unique_lock<std::mutex> ilock(s.inflight_blit_mutex);
        s.inflight_blit_cv.wait_for(ilock, std::chrono::seconds(2), [&s] {
            return s.inflight_async_blits == 0;
        });
    }
    std::vector<uint32_t> mapped_ids;
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        for (auto &kv : s.resources) {
            release_cached_texture(kv.second);
            if (kv.second.mapped_ptr) {
                mapped_ids.push_back(kv.first);
                kv.second.mapped_ptr = nullptr;
                kv.second.mapped_size = 0;
            }
        }
        s.resources.clear();
    }
    for (uint32_t res_id : mapped_ids) {
        s.syms.resource_unmap(res_id);
    }
    s.venus_contexts.clear();
    s.syms.reset();
}

bool macmony_virgl_is_initialized(void) {
    return state().initialized_atomic.load(std::memory_order_acquire);
}

macmony_vulkan_backend_t macmony_virgl_active_backend(void) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    return s.active_backend;
}

bool macmony_virgl_validation_enabled(void) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    return s.validation_enabled;
}

uint64_t macmony_virgl_validation_error_count(void) {
    return state().validation_errors.load(std::memory_order_relaxed);
}

void macmony_virgl_scanout_cache_stats(uint64_t *out_hits, uint64_t *out_misses) {
    auto &s = state();
    if (out_hits) *out_hits = s.scanout_cache_hits.load(std::memory_order_relaxed);
    if (out_misses) *out_misses = s.scanout_cache_misses.load(std::memory_order_relaxed);
}

void macmony_virgl_set_profiling_enabled(bool enabled) {
    state().profiling_enabled.store(enabled, std::memory_order_relaxed);
}

bool macmony_virgl_profiling_enabled(void) {
    return state().profiling_enabled.load(std::memory_order_relaxed);
}

void macmony_virgl_get_profile_stats(macmony_virgl_profile_stats_t *out_stats) {
    if (!out_stats) return;
    auto &s = state();
    out_stats->profiling_enabled = s.profiling_enabled.load(std::memory_order_relaxed);
    out_stats->submit_cmd_count = s.profile.submit_cmd_count.load(std::memory_order_relaxed);
    out_stats->submit_cmd_dwords = s.profile.submit_cmd_dwords.load(std::memory_order_relaxed);
    out_stats->submit_cmd_total_ns = s.profile.submit_cmd_total_ns.load(std::memory_order_relaxed);
    out_stats->submit_cmd_max_ns = s.profile.submit_cmd_max_ns.load(std::memory_order_relaxed);
    out_stats->create_fence_count = s.profile.create_fence_count.load(std::memory_order_relaxed);
    out_stats->export_tex_count = s.profile.export_tex_count.load(std::memory_order_relaxed);
    out_stats->export_tex_total_ns = s.profile.export_tex_total_ns.load(std::memory_order_relaxed);
    out_stats->export_tex_max_ns = s.profile.export_tex_max_ns.load(std::memory_order_relaxed);
    out_stats->scanout_cache_hits = s.scanout_cache_hits.load(std::memory_order_relaxed);
    out_stats->scanout_cache_misses = s.scanout_cache_misses.load(std::memory_order_relaxed);
    out_stats->metal_heap_scanout_exports = s.profile.metal_heap_scanout_exports.load(std::memory_order_relaxed);
    out_stats->nv12_gpu_blit_count = s.profile.nv12_gpu_blit_count.load(std::memory_order_relaxed);
    out_stats->nv12_gpu_blit_total_ns = s.profile.nv12_gpu_blit_total_ns.load(std::memory_order_relaxed);
    out_stats->nv12_gpu_blit_max_ns = s.profile.nv12_gpu_blit_max_ns.load(std::memory_order_relaxed);
}

void macmony_virgl_reset_profile_stats(void) {
    auto &s = state();
    s.profile.reset();
    s.scanout_cache_hits.store(0, std::memory_order_relaxed);
    s.scanout_cache_misses.store(0, std::memory_order_relaxed);
}

const char *macmony_virgl_last_error(void) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    return s.last_error.c_str();
}

int macmony_virgl_get_poll_fd(void) {
    // With VIRGL_RENDERER_ASYNC_FENCE_CB enabled, per-context sync threads
    // retire fences directly via write_context_fence.
    return -1;
}

void macmony_virgl_poll(void) {
    // Safe no-op: do not invoke virgl_renderer_context_poll when
    // VIRGL_RENDERER_ASYNC_FENCE_CB is enabled.
}

uint32_t macmony_virgl_get_num_capsets(void) {
    return 1u;
}

int macmony_virgl_get_capset_info(uint32_t index,
                                  uint32_t *out_capset_id,
                                  uint32_t *out_max_version,
                                  uint32_t *out_max_size) {
    auto &s = state();
    std::unique_lock<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return -EINVAL;
    if (index != 0) return -EINVAL;

    uint32_t max_ver = 0;
    uint32_t max_size = 0;
    s.syms.get_cap_set(MACMONY_VIRGL_CAPSET_VENUS, &max_ver, &max_size);
    if (out_capset_id) *out_capset_id = MACMONY_VIRGL_CAPSET_VENUS;
    if (out_max_version) *out_max_version = max_ver;
    if (out_max_size) *out_max_size = max_size;
    return 0;
}

int macmony_virgl_fill_caps(uint32_t capset_id,
                            uint32_t version,
                            void *caps_buf,
                            uint32_t caps_size) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized || !caps_buf) return -EINVAL;
    if (capset_id != MACMONY_VIRGL_CAPSET_VENUS) return -EINVAL;

    uint32_t max_ver = 0, max_size = 0;
    s.syms.get_cap_set(capset_id, &max_ver, &max_size);
    if (max_size == 0 || caps_size < max_size) return -EINVAL;

    memset(caps_buf, 0, caps_size);
    s.syms.fill_caps(capset_id, version, caps_buf);
    return 0;
}

int macmony_virgl_context_create_with_flags(uint32_t ctx_id,
                                            uint32_t ctx_init,
                                            const char *name,
                                            uint32_t name_len) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized || ctx_id == 0) return -EINVAL;

    const char *safe_name = name ? name : "";
    const uint32_t safe_len = name ? name_len : 0;

    int rc = 0;
    const uint32_t capset = ctx_init & 0xFFu;
    if (ctx_init == 0) {
        rc = s.syms.context_create(ctx_id, safe_len, safe_name);
    } else {
        rc = s.syms.context_create_with_flags(ctx_id, ctx_init, safe_len, safe_name);
    }
    if (rc != 0) return rc < 0 ? rc : -rc;

    if (capset == MACMONY_VIRGL_CAPSET_VENUS) {
        s.venus_contexts.insert(ctx_id);
    }
    return 0;
}

void macmony_virgl_context_destroy(uint32_t ctx_id) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return;

    s.venus_contexts.erase(ctx_id);
    s.syms.context_destroy(ctx_id);
}

void macmony_virgl_ctx_attach_resource(uint32_t ctx_id, uint32_t res_id) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return;
    s.syms.ctx_attach_resource((int)ctx_id, (int)res_id);
}

void macmony_virgl_ctx_detach_resource(uint32_t ctx_id, uint32_t res_id) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return;
    s.syms.ctx_detach_resource((int)ctx_id, (int)res_id);
}

int macmony_virgl_resource_create_2d(uint32_t res_id,
                                     uint32_t format,
                                     uint32_t width,
                                     uint32_t height) {
    macmony_virgl_resource_create_args_t args{};
    args.handle = res_id;
    args.target = 2; // PIPE_TEXTURE_2D
    args.format = format;
    args.width = width;
    args.height = height;
    args.depth = 1;
    args.array_size = 1;
    return macmony_virgl_resource_create_3d(&args);
}

int macmony_virgl_resource_create_3d(const macmony_virgl_resource_create_args_t *args) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized || !args || args->handle == 0) return -EINVAL;

    VirglResourceCreateArgs vargs{};
    vargs.handle = args->handle;
    vargs.target = args->target;
    vargs.format = args->format;
    vargs.bind = args->bind;
    vargs.width = args->width;
    vargs.height = args->height;
    vargs.depth = args->depth ? args->depth : 1;
    vargs.array_size = args->array_size ? args->array_size : 1;
    vargs.last_level = args->last_level;
    vargs.nr_samples = args->nr_samples;
    vargs.flags = args->flags;

    int rc = s.syms.resource_create(&vargs, nullptr, 0);
    if (rc != 0) return rc < 0 ? rc : -rc;

    ResourceRecord rec;
    rec.res_id = args->handle;
    rec.is_blob = false;
    rec.width = args->width;
    rec.height = args->height;
    rec.format = args->format;
    rec.stride = args->width * 4u;
    if (args->width > 0 && args->height > 0 && (uint64_t)args->width * args->height <= (16384ull * 16384ull)) {
        rec.pixels_2d.assign((size_t)rec.stride * args->height, 0);
    }
    bool need_unmap = false;
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        rec.generation = s.next_resource_gen++;
        auto existing = s.resources.find(args->handle);
        if (existing != s.resources.end()) {
            release_cached_texture(existing->second);
            if (existing->second.mapped_ptr) {
                need_unmap = true;
                existing->second.mapped_ptr = nullptr;
                existing->second.mapped_size = 0;
            }
            existing->second = std::move(rec);
        } else {
            s.resources.emplace(args->handle, std::move(rec));
        }
    }
    if (need_unmap) {
        s.syms.resource_unmap(args->handle);
    }
    return 0;
}

int macmony_virgl_resource_create_blob(const macmony_virgl_blob_args_t *args) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized || !args || args->res_id == 0 || args->size == 0) return -EINVAL;

    ResourceRecord rec;
    rec.res_id = args->res_id;
    rec.is_blob = true;
    rec.blob_mem = args->blob_mem;
    rec.requested_size = args->size;

    const uint64_t page = host_page_size();
    const bool is_host_only = (args->blob_mem == MACMONY_VIRGL_BLOB_MEM_HOST3D);
    // For host-only blobs mapped into the host-visible PCI BAR, align map_size
    // to 16 KiB host pages so VZVirtioSharedMemoryRegion.mapMemory receives a
    // page-aligned size matching the underlying shm backing.
    const uint64_t virgl_size = is_host_only ? align_up(args->size, page) : args->size;
    rec.aligned_size = align_up(args->size, page);

    if (args->num_iovs > 0) {
        if (!args->iovecs) return -EINVAL;
        rec.owned_iovs.assign(args->iovecs, args->iovecs + args->num_iovs);
    }

    VirglBlobArgs bargs{};
    bargs.res_handle = args->res_id;
    bargs.ctx_id = args->ctx_id;
    bargs.blob_mem = args->blob_mem;
    bargs.blob_flags = args->blob_flags;
    bargs.blob_id = args->blob_id;
    bargs.size = virgl_size;
    bargs.num_iovs = (uint32_t)rec.owned_iovs.size();

    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        rec.generation = s.next_resource_gen++;
        auto [it, inserted] = s.resources.emplace(args->res_id, std::move(rec));
        if (!inserted) return -EEXIST;
        // Rebind iovecs pointer to the stable vector stored in the map entry.
        // Only virgl_mutex holders insert/erase entries in s.resources, so the
        // element's address remains stable across s.syms.resource_create_blob.
        bargs.iovecs = it->second.owned_iovs.empty() ? nullptr : it->second.owned_iovs.data();
    }

    int rc = s.syms.resource_create_blob(&bargs);
    if (rc != 0) {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        s.resources.erase(args->res_id);
        return rc < 0 ? rc : -rc;
    }
    return 0;
}

void macmony_virgl_resource_unref(uint32_t res_id) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return;

    bool was_mapped = false;
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        auto it = s.resources.find(res_id);
        if (it != s.resources.end()) {
            release_cached_texture(it->second);
            was_mapped = (it->second.mapped_ptr != nullptr);
            s.resources.erase(it);
        }
    }
    if (was_mapped) {
        s.syms.resource_unmap(res_id);
    }
    s.syms.resource_unref(res_id);
}

int macmony_virgl_resource_attach_iov(uint32_t res_id,
                                      const struct iovec *iovs,
                                      uint32_t num_iovs) {
    auto &s = state();
    std::unique_lock<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return -EINVAL;
    if (num_iovs > 0 && !iovs) return -EINVAL;

    std::vector<struct iovec> prev;
    struct iovec *iov_ptr = nullptr;
    int iov_cnt = 0;
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        auto &rec = s.resources[res_id];
        if (rec.res_id == 0) {
            rec.res_id = res_id;
            rec.generation = s.next_resource_gen++;
        }
        prev = std::move(rec.owned_iovs);
        rec.owned_iovs.clear();
        if (num_iovs > 0) rec.owned_iovs.assign(iovs, iovs + num_iovs);
        iov_ptr = rec.owned_iovs.empty() ? nullptr : rec.owned_iovs.data();
        iov_cnt = (int)rec.owned_iovs.size();
    }

    int rc = s.syms.resource_attach_iov((int)res_id, iov_ptr, iov_cnt);
    if (rc != 0) {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        auto it = s.resources.find(res_id);
        if (it != s.resources.end()) {
            it->second.owned_iovs = std::move(prev);
        }
        return rc < 0 ? rc : -rc;
    }
    return 0;
}

void macmony_virgl_resource_detach_iov(uint32_t res_id) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return;

    s.syms.resource_detach_iov((int)res_id, nullptr, nullptr);
    std::lock_guard<std::mutex> rlock(s.resources_mutex);
    auto it = s.resources.find(res_id);
    if (it != s.resources.end()) {
        it->second.owned_iovs.clear();
    }
}

int macmony_virgl_resource_map(uint32_t res_id,
                               void **out_ptr,
                               uint64_t *out_size,
                               uint32_t *out_map_info) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized || !out_ptr || !out_size) return -EINVAL;

    void *ptr = nullptr;
    uint64_t size = 0;
    int rc = s.syms.resource_map(res_id, &ptr, &size);
    if (rc != 0 || !ptr) return rc < 0 ? rc : -EINVAL;

    uint32_t map_info = MACMONY_VIRGL_MAP_CACHE_CACHED;
    uint32_t raw_info = 0;
    if (s.syms.resource_get_map_info(res_id, &raw_info) == 0 && raw_info != 0) {
        // Apple Silicon host-visible SHM mappings are cache-coherent normal RAM;
        // enforce CACHED so guest ARM64 maps MT_NORMAL (atomics & unaligned access).
        map_info = MACMONY_VIRGL_MAP_CACHE_CACHED;
    }

    const uint64_t page = host_page_size();
    const uint64_t aligned_sz = align_up(size, page);

    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        auto &rec = s.resources[res_id];
        if (rec.res_id == 0) {
            rec.res_id = res_id;
            rec.generation = s.next_resource_gen++;
        }
        rec.mapped_ptr = ptr;
        rec.mapped_size = aligned_sz;
    }

    *out_ptr = ptr;
    *out_size = aligned_sz;
    if (out_map_info) *out_map_info = map_info;
    return 0;
}

int macmony_virgl_resource_unmap(uint32_t res_id) {
    auto &s = state();
    std::unique_lock<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return -EINVAL;

    int rc = s.syms.resource_unmap(res_id);
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        auto it = s.resources.find(res_id);
        if (it != s.resources.end()) {
            it->second.mapped_ptr = nullptr;
            it->second.mapped_size = 0;
        }
    }
    return rc < 0 ? rc : -rc;
}

int macmony_virgl_submit_cmd(const void *cmd_buf, uint32_t ctx_id, uint32_t ndw) {
    auto &s = state();
    std::unique_lock<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return -EINVAL;
    if (ndw > 0 && !cmd_buf) return -EINVAL;

    const bool profile = s.profiling_enabled.load(std::memory_order_relaxed);
    const uint64_t t0 = profile ? monotonic_uptime_ns() : 0u;
    int rc = s.syms.submit_cmd(const_cast<void *>(cmd_buf), (int)ctx_id, (int)ndw);
    if (profile) {
        const uint64_t dt = monotonic_uptime_ns() - t0;
        s.profile.submit_cmd_count.fetch_add(1u, std::memory_order_relaxed);
        s.profile.submit_cmd_dwords.fetch_add((uint64_t)ndw, std::memory_order_relaxed);
        s.profile.submit_cmd_total_ns.fetch_add(dt, std::memory_order_relaxed);
        atomic_update_max(s.profile.submit_cmd_max_ns, dt);
    }
    return rc < 0 ? rc : -rc;
}

int macmony_virgl_create_fence(uint64_t fence_id,
                               uint32_t ctx_id,
                               uint32_t ring_idx,
                               bool has_ring_idx) {
    auto &s = state();
    macmony_virgl_callbacks_t cbs_copy{};
    bool immediate_ctx0 = false;
    bool immediate_ctx = false;

    {
        std::lock_guard<std::mutex> lock(s.virgl_mutex);
        if (!s.initialized) return -EINVAL;
        if (s.profiling_enabled.load(std::memory_order_relaxed)) {
            s.profile.create_fence_count.fetch_add(1u, std::memory_order_relaxed);
        }
        cbs_copy = s.user_cbs;

        if (ctx_id != 0 && s.venus_contexts.count(ctx_id) > 0) {
            const uint32_t effective_ring = has_ring_idx ? ring_idx : 0u;
            int rc = s.syms.context_create_fence(ctx_id, 0, effective_ring, fence_id);
            return rc < 0 ? rc : -rc;
        }
        if (ctx_id == 0) {
            immediate_ctx0 = true;
        } else {
            immediate_ctx = true;
        }
    }

    // Without vrend, ctx 0 and non-Venus noop contexts execute synchronously.
    // Retire outside the lock so callbacks can re-enter safely.
    if (immediate_ctx0) {
        if (cbs_copy.write_fence) {
            cbs_copy.write_fence(cbs_copy.opaque, fence_id);
        }
    } else if (immediate_ctx) {
        if (cbs_copy.write_context_fence) {
            cbs_copy.write_context_fence(cbs_copy.opaque, ctx_id, has_ring_idx ? ring_idx : 0u, fence_id);
        } else if (cbs_copy.write_fence) {
            cbs_copy.write_fence(cbs_copy.opaque, fence_id);
        }
    }
    return 0;
}

int macmony_virgl_transfer_to_host_2d(uint32_t res_id,
                                      uint32_t x,
                                      uint32_t y,
                                      uint32_t width,
                                      uint32_t height,
                                      uint64_t offset) {
    auto &s = state();
    std::unique_lock<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return -EINVAL;

    std::lock_guard<std::mutex> rlock(s.resources_mutex);
    auto it = s.resources.find(res_id);
    if (it == s.resources.end()) return -ENOENT;
    auto &rec = it->second;

    if (rec.is_blob || rec.pixels_2d.empty() || rec.owned_iovs.empty()) {
        return 0;
    }
    if (x >= rec.width || y >= rec.height || width == 0 || height == 0) {
        return 0;
    }

    const uint32_t copy_w = std::min(width, rec.width - x);
    const uint32_t copy_h = std::min(height, rec.height - y);
    const size_t row_bytes = (size_t)copy_w * 4u;
    const size_t dst_stride = rec.stride ? rec.stride : (rec.width * 4u);

    for (uint32_t row = 0; row < copy_h; ++row) {
        const uint64_t src_row_off = offset + (uint64_t)row * dst_stride;
        const size_t dst_row_off = (size_t)(y + row) * dst_stride + (size_t)x * 4u;
        if (dst_row_off + row_bytes <= rec.pixels_2d.size()) {
            copy_from_iovecs(rec.owned_iovs, src_row_off, rec.pixels_2d.data() + dst_row_off, row_bytes);
        }
    }
    return 0;
}

int macmony_virgl_transfer_read_iov(uint32_t res_id,
                                    uint32_t ctx_id,
                                    uint32_t level,
                                    uint32_t stride,
                                    uint32_t layer_stride,
                                    const macmony_virgl_box_t *box,
                                    uint64_t offset,
                                    const struct iovec *iovs,
                                    uint32_t num_iovs) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized || !box) return -EINVAL;

    VirglBox vbox{box->x, box->y, box->z, box->w, box->h, box->d};
    int rc = s.syms.transfer_read_iov(res_id, ctx_id, level, stride, layer_stride, &vbox, offset,
                                      const_cast<struct iovec *>(iovs), (int)num_iovs);
    return rc < 0 ? rc : -rc;
}

int macmony_virgl_transfer_write_iov(uint32_t res_id,
                                     uint32_t ctx_id,
                                     uint32_t level,
                                     uint32_t stride,
                                     uint32_t layer_stride,
                                     const macmony_virgl_box_t *box,
                                     uint64_t offset,
                                     const struct iovec *iovs,
                                     uint32_t num_iovs) {
    auto &s = state();
    std::lock_guard<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized || !box) return -EINVAL;

    VirglBox vbox{box->x, box->y, box->z, box->w, box->h, box->d};
    int rc = s.syms.transfer_write_iov(res_id, ctx_id, (int)level, stride, layer_stride, &vbox, offset,
                                       const_cast<struct iovec *>(iovs), num_iovs);
    return rc < 0 ? rc : -rc;
}

int macmony_virgl_set_scanout_info(uint32_t res_id,
                                   uint32_t width,
                                   uint32_t height,
                                   uint32_t format,
                                   uint32_t stride,
                                   uint32_t offset) {
    auto &s = state();
    if (!s.initialized_atomic.load(std::memory_order_acquire)) return -EINVAL;

    std::lock_guard<std::mutex> rlock(s.resources_mutex);
    if (!s.initialized_atomic.load(std::memory_order_acquire)) return -EINVAL;

    auto it = s.resources.find(res_id);
    if (it == s.resources.end()) return -ENOENT;
    auto &rec = it->second;
    const uint32_t new_fmt = format ? format : rec.format;
    const uint32_t bpp = bytes_per_pixel(classify_format(new_fmt));
    const uint32_t new_stride = stride ? stride : (width * bpp);
    if (rec.width != width || rec.height != height || rec.format != new_fmt ||
        rec.stride != new_stride || rec.offset != offset) {
        release_cached_texture(rec);
    }
    rec.width = width;
    rec.height = height;
    rec.format = new_fmt;
    rec.stride = new_stride;
    rec.offset = offset;
    return 0;
}

int macmony_virgl_export_scanout_rgba(uint32_t res_id,
                                      uint8_t *out_rgba,
                                      size_t out_capacity,
                                      uint32_t *out_width,
                                      uint32_t *out_height,
                                      uint32_t *out_stride) {
    auto &s = state();
    std::unique_lock<std::mutex> lock(s.virgl_mutex);
    if (!s.initialized) return -EINVAL;

    bool is_blob = false;
    uint32_t rec_w = 0, rec_h = 0, rec_fmt = 0, rec_stride = 0, rec_offset = 0;
    void *mapped_ptr = nullptr;
    uint64_t mapped_size = 0;
    std::vector<uint8_t> pixels_2d_copy;
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        auto it = s.resources.find(res_id);
        if (it == s.resources.end()) return -ENOENT;
        const auto &rec = it->second;
        is_blob = rec.is_blob;
        rec_w = rec.width;
        rec_h = rec.height;
        rec_fmt = rec.format;
        rec_stride = rec.stride;
        rec_offset = rec.offset;
        mapped_ptr = rec.mapped_ptr;
        mapped_size = rec.mapped_size;
        if (!is_blob && out_rgba) {
            pixels_2d_copy = rec.pixels_2d;
        }
    }

    if (rec_w == 0 || rec_h == 0 || rec_w > 16384u || rec_h > 16384u) return -EINVAL;
    const uint32_t dst_stride = rec_w * 4u;
    const size_t required = (size_t)dst_stride * rec_h;

    if (out_width) *out_width = rec_w;
    if (out_height) *out_height = rec_h;
    if (out_stride) *out_stride = dst_stride;
    if (!out_rgba) return 0;
    if (out_capacity < required) return -ENOSPC;

    const PixelLayout layout = classify_format(rec_fmt);
    const uint32_t src_bpp = bytes_per_pixel(layout);
    const uint32_t src_stride = rec_stride ? rec_stride : (rec_w * src_bpp);
    if (src_stride < rec_w * src_bpp) return -EINVAL;

    if (!is_blob) {
        if (pixels_2d_copy.empty()) return -ENODATA;
        lock.unlock();
        for (uint32_t y = 0; y < rec_h; ++y) {
            const size_t src_off = (size_t)rec_offset + (size_t)y * src_stride;
            if (src_off + (size_t)rec_w * src_bpp > pixels_2d_copy.size()) return -ERANGE;
            convert_row_to_rgba(pixels_2d_copy.data() + src_off,
                                out_rgba + (size_t)y * dst_stride,
                                rec_w, layout);
        }
        return 0;
    }

    // Blob scanout: prefer existing mapping, else transiently map exported SHM fd,
    // else GPU blit readback from an exported MTLHeap-backed OPTIMAL resource.
    const uint8_t *base = nullptr;
    size_t base_size = 0;
    void *temp_map = MAP_FAILED;
    size_t temp_size = 0;

    if (mapped_ptr) {
        base = static_cast<const uint8_t *>(mapped_ptr);
        base_size = (size_t)mapped_size;
    } else {
        uint32_t fd_type = 0;
        int fd = -1;
        if (s.syms.resource_export_blob(res_id, &fd_type, &fd) == 0 && fd >= 0) {
            if (fd_type == kVirglBlobFdTypeShm) {
                struct stat st{};
                if (fstat(fd, &st) == 0 && st.st_size > 0) {
                    temp_size = (size_t)st.st_size;
                    temp_map = mmap(nullptr, temp_size, PROT_READ, MAP_SHARED, fd, 0);
                    if (temp_map != MAP_FAILED) {
                        base = static_cast<const uint8_t *>(temp_map);
                        base_size = temp_size;
                    }
                }
            }
            close(fd);
        } else if (s.syms.resource_export_metal_heap) {
            void *raw_heap = nullptr;
            uint64_t heap_size = 0;
            if (s.syms.resource_export_metal_heap(res_id, &raw_heap, &heap_size) == 0 && raw_heap) {
                @autoreleasepool {
#if __has_feature(objc_arc)
                    id<MTLHeap> mtl_heap = (__bridge_transfer id<MTLHeap>)raw_heap;
#else
                    id<MTLHeap> mtl_heap = [(id<MTLHeap>)raw_heap autorelease];
#endif
                    const uint32_t w = rec_w;
                    const uint32_t h = rec_h;
                    const uint32_t off = rec_offset;
                    const MTLPixelFormat mtl_fmt = metal_format_for_layout(layout);
                    id<MTLTexture> aliased = create_heap_aliased_texture(
                        mtl_heap, mtl_fmt, w, h, off,
                        MTLTextureUsageShaderRead, false);
                    if (aliased) {
                        id<MTLDevice> dev = mtl_heap.device;
                        const size_t tight_row = (size_t)w * src_bpp;
                        const size_t tight_bytes = tight_row * h;
                        // Release virgl_mutex before synchronous GPU readback and CPU row
                        // conversion so headless frame capture never stalls Venus submit_cmd.
                        lock.unlock();
                        id<MTLBuffer> read_buf = [dev newBufferWithLength:tight_bytes
                                                                  options:MTLResourceStorageModeShared];
                        if (read_buf) {
#if !__has_feature(objc_arc)
                            [read_buf autorelease];
#endif
                            bool readback_ok = false;
                            id<MTLCommandBuffer> committed_cb = nil;
                            {
                                std::lock_guard<std::mutex> blit_lock(s.blit_mutex);
                                id<MTLCommandQueue> q = ensure_blit_queue_locked(s, dev);
                                if (q) {
                                    id<MTLCommandBuffer> cb = [q commandBuffer];
                                    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                                    [blit copyFromTexture:aliased
                                              sourceSlice:0
                                              sourceLevel:0
                                             sourceOrigin:MTLOriginMake(0, 0, 0)
                                               sourceSize:MTLSizeMake(w, h, 1)
                                                 toBuffer:read_buf
                                        destinationOffset:0
                                   destinationBytesPerRow:tight_row
                                 destinationBytesPerImage:tight_bytes];
                                    [blit endEncoding];
                                    [cb commit];
#if !__has_feature(objc_arc)
                                    committed_cb = [cb retain];
#else
                                    committed_cb = cb;
#endif
                                }
                            }
                            if (committed_cb) {
                                [committed_cb waitUntilCompleted];
                                readback_ok = (committed_cb.status == MTLCommandBufferStatusCompleted);
#if !__has_feature(objc_arc)
                                [committed_cb release];
#endif
                            }
                            if (!readback_ok) return -EIO;
                            const uint8_t *px = static_cast<const uint8_t *>(read_buf.contents);
                            for (uint32_t y = 0; y < h; ++y) {
                                convert_row_to_rgba(px + (size_t)y * tight_row,
                                                    out_rgba + (size_t)y * dst_stride,
                                                    w, layout);
                            }
                            return 0;
                        }
                    }
                }
            }
        }
    }

    if (!base) return -ENODATA;

    int ret = 0;
    for (uint32_t y = 0; y < rec_h; ++y) {
        const size_t src_off = (size_t)rec_offset + (size_t)y * src_stride;
        if (src_off + (size_t)rec_w * src_bpp > base_size) {
            ret = -ERANGE;
            break;
        }
        convert_row_to_rgba(base + src_off,
                            out_rgba + (size_t)y * dst_stride,
                            rec_w, layout);
    }

    if (temp_map != MAP_FAILED) {
        munmap(temp_map, temp_size);
    }
    return ret;
}

void *macmony_virgl_export_scanout_mtl_texture(uint32_t res_id, void *mtl_device_ptr) {
    @autoreleasepool {
        auto &s = state();
        if (!s.initialized_atomic.load(std::memory_order_acquire)) return nullptr;

        // Measure end-to-end latency including any lock wait so contention is never hidden.
        const bool profile = s.profiling_enabled.load(std::memory_order_relaxed);
        const uint64_t t0 = profile ? monotonic_uptime_ns() : 0u;
        struct ExportTimerGuard {
            ProfileCounters &profile_ref;
            bool enabled;
            uint64_t start_ns;
            ~ExportTimerGuard() {
                if (enabled) {
                    const uint64_t dt = monotonic_uptime_ns() - start_ns;
                    profile_ref.export_tex_count.fetch_add(1u, std::memory_order_relaxed);
                    profile_ref.export_tex_total_ns.fetch_add(dt, std::memory_order_relaxed);
                    atomic_update_max(profile_ref.export_tex_max_ns, dt);
                }
            }
        } timer_guard{s.profile, profile, t0};

#if __has_feature(objc_arc)
        id<MTLDevice> device = mtl_device_ptr
                                   ? (__bridge id<MTLDevice>)mtl_device_ptr
                                   : MTLCreateSystemDefaultDevice();
        void *dev_key = (__bridge void *)device;
#else
        id<MTLDevice> device = mtl_device_ptr
                                   ? (id<MTLDevice>)mtl_device_ptr
                                   : [MTLCreateSystemDefaultDevice() autorelease];
        void *dev_key = (void *)device;
#endif
        if (!device) return nullptr;

        // Lock-free-of-virgl fast path: return cached zero-copy MTLTexture using
        // only the leaf resources_mutex, never blocking on Venus submit_cmd/RPCs.
        {
            std::lock_guard<std::mutex> rlock(s.resources_mutex);
            if (!s.initialized_atomic.load(std::memory_order_acquire)) return nullptr;
            auto it = s.resources.find(res_id);
            if (it == s.resources.end()) return nullptr;
            const auto &rec = it->second;
            if (rec.width == 0 || rec.height == 0 || rec.width > 16384u || rec.height > 16384u) return nullptr;

            const PixelLayout layout = classify_format(rec.format);
            const uint32_t src_bpp = bytes_per_pixel(layout);
            const uint32_t src_stride = rec.stride ? rec.stride : (rec.width * src_bpp);
            if (src_stride < rec.width * src_bpp) return nullptr;

            if (rec.is_blob && rec.cached_mtl_texture &&
                rec.cached_mtl_device == dev_key &&
                rec.cached_w == rec.width &&
                rec.cached_h == rec.height &&
                rec.cached_fmt == rec.format &&
                rec.cached_stride == src_stride &&
                rec.cached_offset == rec.offset) {
                s.scanout_cache_hits.fetch_add(1, std::memory_order_relaxed);
                return (void *)CFRetain(rec.cached_mtl_texture);
            }
        }

        // Cache-miss / non-blob path: serialize virgl export calls with virgl_mutex
        // (strict lock order: virgl_mutex -> resources_mutex).
        std::lock_guard<std::mutex> vlock(s.virgl_mutex);
        if (!s.initialized) return nullptr;

        bool is_blob = false;
        uint64_t rec_gen = 0;
        uint32_t rec_w = 0, rec_h = 0, rec_fmt = 0, rec_stride = 0, rec_offset = 0;
        void *mapped_ptr = nullptr;
        uint64_t mapped_size = 0;
        std::vector<uint8_t> pixels_2d_copy;
        {
            std::lock_guard<std::mutex> rlock(s.resources_mutex);
            auto it = s.resources.find(res_id);
            if (it == s.resources.end()) return nullptr;
            const auto &rec = it->second;
            if (rec.width == 0 || rec.height == 0 || rec.width > 16384u || rec.height > 16384u) return nullptr;

            const PixelLayout fast_layout = classify_format(rec.format);
            const uint32_t fast_bpp = bytes_per_pixel(fast_layout);
            const uint32_t fast_stride = rec.stride ? rec.stride : (rec.width * fast_bpp);
            if (fast_stride < rec.width * fast_bpp) return nullptr;

            // Re-check cache hit in case another thread populated it while waiting.
            if (rec.is_blob && rec.cached_mtl_texture &&
                rec.cached_mtl_device == dev_key &&
                rec.cached_w == rec.width &&
                rec.cached_h == rec.height &&
                rec.cached_fmt == rec.format &&
                rec.cached_stride == fast_stride &&
                rec.cached_offset == rec.offset) {
                s.scanout_cache_hits.fetch_add(1, std::memory_order_relaxed);
                return (void *)CFRetain(rec.cached_mtl_texture);
            }

            is_blob = rec.is_blob;
            rec_gen = rec.generation;
            rec_w = rec.width;
            rec_h = rec.height;
            rec_fmt = rec.format;
            rec_stride = fast_stride;
            rec_offset = rec.offset;
            mapped_ptr = rec.mapped_ptr;
            mapped_size = rec.mapped_size;
            if (!is_blob) {
                pixels_2d_copy = rec.pixels_2d;
            }
        }

        const PixelLayout layout = classify_format(rec_fmt);
        const uint32_t src_bpp = bytes_per_pixel(layout);
        const MTLPixelFormat mtl_fmt = metal_format_for_layout(layout);

        // Zero-copy path for Venus blobs:
        // 1. Prefer true GPU-side MTLHeap-aliased OPTIMAL texture when backed by an
        //    exported Vulkan MTLHeap (zero 20.7 MiB copy, zero SHM mmap).
        // 2. Fall back transparently to SHM-backed MTLBuffer(bytesNoCopy) linear texture.
        if (is_blob) {
            s.scanout_cache_misses.fetch_add(1, std::memory_order_relaxed);
            const bool direct_fmt = (layout == PixelLayout::BGRA || layout == PixelLayout::BGRX ||
                                     layout == PixelLayout::RGBA || layout == PixelLayout::RGBX ||
                                     layout == PixelLayout::RGBA1010102 || layout == PixelLayout::RGBA16F);
            const bool opaque_alpha = (layout == PixelLayout::BGRX || layout == PixelLayout::RGBX);

            if (direct_fmt && s.syms.resource_export_metal_heap) {
                void *raw_heap = nullptr;
                uint64_t heap_size = 0;
                if (s.syms.resource_export_metal_heap(res_id, &raw_heap, &heap_size) == 0 && raw_heap) {
#if __has_feature(objc_arc)
                    id<MTLHeap> mtl_heap = (__bridge_transfer id<MTLHeap>)raw_heap;
#else
                    id<MTLHeap> mtl_heap = [(id<MTLHeap>)raw_heap autorelease];
#endif
                    id<MTLTexture> heap_tex = create_heap_aliased_texture(
                        mtl_heap, mtl_fmt, rec_w, rec_h, rec_offset,
                        MTLTextureUsageShaderRead, opaque_alpha);
                    if (heap_tex) {
                        std::lock_guard<std::mutex> rlock(s.resources_mutex);
                        auto it = s.resources.find(res_id);
                        if (it != s.resources.end() && it->second.generation == rec_gen) {
                            auto &rec = it->second;
                            release_cached_texture(rec);
#if __has_feature(objc_arc)
                            rec.cached_mtl_texture = (void *)CFBridgingRetain(heap_tex);
#else
                            rec.cached_mtl_texture = (void *)CFRetain((CFTypeRef)heap_tex);
#endif
                            rec.cached_mtl_device = dev_key;
                            rec.cached_w = rec_w;
                            rec.cached_h = rec_h;
                            rec.cached_fmt = rec_fmt;
                            rec.cached_stride = rec_stride;
                            rec.cached_offset = rec_offset;
                            s.profile.metal_heap_scanout_exports.fetch_add(1u, std::memory_order_relaxed);
                            return (void *)CFRetain(rec.cached_mtl_texture);
                        }
#if __has_feature(objc_arc)
                        return (void *)CFBridgingRetain(heap_tex);
#else
                        return (void *)CFRetain((CFTypeRef)heap_tex);
#endif
                    }
                }
            }

            uint32_t fd_type = 0;
            int fd = -1;
            if (s.syms.resource_export_blob(res_id, &fd_type, &fd) == 0 && fd >= 0) {
                id<MTLTexture> zero_copy_tex = nil;
                if (fd_type == kVirglBlobFdTypeShm) {
                    struct stat st{};
                    const size_t linear_align = [device minimumLinearTextureAlignmentForPixelFormat:mtl_fmt];
                    const bool stride_aligned = (linear_align > 0) && ((rec_stride % linear_align) == 0);
                    const bool offset_aligned = (linear_align > 0) && ((rec_offset % linear_align) == 0);
                    const size_t needed = (size_t)rec_offset + (size_t)rec_stride * rec_h;

                    if (fstat(fd, &st) == 0 && (size_t)st.st_size >= needed &&
                        stride_aligned && offset_aligned && direct_fmt) {
                        const size_t map_len = (size_t)align_up((uint64_t)st.st_size, host_page_size());
                        void *map_ptr = mmap(nullptr, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
                        if (map_ptr != MAP_FAILED) {
                            id<MTLBuffer> buf = [device newBufferWithBytesNoCopy:map_ptr
                                                                          length:map_len
                                                                         options:MTLResourceStorageModeShared
                                                                     deallocator:^(void *p, NSUInteger len) {
                                                                         munmap(p, len);
                                                                     }];
                            if (buf) {
                                MTLTextureDescriptor *td =
                                    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:mtl_fmt
                                                                                       width:rec_w
                                                                                      height:rec_h
                                                                                   mipmapped:NO];
                                td.storageMode = MTLStorageModeShared;
                                td.usage = MTLTextureUsageShaderRead;
                                zero_copy_tex = [buf newTextureWithDescriptor:td
                                                                       offset:rec_offset
                                                                  bytesPerRow:rec_stride];
#if !__has_feature(objc_arc)
                                [buf release];
#endif
                                if (zero_copy_tex &&
                                    (layout == PixelLayout::BGRX || layout == PixelLayout::RGBX)) {
                                    MTLTextureSwizzleChannels swizzle = MTLTextureSwizzleChannelsMake(
                                        MTLTextureSwizzleRed,
                                        MTLTextureSwizzleGreen,
                                        MTLTextureSwizzleBlue,
                                        MTLTextureSwizzleOne);
                                    id<MTLTexture> opaque_view =
                                        [zero_copy_tex newTextureViewWithPixelFormat:mtl_fmt
                                                                         textureType:MTLTextureType2D
                                                                              levels:NSMakeRange(0, 1)
                                                                              slices:NSMakeRange(0, 1)
                                                                             swizzle:swizzle];
                                    if (opaque_view) {
#if !__has_feature(objc_arc)
                                        [zero_copy_tex release];
#endif
                                        zero_copy_tex = opaque_view;
                                    }
                                }
                            } else {
                                munmap(map_ptr, map_len);
                            }
                        }
                    }
                }
                close(fd);
                if (zero_copy_tex) {
                    std::lock_guard<std::mutex> rlock(s.resources_mutex);
                    auto it = s.resources.find(res_id);
                    if (it != s.resources.end() && it->second.generation == rec_gen) {
                        auto &rec = it->second;
                        release_cached_texture(rec);
#if __has_feature(objc_arc)
                        rec.cached_mtl_texture = (void *)CFBridgingRetain(zero_copy_tex);
#else
                        rec.cached_mtl_texture = (void *)zero_copy_tex; // transfer +1 ownership to cache
#endif
                        rec.cached_mtl_device = dev_key;
                        rec.cached_w = rec_w;
                        rec.cached_h = rec_h;
                        rec.cached_fmt = rec_fmt;
                        rec.cached_stride = rec_stride;
                        rec.cached_offset = rec_offset;
                        return (void *)CFRetain(rec.cached_mtl_texture);
                    }
#if __has_feature(objc_arc)
                    return (void *)CFBridgingRetain(zero_copy_tex);
#else
                    return (void *)zero_copy_tex; // already +1 retained
#endif
                }
            }
        }

        // Fallback upload path (2D resources, non-aligned stride, or ARGB/XRGB layouts).
        std::vector<uint8_t> rgba((size_t)rec_w * rec_h * 4u);
        uint32_t w = 0, h = 0, st = 0;
        if (!is_blob) {
            if (pixels_2d_copy.empty()) return nullptr;
            for (uint32_t y = 0; y < rec_h; ++y) {
                const size_t src_off = (size_t)rec_offset + (size_t)y * rec_stride;
                if (src_off + (size_t)rec_w * src_bpp > pixels_2d_copy.size()) return nullptr;
                convert_row_to_rgba(pixels_2d_copy.data() + src_off,
                                    rgba.data() + (size_t)y * rec_w * 4u,
                                    rec_w, layout);
            }
            w = rec_w;
            h = rec_h;
            st = rec_w * 4u;
        } else if (mapped_ptr) {
            const uint8_t *base = static_cast<const uint8_t *>(mapped_ptr);
            for (uint32_t y = 0; y < rec_h; ++y) {
                const size_t src_off = (size_t)rec_offset + (size_t)y * rec_stride;
                if (src_off + (size_t)rec_w * src_bpp > mapped_size) return nullptr;
                convert_row_to_rgba(base + src_off,
                                    rgba.data() + (size_t)y * rec_w * 4u,
                                    rec_w, layout);
            }
            w = rec_w;
            h = rec_h;
            st = rec_w * 4u;
        } else {
            return nullptr;
        }

        MTLTextureDescriptor *td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:w
                                                              height:h
                                                           mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex = [device newTextureWithDescriptor:td];
        if (!tex) return nullptr;
        [tex replaceRegion:MTLRegionMake2D(0, 0, w, h)
               mipmapLevel:0
                 withBytes:rgba.data()
               bytesPerRow:st];
#if __has_feature(objc_arc)
        return (void *)CFBridgingRetain(tex);
#else
        return (void *)tex; // already +1 retained by newTextureWithDescriptor:
#endif
    }
}

namespace {

int resolve_nv12_dst_planes(BridgeState &s,
                            uint32_t y_res_id,
                            uint32_t uv_res_id,
                            uint32_t width,
                            uint32_t height,
                            bool is_10bit,
                            void **out_dst_y_retained,
                            void **out_dst_uv_retained) {
    const uint32_t uv_w = (width + 1u) / 2u;
    const uint32_t uv_h = (height + 1u) / 2u;
    const MTLPixelFormat y_fmt = is_10bit ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm;
    const MTLPixelFormat uv_fmt = is_10bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;

    void *dst_y_retained = nullptr;
    void *dst_uv_retained = nullptr;

    auto lookup_cached_plane = [&](uint32_t res_id,
                                   uint32_t pw,
                                   uint32_t ph,
                                   MTLPixelFormat pfmt) -> void * {
        auto it = s.resources.find(res_id);
        if (it == s.resources.end() || !it->second.is_blob) return nullptr;
        const auto &rec = it->second;
        const uint32_t fmt_key = (uint32_t)pfmt;
        if (rec.cached_video_plane_texture &&
            rec.cached_video_w == pw &&
            rec.cached_video_h == ph &&
            rec.cached_video_fmt == fmt_key) {
            return (void *)CFRetain(rec.cached_video_plane_texture);
        }
        return nullptr;
    };

    // Fast path: resolve both cached MTLHeap plane views under leaf resources_mutex
    // without ever waiting on virgl_mutex (Venus submit_cmd / RPCs).
    {
        std::lock_guard<std::mutex> rlock(s.resources_mutex);
        if (!s.initialized_atomic.load(std::memory_order_acquire)) return -ENOTSUP;
        dst_y_retained = lookup_cached_plane(y_res_id, width, height, y_fmt);
        dst_uv_retained = lookup_cached_plane(uv_res_id, uv_w, uv_h, uv_fmt);
    }

    if (!dst_y_retained || !dst_uv_retained) {
        std::lock_guard<std::mutex> vlock(s.virgl_mutex);
        if (!s.initialized || !s.syms.resource_export_metal_heap) {
            if (dst_y_retained) CFRelease(dst_y_retained);
            if (dst_uv_retained) CFRelease(dst_uv_retained);
            return -ENOTSUP;
        }

        auto resolve_plane_under_vlock = [&](uint32_t res_id,
                                             uint32_t pw,
                                             uint32_t ph,
                                             MTLPixelFormat pfmt) -> void * {
            uint64_t expected_gen = 0;
            {
                std::lock_guard<std::mutex> rlock(s.resources_mutex);
                auto it = s.resources.find(res_id);
                if (it == s.resources.end() || !it->second.is_blob) return nullptr;
                const auto &rec = it->second;
                const uint32_t fmt_key = (uint32_t)pfmt;
                if (rec.cached_video_plane_texture &&
                    rec.cached_video_w == pw &&
                    rec.cached_video_h == ph &&
                    rec.cached_video_fmt == fmt_key) {
                    return (void *)CFRetain(rec.cached_video_plane_texture);
                }
                expected_gen = rec.generation;
            }

            void *raw_heap = nullptr;
            uint64_t heap_size = 0;
            if (s.syms.resource_export_metal_heap(res_id, &raw_heap, &heap_size) != 0 || !raw_heap) {
                return nullptr;
            }
#if __has_feature(objc_arc)
            id<MTLHeap> mtl_heap = (__bridge_transfer id<MTLHeap>)raw_heap;
#else
            id<MTLHeap> mtl_heap = [(id<MTLHeap>)raw_heap autorelease];
#endif
            id<MTLTexture> plane_tex = create_heap_aliased_texture(
                mtl_heap, pfmt, pw, ph, 0u, MTLTextureUsageShaderRead, false);
            if (!plane_tex) return nullptr;

            std::lock_guard<std::mutex> rlock(s.resources_mutex);
            auto it = s.resources.find(res_id);
            if (it != s.resources.end() && it->second.generation == expected_gen) {
                auto &rec = it->second;
                if (rec.cached_video_plane_texture) {
                    CFRelease(rec.cached_video_plane_texture);
                    rec.cached_video_plane_texture = nullptr;
                }
#if __has_feature(objc_arc)
                rec.cached_video_plane_texture = (void *)CFBridgingRetain(plane_tex);
#else
                rec.cached_video_plane_texture = (void *)CFRetain((CFTypeRef)plane_tex);
#endif
                rec.cached_video_w = pw;
                rec.cached_video_h = ph;
                rec.cached_video_fmt = (uint32_t)pfmt;
                return (void *)CFRetain(rec.cached_video_plane_texture);
            }
#if __has_feature(objc_arc)
            return (void *)CFBridgingRetain(plane_tex);
#else
            return (void *)CFRetain((CFTypeRef)plane_tex);
#endif
        };

        if (!dst_y_retained) {
            dst_y_retained = resolve_plane_under_vlock(y_res_id, width, height, y_fmt);
        }
        if (!dst_y_retained) {
            if (dst_uv_retained) CFRelease(dst_uv_retained);
            return -ENOENT;
        }
        if (!dst_uv_retained) {
            dst_uv_retained = resolve_plane_under_vlock(uv_res_id, uv_w, uv_h, uv_fmt);
        }
        if (!dst_uv_retained) {
            CFRelease(dst_y_retained);
            return -ENOENT;
        }
    }

    *out_dst_y_retained = dst_y_retained;
    *out_dst_uv_retained = dst_uv_retained;
    return 0;
}

int encode_nv12_blit_locked(BridgeState &s,
                            id<MTLTexture> src_y,
                            id<MTLTexture> src_uv,
                            id<MTLTexture> dst_y,
                            id<MTLTexture> dst_uv,
                            uint32_t width,
                            uint32_t height,
                            bool is_10bit,
                            bool swap_uv,
                            id<MTLCommandBuffer> *out_cb) {
    const uint32_t uv_w = (width + 1u) / 2u;
    const uint32_t uv_h = (height + 1u) / 2u;
    const MTLPixelFormat uv_fmt = is_10bit ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm;

    id<MTLCommandQueue> q = ensure_blit_queue_locked(s, dst_y.device);
    if (!q) return -ENOMEM;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    if (!cb) return -EIO;

    id<MTLTexture> uv_copy_src = src_uv;
    if (swap_uv) {
        id<MTLComputePipelineState> pso = ensure_uv_swap_pipeline_locked(s, dst_uv.device);
        id<MTLTexture> scratch = pso ? ensure_uv_swap_scratch_locked(s, dst_uv.device, uv_w, uv_h, uv_fmt) : nil;
        if (!pso || !scratch) return -EIO;
        id<MTLComputeCommandEncoder> comp = [cb computeCommandEncoder];
        if (!comp) return -EIO;
        [comp setComputePipelineState:pso];
        [comp setTexture:src_uv atIndex:0];
        [comp setTexture:scratch atIndex:1];
        MTLSize tg = MTLSizeMake(16, 16, 1);
        MTLSize grid = MTLSizeMake(uv_w, uv_h, 1);
        [comp dispatchThreads:grid threadsPerThreadgroup:tg];
        [comp endEncoding];
        uv_copy_src = scratch;
    }

    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!blit) return -EIO;
    [blit copyFromTexture:src_y
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(width, height, 1)
                toTexture:dst_y
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit copyFromTexture:uv_copy_src
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(uv_w, uv_h, 1)
                toTexture:dst_uv
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    *out_cb = cb;
    return 0;
}

} // namespace

int macmony_virgl_blit_mtl_textures_to_nv12_resources(uint32_t y_res_id,
                                                      uint32_t uv_res_id,
                                                      void *src_y_mtl_texture,
                                                      void *src_uv_mtl_texture,
                                                      uint32_t width,
                                                      uint32_t height,
                                                      bool is_10bit) {
    return macmony_virgl_blit_mtl_textures_to_nv12_resources_ex(
        y_res_id, uv_res_id, src_y_mtl_texture, src_uv_mtl_texture, width, height, is_10bit, false);
}

int macmony_virgl_blit_mtl_textures_to_nv12_resources_ex(uint32_t y_res_id,
                                                         uint32_t uv_res_id,
                                                         void *src_y_mtl_texture,
                                                         void *src_uv_mtl_texture,
                                                         uint32_t width,
                                                         uint32_t height,
                                                         bool is_10bit,
                                                         bool swap_uv) {
    if (y_res_id == 0 || uv_res_id == 0 || !src_y_mtl_texture || !src_uv_mtl_texture ||
        width == 0 || height == 0 || width > 16384u || height > 16384u) {
        return -EINVAL;
    }

    @autoreleasepool {
        auto &s = state();
        if (!s.initialized_atomic.load(std::memory_order_acquire)) return -ENOTSUP;

        void *dst_y_retained = nullptr;
        void *dst_uv_retained = nullptr;
        int rc = resolve_nv12_dst_planes(s, y_res_id, uv_res_id, width, height, is_10bit,
                                         &dst_y_retained, &dst_uv_retained);
        if (rc != 0) return rc;

#if __has_feature(objc_arc)
        id<MTLTexture> dst_y = (__bridge_transfer id<MTLTexture>)dst_y_retained;
        id<MTLTexture> dst_uv = (__bridge_transfer id<MTLTexture>)dst_uv_retained;
        id<MTLTexture> src_y = (__bridge id<MTLTexture>)src_y_mtl_texture;
        id<MTLTexture> src_uv = (__bridge id<MTLTexture>)src_uv_mtl_texture;
#else
        id<MTLTexture> dst_y = [(id<MTLTexture>)dst_y_retained autorelease];
        id<MTLTexture> dst_uv = [(id<MTLTexture>)dst_uv_retained autorelease];
        id<MTLTexture> src_y = (id<MTLTexture>)src_y_mtl_texture;
        id<MTLTexture> src_uv = (id<MTLTexture>)src_uv_mtl_texture;
#endif

        const uint32_t uv_w = (width + 1u) / 2u;
        const uint32_t uv_h = (height + 1u) / 2u;
        if (src_y.width < width || src_y.height < height ||
            src_uv.width < uv_w || src_uv.height < uv_h ||
            src_y.pixelFormat != dst_y.pixelFormat ||
            src_uv.pixelFormat != dst_uv.pixelFormat) {
            return -EINVAL;
        }

        const bool profile = s.profiling_enabled.load(std::memory_order_relaxed);
        const uint64_t t0 = profile ? monotonic_uptime_ns() : 0u;
        id<MTLCommandBuffer> committed_cb = nil;
        {
            std::lock_guard<std::mutex> blit_lock(s.blit_mutex);
            id<MTLCommandBuffer> cb = nil;
            int enc_rc = encode_nv12_blit_locked(
                s, src_y, src_uv, dst_y, dst_uv, width, height, is_10bit, swap_uv, &cb);
            if (enc_rc != 0) return enc_rc;
            [cb commit];
#if !__has_feature(objc_arc)
            committed_cb = [cb retain];
#else
            committed_cb = cb;
#endif
        }
        // Wait outside blit_mutex so concurrent encoders never stall behind GPU completion.
        [committed_cb waitUntilCompleted];
        const bool ok = (committed_cb.status == MTLCommandBufferStatusCompleted);
#if !__has_feature(objc_arc)
        [committed_cb release];
#endif
        if (!ok) return -EIO;

        if (profile) {
            const uint64_t dt = monotonic_uptime_ns() - t0;
            s.profile.nv12_gpu_blit_count.fetch_add(1u, std::memory_order_relaxed);
            s.profile.nv12_gpu_blit_total_ns.fetch_add(dt, std::memory_order_relaxed);
            atomic_update_max(s.profile.nv12_gpu_blit_max_ns, dt);
        }
        return 0;
    }
}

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
    void *user_data) {
    if (y_res_id == 0 || uv_res_id == 0 || !src_y_mtl_texture || !src_uv_mtl_texture ||
        !completion || width == 0 || height == 0 || width > 16384u || height > 16384u) {
        return -EINVAL;
    }

    @autoreleasepool {
        auto &s = state();
        if (!s.initialized_atomic.load(std::memory_order_acquire)) return -ENOTSUP;

        void *dst_y_retained = nullptr;
        void *dst_uv_retained = nullptr;
        int rc = resolve_nv12_dst_planes(s, y_res_id, uv_res_id, width, height, is_10bit,
                                         &dst_y_retained, &dst_uv_retained);
        if (rc != 0) return rc;

#if __has_feature(objc_arc)
        id<MTLTexture> dst_y = (__bridge id<MTLTexture>)dst_y_retained;
        id<MTLTexture> dst_uv = (__bridge id<MTLTexture>)dst_uv_retained;
        id<MTLTexture> src_y = (__bridge id<MTLTexture>)src_y_mtl_texture;
        id<MTLTexture> src_uv = (__bridge id<MTLTexture>)src_uv_mtl_texture;
#else
        id<MTLTexture> dst_y = (id<MTLTexture>)dst_y_retained;
        id<MTLTexture> dst_uv = (id<MTLTexture>)dst_uv_retained;
        id<MTLTexture> src_y = (id<MTLTexture>)src_y_mtl_texture;
        id<MTLTexture> src_uv = (id<MTLTexture>)src_uv_mtl_texture;
#endif

        const uint32_t uv_w = (width + 1u) / 2u;
        const uint32_t uv_h = (height + 1u) / 2u;
        if (src_y.width < width || src_y.height < height ||
            src_uv.width < uv_w || src_uv.height < uv_h ||
            src_y.pixelFormat != dst_y.pixelFormat ||
            src_uv.pixelFormat != dst_uv.pixelFormat) {
            CFRelease(dst_y_retained);
            CFRelease(dst_uv_retained);
            return -EINVAL;
        }

        // Explicitly retain source textures across asynchronous GPU completion so
        // lifetime is identical under both MRC (-fno-objc-arc) and ARC.
        void *src_y_retained = (void *)CFRetain(src_y_mtl_texture);
        void *src_uv_retained = (void *)CFRetain(src_uv_mtl_texture);

        const bool profile = s.profiling_enabled.load(std::memory_order_relaxed);
        const uint64_t t0 = profile ? monotonic_uptime_ns() : 0u;

        {
            std::lock_guard<std::mutex> blit_lock(s.blit_mutex);
            if (!s.initialized_atomic.load(std::memory_order_acquire)) {
                CFRelease(src_y_retained);
                CFRelease(src_uv_retained);
                CFRelease(dst_y_retained);
                CFRelease(dst_uv_retained);
                return -ENOTSUP;
            }

            id<MTLCommandBuffer> cb = nil;
            int enc_rc = encode_nv12_blit_locked(
                s, src_y, src_uv, dst_y, dst_uv, width, height, is_10bit, swap_uv, &cb);
            if (enc_rc != 0) {
                CFRelease(src_y_retained);
                CFRelease(src_uv_retained);
                CFRelease(dst_y_retained);
                CFRelease(dst_uv_retained);
                return enc_rc;
            }

            {
                std::lock_guard<std::mutex> ilock(s.inflight_blit_mutex);
                s.inflight_async_blits++;
            }

            BridgeState *state_ptr = &s;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
                const bool ok = (completed.status == MTLCommandBufferStatusCompleted);
                if (profile) {
                    const uint64_t dt = monotonic_uptime_ns() - t0;
                    state_ptr->profile.nv12_gpu_blit_count.fetch_add(1u, std::memory_order_relaxed);
                    state_ptr->profile.nv12_gpu_blit_total_ns.fetch_add(dt, std::memory_order_relaxed);
                    atomic_update_max(state_ptr->profile.nv12_gpu_blit_max_ns, dt);
                }
                CFRelease(src_y_retained);
                CFRelease(src_uv_retained);
                CFRelease(dst_y_retained);
                CFRelease(dst_uv_retained);
                completion(user_data, ok ? 0 : -EIO);
                {
                    std::lock_guard<std::mutex> ilock(state_ptr->inflight_blit_mutex);
                    if (state_ptr->inflight_async_blits > 0) {
                        state_ptr->inflight_async_blits--;
                    }
                }
                state_ptr->inflight_blit_cv.notify_all();
            }];
            [cb commit];
        }
        return 0;
    }
}
