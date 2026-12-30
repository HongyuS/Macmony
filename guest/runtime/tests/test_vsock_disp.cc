// Unit tests for the AF_VSOCK display wire protocol (drivers/display/vsock_disp.h).
#include <cmath>
#include <cstdio>
#include <cstring>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>
#include "vsock_disp.h"
#include "vsock_input.h"
#include "vsock_clip.h"

namespace {

int g_failures = 0;

#define EXPECT(cond, msg)                                                      \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg); \
            g_failures++;                                                      \
            return;                                                            \
        }                                                                      \
    } while (0)

void test_wire_encoding_le_bytes() {
    MacmonyDispHeader h = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_SHOW, 64u, 0u, 42u};
    uint8_t raw[24];
    std::memcpy(raw, &h, sizeof(raw));
    // Magic 0x4D445350 -> LE bytes 50 53 44 4D ("PSDM" in memory, "MDSP" as u32)
    EXPECT(raw[0] == 0x50 && raw[1] == 0x53 && raw[2] == 0x44 && raw[3] == 0x4D,
           "magic LE bytes mismatch");
    EXPECT(raw[4] == 1 && raw[5] == 0, "version LE bytes mismatch");
    EXPECT(raw[6] == MDISP_SHOW && raw[7] == 0, "type LE bytes mismatch");
    EXPECT(raw[8] == 64 && raw[9] == 0 && raw[10] == 0 && raw[11] == 0, "payload_len LE mismatch");
    EXPECT(raw[16] == 42 && raw[23] == 0, "seq LE mismatch");
}

void test_validation_rules() {
    MacmonyDispHeader h = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_SHOW, 32u + 16u * 4u, 0u, 1u};
    MacmonyDispFrameHeader f = {4u, 4u, 16u, 12u, MDISP_FRAME_OPAQUE, 64u, {0, 0}};
    EXPECT(mdisp_validate_frame(h, f), "valid RGBA8888 frame should pass");

    // Bad magic
    auto hb = h;
    hb.magic = 0xDEADBEEFu;
    EXPECT(!mdisp_validate_frame(hb, f), "bad magic must fail");

    // Oversized payload > 64 MiB
    hb = h;
    hb.payload_len = kMacmonyDispMaxPayload + 1u;
    EXPECT(!mdisp_validate_header(hb), "oversized payload must fail");

    // Stride smaller than width * bpp
    auto fb = f;
    fb.stride = 12u; // width=4, bpp=4 -> needs >= 16
    fb.pixel_bytes = 48u;
    hb = h;
    hb.payload_len = 32u + 48u;
    EXPECT(!mdisp_validate_frame(hb, fb), "undersized stride must fail");

    // Unsupported format
    fb = f;
    fb.ohos_format = 99u;
    EXPECT(!mdisp_validate_frame(h, fb), "unsupported ohos_format must fail");

    // Mismatched payload_len vs pixel_bytes + 32
    hb = h;
    hb.payload_len = 32u + 60u;
    EXPECT(!mdisp_validate_frame(hb, f), "payload_len mismatch must fail");
}

void test_stream_roundtrip() {
    int sp[2];
    EXPECT(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0, "socketpair failed");

    // 1. Guest -> Host: DISPLAY
    MacmonyDispHeader disp_req = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_DISPLAY, 0u, 0u, 0u};
    EXPECT(mdisp_send_all(sp[0], &disp_req, sizeof(disp_req)), "send DISPLAY");

    MacmonyDispHeader got_hdr = {};
    EXPECT(mdisp_recv_all(sp[1], &got_hdr, sizeof(got_hdr)), "recv DISPLAY");
    EXPECT(mdisp_validate_header(got_hdr) && got_hdr.type == MDISP_DISPLAY && got_hdr.payload_len == 0,
           "DISPLAY header mismatch");

    // 2. Host -> Guest: HELLO
    MacmonyDispHello hello = {1920u, 1200u, 60u, 220u};
    MacmonyDispHeader hello_hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_HELLO, sizeof(hello), 0u, 0u};
    EXPECT(mdisp_send_all(sp[1], &hello_hdr, sizeof(hello_hdr)), "send HELLO hdr");
    EXPECT(mdisp_send_all(sp[1], &hello, sizeof(hello)), "send HELLO body");

    MacmonyDispHello got_hello = {};
    EXPECT(mdisp_recv_all(sp[0], &got_hdr, sizeof(got_hdr)), "recv HELLO hdr");
    EXPECT(got_hdr.type == MDISP_HELLO && got_hdr.payload_len == sizeof(hello), "HELLO hdr mismatch");
    EXPECT(mdisp_recv_all(sp[0], &got_hello, sizeof(got_hello)), "recv HELLO body");
    EXPECT(got_hello.width == 1920 && got_hello.height == 1200 && got_hello.hz == 60 && got_hello.dpi == 220,
           "HELLO body mismatch");

    // 3. Guest -> Host: SHOW (4x2 RGBA8888, stride=16, pixels=32B)
    std::vector<uint8_t> pixels(32);
    for (size_t i = 0; i < pixels.size(); ++i) pixels[i] = static_cast<uint8_t>(i * 7 + 3);
    MacmonyDispFrameHeader fh = {4u, 2u, 16u, 12u, MDISP_FRAME_OPAQUE, 32u, {0, 0}};
    MacmonyDispHeader show_hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_SHOW,
                                  static_cast<uint32_t>(sizeof(fh) + pixels.size()), 0u, 9u};
    EXPECT(mdisp_send_all(sp[0], &show_hdr, sizeof(show_hdr)), "send SHOW hdr");
    EXPECT(mdisp_send_all(sp[0], &fh, sizeof(fh)), "send SHOW fh");
    EXPECT(mdisp_send_all(sp[0], pixels.data(), pixels.size()), "send SHOW pixels");

    MacmonyDispFrameHeader got_fh = {};
    std::vector<uint8_t> got_pixels(32);
    EXPECT(mdisp_recv_all(sp[1], &got_hdr, sizeof(got_hdr)), "recv SHOW hdr");
    EXPECT(mdisp_recv_all(sp[1], &got_fh, sizeof(got_fh)), "recv SHOW fh");
    EXPECT(mdisp_validate_frame(got_hdr, got_fh) && got_hdr.seq == 9u, "SHOW frame invalid");
    EXPECT(mdisp_recv_all(sp[1], got_pixels.data(), got_pixels.size()), "recv SHOW pixels");
    EXPECT(got_pixels == pixels, "SHOW pixel payload mismatch");

    // 4. Host -> Guest: DONE + VSYNC, Guest -> Host: POWER
    MacmonyDispHeader done_hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_DONE, 0u, 0u, 9u};
    EXPECT(mdisp_send_all(sp[1], &done_hdr, sizeof(done_hdr)), "send DONE");
    EXPECT(mdisp_recv_all(sp[0], &got_hdr, sizeof(got_hdr)), "recv DONE");
    EXPECT(got_hdr.type == MDISP_DONE && got_hdr.seq == 9u && got_hdr.payload_len == 0, "DONE mismatch");

    MacmonyDispVsync vs = {123456789ull};
    MacmonyDispHeader vs_hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_VSYNC, sizeof(vs), 0u, 0u};
    EXPECT(mdisp_send_all(sp[1], &vs_hdr, sizeof(vs_hdr)) && mdisp_send_all(sp[1], &vs, sizeof(vs)), "send VSYNC");
    MacmonyDispVsync got_vs = {};
    EXPECT(mdisp_recv_all(sp[0], &got_hdr, sizeof(got_hdr)) && mdisp_recv_all(sp[0], &got_vs, sizeof(got_vs)), "recv VSYNC");
    EXPECT(got_hdr.type == MDISP_VSYNC && got_vs.timestamp_ns == 123456789ull, "VSYNC mismatch");

    MacmonyDispPower pw = {1u};
    MacmonyDispHeader pw_hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_POWER, sizeof(pw), 0u, 0u};
    EXPECT(mdisp_send_all(sp[0], &pw_hdr, sizeof(pw_hdr)) && mdisp_send_all(sp[0], &pw, sizeof(pw)), "send POWER");
    MacmonyDispPower got_pw = {};
    EXPECT(mdisp_recv_all(sp[1], &got_hdr, sizeof(got_hdr)) && mdisp_recv_all(sp[1], &got_pw, sizeof(got_pw)), "recv POWER");
    EXPECT(got_hdr.type == MDISP_POWER && got_pw.power_state == 1u, "POWER mismatch");

    close(sp[0]);
    close(sp[1]);
}

void test_show_resource_and_input_wire() {
    // Verify MDISP_SHOW_RESOURCE validation and exact 56-byte wire roundtrip
    MacmonyDispResourceHeader rh = {42u, 1280u, 800u, 5120u, 12u, 0u, MDISP_FRAME_OPAQUE, 0u};
    MacmonyDispHeader hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_SHOW_RESOURCE,
                             sizeof(rh), 0u, 77u};
    EXPECT(mdisp_validate_resource(hdr, rh), "valid MDISP_SHOW_RESOURCE must pass");

    auto bad_r = rh;
    bad_r.res_id = 0u;
    EXPECT(!mdisp_validate_resource(hdr, bad_r), "res_id=0 must fail");
    bad_r = rh;
    bad_r.stride = 1280u * 4u - 4u;
    EXPECT(!mdisp_validate_resource(hdr, bad_r), "undersized resource stride must fail");
    auto bad_h = hdr;
    bad_h.payload_len = 64u;
    EXPECT(!mdisp_validate_resource(bad_h, rh), "wrong payload_len must fail");

    int sp[2];
    EXPECT(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0, "socketpair failed");
    EXPECT(mdisp_send_all(sp[0], &hdr, sizeof(hdr)) && mdisp_send_all(sp[0], &rh, sizeof(rh)),
           "send SHOW_RESOURCE");
    MacmonyDispHeader got_hdr = {};
    MacmonyDispResourceHeader got_rh = {};
    EXPECT(mdisp_recv_all(sp[1], &got_hdr, sizeof(got_hdr)) &&
               mdisp_recv_all(sp[1], &got_rh, sizeof(got_rh)),
           "recv SHOW_RESOURCE");
    EXPECT(mdisp_validate_resource(got_hdr, got_rh) && got_rh.res_id == 42u && got_hdr.seq == 77u,
           "SHOW_RESOURCE roundtrip mismatch");

    // Verify MacmonyResourceTag and MacmonyShadowGenTag sideband offsets stay
    // strictly past struct Meta (7684B), non-overlapping, aligned, and within 8192B
    EXPECT(kMacmonyResourceTagOffset >= 7688ull && kMacmonyResourceTagOffset + sizeof(MacmonyResourceTag) <= 8192ull,
           "MacmonyResourceTag offset out of bounds");
    EXPECT(kMacmonyShadowGenOffset >= kMacmonyResourceTagOffset + sizeof(MacmonyResourceTag) &&
               kMacmonyShadowGenOffset >= kMacmonyClientTargetOffset + sizeof(uint32_t) &&
               (kMacmonyShadowGenOffset % 16ull) == 0ull &&
               kMacmonyShadowGenOffset + sizeof(MacmonyShadowGenTag) <= 8192ull,
           "MacmonyShadowGenTag offset/alignment out of bounds");
    EXPECT(mdisp_resource_tag_file_offset(4096000ull) == 4096000ull + kMacmonyResourceTagOffset,
           "page-aligned tag offset mismatch");
    EXPECT(mdisp_resource_tag_file_offset(100ull) == 4096ull + kMacmonyResourceTagOffset,
           "unaligned tag offset mismatch");

    // Verify MDISP_SHOW_RESOURCE validation with EDR gain + HDR color spaces + HDR formats (34=RGBA1010102, 39=RGBA16F)
    EXPECT(mdisp_decode_colorspace(MDISP_FRAME_OPAQUE | mdisp_encode_colorspace(MDISP_CS_SRGB)) == MDISP_CS_SRGB,
           "sRGB colorspace decode mismatch");
    EXPECT(mdisp_decode_colorspace(MDISP_FRAME_OPAQUE | MDISP_FRAME_HAS_EDR_GAIN | mdisp_encode_colorspace(MDISP_CS_DISPLAY_P3)) == MDISP_CS_DISPLAY_P3,
           "DisplayP3 colorspace decode mismatch");
    EXPECT(mdisp_decode_colorspace(MDISP_FRAME_OPAQUE | mdisp_encode_colorspace(MDISP_CS_BT2020_HLG)) == MDISP_CS_BT2020_HLG,
           "BT2020_HLG colorspace decode mismatch");
    EXPECT(mdisp_decode_colorspace(MDISP_FRAME_OPAQUE | mdisp_encode_colorspace(MDISP_CS_BT2020_PQ)) == MDISP_CS_BT2020_PQ,
           "BT2020_PQ colorspace decode mismatch");
    EXPECT(mdisp_decode_colorspace(MDISP_FRAME_OPAQUE | mdisp_encode_colorspace(MDISP_CS_BT2020_LINEAR)) == MDISP_CS_BT2020_LINEAR,
           "BT2020_LINEAR colorspace decode mismatch");
    MacmonyDispResourceHeader rh_hdr = {
        43u, 2880u, 1800u, 2880u * 4u, 34u, 0u,
        MDISP_FRAME_OPAQUE | MDISP_FRAME_HAS_EDR_GAIN | mdisp_encode_colorspace(MDISP_CS_BT2020_HLG),
        mdisp_encode_edr_gain(3.5f)
    };
    EXPECT(mdisp_validate_resource(hdr, rh_hdr), "valid RGBA1010102 EDR resource must pass");
    MacmonyDispResourceHeader rh_f16 = {
        44u, 1280u, 800u, 1280u * 8u, 39u, 0u,
        MDISP_FRAME_OPAQUE | MDISP_FRAME_HAS_EDR_GAIN,
        mdisp_encode_edr_gain(4.0f)
    };
    EXPECT(mdisp_validate_resource(hdr, rh_f16), "valid RGBA16F EDR resource must pass");
    rh_f16.stride = 1280u * 4u;
    EXPECT(!mdisp_validate_resource(hdr, rh_f16), "RGBA16F requires >= 8 bpp stride");

    // Verify MacmonyInputPacket LE encoding and validation (including MINPUT_DEV_TOUCHPAD=4)
    MacmonyInputPacket pkt = {kMacmonyInputMagic, MINPUT_DEV_TOUCH, 3u, 0x35u, 0u, 640};
    uint8_t raw[16];
    std::memcpy(raw, &pkt, sizeof(raw));
    EXPECT(raw[0] == 0x50 && raw[1] == 0x4E && raw[2] == 0x49 && raw[3] == 0x4D,
           "MINP magic LE mismatch");
    EXPECT(minput_validate_packet(&pkt) == 1, "valid MINP packet must pass");
    pkt.device = MINPUT_DEV_TOUCHPAD;
    EXPECT(minput_validate_packet(&pkt) == 1, "MINPUT_DEV_TOUCHPAD (4) must pass");
    pkt.device = kMacmonyInputMaxDevices;
    EXPECT(minput_validate_packet(&pkt) == 0, "out-of-range input device must fail");

    close(sp[0]);
    close(sp[1]);
}

void test_resize_and_clipboard_wire() {
    // Verify MDISP_RESIZE (type=12, 16B payload) validation and roundtrip
    MacmonyDispResize rz = {1920u, 1080u, 60u, 220u};
    MacmonyDispHeader rh = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_RESIZE, sizeof(rz), 0u, 5u};
    EXPECT(mdisp_validate_resize(rh, rz), "valid MDISP_RESIZE must pass");

    auto bad_rz = rz;
    bad_rz.width = 100u;
    EXPECT(!mdisp_validate_resize(rh, bad_rz), "width < 320 must fail");
    bad_rz = rz;
    bad_rz.hz = 0u;
    EXPECT(!mdisp_validate_resize(rh, bad_rz), "hz=0 must fail");
    bad_rz = rz;
    bad_rz.dpi = 0u;
    EXPECT(mdisp_validate_resize(rh, bad_rz), "dpi=0 (keep existing) must pass");

    int sp[2];
    EXPECT(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0, "socketpair failed");
    EXPECT(mdisp_send_all(sp[0], &rh, sizeof(rh)) && mdisp_send_all(sp[0], &rz, sizeof(rz)),
           "send MDISP_RESIZE");
    MacmonyDispHeader got_rh = {};
    MacmonyDispResize got_rz = {};
    EXPECT(mdisp_recv_all(sp[1], &got_rh, sizeof(got_rh)) && mdisp_recv_all(sp[1], &got_rz, sizeof(got_rz)),
           "recv MDISP_RESIZE");
    EXPECT(mdisp_validate_resize(got_rh, got_rz) && got_rz.width == 1920u && got_rz.height == 1080u &&
               got_rz.hz == 60u && got_rz.dpi == 220u,
           "MDISP_RESIZE roundtrip mismatch");

    // Verify MCLP clipboard & IME commit wire protocol (port 5002, 16B header)
    const char* sample = "Hello HarmonyOS \xE4\xBD\xA0\xE5\xA5\xBD";
    const uint32_t sample_len = static_cast<uint32_t>(std::strlen(sample));
    MacmonyClipHeader ch = {kMacmonyClipMagic, kMacmonyClipVersion, MCLP_SET_TEXT, sample_len, 0u};
    uint8_t raw[16];
    std::memcpy(raw, &ch, sizeof(raw));
    EXPECT(raw[0] == 0x50 && raw[1] == 0x4C && raw[2] == 0x43 && raw[3] == 0x4D,
           "MCLP magic LE mismatch");
    EXPECT(mclip_validate_header(&ch) == 1, "valid MCLP_SET_TEXT must pass");

    auto bad_ch = ch;
    bad_ch.payload_len = kMacmonyClipMaxPayload + 1u;
    EXPECT(mclip_validate_header(&bad_ch) == 0, "oversized MCLP payload must fail");
    bad_ch = {kMacmonyClipMagic, kMacmonyClipVersion, MCLP_GET_TEXT, 4u, 0u};
    EXPECT(mclip_validate_header(&bad_ch) == 0, "non-zero MCLP_GET_TEXT must fail");
    bad_ch = {kMacmonyClipMagic, kMacmonyClipVersion, MCLP_ACK, 0u, 0u};
    EXPECT(mclip_validate_header(&bad_ch) == 1, "valid MCLP_ACK must pass");
    bad_ch = {kMacmonyClipMagic, kMacmonyClipVersion, MCLP_COMMIT_TEXT, sample_len, 0u};
    EXPECT(mclip_validate_header(&bad_ch) == 1, "valid MCLP_COMMIT_TEXT must pass");

    EXPECT(mclip_send_all(sp[0], &ch, sizeof(ch)) && mclip_send_all(sp[0], sample, sample_len),
           "send MCLP_SET_TEXT");
    MacmonyClipHeader got_ch = {};
    std::vector<char> got_text(sample_len + 1, '\0');
    EXPECT(mclip_recv_all(sp[1], &got_ch, sizeof(got_ch)) && mclip_validate_header(&got_ch) &&
               got_ch.type == MCLP_SET_TEXT && got_ch.payload_len == sample_len,
           "recv MCLP_SET_TEXT hdr");
    EXPECT(mclip_recv_all(sp[1], got_text.data(), sample_len) &&
               std::memcmp(got_text.data(), sample, sample_len) == 0,
           "recv MCLP_SET_TEXT payload");

    close(sp[0]);
    close(sp[1]);
}

void test_display_caps_and_edr_math() {
    // Verify MDISP_DISPLAY_CAPS (type=13, 48B payload) validation, LE layout & roundtrip
    MacmonyDispCapabilities caps = {
        MDISP_CAPS_EDR_ENABLED | MDISP_CAPS_SUPPORTS_P3 | MDISP_CAPS_SUPPORTS_HDR_EDR | MDISP_CAPS_BUILTIN,
        120u, 344u, 215u,
        4.0f, 16.0f, 0.0f,
        250.0f, 1600.0f, 1000.0f, 0.001f, 2.0f
    };
    MacmonyDispHeader hdr = {
        kMacmonyDispMagic, kMacmonyDispVersion, MDISP_DISPLAY_CAPS,
        sizeof(caps), 0u, 11u
    };
    EXPECT(mdisp_validate_capabilities(hdr, caps), "valid XDR MDISP_DISPLAY_CAPS must pass");

    // SDR display (current=1.0, peak=sdr=300, EDR_ENABLED=0) must also pass
    auto sdr_caps = caps;
    sdr_caps.flags = MDISP_CAPS_SUPPORTS_P3;
    sdr_caps.current_edr_headroom = 1.0f;
    sdr_caps.potential_edr_headroom = 1.0f;
    sdr_caps.sdr_white_nits = 300.0f;
    sdr_caps.peak_luminance_nits = 300.0f;
    sdr_caps.max_average_nits = 300.0f;
    EXPECT(mdisp_validate_capabilities(hdr, sdr_caps), "valid SDR MDISP_DISPLAY_CAPS must pass");

    // Reject invalid bounds and NaN/Inf
    auto bad = caps;
    bad.current_edr_headroom = 0.5f;
    EXPECT(!mdisp_validate_capabilities(hdr, bad), "current_edr_headroom < 1.0 must fail");
    bad = caps;
    bad.peak_luminance_nits = bad.sdr_white_nits - 1.0f;
    EXPECT(!mdisp_validate_capabilities(hdr, bad), "peak < sdr must fail");
    bad = caps;
    bad.sdr_white_nits = 5.0f;
    EXPECT(!mdisp_validate_capabilities(hdr, bad), "sdr_white_nits < 10 must fail");
    bad = caps;
    uint32_t nan_bits = 0x7FC00000u;
    std::memcpy(&bad.current_edr_headroom, &nan_bits, 4);
    EXPECT(!mdisp_validate_capabilities(hdr, bad), "NaN headroom must fail");
    auto bad_hdr = hdr;
    bad_hdr.payload_len = 32u;
    EXPECT(!mdisp_validate_capabilities(bad_hdr, caps), "wrong payload_len must fail");

    int sp[2];
    EXPECT(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0, "socketpair failed");
    EXPECT(mdisp_send_all(sp[0], &hdr, sizeof(hdr)) && mdisp_send_all(sp[0], &caps, sizeof(caps)),
           "send MDISP_DISPLAY_CAPS");
    MacmonyDispHeader got_hdr = {};
    MacmonyDispCapabilities got_caps = {};
    EXPECT(mdisp_recv_all(sp[1], &got_hdr, sizeof(got_hdr)) &&
               mdisp_recv_all(sp[1], &got_caps, sizeof(got_caps)),
           "recv MDISP_DISPLAY_CAPS");
    EXPECT(mdisp_validate_capabilities(got_hdr, got_caps) &&
               got_caps.flags == caps.flags && got_caps.max_refresh_hz == 120u &&
               got_caps.physical_width_mm == 344u && got_caps.physical_height_mm == 215u &&
               got_caps.current_edr_headroom == 4.0f && got_caps.peak_luminance_nits == 1600.0f,
           "MDISP_DISPLAY_CAPS roundtrip mismatch");
    close(sp[0]);
    close(sp[1]);

    // Verify gamma-2.2 SDRBrightnessRatio -> linear EDR gain inverse math
    EXPECT(mdisp_sdr_ratio_to_linear_edr_gain(1.0f) == 0.0f, "ratio=1.0 must yield 0 (no boost)");
    EXPECT(mdisp_sdr_ratio_to_linear_edr_gain(0.01f) == 0.0f, "ratio<=0.05 must yield 0");
    float r4 = std::pow(1.0f / 4.0f, 1.0f / 2.2f); // ~0.53252
    float g4 = mdisp_sdr_ratio_to_linear_edr_gain(r4);
    EXPECT(std::fabs(g4 - 4.0f) < 0.01f, "ratio for 4x headroom must recover 4.0x linear gain");
    float r8 = std::pow(1.0f / 8.0f, 1.0f / 2.2f); // ~0.38862
    float g8 = mdisp_sdr_ratio_to_linear_edr_gain(r8);
    EXPECT(std::fabs(g8 - 8.0f) < 0.02f, "ratio for 8x headroom must recover 8.0x linear gain");

    // Verify HDR backlight level <-> headroom roundtrip (disjoint from all 0..65535 SDR levels)
    EXPECT(mdisp_backlight_level_to_headroom(255u) == 0.0f, "SDR backlight 255 must not decode as HDR headroom");
    EXPECT(mdisp_backlight_level_to_headroom(11363u) == 0.0f, "16-bit SDR backlight 11363 must not decode as HDR headroom");
    EXPECT(mdisp_backlight_level_to_headroom(65535u) == 0.0f, "16-bit SDR backlight 65535 must not decode as HDR headroom");
    EXPECT(mdisp_headroom_to_backlight_level(1.0f) == (kMacmonyHdrBacklightMagic | 1000u), "1.0x headroom must map to tagged 1000");
    uint32_t lvl4 = mdisp_headroom_to_backlight_level(4.0f);
    EXPECT(std::fabs(mdisp_backlight_level_to_headroom(lvl4) - 4.0f) < 0.001f, "4.0x backlight level roundtrip mismatch");
    uint32_t lvl8 = mdisp_headroom_to_backlight_level(8.0f);
    EXPECT(std::fabs(mdisp_backlight_level_to_headroom(lvl8) - 8.0f) < 0.001f, "8.0x backlight level roundtrip mismatch");

    // Verify MacmonyHdrMetaTag offset stays non-overlapping after ShadowGenTag (8032..8047) and within 8192B
    EXPECT(kMacmonyHdrMetaOffset >= kMacmonyShadowGenOffset + sizeof(MacmonyShadowGenTag) &&
               (kMacmonyHdrMetaOffset % 16ull) == 0ull &&
               kMacmonyHdrMetaOffset + sizeof(MacmonyHdrMetaTag) <= 8192ull,
           "MacmonyHdrMetaTag offset/alignment out of bounds");
    // Logical viewport size packing in MacmonyDispHeader.flags
    const uint32_t packed = mdisp_pack_logical_size(3456u, 2056u);
    EXPECT(packed == ((2056u << 16) | 3456u), "logical size pack bit layout");
    uint32_t uw = 0u, uh = 0u;
    mdisp_unpack_logical_size(packed, MDISP_FRAME_OPAQUE | MDISP_FRAME_HAS_LOGICAL_SIZE,
                              3456u, 2160u, uw, uh);
    EXPECT(uw == 3456u && uh == 2056u, "logical size unpack with flag");
    mdisp_unpack_logical_size(packed, MDISP_FRAME_OPAQUE, 3456u, 2160u, uw, uh);
    EXPECT(uw == 3456u && uh == 2160u, "logical size fallback without flag");
    mdisp_unpack_logical_size(0u, MDISP_FRAME_OPAQUE | MDISP_FRAME_HAS_LOGICAL_SIZE,
                              3456u, 2160u, uw, uh);
    EXPECT(uw == 3456u && uh == 2160u, "logical size fallback on zero payload");
    EXPECT(mdisp_pack_logical_size(0u, 1080u) == 0u, "zero width must pack to 0");
    EXPECT(mdisp_pack_logical_size(70000u, 1080u) == 0u, "overflow width must pack to 0");
}

void test_cursor_wire() {
    // 1. Move-only update (32B header, 0 pixel bytes)
    MacmonyDispCursorHeader mv = {-4, 120, 64u, 64u, 0u, 0u, MDISP_CURSOR_VISIBLE | MDISP_CURSOR_PREMULTIPLIED, 0u};
    MacmonyDispHeader mv_hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_CURSOR, sizeof(mv), 0u, 0u};
    EXPECT(mdisp_validate_cursor(mv_hdr, mv), "valid move-only MDISP_CURSOR must pass");

    // 2. Hide update (flags=0, 0 pixel bytes)
    MacmonyDispCursorHeader hide = {0, 0, 0u, 0u, 0u, 0u, 0u, 0u};
    EXPECT(mdisp_validate_cursor(mv_hdr, hide), "valid hide MDISP_CURSOR must pass");

    // 3. Bitmap update (4x4 RGBA8888, 64 pixel bytes)
    std::vector<uint8_t> px(64, 0xAAu);
    MacmonyDispCursorHeader bmp = {100, 200, 4u, 4u, 16u, 12u,
                                   MDISP_CURSOR_VISIBLE | MDISP_CURSOR_HAS_PIXELS | MDISP_CURSOR_PREMULTIPLIED,
                                   64u};
    MacmonyDispHeader bmp_hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_CURSOR,
                                 static_cast<uint32_t>(sizeof(bmp) + px.size()), 0u, 0u};
    EXPECT(mdisp_validate_cursor(bmp_hdr, bmp), "valid bitmap MDISP_CURSOR must pass");

    // Reject oversized dims, bad format, mismatched pixel_bytes
    auto bad = bmp;
    bad.width = kMacmonyDispMaxCursorDim + 1u;
    EXPECT(!mdisp_validate_cursor(bmp_hdr, bad), "cursor width > 512 must fail");
    bad = bmp;
    bad.ohos_format = 34u;
    EXPECT(!mdisp_validate_cursor(bmp_hdr, bad), "unsupported cursor format must fail");
    bad = mv;
    bad.pixel_bytes = 16u;
    EXPECT(!mdisp_validate_cursor(mv_hdr, bad), "move-only cursor with non-zero pixel_bytes must fail");

    int sp[2];
    EXPECT(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0, "socketpair failed");
    EXPECT(mdisp_send_all(sp[0], &bmp_hdr, sizeof(bmp_hdr)) &&
               mdisp_send_all(sp[0], &bmp, sizeof(bmp)) &&
               mdisp_send_all(sp[0], px.data(), px.size()),
           "send MDISP_CURSOR bitmap");
    MacmonyDispHeader got_h = {};
    MacmonyDispCursorHeader got_c = {};
    std::vector<uint8_t> got_px(64, 0u);
    EXPECT(mdisp_recv_all(sp[1], &got_h, sizeof(got_h)) &&
               mdisp_recv_all(sp[1], &got_c, sizeof(got_c)) &&
               mdisp_validate_cursor(got_h, got_c) &&
               mdisp_recv_all(sp[1], got_px.data(), got_px.size()) &&
               got_px == px && got_c.x == 100 && got_c.y == 200,
           "MDISP_CURSOR bitmap roundtrip mismatch");
    close(sp[0]);
    close(sp[1]);
}

void test_rich_clipboard_v2_wire() {
    MacmonyClipHeader h = {kMacmonyClipMagic, kMacmonyClipVersion, MCLP_SET_IMAGE, 1024u, 0u};
    EXPECT(mclip_validate_header(&h) == 1, "MCLP_SET_IMAGE valid");
    h.payload_len = kMacmonyClipMaxPayload;
    EXPECT(mclip_validate_header(&h) == 1, "MCLP_SET_IMAGE 16 MiB valid");
    h.payload_len = kMacmonyClipMaxPayload + 1u;
    EXPECT(mclip_validate_header(&h) == 0, "MCLP_SET_IMAGE >16 MiB rejected");

    h.type = MCLP_GET_IMAGE; h.payload_len = 0u;
    EXPECT(mclip_validate_header(&h) == 1, "MCLP_GET_IMAGE 0B valid");
    h.payload_len = 1u;
    EXPECT(mclip_validate_header(&h) == 0, "MCLP_GET_IMAGE non-zero rejected");

    h.type = MCLP_GET_HTML; h.payload_len = 0u;
    EXPECT(mclip_validate_header(&h) == 1, "MCLP_GET_HTML 0B valid");
    h.payload_len = 8u;
    EXPECT(mclip_validate_header(&h) == 0, "MCLP_GET_HTML non-zero rejected");

    h.type = MCLP_SET_HTML; h.payload_len = 0u;
    EXPECT(mclip_validate_header(&h) == 1, "MCLP_SET_HTML 0B empty reply valid");
    h.payload_len = 4u;
    EXPECT(mclip_validate_header(&h) == 0, "MCLP_SET_HTML truncated header rejected");
    h.payload_len = 8u;
    EXPECT(mclip_validate_header(&h) == 1, "MCLP_SET_HTML 8B header valid");

    // HTML payload framing validation
    const char* html = "<b>Hi</b>";
    const char* plain = "Hi";
    MacmonyClipHtmlHeader hh = {(uint32_t)std::strlen(html), (uint32_t)std::strlen(plain)};
    std::vector<uint8_t> buf(sizeof(hh) + hh.html_len + hh.plain_len);
    std::memcpy(buf.data(), &hh, sizeof(hh));
    std::memcpy(buf.data() + sizeof(hh), html, hh.html_len);
    std::memcpy(buf.data() + sizeof(hh) + hh.html_len, plain, hh.plain_len);
    uint32_t got_hl = 0, got_pl = 0;
    EXPECT(mclip_validate_html_payload(buf.data(), (uint32_t)buf.size(), &got_hl, &got_pl) == 1 &&
           got_hl == hh.html_len && got_pl == hh.plain_len, "valid HTML payload");
    EXPECT(mclip_validate_html_payload(buf.data(), (uint32_t)buf.size() - 1u, &got_hl, &got_pl) == 0,
           "length mismatch HTML payload rejected");
    EXPECT(mclip_fnv1a64(MCLP_SET_HTML, buf.data(), buf.size()) !=
           mclip_fnv1a64(MCLP_SET_IMAGE, buf.data(), buf.size()),
           "FNV-1a hash must domain-separate by packet type");
}

} // namespace

int main() {
    test_wire_encoding_le_bytes();
    test_validation_rules();
    test_stream_roundtrip();
    test_show_resource_and_input_wire();
    test_resize_and_clipboard_wire();
    test_display_caps_and_edr_math();
    test_cursor_wire();
    test_rich_clipboard_v2_wire();
    if (g_failures == 0) {
        std::printf("PASS: all 8 AF_VSOCK display, caps, cursor, input, resize & rich clipboard wire protocol test suites passed\n");
        return 0;
    }
    std::fprintf(stderr, "FAIL: %d assertion(s) failed\n", g_failures);
    return 1;
}
