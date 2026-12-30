// Binary wire protocol for the guest-to-host AF_VSOCK hardware video decoder
// bridge (drivers/video/omx.cc <-> host VideoToolbox server).
// Runs over AF_VSOCK SOCK_STREAM (VMADDR_CID_HOST = 2, default port 5003,
// overridable via MACMONY_VIDEO_VSOCK_PORT).
//
// All integer fields are little-endian with natural alignment and zero implicit
// padding. Zero C++ STL dependencies so this header compiles cleanly under
// -nostdinc++ -fno-exceptions -fno-rtti.
#pragma once

#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static constexpr uint32_t kMacmonyVideoMagic = 0x4D564944u; // "MVID"
static constexpr uint16_t kMacmonyVideoVersion = 1u;
static constexpr uint32_t kMacmonyVideoDefaultPort = 5003u;
static constexpr uint32_t kMacmonyVideoMaxPayload = 128u * 1024u * 1024u; // 128 MiB (fits 8K P010 / 48MP HEIC)

enum MacmonyVideoOp : uint16_t {
    MVID_OPEN = 1u,
    MVID_IN = 2u,
    MVID_OUT = 3u,
    MVID_FLUSH = 4u,
    MVID_CLOSE = 5u,
    MVID_SET = 6u,
};

// Feature bit returned in MacmonyVideoReply.reserved for MVID_OPEN (encoder):
// host can import virtio-gpu scanout MTLTextures directly via MVID_IN.reserved.
static constexpr uint32_t kMacmonyVideoOpenFlagScanoutEncode = 1u;

enum MacmonyVideoCodec : uint32_t {
    MVID_CODEC_H264 = 0u,
    MVID_CODEC_HEVC = 1u,
};

enum MacmonyVideoPixelFormat : uint32_t {
    MVID_PIXFMT_NV12 = 0u, // 8-bit 4:2:0 semi-planar (Y + interleaved UV)
    MVID_PIXFMT_P010 = 1u, // 10-bit 4:2:0 semi-planar (16-bit LE Y + interleaved UV)
};

// Host returned a picture already blitted directly into the guest's host-GPU
// NV12/P010 MTLHeap resources (0 pixel bytes follow the reply header).
static constexpr int32_t kMacmonyVideoStatusDirect = 4;

// Shared-memory sideband tag written into the unused tail of a video
// BufferHandle's 8 KiB metadata page (offset 8000, clear of HarmonyOS Meta's
// 7684 bytes and display scanout tags at 7936/7968) so vulkan.msh.so can
// advertise its DISJOINT NV12/P010 MTLHeap plane resource IDs to omx.cc for
// zero-copy host GPU VideoToolbox blits.
static constexpr uint32_t kMacmonyVideoTagMagic = 0x4D565254u; // "MVRT"
static constexpr uint64_t kMacmonyVideoTagOffset = 8000ull;

struct MacmonyVideoResourceTag {
    uint32_t magic;      // kMacmonyVideoTagMagic ("MVRT")
    uint32_t y_res_id;   // Host virtio-gpu MTLHeap res_id for plane 0 (Y)
    uint32_t uv_res_id;  // Host virtio-gpu MTLHeap res_id for plane 1 (UV)
    uint32_t width;      // Allocated VkImage width
    uint32_t height;     // Allocated VkImage height
    uint32_t pixel_fmt;  // MacmonyVideoPixelFormat (0=NV12, 1=P010)
    uint64_t direct_gen; // Incremented by omx.cc after each direct host GPU blit
};
static_assert(sizeof(MacmonyVideoResourceTag) == 32, "MacmonyVideoResourceTag must be 32 bytes");

struct MacmonyVideoHeader {
    uint32_t magic;
    uint16_t version;
    uint16_t op;
    uint32_t payload_len;
    uint32_t reserved;
};
static_assert(sizeof(MacmonyVideoHeader) == 16, "MacmonyVideoHeader must be 16 bytes");

struct MacmonyVideoOpenReq {
    uint32_t codec;      // MacmonyVideoCodec (0=H264, 1=HEVC)
    uint32_t is_encoder; // 0=decoder, 1=encoder
    uint32_t width;
    uint32_t height;
};
static_assert(sizeof(MacmonyVideoOpenReq) == 16, "MacmonyVideoOpenReq must be 16 bytes");

struct MacmonyVideoSetReq {
    uint32_t width;        // Coded width
    uint32_t height;       // Coded height
    uint32_t color;        // HarmonyOS pixel format (12/13/20/24/25/34/35/36)
    uint32_t bitrate;      // Target average bitrate in bits/sec
    uint32_t framerate;    // OMX Q16.16 framerate or integer fps (<= 240)
    uint32_t gop;          // Keyframe interval in frames
    uint32_t bitrate_mode; // 1=VBR, 2=CBR
    uint32_t force_key;    // Non-zero to request an immediate IDR keyframe
};
static_assert(sizeof(MacmonyVideoSetReq) == 32, "MacmonyVideoSetReq must be 32 bytes");

struct MacmonyVideoInReq {
    int64_t pts;
    uint32_t flags;    // OMX buffer flags (0x01=EOS, 0x20=SYNC, 0x80=CONFIG)
    uint32_t color;    // Output color format hint (24=NV12, 25=NV21, 35=P010, 36=YCRCB_P010)
    uint32_t width;
    uint32_t height;
    uint32_t data_len; // Immediately followed by data_len Annex-B bytes
    uint32_t reserved;
};
static_assert(sizeof(MacmonyVideoInReq) == 32, "MacmonyVideoInReq must be 32 bytes");

struct MacmonyVideoOutReq {
    uint32_t color;     // Requested HarmonyOS output format (24, 25, 35, 36)
    uint32_t eos;       // Non-zero when input EOS has been signaled
    uint32_t wait;      // Non-zero when guest input queue is idle and willing to wait
    uint32_t width;     // Guest BufferHandle width
    uint32_t height;    // Guest BufferHandle height
    uint32_t stride;    // Guest BufferHandle row stride in bytes
    uint32_t y_res_id;  // Optional host MTLHeap res_id for plane 0 (Y); 0 = AF_VSOCK copy
    uint32_t uv_res_id; // Optional host MTLHeap res_id for plane 1 (UV); 0 = AF_VSOCK copy
};
static_assert(sizeof(MacmonyVideoOutReq) == 32, "MacmonyVideoOutReq must be 32 bytes");

struct MacmonyVideoReply {
    int32_t status;        // VS_NONE=0, VS_PIC=1, VS_END=2, VS_BUSY=3, DIRECT=4, <0=error
    int32_t err;           // OSStatus / errno detail
    int32_t ready;         // Decoded frames queued on host
    int32_t inflight;      // Input frames currently in flight
    uint32_t width;        // Coded/visible output width
    uint32_t height;       // Coded/visible output height
    uint32_t pixel_format; // MacmonyVideoPixelFormat (0=NV12, 1=P010)
    uint32_t y_bytes;      // Tightly packed Y plane bytes following reply when status==VS_PIC
    uint32_t uv_bytes;     // Tightly packed interleaved UV bytes following Y when status==VS_PIC
    uint32_t reserved;
    int64_t pts;           // Presentation timestamp of returned picture
};
static_assert(sizeof(MacmonyVideoReply) == 48, "MacmonyVideoReply must be 48 bytes");

static inline bool mvid_send_all(int fd, const void* buf, size_t len) {
    const uint8_t* p = static_cast<const uint8_t*>(buf);
    size_t sent = 0;
    while (sent < len) {
#ifdef MSG_NOSIGNAL
        ssize_t n = send(fd, p + sent, len - sent, MSG_NOSIGNAL);
#else
        ssize_t n = send(fd, p + sent, len - sent, 0);
#endif
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

static inline bool mvid_recv_all(int fd, void* buf, size_t len) {
    uint8_t* p = static_cast<uint8_t*>(buf);
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        got += static_cast<size_t>(n);
    }
    return true;
}

static inline bool mvid_drain(int fd, size_t len) {
    uint8_t scratch[1024];
    size_t rem = len;
    while (rem > 0) {
        size_t chunk = rem < sizeof(scratch) ? rem : sizeof(scratch);
        if (!mvid_recv_all(fd, scratch, chunk)) return false;
        rem -= chunk;
    }
    return true;
}
