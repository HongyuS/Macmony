// Host/musl ASan+UBSan unit tests for drivers/camera/vsock_cam.h (MCAM wire protocol).
#include <cassert>
#include <cstdio>
#include <cstring>
#include <initializer_list>

#include "vsock_cam.h"

static void test_mcam_headers() {
    MacmonyCamHeader h{};
    h.magic = kMacmonyCamMagic;
    h.version = kMacmonyCamVersion;
    h.seq = 42;

    // 0-byte control messages
    for (uint16_t t : { (uint16_t)MCAM_LIST_REQ, (uint16_t)MCAM_START,
                        (uint16_t)MCAM_STOP, (uint16_t)MCAM_CLOSE, (uint16_t)MCAM_ACK }) {
        h.type = t;
        h.payload_len = 0;
        assert(mcam_validate_header(&h) == 1);
        h.payload_len = 4;
        assert(mcam_validate_header(&h) == 0);
    }

    // MCAM_LIST_RESP must be an integer multiple of 64B up to kMacmonyCamMaxDevices
    h.type = MCAM_LIST_RESP;
    h.payload_len = 0;
    assert(mcam_validate_header(&h) == 1);
    h.payload_len = sizeof(MacmonyCamInfo) * 2;
    assert(mcam_validate_header(&h) == 1);
    h.payload_len = sizeof(MacmonyCamInfo) + 1;
    assert(mcam_validate_header(&h) == 0);
    h.payload_len = sizeof(MacmonyCamInfo) * (kMacmonyCamMaxDevices + 1);
    assert(mcam_validate_header(&h) == 0);

    // MCAM_OPEN & MCAM_OPEN_RESP exact 24B
    h.type = MCAM_OPEN;
    h.payload_len = sizeof(MacmonyCamOpenReq);
    assert(mcam_validate_header(&h) == 1);
    h.payload_len = 16;
    assert(mcam_validate_header(&h) == 0);

    h.type = MCAM_OPEN_RESP;
    h.payload_len = sizeof(MacmonyCamOpenResp);
    assert(mcam_validate_header(&h) == 1);

    // MCAM_SHOT exact 16B
    h.type = MCAM_SHOT;
    h.payload_len = sizeof(MacmonyCamShotReq);
    assert(mcam_validate_header(&h) == 1);
    h.payload_len = 8;
    assert(mcam_validate_header(&h) == 0);

    // MCAM_FRAME & MCAM_SHOT_RESP variable >= 24B up to 16 MiB
    h.type = MCAM_FRAME;
    h.payload_len = sizeof(MacmonyCamFrameHeader) + 1280u * 720u * 3u / 2u;
    assert(mcam_validate_header(&h) == 1);
    h.payload_len = sizeof(MacmonyCamFrameHeader) - 1;
    assert(mcam_validate_header(&h) == 0);
    h.payload_len = kMacmonyCamMaxPayload + 1;
    assert(mcam_validate_header(&h) == 0);

    // Bad magic / version / unknown type rejected
    h.type = MCAM_START;
    h.payload_len = 0;
    h.magic = 0xDEADBEEFu;
    assert(mcam_validate_header(&h) == 0);
    h.magic = kMacmonyCamMagic;
    h.version = 2;
    assert(mcam_validate_header(&h) == 0);
    h.version = kMacmonyCamVersion;
    h.type = 99;
    assert(mcam_validate_header(&h) == 0);
    std::printf("PASS test_mcam_headers\n");
}

static void test_mcam_frame_validation() {
    MacmonyCamFrameHeader fh{};
    fh.w = 1280;
    fh.h = 720;
    fh.stride = 1280;
    fh.pixfmt = MCAM_PIXFMT_NV12;
    fh.timestamp_ns = 123456789ull;
    uint32_t ok_len = (uint32_t)sizeof(fh) + 1280u * 720u * 3u / 2u;
    assert(mcam_validate_frame(&fh, ok_len) == 1);
    assert(mcam_validate_frame(&fh, ok_len - 1) == 0);
    assert(mcam_validate_frame(&fh, ok_len + 1) == 0);

    // Padded stride valid when payload matches stride * h * 3 / 2
    fh.stride = 1344;
    uint32_t pad_len = (uint32_t)sizeof(fh) + 1344u * 720u * 3u / 2u;
    assert(mcam_validate_frame(&fh, pad_len) == 1);

    // NV21 valid, JPEG rejected for streaming frame
    fh.pixfmt = MCAM_PIXFMT_NV21;
    assert(mcam_validate_frame(&fh, pad_len) == 1);
    fh.pixfmt = MCAM_PIXFMT_JPEG;
    assert(mcam_validate_frame(&fh, pad_len) == 0);

    // Odd dimensions or stride < w rejected
    fh.pixfmt = MCAM_PIXFMT_NV12;
    fh.w = 1281;
    assert(mcam_frame_pixel_bytes(fh.w, fh.h, fh.stride) == 0);
    fh.w = 1280;
    fh.stride = 1000;
    assert(mcam_frame_pixel_bytes(fh.w, fh.h, fh.stride) == 0);
    std::printf("PASS test_mcam_frame_validation\n");
}

int main() {
    test_mcam_headers();
    test_mcam_frame_validation();
    std::printf("MCAM_UNIT_TEST_PASS (2/2 suites)\n");
    return 0;
}
