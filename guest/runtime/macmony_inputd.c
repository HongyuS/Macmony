// Guest root daemon bridging host AF_VSOCK input packets (port 5001) to the
// four HarmonyOS virtual input FIFOs (<root>/dev/input/event{0..3}).
//
// Keeps all four FIFOs open O_RDWR | O_NONBLOCK so HarmonyOS mmi_service never
// receives EOF, batches incoming 16-byte MacmonyInputPacket events per device
// until EV_SYN / SYN_REPORT (type=0, code=0), and writes standard 24-byte
// Linux struct input_event frames with CLOCK_MONOTONIC timestamps.
#include <errno.h>
#include <fcntl.h>
#ifndef MACMONY_INPUTD_UNIT_TEST
#include <linux/input.h>
#include <linux/vm_sockets.h>
#endif
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#ifndef MACMONY_INPUTD_UNIT_TEST
#include <sys/prctl.h>
#endif
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "vsock_input.h"

struct DeviceClockState {
    int valid;
    uint64_t synth_us;
    uint64_t last_wall_us;
};

// Reconstruct smooth monotonic frame timestamps from host hardware NSEvent.timestamp
// deltas (100 us units in SYN_REPORT.reserved) so bursty AF_VSOCK delivery never
// compresses inter-frame dt and distorts libinput trackpad scroll velocity.
static uint64_t compute_frame_timestamp_us(struct DeviceClockState* st,
                                           uint16_t host_dt_100us,
                                           uint64_t now_mono_us) {
    if (!st || !st->valid || host_dt_100us == 0u ||
        now_mono_us < st->last_wall_us ||
        (now_mono_us - st->last_wall_us) > 250000ULL) {
        if (st) {
            st->valid = 1;
            st->synth_us = now_mono_us;
            st->last_wall_us = now_mono_us;
        }
        return now_mono_us;
    }
    uint64_t dt_us = (uint64_t)host_dt_100us * 100ULL;
    if (dt_us > 250000ULL) dt_us = 250000ULL;
    uint64_t next_us = st->synth_us + dt_us;
    if (next_us > now_mono_us + 50000ULL) {
        next_us = now_mono_us + 50000ULL;
    } else if (now_mono_us > 50000ULL && next_us < now_mono_us - 50000ULL) {
        next_us = now_mono_us - 50000ULL;
    }
    if (next_us <= st->synth_us) {
        next_us = st->synth_us + 1000ULL;
    }
    st->synth_us = next_us;
    st->last_wall_us = now_mono_us;
    return next_us;
}

#ifndef MACMONY_INPUTD_UNIT_TEST

struct LinuxInputEvent {
    int64_t tv_sec;
    int64_t tv_usec;
    uint16_t type;
    uint16_t code;
    int32_t value;
};
_Static_assert(sizeof(struct LinuxInputEvent) == 24, "LinuxInputEvent must be 24 bytes");

enum { kBatchMax = 64 };

static int connect_host_vsock(uint32_t port) {
    int s = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (s < 0) return -1;
    struct sockaddr_vm sa;
    memset(&sa, 0, sizeof(sa));
    sa.svm_family = AF_VSOCK;
    sa.svm_cid = VMADDR_CID_HOST;
    sa.svm_port = port;
    if (connect(s, (struct sockaddr*)&sa, sizeof(sa)) < 0) {
        close(s);
        return -1;
    }
    return s;
}

static void flush_device(int fifo_fd, struct LinuxInputEvent* buf, size_t* count,
                         uint16_t dev, uint16_t host_dt_100us,
                         struct DeviceClockState* clk, uint64_t* total_syncs) {
    if (*count == 0) return;
    if (fifo_fd >= 0) {
        // Stamp every event in this hardware frame with a single coherent monotonic
        // timestamp; for touchpad frames carrying host NSEvent.timestamp deltas,
        // preserve hardware cadence even when AF_VSOCK delivers multiple frames in a burst.
        struct timespec frame_ts;
        clock_gettime(CLOCK_MONOTONIC, &frame_ts);
        uint64_t now_us = (uint64_t)frame_ts.tv_sec * 1000000ULL + (uint64_t)(frame_ts.tv_nsec / 1000ll);
        uint64_t stamp_us = (dev == MINPUT_DEV_TOUCHPAD)
            ? compute_frame_timestamp_us(clk, host_dt_100us, now_us)
            : now_us;
        const int64_t sec = (int64_t)(stamp_us / 1000000ULL);
        const int64_t usec = (int64_t)(stamp_us % 1000000ULL);
        for (size_t i = 0; i < *count; i++) {
            buf[i].tv_sec = sec;
            buf[i].tv_usec = usec;
        }
        const uint8_t* p = (const uint8_t*)buf;
        size_t rem = (*count) * sizeof(struct LinuxInputEvent);
        int eagain_retries = 0;
        while (rem > 0) {
            ssize_t w = write(fifo_fd, p, rem);
            if (w < 0) {
                if (errno == EINTR) continue;
                if (errno == EAGAIN && eagain_retries++ < 25) {
                    struct pollfd pfd = { fifo_fd, POLLOUT, 0 };
                    (void)poll(&pfd, 1, 20);
                    continue;
                }
                fprintf(stderr, "MACMONY_INPUTD_WARN fifo write dev=%u rem=%zu errno=%d\n",
                        (unsigned)dev, rem, errno);
                break;
            }
            p += w;
            rem -= (size_t)w;
        }
        (*total_syncs)++;
        if (*total_syncs <= 24) {
            struct timespec now_ts;
            clock_gettime(CLOCK_MONOTONIC, &now_ts);
            unsigned long long t_ms = (unsigned long long)now_ts.tv_sec * 1000ull +
                                      (unsigned long long)(now_ts.tv_nsec / 1000000ll);
            printf("MACMONY_INPUTD_FLUSH dev=%u events=%zu total_syncs=%llu t_ms=%llu\n",
                   (unsigned)dev, *count, (unsigned long long)*total_syncs, t_ms);
            fflush(stdout);
        }
    }
    *count = 0;
}

static void spawn_acpi_power_watcher(pid_t boot_pid) {
    if (boot_pid <= 1) return;
    int gpio_fd = -1;
    char dev_path[64] = {0};
    for (int i = 0; i < 8; i++) {
        snprintf(dev_path, sizeof(dev_path), "/dev/input/event%d", i);
        int fd = open(dev_path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        char name[128] = {0};
        if (ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name) >= 0 &&
            (strstr(name, "gpio-keys") != NULL || strstr(name, "Power Button") != NULL)) {
            gpio_fd = fd;
            break;
        }
        close(fd);
    }
    if (gpio_fd < 0) return;

    pid_t pid = fork();
    if (pid != 0) {
        close(gpio_fd);
        return;
    }
    (void)prctl(PR_SET_PDEATHSIG, SIGTERM);
    struct LinuxInputEvent ev;
    for (;;) {
        ssize_t n = read(gpio_fd, &ev, sizeof(ev));
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == (ssize_t)sizeof(ev) && ev.type == EV_KEY && ev.code == KEY_POWER && ev.value == 1) {
            printf("MACMONY_ACPI_POWER_BUTTON_RECEIVED dev=%s target_pid=%d\n", dev_path, (int)boot_pid);
            fflush(stdout);
            (void)kill(boot_pid, SIGTERM);
            break;
        }
    }
    close(gpio_fd);
    _exit(0);
}

static void flush_pointer_packets(int* ptr_fd, const char* ptr_path,
                                  const struct MacmonyInputPacket* pkts, size_t count,
                                  int is_pure_move,
                                  uint64_t* total_ptr_syncs) {
    if (count == 0) return;
    if (*ptr_fd < 0) {
        *ptr_fd = open(ptr_path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    }
    if (*ptr_fd < 0) return;

    const uint8_t* p = (const uint8_t*)pkts;
    const size_t total = count * sizeof(struct MacmonyInputPacket);
    size_t rem = total;
    int eagain_retries = 0;
    while (rem > 0) {
        ssize_t w = write(*ptr_fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                // Pure pointer moves fit within PIPE_BUF (atomic all-or-nothing write):
                // drop immediately on EAGAIN so a busy pointer daemon never stalls
                // AF_VSOCK reads, keyboard, or trackpad events.
                if (is_pure_move && rem == total) break;
                if (rem == total && eagain_retries++ >= 10) break;
                // Never abandon mid-packet if a partial write already occurred.
                struct pollfd pfd = { *ptr_fd, POLLOUT, 0 };
                (void)poll(&pfd, 1, 5);
                continue;
            }
            break;
        }
        p += w;
        rem -= (size_t)w;
    }
    (*total_ptr_syncs)++;
    if (*total_ptr_syncs <= 16) {
        struct timespec now_ts;
        clock_gettime(CLOCK_MONOTONIC, &now_ts);
        unsigned long long t_ms = (unsigned long long)now_ts.tv_sec * 1000ull +
                                  (unsigned long long)(now_ts.tv_nsec / 1000000ll);
        printf("MACMONY_INPUTD_PTR_FLUSH packets=%zu total=%llu t_ms=%llu\n",
               count, (unsigned long long)*total_ptr_syncs, t_ms);
        fflush(stdout);
    }
}

int main(int argc, char** argv) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);
    spawn_acpi_power_watcher(getppid());

    const char* root = (argc >= 2) ? argv[1] : "/mnt/rootfs/root";
    uint32_t port = kMacmonyInputDefaultPort;
    const char* env_port = getenv("MACMONY_INPUT_VSOCK_PORT");
    if (env_port && env_port[0]) {
        unsigned long parsed = strtoul(env_port, NULL, 10);
        if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
    }
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--port") && i + 1 < argc) {
            unsigned long parsed = strtoul(argv[++i], NULL, 10);
            if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
        }
    }

    int dev_fds[kMacmonyInputMaxDevices];
    for (uint16_t i = 0; i < kMacmonyInputMaxDevices; i++) {
        char path[512];
        snprintf(path, sizeof(path), "%s/dev/input/event%u", root, (unsigned)i);
        dev_fds[i] = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
#ifdef F_SETPIPE_SZ
        if (dev_fds[i] >= 0) {
            (void)fcntl(dev_fds[i], F_SETPIPE_SZ, 131072);
        }
#endif
    }
    char ptr_path[512];
    snprintf(ptr_path, sizeof(ptr_path), "%s/dev/msh/pointer.fifo", root);
    int ptr_fd = open(ptr_path, O_RDWR | O_NONBLOCK | O_CLOEXEC);

    struct LinuxInputEvent batches[kMacmonyInputMaxDevices][kBatchMax];
    size_t batch_len[kMacmonyInputMaxDevices] = {0};
    struct DeviceClockState dev_clocks[kMacmonyInputMaxDevices];
    memset(dev_clocks, 0, sizeof(dev_clocks));
    struct MacmonyInputPacket mouse_raw[kBatchMax];
    size_t mouse_raw_len = 0;
    int mouse_has_abs = 0;
    uint64_t total_syncs = 0;
    uint64_t total_ptr_syncs = 0;
    int connected_once = 0;

    for (;;) {
        int sock = connect_host_vsock(port);
        if (sock < 0) {
            usleep(200000);
            continue;
        }
        if (!connected_once) {
            connected_once = 1;
            printf("MACMONY_INPUTD_READY port=%u fds=%d,%d,%d,%d,%d ptr_fd=%d\n",
                   (unsigned)port, dev_fds[0], dev_fds[1], dev_fds[2], dev_fds[3], dev_fds[4], ptr_fd);
            fflush(stdout);
        }

        uint8_t rx_buf[sizeof(struct MacmonyInputPacket) * 128];
        size_t rx_len = 0;
        struct MacmonyInputPacket coalesced_move[4];
        size_t coalesced_move_len = 0;
        int has_coalesced_move = 0;
        int mouse_has_non_move = 0;

        for (;;) {
            ssize_t rn = recv(sock, rx_buf + rx_len, sizeof(rx_buf) - rx_len, 0);
            if (rn < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (rn == 0) break;
            rx_len += (size_t)rn;
            // Opportunistically drain any already-queued AF_VSOCK bytes so bursty
            // high-rate pointer moves coalesce in one pass before hitting pointer.fifo.
            while (rx_len < sizeof(rx_buf)) {
                ssize_t extra = recv(sock, rx_buf + rx_len, sizeof(rx_buf) - rx_len, MSG_DONTWAIT);
                if (extra > 0) {
                    rx_len += (size_t)extra;
                    continue;
                }
                if (extra < 0 && errno == EINTR) continue;
                break;
            }

            size_t pos = 0;
            int bad_stream = 0;
            while (rx_len - pos >= sizeof(struct MacmonyInputPacket)) {
                struct MacmonyInputPacket pkt;
                memcpy(&pkt, rx_buf + pos, sizeof(pkt));
                pos += sizeof(pkt);
                if (!minput_validate_packet(&pkt)) {
                    fprintf(stderr, "MACMONY_INPUTD_WARN bad packet magic=0x%x dev=%u\n",
                            (unsigned)pkt.magic, (unsigned)pkt.device);
                    bad_stream = 1;
                    break;
                }
                uint16_t d = pkt.device;
                if (d == MINPUT_DEV_MOUSE) {
                    if (pkt.ev_type == EV_ABS && (pkt.ev_code == ABS_X || pkt.ev_code == ABS_Y)) {
                        mouse_has_abs = 1;
                    } else if (pkt.ev_type == EV_KEY || pkt.ev_type == EV_REL) {
                        mouse_has_non_move = 1;
                    }
                    if (mouse_raw_len < kBatchMax) {
                        mouse_raw[mouse_raw_len++] = pkt;
                    }
                }
                if (batch_len[d] >= kBatchMax) {
                    if (d == MINPUT_DEV_MOUSE && ptr_fd < 0) {
                        ptr_fd = open(ptr_path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
                    }
                    if (d == MINPUT_DEV_MOUSE && ptr_fd >= 0) {
                        if (has_coalesced_move) {
                            flush_pointer_packets(&ptr_fd, ptr_path, coalesced_move, coalesced_move_len, 1, &total_ptr_syncs);
                            has_coalesced_move = 0;
                            coalesced_move_len = 0;
                        }
                        flush_pointer_packets(&ptr_fd, ptr_path, mouse_raw, mouse_raw_len, mouse_has_abs && !mouse_has_non_move, &total_ptr_syncs);
                        mouse_raw_len = 0;
                        mouse_has_non_move = 0;
                        batch_len[d] = 0;
                    } else {
                        flush_device(dev_fds[d], batches[d], &batch_len[d], d, 0u, &dev_clocks[d], &total_syncs);
                        if (d == MINPUT_DEV_MOUSE) { mouse_raw_len = 0; mouse_has_non_move = 0; }
                    }
                }
                struct LinuxInputEvent* ev = &batches[d][batch_len[d]++];
                ev->tv_sec = 0;
                ev->tv_usec = 0;
                ev->type = pkt.ev_type;
                ev->code = pkt.ev_code;
                ev->value = pkt.ev_value;
                if (pkt.ev_type == 0u && pkt.ev_code == 0u) {
                    if (d == MINPUT_DEV_MOUSE && ptr_fd < 0) {
                        ptr_fd = open(ptr_path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
                    }
                    if (d == MINPUT_DEV_MOUSE && ptr_fd >= 0) {
                        if (mouse_has_abs && !mouse_has_non_move && mouse_raw_len <= 4) {
                            memcpy(coalesced_move, mouse_raw, mouse_raw_len * sizeof(struct MacmonyInputPacket));
                            coalesced_move_len = mouse_raw_len;
                            has_coalesced_move = 1;
                        } else {
                            if (has_coalesced_move) {
                                flush_pointer_packets(&ptr_fd, ptr_path, coalesced_move, coalesced_move_len, 1, &total_ptr_syncs);
                                has_coalesced_move = 0;
                                coalesced_move_len = 0;
                            }
                            flush_pointer_packets(&ptr_fd, ptr_path, mouse_raw, mouse_raw_len, 0, &total_ptr_syncs);
                        }
                        batch_len[d] = 0;
                    } else {
                        flush_device(dev_fds[d], batches[d], &batch_len[d], d, pkt.reserved, &dev_clocks[d], &total_syncs);
                    }
                    if (d == MINPUT_DEV_MOUSE) {
                        mouse_raw_len = 0;
                        mouse_has_abs = 0;
                        mouse_has_non_move = 0;
                    }
                }
            }
            if (has_coalesced_move) {
                flush_pointer_packets(&ptr_fd, ptr_path, coalesced_move, coalesced_move_len, 1, &total_ptr_syncs);
                has_coalesced_move = 0;
                coalesced_move_len = 0;
            }
            if (bad_stream) break;
            if (pos > 0) {
                memmove(rx_buf, rx_buf + pos, rx_len - pos);
                rx_len -= pos;
            }
        }

        for (uint16_t d = 0; d < kMacmonyInputMaxDevices; d++) {
            batch_len[d] = 0;
        }
        mouse_raw_len = 0;
        mouse_has_abs = 0;
        close(sock);
        usleep(200000);
    }
    if (ptr_fd >= 0) close(ptr_fd);
    return 0;
}
#else
#include <assert.h>
int main(void) {
    struct DeviceClockState st;
    memset(&st, 0, sizeof(st));
    // Gesture start (reserved=0) anchors to wall CLOCK_MONOTONIC.
    assert(compute_frame_timestamp_us(&st, 0u, 1000000ULL) == 1000000ULL);
    // 3 burst-delivered frames arriving 10 us apart on vsock with 8.3 ms (83 * 100 us) host cadence
    // must preserve exact 8.3 ms spacing instead of collapsing dt to 10 us.
    uint64_t t1 = compute_frame_timestamp_us(&st, 83u, 1000010ULL);
    uint64_t t2 = compute_frame_timestamp_us(&st, 83u, 1000020ULL);
    uint64_t t3 = compute_frame_timestamp_us(&st, 84u, 1000030ULL);
    assert(t1 == 1008300ULL);
    assert(t2 == 1016600ULL);
    assert(t3 == 1025000ULL);
    // Idle gap > 250 ms re-anchors cleanly to wall time.
    uint64_t t4 = compute_frame_timestamp_us(&st, 83u, 1500000ULL);
    assert(t4 == 1500000ULL);
    // Extreme drift clamps within +/- 50 ms of wall clock while staying strictly monotonic.
    uint64_t t5 = compute_frame_timestamp_us(&st, 1000u, 1501000ULL);
    assert(t5 == 1551000ULL);
    uint64_t t6 = compute_frame_timestamp_us(&st, 83u, 1501010ULL);
    assert(t6 > t5);
    printf("INPUTD_UNIT_TEST_PASS (6/6 touchpad pacing checks)\n");
    return 0;
}
#endif
