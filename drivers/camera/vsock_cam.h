// Binary wire protocol for lazy on-demand host <-> guest webcam passthrough
// over AF_VSOCK SOCK_STREAM (VMADDR_CID_HOST = 2, default port 5006,
// overridable via MACMONY_CAM_VSOCK_PORT).
//
// All integer fields are little-endian with natural alignment and zero implicit
// padding. Compatible with both C11 and C++20 without STL dependencies.
//
// Frame pixel layout (MCAM_FRAME payload after 24B MacmonyCamFrameHeader):
//   - Tightly packed Y plane: stride * h bytes
//   - Immediately followed by interleaved UV (NV12) or VU (NV21) plane:
//     stride * (h / 2) bytes
//   - Total pixel bytes = stride * h * 3 / 2 (with stride >= w, even w & h).
#pragma once

#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>

static const uint32_t kMacmonyCamMagic = 0x4D43414Du; // "MCAM" (LE: 4D 41 43 4D)
static const uint16_t kMacmonyCamVersion = 1u;
static const uint32_t kMacmonyCamDefaultPort = 5006u;
static const uint32_t kMacmonyCamMaxPayload = 16u * 1024u * 1024u; // 16 MiB
static const uint32_t kMacmonyCamMaxDevices = 16u;

enum MacmonyCamType {
    MCAM_LIST_REQ  = 1u,  // G->H: 0B; host queries discovery only (LED stays OFF)
    MCAM_LIST_RESP = 2u,  // H->G: N * 64B MacmonyCamInfo
    MCAM_OPEN      = 3u,  // G->H: 24B MacmonyCamOpenReq (prepares session, LED stays OFF)
    MCAM_OPEN_RESP = 4u,  // H->G: 24B MacmonyCamOpenResp
    MCAM_START     = 5u,  // G->H: 0B; starts AVCaptureSession (LED ON)
    MCAM_STOP      = 6u,  // G->H: 0B; stops AVCaptureSession immediately (LED OFF)
    MCAM_CLOSE     = 7u,  // G->H: 0B; tears down session (LED OFF)
    MCAM_FRAME     = 8u,  // H->G: 24B MacmonyCamFrameHeader + NV12/NV21 pixels
    MCAM_SHOT      = 9u,  // G->H: 16B MacmonyCamShotReq
    MCAM_SHOT_RESP = 10u, // H->G: 24B MacmonyCamShotResp + JPEG/NV12/NV21 bytes
    MCAM_ACK       = 11u, // H->G: 0B (flags: 0=ok, non-zero=error)
};

enum MacmonyCamFacing {
    MCAM_FACING_FRONT    = 0u,
    MCAM_FACING_BACK     = 1u,
    MCAM_FACING_EXTERNAL = 2u,
};

enum MacmonyCamPixFmt {
    MCAM_PIXFMT_NV12 = 0u, // Y plane + interleaved UV (native macOS CVPixelBuffer)
    MCAM_PIXFMT_NV21 = 1u, // Y plane + interleaved VU
    MCAM_PIXFMT_JPEG = 2u, // Compressed JPEG bytes (still photo only)
};

struct MacmonyCamHeader {
    uint32_t magic;
    uint16_t version;
    uint16_t type;
    uint32_t payload_len;
    uint32_t flags;
    uint64_t seq;
};

struct MacmonyCamInfo {
    uint32_t id;
    uint32_t facing;
    uint32_t max_w;
    uint32_t max_h;
    uint32_t max_fps;
    uint32_t rotation_deg;
    uint32_t flags;
    uint32_t reserved;
    char name[32];
};

struct MacmonyCamOpenReq {
    uint32_t cam_id;
    uint32_t w;
    uint32_t h;
    uint32_t fps;
    uint32_t pixfmt;
    uint32_t flags;
};

struct MacmonyCamOpenResp {
    int32_t status;
    uint32_t w;
    uint32_t h;
    uint32_t stride;
    uint32_t fps;
    uint32_t pixfmt;
};

struct MacmonyCamFrameHeader {
    uint32_t w;
    uint32_t h;
    uint32_t stride;
    uint32_t pixfmt;
    uint64_t timestamp_ns;
};

struct MacmonyCamShotReq {
    uint32_t shot_id;
    uint32_t w;
    uint32_t h;
    uint32_t quality;
};

struct MacmonyCamShotResp {
    uint32_t shot_id;
    int32_t status;
    uint32_t w;
    uint32_t h;
    uint32_t fmt;
    uint32_t stride; // 0 for JPEG; row stride in bytes for NV12/NV21
};

#ifdef __cplusplus
static_assert(sizeof(MacmonyCamHeader) == 24, "MacmonyCamHeader must be 24 bytes");
static_assert(offsetof(MacmonyCamHeader, magic) == 0);
static_assert(offsetof(MacmonyCamHeader, version) == 4);
static_assert(offsetof(MacmonyCamHeader, type) == 6);
static_assert(offsetof(MacmonyCamHeader, payload_len) == 8);
static_assert(offsetof(MacmonyCamHeader, flags) == 12);
static_assert(offsetof(MacmonyCamHeader, seq) == 16);
static_assert(sizeof(MacmonyCamInfo) == 64, "MacmonyCamInfo must be 64 bytes");
static_assert(sizeof(MacmonyCamOpenReq) == 24, "MacmonyCamOpenReq must be 24 bytes");
static_assert(sizeof(MacmonyCamOpenResp) == 24, "MacmonyCamOpenResp must be 24 bytes");
static_assert(sizeof(MacmonyCamFrameHeader) == 24, "MacmonyCamFrameHeader must be 24 bytes");
static_assert(sizeof(MacmonyCamShotReq) == 16, "MacmonyCamShotReq must be 16 bytes");
static_assert(sizeof(MacmonyCamShotResp) == 24, "MacmonyCamShotResp must be 24 bytes");
#else
_Static_assert(sizeof(struct MacmonyCamHeader) == 24, "MacmonyCamHeader must be 24 bytes");
_Static_assert(sizeof(struct MacmonyCamInfo) == 64, "MacmonyCamInfo must be 64 bytes");
_Static_assert(sizeof(struct MacmonyCamOpenReq) == 24, "MacmonyCamOpenReq must be 24 bytes");
_Static_assert(sizeof(struct MacmonyCamOpenResp) == 24, "MacmonyCamOpenResp must be 24 bytes");
_Static_assert(sizeof(struct MacmonyCamFrameHeader) == 24, "MacmonyCamFrameHeader must be 24 bytes");
_Static_assert(sizeof(struct MacmonyCamShotReq) == 16, "MacmonyCamShotReq must be 16 bytes");
_Static_assert(sizeof(struct MacmonyCamShotResp) == 24, "MacmonyCamShotResp must be 24 bytes");
#endif

static inline uint64_t mcam_frame_pixel_bytes(uint32_t w, uint32_t h, uint32_t stride) {
    if (w < 2u || h < 2u || (w & 1u) != 0u || (h & 1u) != 0u) return 0u;
    if (stride < w || w > 8192u || h > 8192u || stride > 16384u) return 0u;
    return (uint64_t)stride * (uint64_t)h * 3u / 2u;
}

static inline int mcam_validate_header(const struct MacmonyCamHeader* h) {
    if (!h) return 0;
    if (h->magic != kMacmonyCamMagic || h->version != kMacmonyCamVersion) return 0;
    if (h->payload_len > kMacmonyCamMaxPayload) return 0;
    switch (h->type) {
    case MCAM_LIST_REQ:
    case MCAM_START:
    case MCAM_STOP:
    case MCAM_CLOSE:
    case MCAM_ACK:
        return h->payload_len == 0u;
    case MCAM_LIST_RESP:
        return (h->payload_len % (uint32_t)sizeof(struct MacmonyCamInfo)) == 0u &&
               (h->payload_len / (uint32_t)sizeof(struct MacmonyCamInfo)) <= kMacmonyCamMaxDevices;
    case MCAM_OPEN:
        return h->payload_len == (uint32_t)sizeof(struct MacmonyCamOpenReq);
    case MCAM_OPEN_RESP:
        return h->payload_len == (uint32_t)sizeof(struct MacmonyCamOpenResp);
    case MCAM_FRAME:
        return h->payload_len >= (uint32_t)sizeof(struct MacmonyCamFrameHeader);
    case MCAM_SHOT:
        return h->payload_len == (uint32_t)sizeof(struct MacmonyCamShotReq);
    case MCAM_SHOT_RESP:
        return h->payload_len >= (uint32_t)sizeof(struct MacmonyCamShotResp);
    default:
        return 0;
    }
}

static inline int mcam_validate_frame(const struct MacmonyCamFrameHeader* fh, uint32_t payload_len) {
    if (!fh || payload_len < (uint32_t)sizeof(struct MacmonyCamFrameHeader)) return 0;
    if (fh->pixfmt != MCAM_PIXFMT_NV12 && fh->pixfmt != MCAM_PIXFMT_NV21) return 0;
    uint64_t need = mcam_frame_pixel_bytes(fh->w, fh->h, fh->stride);
    if (need == 0u || need > (uint64_t)kMacmonyCamMaxPayload - sizeof(struct MacmonyCamFrameHeader)) return 0;
    return (uint64_t)(payload_len - (uint32_t)sizeof(struct MacmonyCamFrameHeader)) == need;
}

static inline int mcam_send_all(int fd, const void* buf, size_t len) {
    const uint8_t* p = (const uint8_t*)buf;
    size_t sent = 0;
    while (sent < len) {
#ifdef MSG_NOSIGNAL
        ssize_t n = send(fd, p + sent, len - sent, MSG_NOSIGNAL);
#else
        ssize_t n = send(fd, p + sent, len - sent, 0);
#endif
        if (n < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (n == 0) return 0;
        sent += (size_t)n;
    }
    return 1;
}

static inline int mcam_recv_all(int fd, void* buf, size_t len) {
    uint8_t* p = (uint8_t*)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (n == 0) return 0;
        got += (size_t)n;
    }
    return 1;
}

static inline int mcam_drain(int fd, size_t len) {
    uint8_t scratch[512];
    size_t rem = len;
    while (rem > 0) {
        size_t chunk = rem < sizeof(scratch) ? rem : sizeof(scratch);
        if (!mcam_recv_all(fd, scratch, chunk)) return 0;
        rem -= chunk;
    }
    return 1;
}

static inline int mcam_send_msg(int fd, uint16_t type, uint32_t flags, uint64_t seq,
                                const void* payload, uint32_t len) {
    struct MacmonyCamHeader hdr;
    hdr.magic = kMacmonyCamMagic;
    hdr.version = kMacmonyCamVersion;
    hdr.type = type;
    hdr.payload_len = len;
    hdr.flags = flags;
    hdr.seq = seq;
    if (!mcam_send_all(fd, &hdr, sizeof(hdr))) return 0;
    if (len > 0u && payload && !mcam_send_all(fd, payload, len)) return 0;
    return 1;
}
