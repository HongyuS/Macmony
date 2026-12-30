// Binary wire protocol for bidirectional host <-> guest clipboard sync and
// IME text commit over AF_VSOCK SOCK_STREAM (VMADDR_CID_HOST = 2, default
// port 5002, overridable via MACMONY_CLIP_VSOCK_PORT).
//
// All integer fields are little-endian with natural alignment and zero implicit
// padding. Compatible with both C11 and C++20 without STL dependencies.
#pragma once

#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>

static const uint32_t kMacmonyClipMagic = 0x4D434C50u; // "MCLP" (LE: 50 4C 43 4D)
static const uint16_t kMacmonyClipVersion = 1u;
static const uint32_t kMacmonyClipDefaultPort = 5002u;
static const uint32_t kMacmonyClipMaxPayload = 1024u * 1024u; // 1 MiB UTF-8

enum MacmonyClipType {
    MCLP_SET_TEXT = 1u,    // Bidirectional: payload is UTF-8 bytes
    MCLP_GET_TEXT = 2u,    // Host -> Guest: 0B payload; Guest replies with MCLP_SET_TEXT
    MCLP_COMMIT_TEXT = 3u, // Host -> Guest: UTF-8 IME text -> set pasteboard + Ctrl+V
    MCLP_ACK = 4u,         // Bidirectional: 0B payload (flags: 0=ok, non-zero=error)
};

struct MacmonyClipHeader {
    uint32_t magic;
    uint16_t version;
    uint16_t type;
    uint32_t payload_len;
    uint32_t flags;
};

#ifdef __cplusplus
static_assert(sizeof(MacmonyClipHeader) == 16, "MacmonyClipHeader must be 16 bytes");
static_assert(offsetof(MacmonyClipHeader, magic) == 0);
static_assert(offsetof(MacmonyClipHeader, version) == 4);
static_assert(offsetof(MacmonyClipHeader, type) == 6);
static_assert(offsetof(MacmonyClipHeader, payload_len) == 8);
static_assert(offsetof(MacmonyClipHeader, flags) == 12);
#else
_Static_assert(sizeof(struct MacmonyClipHeader) == 16, "MacmonyClipHeader must be 16 bytes");
#endif

static inline int mclip_validate_header(const struct MacmonyClipHeader* h) {
    if (!h) return 0;
    if (h->magic != kMacmonyClipMagic || h->version != kMacmonyClipVersion) return 0;
    if (h->payload_len > kMacmonyClipMaxPayload) return 0;
    switch (h->type) {
    case MCLP_SET_TEXT:
    case MCLP_COMMIT_TEXT:
        return 1;
    case MCLP_GET_TEXT:
    case MCLP_ACK:
        return h->payload_len == 0u;
    default:
        return 0;
    }
}

static inline int mclip_send_all(int fd, const void* buf, size_t len) {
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

static inline int mclip_recv_all(int fd, void* buf, size_t len) {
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

static inline int mclip_drain(int fd, size_t len) {
    uint8_t scratch[512];
    size_t rem = len;
    while (rem > 0) {
        size_t chunk = rem < sizeof(scratch) ? rem : sizeof(scratch);
        if (!mclip_recv_all(fd, scratch, chunk)) return 0;
        rem -= chunk;
    }
    return 1;
}
