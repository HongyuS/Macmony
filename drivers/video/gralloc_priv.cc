// Minimal replacement for vendor passthrough/libgralloc_priv.z.so so
// libHeifDecoderCore.z.so (codec_image_service / codec_host) loads cleanly
// without unresolved vendor allocator symbols and shares the 8 KiB BufferHandle
// metadata page layout with drivers/display/gralloc.cc.
#include "link.h"
#include "ohos.h"
#include <sched.h>
#include <sys/mman.h>

namespace {

enum : int32_t {
    kOk = 0,
    kFail = -1,
    kBadParam = -3,
    kUnsupported = -5,
    kNoSpace = -6,
};

struct Meta {
    u32 lock;
    struct {
        u32 key;
        u32 len;
        u8 data[504];
    } e[15];
};

static constexpr u64 kMetaSize = 8192;

struct MetaMap {
    Meta* m = nullptr;

    explicit MetaMap(const BufferHandle* h) {
        if (!h || h->fd < 0 || h->size <= 0) return;
        const off_t off = static_cast<off_t>((static_cast<u64>(h->size) + 4095ull) & ~4095ull);
        void* p = mmap(nullptr, kMetaSize, PROT_READ | PROT_WRITE, MAP_SHARED, h->fd, off);
        if (p != MAP_FAILED) {
            m = static_cast<Meta*>(p);
            for (int i = 0; __atomic_exchange_n(&m->lock, 1, __ATOMIC_ACQUIRE) && i < 100000; i++) {
                sched_yield();
            }
        }
    }

    ~MetaMap() {
        if (m) {
            __atomic_store_n(&m->lock, 0, __ATOMIC_RELEASE);
            munmap(m, kMetaSize);
        }
    }
};

} // namespace

extern "C" {

EXPORT int32_t _ZN7gralloc14GrallocPrivItf11SetMetadataEPK12BufferHandlejRKNSt3__h6vectorIhNS4_9allocatorIhEEEE(
    const BufferHandle* h, u32 key, const Vec<u8>& v) {
    MetaMap map(h);
    if (!map.m) return kFail;
    if (v.size() > sizeof(map.m->e[0].data)) return kBadParam;
    int slot = -1;
    for (int i = 0; i < 15; i++) {
        auto& e = map.m->e[i];
        if (e.key == key + 1) {
            slot = i;
            break;
        }
        if (!e.key && slot < 0) slot = i;
    }
    if (slot < 0) return kNoSpace;
    auto& e = map.m->e[slot];
    e.key = key + 1;
    e.len = static_cast<u32>(v.size());
    if (v.size()) memcpy(e.data, v.b, v.size());
    return kOk;
}

EXPORT int32_t _ZN7gralloc14GrallocPrivItf11GetMetadataEPK12BufferHandlejRNSt3__h6vectorIhNS4_9allocatorIhEEEE(
    const BufferHandle* h, u32 key, Vec<u8>& v) {
    MetaMap map(h);
    if (!map.m) return kFail;
    for (auto& e : map.m->e) {
        if (e.key == key + 1) {
            const u32 n = e.len <= sizeof(e.data) ? e.len : 0;
            v.resize(n);
            if (n) memcpy(v.b, e.data, n);
            return kOk;
        }
    }
    return kUnsupported;
}

EXPORT int32_t _ZN7gralloc14GrallocPrivItf16ListMetadataKeysEPK12BufferHandleRNSt3__h6vectorIjNS4_9allocatorIjEEEE(
    const BufferHandle* h, Vec<u32>& keys) {
    MetaMap map(h);
    if (!map.m) return kFail;
    u32 count = 0;
    for (auto& e : map.m->e) {
        if (e.key) count++;
    }
    keys.resize(count);
    u32 idx = 0;
    for (auto& e : map.m->e) {
        if (e.key) keys.b[idx++] = e.key - 1;
    }
    return kOk;
}

EXPORT int32_t _ZN7gralloc14GrallocPrivItf16EraseMetadataKeyEPK12BufferHandlej(
    const BufferHandle* h, u32 key) {
    MetaMap map(h);
    if (!map.m) return kFail;
    for (auto& e : map.m->e) {
        if (e.key == key + 1) {
            e.key = 0;
            e.len = 0;
            return kOk;
        }
    }
    return kUnsupported;
}

EXPORT int32_t _ZN7gralloc14GrallocPrivItf12IsPrivHandleEP12BufferHandle(BufferHandle*) { return 0; }
EXPORT int32_t _ZN7gralloc14GrallocPrivItf13AttrBufferMapEP12BufferHandleb(BufferHandle*, bool) { return kUnsupported; }
EXPORT int32_t _ZN7gralloc14GrallocPrivItf15AttrBufferUnmapEP12BufferHandle(BufferHandle*) { return kOk; }
EXPORT int32_t _ZN7gralloc14GrallocPrivItf15AllocAttrBufferEP12BufferHandle(BufferHandle*) { return kUnsupported; }
EXPORT int32_t _ZN7gralloc14GrallocPrivItf14AttrBufferReadEP12BufferHandlejPi(BufferHandle*, u32, int*) { return kUnsupported; }
EXPORT int32_t _ZN7gralloc14GrallocPrivItf15AttrBufferWriteEP12BufferHandlejPKi(BufferHandle*, u32, const int*) { return kUnsupported; }
EXPORT void _ZN7gralloc14GrallocPrivItf14DumpPrivHandleEP12BufferHandle(BufferHandle*) {}
EXPORT int32_t _ZN7gralloc14GrallocPrivItf31PrivateHandleGetOverlayMetadataEP12BufferHandlePNS_18overlay_metadata_sE(BufferHandle*, void*) { return kUnsupported; }
EXPORT int32_t _ZN7gralloc14GrallocPrivItf31PrivateHandleSetOverlayMetadataEP12BufferHandlePNS_18overlay_metadata_sE(BufferHandle*, void*) { return kUnsupported; }
EXPORT int32_t _ZN7gralloc14GrallocPrivItf34PrivateHandleGetOverlayDynMetadataEP12BufferHandlePNS_22overlay_dyn_metadata_sE(BufferHandle*, void*) { return kUnsupported; }
EXPORT int32_t _ZN7gralloc14GrallocPrivItf34PrivateHandleSetOverlayDynMetadataEP12BufferHandlePNS_22overlay_dyn_metadata_sE(BufferHandle*, void*) { return kUnsupported; }

} // extern "C"
