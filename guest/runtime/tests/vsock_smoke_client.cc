// Standalone static aarch64-linux-musl AF_VSOCK display smoke client.
// Connects from inside the Linux microVM to the macOS host MacmonyDisplay
// listener (VMADDR_CID_HOST = 2, default port 5000 / MACMONY_DISP_VSOCK_PORT),
// runs the MDSP v1 handshake (DISPLAY -> HELLO), transmits a multi-color
// gradient/checkerboard RGBA8888 test frame (SHOW -> DONE), sends POWER=0,
// and exits 0 only on full end-to-end verification.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <linux/vm_sockets.h>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>
#include "vsock_disp.h"

int main(int argc, char** argv) {
    uint32_t port = kMacmonyDispDefaultPort;
    if (argc >= 2 && argv[1][0] != '\0') {
        unsigned long parsed = std::strtoul(argv[1], nullptr, 10);
        if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = static_cast<uint32_t>(parsed);
    } else if (const char* ep = std::getenv("MACMONY_DISP_VSOCK_PORT"); ep && ep[0]) {
        unsigned long parsed = std::strtoul(ep, nullptr, 10);
        if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = static_cast<uint32_t>(parsed);
    }

    int fd = -1;
    for (int attempt = 0; attempt < 25; ++attempt) {
        fd = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            std::perror("VSOCK_SMOKE_FAIL socket(AF_VSOCK)");
            return 1;
        }
        sockaddr_vm sa = {};
        sa.svm_family = AF_VSOCK;
        sa.svm_cid = VMADDR_CID_HOST;
        sa.svm_port = port;
        if (connect(fd, reinterpret_cast<sockaddr*>(&sa), sizeof(sa)) == 0) {
            break;
        }
        int err = errno;
        close(fd);
        fd = -1;
        if (attempt == 24) {
            std::fprintf(stderr, "VSOCK_SMOKE_FAIL connect(cid=2, port=%u): %s\n",
                         port, std::strerror(err));
            return 1;
        }
        usleep(100000);
    }

    std::printf("VSOCK_CONNECTED cid=2 port=%u\n", port);
    std::fflush(stdout);

    // 1. DISPLAY -> HELLO
    MacmonyDispHeader req = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_DISPLAY, 0u, 0u, 0u};
    if (!mdisp_send_all(fd, &req, sizeof(req))) {
        std::fprintf(stderr, "VSOCK_SMOKE_FAIL send DISPLAY\n");
        close(fd);
        return 1;
    }

    MacmonyDispHeader rsp = {};
    MacmonyDispHello hello = {};
    if (!mdisp_recv_all(fd, &rsp, sizeof(rsp)) ||
        !mdisp_validate_header(rsp) ||
        rsp.type != MDISP_HELLO ||
        rsp.payload_len != sizeof(hello) ||
        !mdisp_recv_all(fd, &hello, sizeof(hello)) ||
        hello.width == 0 || hello.height == 0) {
        std::fprintf(stderr, "VSOCK_SMOKE_FAIL bad HELLO (magic=0x%x type=%u len=%u)\n",
                     rsp.magic, rsp.type, rsp.payload_len);
        close(fd);
        return 1;
    }
    std::printf("VSOCK_HELLO width=%u height=%u hz=%u dpi=%u\n",
                hello.width, hello.height, hello.hz, hello.dpi);
    std::fflush(stdout);

    // 2. Render deterministic multi-color gradient + checkerboard RGBA8888 frame
    const uint32_t w = hello.width;
    const uint32_t h = hello.height;
    const uint32_t stride = w * 4u;
    const uint32_t pixel_bytes = stride * h;
    std::vector<uint8_t> pixels(pixel_bytes);
    for (uint32_t y = 0; y < h; ++y) {
        uint8_t* row = pixels.data() + static_cast<size_t>(y) * stride;
        for (uint32_t x = 0; x < w; ++x) {
            bool checker = (((x >> 5) ^ (y >> 5)) & 1u) != 0;
            uint8_t r = static_cast<uint8_t>((x * 255u) / (w > 1 ? w - 1 : 1));
            uint8_t g = static_cast<uint8_t>((y * 255u) / (h > 1 ? h - 1 : 1));
            uint8_t b = checker ? 220u : 40u;
            row[x * 4 + 0] = r;
            row[x * 4 + 1] = g;
            row[x * 4 + 2] = b;
            row[x * 4 + 3] = 255u;
        }
    }

    MacmonyDispFrameHeader fh = {w, h, stride, 12u, MDISP_FRAME_OPAQUE, pixel_bytes, {0, 0}};
    MacmonyDispHeader show_hdr = {
        kMacmonyDispMagic, kMacmonyDispVersion, MDISP_SHOW,
        static_cast<uint32_t>(sizeof(fh) + pixel_bytes), 0u, 1u
    };
    if (!mdisp_validate_frame(show_hdr, fh) ||
        !mdisp_send_all(fd, &show_hdr, sizeof(show_hdr)) ||
        !mdisp_send_all(fd, &fh, sizeof(fh)) ||
        !mdisp_send_all(fd, pixels.data(), pixels.size())) {
        std::fprintf(stderr, "VSOCK_SMOKE_FAIL send SHOW\n");
        close(fd);
        return 1;
    }

    // 3. Wait for DONE (ignoring any interleaved VSYNC messages)
    bool got_done = false;
    uint32_t vsync_count = 0;
    for (int i = 0; i < 64 && !got_done; ++i) {
        MacmonyDispHeader h2 = {};
        if (!mdisp_recv_all(fd, &h2, sizeof(h2)) || !mdisp_validate_header(h2)) {
            std::fprintf(stderr, "VSOCK_SMOKE_FAIL recv waiting for DONE\n");
            close(fd);
            return 1;
        }
        if (h2.type == MDISP_DONE && h2.payload_len == 0 && h2.seq == 1u) {
            got_done = true;
            break;
        }
        if (h2.type == MDISP_VSYNC && h2.payload_len == sizeof(MacmonyDispVsync)) {
            MacmonyDispVsync vs = {};
            if (!mdisp_recv_all(fd, &vs, sizeof(vs))) {
                close(fd);
                return 1;
            }
            vsync_count++;
        } else if (h2.payload_len > 0) {
            if (!mdisp_drain(fd, h2.payload_len)) {
                close(fd);
                return 1;
            }
        }
    }
    if (!got_done) {
        std::fprintf(stderr, "VSOCK_SMOKE_FAIL no DONE received\n");
        close(fd);
        return 1;
    }
    std::printf("VSOCK_SHOW_DONE seq=1 vsyncs=%u\n", vsync_count);

    // 4. Send POWER=0 (on)
    MacmonyDispPower pw = {0u};
    MacmonyDispHeader pw_hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_POWER, sizeof(pw), 0u, 0u};
    if (!mdisp_send_all(fd, &pw_hdr, sizeof(pw_hdr)) || !mdisp_send_all(fd, &pw, sizeof(pw))) {
        std::fprintf(stderr, "VSOCK_SMOKE_FAIL send POWER\n");
        close(fd);
        return 1;
    }

    // Give host a brief moment to flush capture before closing socket
    usleep(200000);
    close(fd);
    std::printf("VSOCK_SMOKE_PASS\n");
    std::fflush(stdout);
    return 0;
}
