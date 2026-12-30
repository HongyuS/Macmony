// Binary wire protocol for host-to-guest AF_VSOCK input injection.
// Runs over AF_VSOCK SOCK_STREAM (VMADDR_CID_HOST = 2, default port 5001,
// overridable via MACMONY_INPUT_VSOCK_PORT).
//
// Each 16-byte little-endian packet carries one Linux evdev event routed to
// one of the five HarmonyOS virtual input FIFOs (/dev/input/event{0..4}).
#pragma once

#include <stddef.h>
#include <stdint.h>

static const uint32_t kMacmonyInputMagic = 0x4D494E50u; // "MINP" (LE: 50 4E 49 4D)
static const uint32_t kMacmonyInputDefaultPort = 5001u;
enum { kMacmonyInputMaxDevices = 5u };

enum MacmonyInputDevice {
    MINPUT_DEV_TOUCH = 0u,    // /dev/input/event0 (01660, MT Protocol B absolute touch)
    MINPUT_DEV_KEYS = 1u,     // /dev/input/event1 (01661, power/back/volume keys)
    MINPUT_DEV_KEYBOARD = 2u, // /dev/input/event2 (01662, full Linux keyboard)
    MINPUT_DEV_MOUSE = 3u,    // PC mouse: EV_ABS(ABS_X/ABS_Y in active framebuffer pixels) + EV_KEY(BTN_*) + EV_REL(REL_*WHEEL*/REL_X/REL_Y) + EV_SYN
    MINPUT_DEV_TOUCHPAD = 4u, // /dev/input/event4 (01664, indirect multi-finger touchpad 1200x800 @ 10 u/mm)
};

struct MacmonyInputPacket {
    uint32_t magic;    // kMacmonyInputMagic
    uint16_t device;   // MacmonyInputDevice (0..4)
    uint16_t ev_type;  // Linux EV_SYN(0), EV_KEY(1), EV_REL(2), EV_ABS(3)
    uint16_t ev_code;  // Linux ABS_MT_*, BTN_*, KEY_*, REL_*
    uint16_t reserved; // 0 normally; on MINPUT_DEV_TOUCHPAD EV_SYN/SYN_REPORT: host hardware delta in 100 us units (0 = anchor)
    int32_t ev_value;
};

#ifdef __cplusplus
static_assert(sizeof(MacmonyInputPacket) == 16, "MacmonyInputPacket must be 16 bytes");
static_assert(offsetof(MacmonyInputPacket, magic) == 0);
static_assert(offsetof(MacmonyInputPacket, device) == 4);
static_assert(offsetof(MacmonyInputPacket, ev_type) == 6);
static_assert(offsetof(MacmonyInputPacket, ev_code) == 8);
static_assert(offsetof(MacmonyInputPacket, ev_value) == 12);
#else
_Static_assert(sizeof(struct MacmonyInputPacket) == 16, "MacmonyInputPacket must be 16 bytes");
#endif

static inline int minput_validate_packet(const struct MacmonyInputPacket* p) {
    return p &&
           p->magic == kMacmonyInputMagic &&
           p->device < kMacmonyInputMaxDevices;
}

// Lockless seqlock shared memory published by composer_host on every visible
// UpdateHardwareCursor call so macmony_pointerd can perform closed-loop
// zero-drift reconciliation without any Binder IPC.
#define MACMONY_CURSOR_POS_SHM_PATH "/dev/msh/cursor_pos.shm"
#define MACMONY_CURSOR_POS_SHM_MAGIC 0x4D435053u /* "MCPS" */
#define MACMONY_CURSOR_POS_SHM_VERSION 1u
#define MACMONY_CURSOR_POS_FLAG_VISIBLE 1u

struct MacmonyCursorPosShm {
    uint32_t seq;        // seqlock: odd = writer active, even = consistent
    uint32_t magic;      // MACMONY_CURSOR_POS_SHM_MAGIC
    uint32_t version;    // MACMONY_CURSOR_POS_SHM_VERSION
    uint32_t update_gen; // increments on every visible cursor update
    int32_t x;           // HarmonyOS logical cursor hotspot X (c.x + c.w/2)
    int32_t y;           // HarmonyOS logical cursor hotspot Y (c.y + c.h/2)
    uint64_t mono_ns;    // CLOCK_MONOTONIC timestamp of this cursor update
    int32_t disp_w;      // Active display width in pixels
    int32_t disp_h;      // Active display height in pixels
    uint32_t disp_gen;   // Display geometry generation matching /dev/msh/display_info
    uint32_t flags;      // bit 0: MACMONY_CURSOR_POS_FLAG_VISIBLE
};

#ifdef __cplusplus
static_assert(sizeof(MacmonyCursorPosShm) == 48, "MacmonyCursorPosShm must be 48 bytes");
#else
_Static_assert(sizeof(struct MacmonyCursorPosShm) == 48, "MacmonyCursorPosShm must be 48 bytes");
#endif
