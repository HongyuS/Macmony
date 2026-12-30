// HarmonyOS guest clipboard sync and IME text commit daemon (AF_VSOCK port 5002).
// Runs inside the msh runtime so it communicates directly with HarmonyOS
// pasteboard_service via /system/lib64/ndk/libpasteboard.so and libudmf.so,
// while connecting out to the macOS host over AF_VSOCK (VMADDR_CID_HOST = 2).
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "vsock_clip.h"

// Linux input_event (64-bit) for Ctrl+V injection into /dev/input/event2
struct LinuxInputEvent {
    int64_t tv_sec;
    int64_t tv_usec;
    uint16_t type;
    uint16_t code;
    int32_t value;
};
_Static_assert(sizeof(struct LinuxInputEvent) == 24, "LinuxInputEvent must be 24 bytes");

enum {
    kEvSyn = 0,
    kEvKey = 1,
    kSynReport = 0,
    kKeyLeftCtrl = 29,
    kKeyV = 47,
};

// OpenHarmony NDK opaque types (libpasteboard.so + libudmf.so)
typedef struct OH_Pasteboard OH_Pasteboard;
typedef struct OH_UdmfData OH_UdmfData;
typedef struct OH_UdmfRecord OH_UdmfRecord;
typedef struct OH_UdsPlainText OH_UdsPlainText;

struct OhosPasteboardApi {
    void* pb_lib;
    void* udmf_lib;
    OH_Pasteboard* pb;

    OH_Pasteboard* (*PB_Create)(void);
    void (*PB_Destroy)(OH_Pasteboard*);
    uint32_t (*PB_GetChangeCount)(OH_Pasteboard*);
    OH_UdmfData* (*PB_GetData)(OH_Pasteboard*, int*);
    int (*PB_SetData)(OH_Pasteboard*, OH_UdmfData*);
    bool (*PB_HasData)(OH_Pasteboard*);

    OH_UdmfData* (*Data_Create)(void);
    void (*Data_Destroy)(OH_UdmfData*);
    int (*Data_AddRecord)(OH_UdmfData*, OH_UdmfRecord*);
    int (*Data_GetPrimaryPlainText)(OH_UdmfData*, OH_UdsPlainText*);
    OH_UdmfRecord** (*Data_GetRecords)(OH_UdmfData*, unsigned int*);

    OH_UdmfRecord* (*Rec_Create)(void);
    void (*Rec_Destroy)(OH_UdmfRecord*);
    int (*Rec_AddPlainText)(OH_UdmfRecord*, OH_UdsPlainText*);
    int (*Rec_GetPlainText)(OH_UdmfRecord*, OH_UdsPlainText*);

    OH_UdsPlainText* (*Text_Create)(void);
    void (*Text_Destroy)(OH_UdsPlainText*);
    int (*Text_SetContent)(OH_UdsPlainText*, const char*);
    const char* (*Text_GetContent)(OH_UdsPlainText*);
};

typedef int (*HiLogPrintFn)(unsigned int, unsigned int, unsigned int, const char*, const char*, ...);
static HiLogPrintFn g_hilog_print = NULL;

static void clip_log(const char* fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    printf("%s\n", msg);
    fflush(stdout);
    if (g_hilog_print) {
        g_hilog_print(3u, 5u, 0xD001400u, "mshclip", "%{public}s", msg);
    }
}

static int pb_api_init(struct OhosPasteboardApi* api) {
    memset(api, 0, sizeof(*api));
    api->udmf_lib = dlopen("/system/lib64/ndk/libudmf.so", RTLD_NOW | RTLD_GLOBAL);
    if (!api->udmf_lib) {
        fprintf(stderr, "MACMONY_CLIPD_ERR dlopen libudmf.so: %s\n", dlerror());
        return 0;
    }
    api->pb_lib = dlopen("/system/lib64/ndk/libpasteboard.so", RTLD_NOW | RTLD_LOCAL);
    if (!api->pb_lib) {
        fprintf(stderr, "MACMONY_CLIPD_ERR dlopen libpasteboard.so: %s\n", dlerror());
        dlclose(api->udmf_lib);
        api->udmf_lib = NULL;
        return 0;
    }
    if (!g_hilog_print) {
        *(void**)(&g_hilog_print) = dlsym(RTLD_DEFAULT, "HiLogPrint");
    }

#define LOAD_SYM(lib, field, name) \
    do { \
        *(void**)(&api->field) = dlsym(api->lib, name); \
        if (!api->field) { \
            fprintf(stderr, "MACMONY_CLIPD_ERR missing symbol %s\n", name); \
            return 0; \
        } \
    } while (0)

    LOAD_SYM(pb_lib, PB_Create, "OH_Pasteboard_Create");
    LOAD_SYM(pb_lib, PB_Destroy, "OH_Pasteboard_Destroy");
    LOAD_SYM(pb_lib, PB_GetChangeCount, "OH_Pasteboard_GetChangeCount");
    LOAD_SYM(pb_lib, PB_GetData, "OH_Pasteboard_GetData");
    LOAD_SYM(pb_lib, PB_SetData, "OH_Pasteboard_SetData");
    LOAD_SYM(pb_lib, PB_HasData, "OH_Pasteboard_HasData");

    LOAD_SYM(udmf_lib, Data_Create, "OH_UdmfData_Create");
    LOAD_SYM(udmf_lib, Data_Destroy, "OH_UdmfData_Destroy");
    LOAD_SYM(udmf_lib, Data_AddRecord, "OH_UdmfData_AddRecord");
    LOAD_SYM(udmf_lib, Data_GetRecords, "OH_UdmfData_GetRecords");
    *(void**)(&api->Data_GetPrimaryPlainText) = dlsym(api->udmf_lib, "OH_UdmfData_GetPrimaryPlainText");

    LOAD_SYM(udmf_lib, Rec_Create, "OH_UdmfRecord_Create");
    LOAD_SYM(udmf_lib, Rec_Destroy, "OH_UdmfRecord_Destroy");
    LOAD_SYM(udmf_lib, Rec_AddPlainText, "OH_UdmfRecord_AddPlainText");
    LOAD_SYM(udmf_lib, Rec_GetPlainText, "OH_UdmfRecord_GetPlainText");

    LOAD_SYM(udmf_lib, Text_Create, "OH_UdsPlainText_Create");
    LOAD_SYM(udmf_lib, Text_Destroy, "OH_UdsPlainText_Destroy");
    LOAD_SYM(udmf_lib, Text_SetContent, "OH_UdsPlainText_SetContent");
    LOAD_SYM(udmf_lib, Text_GetContent, "OH_UdsPlainText_GetContent");
#undef LOAD_SYM

    api->pb = api->PB_Create();
    if (!api->pb) {
        fprintf(stderr, "MACMONY_CLIPD_ERR OH_Pasteboard_Create returned NULL\n");
        return 0;
    }
    return 1;
}

static void pb_api_destroy(struct OhosPasteboardApi* api) {
    if (api->pb && api->PB_Destroy) api->PB_Destroy(api->pb);
    api->pb = NULL;
    if (api->pb_lib) dlclose(api->pb_lib);
    if (api->udmf_lib) dlclose(api->udmf_lib);
    api->pb_lib = NULL;
    api->udmf_lib = NULL;
}

static int pb_set_text(struct OhosPasteboardApi* api, const char* text, size_t len) {
    if (!api || !api->pb || !text) return 0;
    // Ensure NUL-terminated copy for UDMF C API.
    char* nul = (char*)malloc(len + 1);
    if (!nul) return 0;
    if (len > 0) memcpy(nul, text, len);
    nul[len] = '\0';

    OH_UdsPlainText* pt = api->Text_Create();
    OH_UdmfRecord* rec = api->Rec_Create();
    OH_UdmfData* data = api->Data_Create();
    int r1 = -999, r2 = -999, r3 = -999, r4 = -999;
    int ok = 0;
    if (pt && rec && data) {
        r1 = api->Text_SetContent(pt, nul);
        if (r1 == 0) r2 = api->Rec_AddPlainText(rec, pt);
        if (r2 == 0) r3 = api->Data_AddRecord(data, rec);
        if (r3 == 0) r4 = api->PB_SetData(api->pb, data);
        if (r4 == 0) ok = 1;
    }
    if (!ok) {
        clip_log("MACMONY_CLIPD_WARN pb_set_text failed r1=%d r2=%d r3=%d r4=%d", r1, r2, r3, r4);
    }
    if (data) api->Data_Destroy(data);
    if (rec) api->Rec_Destroy(rec);
    if (pt) api->Text_Destroy(pt);
    free(nul);
    return ok;
}

// Returns heap-allocated NUL-terminated UTF-8 string (caller frees), or NULL if empty/unavailable.
static char* pb_get_text(struct OhosPasteboardApi* api, size_t* out_len) {
    if (out_len) *out_len = 0;
    if (!api || !api->pb) return NULL;
    int status = -999;
    OH_UdmfData* data = api->PB_GetData(api->pb, &status);
    if (!data || status != 0) {
        if (status != 0) {
            clip_log("MACMONY_CLIPD_WARN pb_get_text status=%d", status);
        }
        if (data) api->Data_Destroy(data);
        return NULL;
    }

    char* result = NULL;
    OH_UdsPlainText* pt = api->Text_Create();
    if (pt) {
        int got = 0;
        if (api->Data_GetPrimaryPlainText && api->Data_GetPrimaryPlainText(data, pt) == 0) {
            got = 1;
        } else {
            unsigned int count = 0;
            OH_UdmfRecord** recs = api->Data_GetRecords(data, &count);
            if (recs && count > 0 && recs[0] && api->Rec_GetPlainText(recs[0], pt) == 0) {
                got = 1;
            }
        }
        if (got) {
            const char* content = api->Text_GetContent(pt);
            if (content) {
                size_t len = strlen(content);
                if (len > kMacmonyClipMaxPayload) len = kMacmonyClipMaxPayload;
                result = (char*)malloc(len + 1);
                if (result) {
                    memcpy(result, content, len);
                    result[len] = '\0';
                    if (out_len) *out_len = len;
                }
            }
        }
        api->Text_Destroy(pt);
    }
    api->Data_Destroy(data);
    return result;
}

static int inject_ctrl_v(int kbd_fd) {
    if (kbd_fd < 0) return 0;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    const int64_t sec = (int64_t)ts.tv_sec;
    const int64_t usec = (int64_t)(ts.tv_nsec / 1000);

    struct LinuxInputEvent evs[8] = {
        { sec, usec, kEvKey, kKeyLeftCtrl, 1 },
        { sec, usec, kEvSyn, kSynReport, 0 },
        { sec, usec, kEvKey, kKeyV, 1 },
        { sec, usec, kEvSyn, kSynReport, 0 },
        { sec, usec, kEvKey, kKeyV, 0 },
        { sec, usec, kEvSyn, kSynReport, 0 },
        { sec, usec, kEvKey, kKeyLeftCtrl, 0 },
        { sec, usec, kEvSyn, kSynReport, 0 },
    };
    const uint8_t* p = (const uint8_t*)evs;
    size_t rem = sizeof(evs);
    while (rem > 0) {
        ssize_t w = write(kbd_fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        p += w;
        rem -= (size_t)w;
    }
    return 1;
}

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

static int send_packet(int sock, uint16_t type, uint32_t flags, const void* payload, uint32_t len) {
    struct MacmonyClipHeader hdr;
    hdr.magic = kMacmonyClipMagic;
    hdr.version = kMacmonyClipVersion;
    hdr.type = type;
    hdr.payload_len = len;
    hdr.flags = flags;
    if (!mclip_send_all(sock, &hdr, sizeof(hdr))) return 0;
    if (len > 0 && payload && !mclip_send_all(sock, payload, len)) return 0;
    return 1;
}

static int run_selftest_ohos(void) {
    struct OhosPasteboardApi api;
    if (!pb_api_init(&api)) return 1;
    const char* probe = "macmony-ohos-pasteboard-selftest-你好";
    if (!pb_set_text(&api, probe, strlen(probe))) {
        fprintf(stderr, "MACMONY_CLIPD_ERR OH_Pasteboard_SetData failed\n");
        pb_api_destroy(&api);
        return 1;
    }
    size_t got_len = 0;
    char* got = pb_get_text(&api, &got_len);
    int ok = got && got_len == strlen(probe) && memcmp(got, probe, got_len) == 0;
    printf("OHOS_PASTEBOARD_SELFTEST=%s len=%zu\n", ok ? "PASS" : "FAIL", got_len);
    fflush(stdout);
    free(got);
    pb_api_destroy(&api);
    return ok ? 0 : 1;
}

static int run_smoke_vsock(uint32_t port) {
    int sock = -1;
    for (int i = 0; i < 30 && sock < 0; ++i) {
        sock = connect_host_vsock(port);
        if (sock < 0) usleep(100000);
    }
    if (sock < 0) {
        printf("CLIPBOARD_H2G=FAIL reason=vsock_connect_failed port=%u errno=%d\n", (unsigned)port, errno);
        printf("CLIPBOARD_G2H=FAIL reason=vsock_connect_failed\n");
        fflush(stdout);
        return 1;
    }

    int h2g_ok = 0;
    int g2h_ok = 0;
    int ime_ok = 0;
    char saved[256];
    snprintf(saved, sizeof(saved), "macmony-clip-smoke-%d", (int)getpid());

    // Step 1 (G2H): Push a unique token to host clipboard and wait for MCLP_ACK(0).
    if (send_packet(sock, MCLP_SET_TEXT, 0u, saved, (uint32_t)strlen(saved))) {
        for (int tries = 0; tries < 4 && !g2h_ok; ++tries) {
            struct pollfd pfd = { sock, POLLIN, 0 };
            if (poll(&pfd, 1, 2000) <= 0 || !(pfd.revents & POLLIN)) break;
            struct MacmonyClipHeader hdr;
            if (!mclip_recv_all(sock, &hdr, sizeof(hdr)) || !mclip_validate_header(&hdr)) break;
            if (hdr.type == MCLP_ACK && hdr.flags == 0u) {
                g2h_ok = 1;
            } else if (hdr.type == MCLP_SET_TEXT || hdr.type == MCLP_COMMIT_TEXT) {
                char* buf = (char*)malloc(hdr.payload_len + 1);
                if (buf && (hdr.payload_len == 0 || mclip_recv_all(sock, buf, hdr.payload_len))) {
                    buf[hdr.payload_len] = '\0';
                    if (hdr.payload_len > 0) {
                        h2g_ok = 1;
                        if (hdr.type == MCLP_COMMIT_TEXT) ime_ok = 1;
                        snprintf(saved, sizeof(saved), "%.*s", (int)sizeof(saved) - 1, buf);
                    }
                    send_packet(sock, MCLP_ACK, 0u, NULL, 0u);
                }
                free(buf);
            } else if (hdr.type == MCLP_GET_TEXT) {
                send_packet(sock, MCLP_SET_TEXT, 0u, saved, (uint32_t)strlen(saved));
            }
        }
    }

    // Step 2 (H2G): Request current host clipboard text back via MCLP_GET_TEXT.
    if (!h2g_ok && send_packet(sock, MCLP_GET_TEXT, 0u, NULL, 0u)) {
        for (int tries = 0; tries < 4 && !h2g_ok; ++tries) {
            struct pollfd pfd = { sock, POLLIN, 0 };
            if (poll(&pfd, 1, 2000) <= 0 || !(pfd.revents & POLLIN)) break;
            struct MacmonyClipHeader hdr;
            if (!mclip_recv_all(sock, &hdr, sizeof(hdr)) || !mclip_validate_header(&hdr)) break;
            if (hdr.type == MCLP_SET_TEXT || hdr.type == MCLP_COMMIT_TEXT) {
                char* buf = (char*)malloc(hdr.payload_len + 1);
                if (buf && (hdr.payload_len == 0 || mclip_recv_all(sock, buf, hdr.payload_len))) {
                    buf[hdr.payload_len] = '\0';
                    if (hdr.payload_len > 0) {
                        h2g_ok = 1;
                        if (hdr.type == MCLP_COMMIT_TEXT) ime_ok = 1;
                        printf("CLIPBOARD_H2G_TEXT=%s\n", buf);
                    }
                }
                free(buf);
            } else if (hdr.type == MCLP_GET_TEXT) {
                send_packet(sock, MCLP_SET_TEXT, 0u, saved, (uint32_t)strlen(saved));
            } else if (hdr.type == MCLP_ACK) {
                if (hdr.flags == 0u) g2h_ok = 1;
            }
        }
    }

    close(sock);
    printf("CLIPBOARD_H2G=%s\n", h2g_ok ? "PASS" : "FAIL");
    printf("CLIPBOARD_G2H=%s\n", g2h_ok ? "PASS" : "FAIL");
    if (ime_ok) printf("INPUT_IME=PASS\n");
    fflush(stdout);
    return (h2g_ok && g2h_ok) ? 0 : 1;
}

int main(int argc, char** argv) {
    signal(SIGPIPE, SIG_IGN);

    uint32_t port = kMacmonyClipDefaultPort;
    const char* env_port = getenv("MACMONY_CLIP_VSOCK_PORT");
    if (env_port && env_port[0]) {
        unsigned long parsed = strtoul(env_port, NULL, 10);
        if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
    }

    int selftest_ohos = 0;
    int smoke_vsock = 0;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--port") && i + 1 < argc) {
            unsigned long parsed = strtoul(argv[++i], NULL, 10);
            if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
        } else if (!strcmp(argv[i], "--selftest-ohos")) {
            selftest_ohos = 1;
        } else if (!strcmp(argv[i], "--smoke-vsock")) {
            smoke_vsock = 1;
        }
    }

    if (selftest_ohos) return run_selftest_ohos();
    if (smoke_vsock) return run_smoke_vsock(port);

    struct OhosPasteboardApi api;
    int pb_ready = 0;
    for (int i = 0; i < 60 && !pb_ready; ++i) {
        if (pb_api_init(&api)) {
            pb_ready = 1;
            break;
        }
        usleep(500000);
    }
    if (!pb_ready) {
        fprintf(stderr, "MACMONY_CLIPD_ERR failed to initialize HarmonyOS pasteboard API\n");
        return 1;
    }

    int kbd_fd = open("/dev/input/event2", O_RDWR | O_NONBLOCK | O_CLOEXEC);
    char* last_synced = NULL;
    size_t last_synced_len = 0;
    uint32_t last_change_count = api.PB_GetChangeCount(api.pb);
    int connected_once = 0;

    for (;;) {
        int sock = connect_host_vsock(port);
        if (sock < 0) {
            usleep(250000);
            continue;
        }
        if (!connected_once) {
            connected_once = 1;
            clip_log("MACMONY_CLIPD_READY port=%u kbd_fd=%d change_count=%u",
                     (unsigned)port, kbd_fd, (unsigned)last_change_count);
        }

        for (;;) {
            struct pollfd pfd = { sock, POLLIN, 0 };
            int pr = poll(&pfd, 1, 250);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (pr > 0) {
                if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) break;
                if (pfd.revents & POLLIN) {
                    struct MacmonyClipHeader hdr;
                    if (!mclip_recv_all(sock, &hdr, sizeof(hdr))) break;
                    if (!mclip_validate_header(&hdr)) {
                        fprintf(stderr, "MACMONY_CLIPD_WARN bad header magic=0x%x ver=%u type=%u len=%u\n",
                                (unsigned)hdr.magic, (unsigned)hdr.version, (unsigned)hdr.type, (unsigned)hdr.payload_len);
                        break;
                    }

                    if (hdr.type == MCLP_SET_TEXT || hdr.type == MCLP_COMMIT_TEXT) {
                        char* text = (char*)malloc(hdr.payload_len + 1);
                        if (!text) {
                            mclip_drain(sock, hdr.payload_len);
                            send_packet(sock, MCLP_ACK, 1u, NULL, 0u);
                            continue;
                        }
                        if (hdr.payload_len > 0 && !mclip_recv_all(sock, text, hdr.payload_len)) {
                            free(text);
                            break;
                        }
                        text[hdr.payload_len] = '\0';

                        int ok = pb_set_text(&api, text, hdr.payload_len);
                        if (ok) {
                            free(last_synced);
                            last_synced = text;
                            last_synced_len = hdr.payload_len;
                            last_change_count = api.PB_GetChangeCount(api.pb);
                            if (hdr.type == MCLP_COMMIT_TEXT) {
                                // Brief yield so pasteboard_service commits before Ctrl+V.
                                usleep(15000);
                                int pasted = inject_ctrl_v(kbd_fd);
                                clip_log("INPUT_IME=%s bytes=%u", pasted ? "PASS" : "FAIL", (unsigned)hdr.payload_len);
                                ok = pasted;
                            } else {
                                clip_log("CLIPBOARD_H2G=PASS bytes=%u", (unsigned)hdr.payload_len);
                            }
                        } else {
                            free(text);
                        }
                        if (!send_packet(sock, MCLP_ACK, ok ? 0u : 1u, NULL, 0u)) break;
                    } else if (hdr.type == MCLP_GET_TEXT) {
                        size_t cur_len = 0;
                        char* cur = pb_get_text(&api, &cur_len);
                        int sent = send_packet(sock, MCLP_SET_TEXT, 0u, cur ? cur : "", (uint32_t)cur_len);
                        if (sent && cur_len > 0) {
                            clip_log("CLIPBOARD_G2H=PASS bytes=%zu", cur_len);
                        }
                        free(cur);
                        if (!sent) break;
                    } else if (hdr.type == MCLP_ACK) {
                        // Ack from host for our G2H push.
                    }
                }
            }

            // Poll HarmonyOS pasteboard for guest-originated clipboard updates.
            uint32_t cur_count = api.PB_GetChangeCount(api.pb);
            if (cur_count != last_change_count) {
                last_change_count = cur_count;
                size_t cur_len = 0;
                char* cur = pb_get_text(&api, &cur_len);
                if (cur && cur_len > 0) {
                    int same = last_synced && last_synced_len == cur_len &&
                               memcmp(last_synced, cur, cur_len) == 0;
                    if (!same) {
                        if (!send_packet(sock, MCLP_SET_TEXT, 0u, cur, (uint32_t)cur_len)) {
                            free(cur);
                            break;
                        }
                        free(last_synced);
                        last_synced = cur;
                        last_synced_len = cur_len;
                        printf("CLIPBOARD_G2H=PASS bytes=%zu\n", cur_len);
                        fflush(stdout);
                    } else {
                        free(cur);
                    }
                } else {
                    free(cur);
                }
            }
        }

        close(sock);
        usleep(250000);
    }

    if (kbd_fd >= 0) close(kbd_fd);
    free(last_synced);
    pb_api_destroy(&api);
    return 0;
}
