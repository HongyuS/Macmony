// Binary wire protocol for the guest-to-host AF_VSOCK display bridge.
// Runs over AF_VSOCK SOCK_STREAM (VMADDR_CID_HOST = 2, default port 5000,
// overridable via MACMONY_DISP_VSOCK_PORT).
//
// All integer fields are little-endian with natural alignment and zero implicit
// padding. Zero C++ STL dependencies so this header compiles cleanly under
// -nostdinc++ -fno-exceptions -fno-rtti.
#pragma once

#include <errno.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static constexpr uint32_t kMacmonyDispMagic = 0x4D445350u; // "MDSP" (LE: 50 53 44 4D)
static constexpr uint16_t kMacmonyDispVersion = 1u;
static constexpr uint32_t kMacmonyDispDefaultPort = 5000u;
static constexpr uint32_t kMacmonyDispMaxPayload = 64u * 1024u * 1024u; // 64 MiB

enum MacmonyDispType : uint16_t {
    MDISP_DISPLAY = 3u, // Guest -> Host: request display parameters (0B payload)
    MDISP_SHOW = 4u,    // Guest -> Host: FrameHeader (32B) + linear pixel bytes
    MDISP_HELLO = 5u,   // Host -> Guest: Hello (16B)
    MDISP_VSYNC = 6u,         // Host -> Guest: Vsync (8B)
    MDISP_DONE = 7u,          // Host -> Guest: frame seq completed (0B payload)
    MDISP_POWER = 10u,        // Guest -> Host: Power (4B)
    MDISP_SHOW_RESOURCE = 11u,// Guest -> Host: ResourceHeader (32B), 0 pixel bytes
    MDISP_RESIZE = 12u,       // Host -> Guest: Resize (16B: width, height, hz, dpi)
    MDISP_DISPLAY_CAPS = 13u, // Host -> Guest: DisplayCapabilities (48B: live gamut/EDR/luminance)
    MDISP_CURSOR = 14u,       // Guest -> Host: Hardware cursor overlay (32B header + optional RGBA/BGRA pixels)
};

enum MacmonyDispCursorFlags : uint32_t {
    MDISP_CURSOR_VISIBLE = 1u << 0,       // Cursor overlay is visible
    MDISP_CURSOR_HAS_PIXELS = 1u << 1,    // pixel_bytes follow the 32B header
    MDISP_CURSOR_PREMULTIPLIED = 1u << 2, // Cursor pixels use premultiplied alpha
};

enum MacmonyDispCapsFlags : uint32_t {
    MDISP_CAPS_EDR_ENABLED = 1u << 0,     // Runtime EDR active and current_edr_headroom > 1.01
    MDISP_CAPS_SUPPORTS_P3 = 1u << 1,     // Host display can represent Display P3
    MDISP_CAPS_SUPPORTS_HDR_EDR = 1u << 2,// Host display panel supports HDR/EDR (potential > 1.01)
    MDISP_CAPS_REFERENCE_MODE = 1u << 3,  // Apple Reference Mode active (calibrated luminance)
    MDISP_CAPS_BUILTIN = 1u << 4,         // Built-in panel (vs external display)
};

enum MacmonyDispFrameFlags : uint32_t {
    MDISP_FRAME_OPAQUE = 1u << 0,
    MDISP_FRAME_HAS_EDR_GAIN = 1u << 1, // IEEE-754 float32 gain in ResourceHeader.reserved / FrameHeader.reserved[0]
    MDISP_FRAME_COLORSPACE_SHIFT = 2u,
    MDISP_FRAME_COLORSPACE_MASK = 7u << 2, // 3-bit MacmonyDispColorSpace in bits 2..4
    // When set on MDISP_SHOW_RESOURCE / MDISP_SHOW, MacmonyDispHeader.flags
    // carries packed logical guest display dimensions:
    //   low 16 bits = logical_width, high 16 bits = logical_height.
    // Allows ROG-scaled CLIENT composition buffers (backing texture PHY_W x PHY_H)
    // to present into the exact active logical viewport (SW x SH) without aspect
    // ratio oscillation against single-layer DEVICE scanout frames.
    MDISP_FRAME_HAS_LOGICAL_SIZE = 1u << 5,
};

enum MacmonyDispColorSpace : uint32_t {
    MDISP_CS_SRGB = 0u,
    MDISP_CS_DISPLAY_P3 = 1u,
    MDISP_CS_BT2020_HLG = 2u,
    MDISP_CS_BT2020_PQ = 3u,
    MDISP_CS_BT2020_LINEAR = 4u,
};

static inline uint32_t mdisp_encode_colorspace(uint32_t cs) {
    return (cs & 7u) << MDISP_FRAME_COLORSPACE_SHIFT;
}

static inline uint32_t mdisp_decode_colorspace(uint32_t flags) {
    return (flags & MDISP_FRAME_COLORSPACE_MASK) >> MDISP_FRAME_COLORSPACE_SHIFT;
}

static inline uint32_t mdisp_pack_logical_size(uint32_t logical_w, uint32_t logical_h) {
    if (logical_w == 0u || logical_h == 0u || logical_w > 0xFFFFu || logical_h > 0xFFFFu) {
        return 0u;
    }
    return ((logical_h & 0xFFFFu) << 16) | (logical_w & 0xFFFFu);
}

static inline void mdisp_unpack_logical_size(uint32_t hdr_flags,
                                             uint32_t frame_flags,
                                             uint32_t fallback_w,
                                             uint32_t fallback_h,
                                             uint32_t& out_w,
                                             uint32_t& out_h) {
    if ((frame_flags & MDISP_FRAME_HAS_LOGICAL_SIZE) != 0u) {
        uint32_t lw = hdr_flags & 0xFFFFu;
        uint32_t lh = (hdr_flags >> 16) & 0xFFFFu;
        if (lw > 0u && lh > 0u) {
            out_w = lw;
            out_h = lh;
            return;
        }
    }
    out_w = fallback_w;
    out_h = fallback_h;
}

struct MacmonyDispHeader {
    uint32_t magic;
    uint16_t version;
    uint16_t type;
    uint32_t payload_len;
    uint32_t flags;
    uint64_t seq;
};
static_assert(sizeof(MacmonyDispHeader) == 24, "MacmonyDispHeader must be 24 bytes");
static_assert(offsetof(MacmonyDispHeader, magic) == 0);
static_assert(offsetof(MacmonyDispHeader, version) == 4);
static_assert(offsetof(MacmonyDispHeader, type) == 6);
static_assert(offsetof(MacmonyDispHeader, payload_len) == 8);
static_assert(offsetof(MacmonyDispHeader, flags) == 12);
static_assert(offsetof(MacmonyDispHeader, seq) == 16);

struct MacmonyDispHello {
    uint32_t width;
    uint32_t height;
    uint32_t hz;
    uint32_t dpi;
};
static_assert(sizeof(MacmonyDispHello) == 16, "MacmonyDispHello must be 16 bytes");

struct MacmonyDispResize {
    uint32_t width;
    uint32_t height;
    uint32_t hz;
    uint32_t dpi;
};
static_assert(sizeof(MacmonyDispResize) == 16, "MacmonyDispResize must be 16 bytes");
static_assert(offsetof(MacmonyDispResize, width) == 0);
static_assert(offsetof(MacmonyDispResize, height) == 4);
static_assert(offsetof(MacmonyDispResize, hz) == 8);
static_assert(offsetof(MacmonyDispResize, dpi) == 12);

struct MacmonyDispCapabilities {
    uint32_t flags;                  // MacmonyDispCapsFlags bitmask
    uint32_t max_refresh_hz;         // e.g. 60, 120
    uint32_t physical_width_mm;      // Host panel physical width in mm (e.g. 344)
    uint32_t physical_height_mm;     // Host panel physical height in mm (e.g. 215)
    float current_edr_headroom;      // Live NSScreen.maximumExtendedDynamicRangeColorComponentValue (>= 1.0)
    float potential_edr_headroom;    // NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue (>= 1.0)
    float reference_edr_headroom;    // NSScreen.maximumReferenceExtendedDynamicRangeColorComponentValue (0 if non-ref)
    float sdr_white_nits;            // Estimated/calibrated SDR white luminance in nits (e.g. 200..600)
    float peak_luminance_nits;       // Peak HDR luminance in nits (e.g. 1600 on XDR)
    float max_average_nits;          // Sustained full-screen HDR luminance in nits (e.g. 1000 on XDR)
    float min_luminance_nits;        // Black floor in nits (e.g. 0.001 on Mini-LED/OLED)
    float backing_scale;             // NSScreen.backingScaleFactor (e.g. 2.0)
};
static_assert(sizeof(MacmonyDispCapabilities) == 48, "MacmonyDispCapabilities must be 48 bytes");
static_assert(offsetof(MacmonyDispCapabilities, flags) == 0);
static_assert(offsetof(MacmonyDispCapabilities, max_refresh_hz) == 4);
static_assert(offsetof(MacmonyDispCapabilities, physical_width_mm) == 8);
static_assert(offsetof(MacmonyDispCapabilities, physical_height_mm) == 12);
static_assert(offsetof(MacmonyDispCapabilities, current_edr_headroom) == 16);
static_assert(offsetof(MacmonyDispCapabilities, potential_edr_headroom) == 20);
static_assert(offsetof(MacmonyDispCapabilities, reference_edr_headroom) == 24);
static_assert(offsetof(MacmonyDispCapabilities, sdr_white_nits) == 28);
static_assert(offsetof(MacmonyDispCapabilities, peak_luminance_nits) == 32);
static_assert(offsetof(MacmonyDispCapabilities, max_average_nits) == 36);
static_assert(offsetof(MacmonyDispCapabilities, min_luminance_nits) == 40);
static_assert(offsetof(MacmonyDispCapabilities, backing_scale) == 44);

// Seqlock-protected shared-memory snapshot published by composer_host so
// render_service's luminance plugin (libluminance_ext.z.so) reads live host
// display capabilities with zero per-frame syscalls.
static constexpr uint32_t kMacmonyDispCapsShmMagic = 0x4D444350u; // "MDCP"
static constexpr uint32_t kMacmonyDispCapsShmVersion = 1u;
static constexpr const char* kMacmonyDispCapsShmPath = "/dev/msh/display_caps";

struct MacmonyDispCapsShm {
    uint32_t magic;
    uint32_t version;
    uint32_t seq;        // Even = stable, odd = writer in progress
    uint32_t generation; // Monotonic update counter
    MacmonyDispCapabilities caps;
};
static_assert(sizeof(MacmonyDispCapsShm) == 64, "MacmonyDispCapsShm must be 64 bytes");
static_assert(offsetof(MacmonyDispCapsShm, caps) == 16);

struct MacmonyDispFrameHeader {
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t ohos_format; // OHOS pixel format: 12=RGBA8888, 11=RGBX8888, 20=BGRA8888, 3=RGB565
    uint32_t flags;
    uint32_t pixel_bytes; // == stride * height
    uint32_t reserved[2];
};
static_assert(sizeof(MacmonyDispFrameHeader) == 32, "MacmonyDispFrameHeader must be 32 bytes");
static_assert(offsetof(MacmonyDispFrameHeader, pixel_bytes) == 20);

struct MacmonyDispVsync {
    uint64_t timestamp_ns;
};
static_assert(sizeof(MacmonyDispVsync) == 8, "MacmonyDispVsync must be 8 bytes");

struct MacmonyDispPower {
    uint32_t power_state; // 0 = on, non-zero = off
};
static_assert(sizeof(MacmonyDispPower) == 4, "MacmonyDispPower must be 4 bytes");

struct MacmonyDispResourceHeader {
    uint32_t res_id;      // Host virtio-gpu resource ID (> 0)
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t ohos_format; // 12=RGBA8888, 11=RGBX8888, 19=BGRX8888, 20=BGRA8888, 3=RGB565
    uint32_t offset;      // Byte offset within resource (usually 0)
    uint32_t flags;       // MDISP_FRAME_OPAQUE
    uint32_t reserved;    // 0
};
static_assert(sizeof(MacmonyDispResourceHeader) == 32, "MacmonyDispResourceHeader must be 32 bytes");
static_assert(offsetof(MacmonyDispResourceHeader, res_id) == 0);
static_assert(offsetof(MacmonyDispResourceHeader, stride) == 12);
static_assert(offsetof(MacmonyDispResourceHeader, offset) == 20);

static constexpr uint32_t kMacmonyDispMaxCursorDim = 512u;

struct MacmonyDispCursorHeader {
    int32_t x;            // Top-left X in guest framebuffer pixels (signed for edge clipping)
    int32_t y;            // Top-left Y in guest framebuffer pixels (signed for edge clipping)
    uint32_t width;       // Cursor texture width in pixels (<= 512)
    uint32_t height;      // Cursor texture height in pixels (<= 512)
    uint32_t stride;      // Row stride in bytes when MDISP_CURSOR_HAS_PIXELS is set
    uint32_t ohos_format; // 12=RGBA8888 or 20=BGRA8888
    uint32_t flags;       // MacmonyDispCursorFlags bitmask
    uint32_t pixel_bytes; // == stride * height when MDISP_CURSOR_HAS_PIXELS, else 0
};
static_assert(sizeof(MacmonyDispCursorHeader) == 32, "MacmonyDispCursorHeader must be 32 bytes");
static_assert(offsetof(MacmonyDispCursorHeader, x) == 0);
static_assert(offsetof(MacmonyDispCursorHeader, y) == 4);
static_assert(offsetof(MacmonyDispCursorHeader, width) == 8);
static_assert(offsetof(MacmonyDispCursorHeader, height) == 12);
static_assert(offsetof(MacmonyDispCursorHeader, stride) == 16);
static_assert(offsetof(MacmonyDispCursorHeader, ohos_format) == 20);
static_assert(offsetof(MacmonyDispCursorHeader, flags) == 24);
static_assert(offsetof(MacmonyDispCursorHeader, pixel_bytes) == 28);

// Shared-memory sideband tag written into the unused tail of a BufferHandle's
// 8 KiB metadata page (struct Meta uses 7684 bytes; offset 7936 is untouched)
// so vulkan.msh.so in render_service can hand off a virtio-gpu res_id to
// composer_host without changing HarmonyOS binder IPC or copying pixels.
static constexpr uint32_t kMacmonyResourceTagMagic = 0x4D435253u; // "MCRS"
static constexpr uint64_t kMacmonyResourceTagOffset = 7936ull;
static constexpr uint32_t kMacmonyClientTargetMagic = 0x4D434642u; // "MCFB"
static constexpr uint64_t kMacmonyClientTargetOffset = 7968ull;
// Note: offset 8000..8031 holds MacmonyVideoResourceTag ("MVRT") in vsock_video.h.
static constexpr uint32_t kMacmonyShadowGenMagic = 0x4D534847u; // "MSHG"
static constexpr uint64_t kMacmonyShadowGenOffset = 8032ull;
static constexpr uint32_t kMacmonyHdrMetaMagic = 0x4D484452u; // "MHDR"
static constexpr uint64_t kMacmonyHdrMetaOffset = 8064ull;

struct MacmonyShadowGenTag {
    uint32_t magic;
    uint32_t reserved;
    uint64_t write_gen;
};
static_assert(sizeof(MacmonyShadowGenTag) == 16, "MacmonyShadowGenTag must be 16 bytes");

// Exact linear EDR gain baked into a specific BufferHandle when rendered by
// render_service (RSUniRenderThread), preventing frame-ahead SetDisplayBacklight
// updates from over-brightening an undimmed prior SDR frame.
struct MacmonyHdrMetaTag {
    uint32_t magic;
    float edr_gain;
    uint64_t generation;
};
static_assert(sizeof(MacmonyHdrMetaTag) == 16, "MacmonyHdrMetaTag must be 16 bytes");

struct MacmonyResourceTag {
    uint32_t magic;
    uint32_t res_id;
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t ohos_format;
    uint64_t generation;
};
static_assert(sizeof(MacmonyResourceTag) == 32, "MacmonyResourceTag must be 32 bytes");

static inline uint64_t mdisp_resource_tag_file_offset(uint64_t pixel_buf_size) {
    return ((pixel_buf_size + 4095ull) & ~4095ull) + kMacmonyResourceTagOffset;
}

static inline uint32_t mdisp_encode_edr_gain(float gain) {
    uint32_t bits = 0u;
    memcpy(&bits, &gain, sizeof(bits));
    return bits;
}

static inline bool mdisp_is_finite_f32(float v) {
    uint32_t bits = 0u;
    memcpy(&bits, &v, sizeof(bits));
    return (bits & 0x7F800000u) != 0x7F800000u;
}

// HarmonyOS render_service computes SDRBrightnessRatio in gamma-2.2 encoded
// space: ratio = pow(sdrNits / displayNits, 1 / 2.2), and dims SDR layers by
// multiplying encoded RGB by ratio. Recover the true linear EDR gain
// (displayNits / sdrNits) = pow(1 / ratio, 2.2).
static inline float mdisp_sdr_ratio_to_linear_edr_gain(float ratio) {
    if (!mdisp_is_finite_f32(ratio) || ratio <= 0.05f || ratio >= 0.999f) {
        return 0.0f;
    }
    float gain = powf(1.0f / ratio, 2.2f);
    if (!mdisp_is_finite_f32(gain) || gain <= 1.001f) {
        return 0.0f;
    }
    if (gain > 16.0f) {
        gain = 16.0f;
    }
    return gain;
}

// Frame-locked HDR backlight level encoding shared between libluminance_ext
// (GetNewHdrLuminance -> SetScreenBacklight) and composer_host
// (SetDisplayBacklight). Tagged with upper-16-bit magic 0x4D480000 ("MH") so
// it can never collide with HarmonyOS 16-bit SDR brightness levels (0..65535).
static constexpr uint32_t kMacmonyHdrBacklightMagic = 0x4D480000u;
static constexpr uint32_t kMacmonyHdrBacklightMask = 0xFFFF0000u;
static constexpr uint32_t kMacmonyHdrBacklightScale = 1000u; // fixed-point milli-headroom (1000..16000)

static inline uint32_t mdisp_headroom_to_backlight_level(float headroom) {
    if (!mdisp_is_finite_f32(headroom) || headroom <= 1.0f) {
        return kMacmonyHdrBacklightMagic | kMacmonyHdrBacklightScale;
    }
    if (headroom > 16.0f) {
        headroom = 16.0f;
    }
    uint32_t milli = static_cast<uint32_t>(headroom * static_cast<float>(kMacmonyHdrBacklightScale) + 0.5f);
    if (milli < kMacmonyHdrBacklightScale) milli = kMacmonyHdrBacklightScale;
    if (milli > 16000u) milli = 16000u;
    return kMacmonyHdrBacklightMagic | milli;
}

static inline float mdisp_backlight_level_to_headroom(uint32_t level) {
    if ((level & kMacmonyHdrBacklightMask) != kMacmonyHdrBacklightMagic) {
        return 0.0f;
    }
    uint32_t milli = level & 0xFFFFu;
    if (milli < kMacmonyHdrBacklightScale || milli > 16000u) {
        return 0.0f;
    }
    return static_cast<float>(milli) / static_cast<float>(kMacmonyHdrBacklightScale);
}

static inline bool mdisp_format_supported(uint32_t ohos_format) {
    return ohos_format == 12u || ohos_format == 11u || ohos_format == 19u ||
           ohos_format == 20u || ohos_format == 3u || ohos_format == 34u ||
           ohos_format == 39u;
}

static inline uint32_t mdisp_format_bpp(uint32_t ohos_format) {
    switch (ohos_format) {
    case 3u:  return 2u;
    case 11u:
    case 12u:
    case 19u:
    case 20u:
    case 34u: return 4u;
    case 39u: return 8u;
    default:  return 0u;
    }
}

static inline bool mdisp_validate_header(const MacmonyDispHeader& h) {
    return h.magic == kMacmonyDispMagic &&
           h.version == kMacmonyDispVersion &&
           h.payload_len <= kMacmonyDispMaxPayload;
}

static inline bool mdisp_validate_frame(const MacmonyDispHeader& h, const MacmonyDispFrameHeader& f) {
    if (!mdisp_validate_header(h) || h.type != MDISP_SHOW) {
        return false;
    }
    if (f.width == 0u || f.height == 0u || !mdisp_format_supported(f.ohos_format)) {
        return false;
    }
    const uint64_t min_stride = static_cast<uint64_t>(f.width) * mdisp_format_bpp(f.ohos_format);
    if (f.stride < min_stride) {
        return false;
    }
    const uint64_t expected_pixels = static_cast<uint64_t>(f.stride) * static_cast<uint64_t>(f.height);
    if (expected_pixels != static_cast<uint64_t>(f.pixel_bytes)) {
        return false;
    }
    const uint64_t expected_payload = sizeof(MacmonyDispFrameHeader) + expected_pixels;
    if (expected_payload > kMacmonyDispMaxPayload || expected_payload != static_cast<uint64_t>(h.payload_len)) {
        return false;
    }
    return true;
}

static inline bool mdisp_validate_resource(const MacmonyDispHeader& h, const MacmonyDispResourceHeader& r) {
    if (!mdisp_validate_header(h) || h.type != MDISP_SHOW_RESOURCE) {
        return false;
    }
    if (h.payload_len != sizeof(MacmonyDispResourceHeader)) {
        return false;
    }
    if (r.res_id == 0u || r.width == 0u || r.height == 0u || !mdisp_format_supported(r.ohos_format)) {
        return false;
    }
    const uint64_t min_stride = static_cast<uint64_t>(r.width) * mdisp_format_bpp(r.ohos_format);
    if (r.stride < min_stride) {
        return false;
    }
    return true;
}

static inline bool mdisp_validate_resize(const MacmonyDispHeader& h, const MacmonyDispResize& r) {
    if (!mdisp_validate_header(h) || h.type != MDISP_RESIZE) {
        return false;
    }
    if (h.payload_len != sizeof(MacmonyDispResize)) {
        return false;
    }
    if (r.width < 320u || r.width > 7680u || r.height < 240u || r.height > 4320u) {
        return false;
    }
    if (r.hz < 15u || r.hz > 240u) {
        return false;
    }
    if (r.dpi != 0u && (r.dpi < 72u || r.dpi > 640u)) {
        return false;
    }
    return true;
}

static inline bool mdisp_validate_capabilities(const MacmonyDispHeader& h, const MacmonyDispCapabilities& c) {
    if (!mdisp_validate_header(h) || h.type != MDISP_DISPLAY_CAPS) {
        return false;
    }
    if (h.payload_len != sizeof(MacmonyDispCapabilities)) {
        return false;
    }
    if (c.max_refresh_hz > 480u || c.physical_width_mm > 5000u || c.physical_height_mm > 5000u) {
        return false;
    }
    if (!mdisp_is_finite_f32(c.current_edr_headroom) ||
        !mdisp_is_finite_f32(c.potential_edr_headroom) ||
        !mdisp_is_finite_f32(c.reference_edr_headroom) ||
        !mdisp_is_finite_f32(c.sdr_white_nits) ||
        !mdisp_is_finite_f32(c.peak_luminance_nits) ||
        !mdisp_is_finite_f32(c.max_average_nits) ||
        !mdisp_is_finite_f32(c.min_luminance_nits) ||
        !mdisp_is_finite_f32(c.backing_scale)) {
        return false;
    }
    if (c.current_edr_headroom < 1.0f || c.current_edr_headroom > 32.0f) {
        return false;
    }
    if (c.potential_edr_headroom < 1.0f || c.potential_edr_headroom > 32.0f) {
        return false;
    }
    if (c.reference_edr_headroom < 0.0f || c.reference_edr_headroom > 32.0f) {
        return false;
    }
    if (c.sdr_white_nits < 10.0f || c.sdr_white_nits > 4000.0f) {
        return false;
    }
    if (c.peak_luminance_nits < c.sdr_white_nits || c.peak_luminance_nits > 10000.0f) {
        return false;
    }
    if (c.max_average_nits < 0.0f || c.max_average_nits > 10000.0f) {
        return false;
    }
    if (c.min_luminance_nits < 0.0f || c.min_luminance_nits > 100.0f) {
        return false;
    }
    if (c.backing_scale < 0.0f || c.backing_scale > 8.0f) {
        return false;
    }
    return true;
}

static inline bool mdisp_validate_cursor(const MacmonyDispHeader& h, const MacmonyDispCursorHeader& c) {
    if (!mdisp_validate_header(h) || h.type != MDISP_CURSOR) {
        return false;
    }
    const bool has_pixels = (c.flags & MDISP_CURSOR_HAS_PIXELS) != 0u;
    if (!has_pixels) {
        if (c.pixel_bytes != 0u || h.payload_len != sizeof(MacmonyDispCursorHeader)) {
            return false;
        }
        return c.width <= kMacmonyDispMaxCursorDim && c.height <= kMacmonyDispMaxCursorDim;
    }
    if (c.width == 0u || c.height == 0u ||
        c.width > kMacmonyDispMaxCursorDim || c.height > kMacmonyDispMaxCursorDim) {
        return false;
    }
    if (c.ohos_format != 12u && c.ohos_format != 20u) {
        return false;
    }
    const uint64_t min_stride = static_cast<uint64_t>(c.width) * 4ull;
    if (c.stride < min_stride) {
        return false;
    }
    const uint64_t expected_pixels = static_cast<uint64_t>(c.stride) * static_cast<uint64_t>(c.height);
    if (expected_pixels != static_cast<uint64_t>(c.pixel_bytes)) {
        return false;
    }
    const uint64_t expected_payload = sizeof(MacmonyDispCursorHeader) + expected_pixels;
    if (expected_payload > kMacmonyDispMaxPayload || expected_payload != static_cast<uint64_t>(h.payload_len)) {
        return false;
    }
    return true;
}

static inline bool mdisp_send_all(int fd, const void* buf, size_t len) {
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

static inline bool mdisp_recv_all(int fd, void* buf, size_t len) {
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

static inline bool mdisp_drain(int fd, size_t len) {
    uint8_t scratch[512];
    size_t rem = len;
    while (rem > 0) {
        size_t chunk = rem < sizeof(scratch) ? rem : sizeof(scratch);
        if (!mdisp_recv_all(fd, scratch, chunk)) return false;
        rem -= chunk;
    }
    return true;
}
