// HarmonyOS guest system ecosystem sync daemon (AF_VSOCK port 5005).
// Runs inside the msh runtime as an init.msh.cfg system_basic service so it
// can directly invoke HarmonyOS TimeServiceClient & UiAppearanceAbilityClient,
// update virtual power_supply sysfs + /dev/msh/wifi + /dev/msh/zone, trigger
// instant netlink/uevent delivery via /dev/msh/sys_sync.fifo, and bridge
// on-demand CoreLocation fixes to vendorGnssAdapter.so over /dev/msh/gnss.sock.
//
// Wire protocol: newline-delimited flat UTF-8 JSON (max 8192 bytes/line).
#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <linux/vm_sockets.h>
#endif

#include "vsock_sys.h"

#ifndef SOCK_CLOEXEC
#define SOCK_CLOEXEC 0
#endif
#ifndef SOCK_NONBLOCK
#define SOCK_NONBLOCK 0
#endif
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

typedef int (*HiLogPrintFn)(unsigned int, unsigned int, unsigned int, const char*, const char*, ...);
static HiLogPrintFn g_hilog_print = NULL;

static void sys_log(const char* fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    printf("%s\n", msg);
    fflush(stdout);
    if (g_hilog_print) {
        g_hilog_print(3u, 5u, 0xD001400u, "mshsys", "%{public}s", msg);
    }
}

static uint64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)(ts.tv_nsec / 1000000ll);
}

// ============================================================================
// Flat JSON field extractors (zero heap allocations, bounds-checked)
// ============================================================================

static const char* json_find_key(const char* json, const char* key) {
    size_t klen = strlen(key);
    const char* p = json;
    while (*p) {
        while (*p && *p != '"') p++;
        if (!*p) return NULL;
        p++; // skip opening quote
        const char* start = p;
        while (*p && *p != '"') {
            if (*p == '\\' && p[1]) p++;
            p++;
        }
        if (!*p) return NULL;
        size_t len = (size_t)(p - start);
        p++; // skip closing quote
        const char* after = p;
        while (*after == ' ' || *after == '\t' || *after == '\r' || *after == '\n') after++;
        if (*after == ':' && len == klen && memcmp(start, key, klen) == 0) {
            after++;
            while (*after == ' ' || *after == '\t' || *after == '\r' || *after == '\n') after++;
            return after;
        }
        p = after;
    }
    return NULL;
}

static int json_get_string(const char* json, const char* key, char* out, size_t out_sz) {
    if (!json || !key || !out || out_sz == 0) return 0;
    const char* v = json_find_key(json, key);
    if (!v || *v != '"') return 0;
    v++;
    size_t n = 0;
    while (*v && *v != '"') {
        char c = *v++;
        if (c == '\\') {
            if (!*v) return 0;
            char esc = *v++;
            switch (esc) {
                case '"':  c = '"';  break;
                case '\\': c = '\\'; break;
                case '/':  c = '/';  break;
                case 'n':  c = '\n'; break;
                case 'r':  c = '\r'; break;
                case 't':  c = '\t'; break;
                default:   c = esc;  break;
            }
        }
        if (n + 1 < out_sz) out[n++] = c;
    }
    if (*v != '"') return 0;
    out[n] = '\0';
    return 1;
}

static int json_get_int64(const char* json, const char* key, int64_t* out) {
    if (!json || !key || !out) return 0;
    const char* v = json_find_key(json, key);
    if (!v) return 0;
    if (!strncmp(v, "true", 4)) { *out = 1; return 1; }
    if (!strncmp(v, "false", 5)) { *out = 0; return 1; }
    if (*v != '-' && !isdigit((unsigned char)*v)) return 0;
    char* end = NULL;
    errno = 0;
    long long val = strtoll(v, &end, 10);
    if (end == v || errno == ERANGE) return 0;
    *out = (int64_t)val;
    return 1;
}

static int json_get_double(const char* json, const char* key, double* out) {
    if (!json || !key || !out) return 0;
    const char* v = json_find_key(json, key);
    if (!v) return 0;
    if (*v != '-' && *v != '+' && *v != '.' && !isdigit((unsigned char)*v)) return 0;
    char* end = NULL;
    errno = 0;
    double val = strtod(v, &end);
    if (end == v || errno == ERANGE || !isfinite(val)) return 0;
    *out = val;
    return 1;
}

// ============================================================================
// Pure normalization & formatting helpers (covered by --unit-test)
// ============================================================================

struct BatteryParams {
    int present;
    int capacity;
    char status[24]; // "Charging", "Discharging", "Full", "Not charging"
    int ac_online;
    int temp_deci_c;
    int64_t voltage_uv;
    int64_t current_ua;
    int64_t charge_now_uah;
};

static void normalize_battery(int present, int capacity, const char* status_in,
                              int ac, int temp_deci_c, int voltage_mv,
                              struct BatteryParams* out) {
    memset(out, 0, sizeof(*out));
    // Always expose present=1 to HarmonyOS battery_host so MateBook Pro SystemUI
    // stays healthy; Desktop Macs (present==0) report fixed 100% Full / AC online.
    out->present = 1;
    if (!present) {
        out->capacity = 100;
        snprintf(out->status, sizeof(out->status), "Full");
        out->ac_online = 1;
        out->temp_deci_c = 250;
        out->voltage_uv = 4200000;
        out->current_ua = 0;
        out->charge_now_uah = 4000000;
        return;
    }

    // Clamp capacity >= 2% so HarmonyOS battery_config.json (soc.shutdown=1)
    // never abruptly powers off the VM before macOS hibernates.
    if (capacity < 2) capacity = 2;
    if (capacity > 100) capacity = 100;
    out->capacity = capacity;
    out->ac_online = ac ? 1 : 0;

    if (status_in && (!strcasecmp(status_in, "charging"))) {
        snprintf(out->status, sizeof(out->status), "Charging");
        out->current_ua = 1500000;
    } else if (status_in && (!strcasecmp(status_in, "full"))) {
        snprintf(out->status, sizeof(out->status), "Full");
        out->current_ua = 0;
    } else if (status_in && (!strcasecmp(status_in, "not_charging") || !strcasecmp(status_in, "not charging"))) {
        snprintf(out->status, sizeof(out->status), "Not charging");
        out->current_ua = 0;
    } else if (status_in && (!strcasecmp(status_in, "discharging"))) {
        snprintf(out->status, sizeof(out->status), "Discharging");
        out->current_ua = -1200000;
    } else {
        if (out->ac_online) {
            snprintf(out->status, sizeof(out->status), "%s", capacity >= 99 ? "Full" : "Charging");
            out->current_ua = (capacity >= 99) ? 0 : 1500000;
        } else {
            snprintf(out->status, sizeof(out->status), "Discharging");
            out->current_ua = -1200000;
        }
    }

    if (temp_deci_c < -200 || temp_deci_c > 550) temp_deci_c = 250;
    out->temp_deci_c = temp_deci_c;

    if (voltage_mv >= 3000 && voltage_mv <= 25000) {
        out->voltage_uv = (int64_t)voltage_mv * 1000ll;
    } else {
        out->voltage_uv = 4200000;
    }
    out->charge_now_uah = (int64_t)out->capacity * 40000ll;
}

static int format_battery_uevent(const struct BatteryParams* b, uint64_t seq, char* buf, size_t sz) {
    return snprintf(buf, sz,
        "change@/devices/virtual/power_supply/battery\n"
        "ACTION=change\n"
        "DEVPATH=/devices/virtual/power_supply/battery\n"
        "SUBSYSTEM=power_supply\n"
        "SEQNUM=%llu\n"
        "POWER_SUPPLY_NAME=battery\n"
        "POWER_SUPPLY_TYPE=Battery\n"
        "POWER_SUPPLY_PRESENT=%d\n"
        "POWER_SUPPLY_STATUS=%s\n"
        "POWER_SUPPLY_HEALTH=Good\n"
        "POWER_SUPPLY_TECHNOLOGY=Li-ion\n"
        "POWER_SUPPLY_CAPACITY=%d\n"
        "POWER_SUPPLY_TEMP=%d\n"
        "POWER_SUPPLY_VOLTAGE_NOW=%lld\n"
        "POWER_SUPPLY_CURRENT_NOW=%lld\n"
        "POWER_SUPPLY_CHARGE_COUNTER=%lld\n",
        (unsigned long long)seq,
        b->present, b->status, b->capacity, b->temp_deci_c,
        (long long)b->voltage_uv, (long long)b->current_ua,
        (long long)b->charge_now_uah);
}

static int is_valid_iana_tz(const char* tz) {
    if (!tz || !tz[0]) return 0;
    size_t n = strlen(tz);
    if (n > 63) return 0;
    if (tz[0] == '/' || strstr(tz, "..") != NULL) return 0;
    for (size_t i = 0; i < n; ++i) {
        char c = tz[i];
        if (!isalnum((unsigned char)c) && c != '_' && c != '+' && c != '-' && c != '/') {
            return 0;
        }
    }
    return 1;
}

static void sanitize_single_line(char* s, size_t max_len) {
    size_t n = 0;
    for (size_t i = 0; s[i] && n < max_len; ++i) {
        unsigned char c = (unsigned char)s[i];
        if (c == '\r' || c == '\n' || c < 0x20u) continue;
        s[n++] = (char)c;
    }
    s[n] = '\0';
}

static int parse_network_kind(const char* kind_str, int connected) {
    if (!connected || !kind_str) return 0;
    if (!strcasecmp(kind_str, "wifi")) return 2;
    if (!strcasecmp(kind_str, "ethernet")) return 1;
    return 0;
}

static int format_wifi_file(const char* ssid, const char* bssid,
                            int rssi, int freq, int speed,
                            int security, int standard,
                            char* buf, size_t sz) {
    char clean_ssid[33];
    snprintf(clean_ssid, sizeof(clean_ssid), "%s", (ssid && ssid[0]) ? ssid : "Mac Wi-Fi");
    sanitize_single_line(clean_ssid, 32);
    if (!clean_ssid[0]) snprintf(clean_ssid, sizeof(clean_ssid), "Mac Wi-Fi");

    char clean_bssid[32];
    snprintf(clean_bssid, sizeof(clean_bssid), "%s", (bssid && bssid[0]) ? bssid : "02:6d:73:68:00:aa");
    sanitize_single_line(clean_bssid, 24);
    unsigned m[6];
    if (sscanf(clean_bssid, "%x:%x:%x:%x:%x:%x", &m[0], &m[1], &m[2], &m[3], &m[4], &m[5]) != 6) {
        snprintf(clean_bssid, sizeof(clean_bssid), "02:6d:73:68:00:aa");
    }

    if (rssi >= 0 || rssi < -110) rssi = -50;
    if (freq < 2412 || freq > 7125) freq = 5180;
    if (speed <= 0 || speed > 10000) speed = 866;
    if (security < 0 || security > 9) security = 2;
    if (standard < 4 || standard > 8) standard = 6;

    return snprintf(buf, sz,
        "ssid=%s\n"
        "bssid=%s\n"
        "rssi=%d\n"
        "freq=%d\n"
        "speed=%d\n"
        "security=%d\n"
        "standard=%d\n",
        clean_ssid, clean_bssid, rssi, freq, speed, security, standard);
}

static int parse_location_fix(const char* json, struct MacmonyGnssFix* out) {
    double lat = 0.0, lon = 0.0, alt = 0.0, acc = 15.0, speed = 0.0, bearing = 0.0;
    int64_t ts_ms = 0;
    if (!json_get_double(json, "lat", &lat) || !json_get_double(json, "lon", &lon)) {
        return 0;
    }
    if (lat < -90.0 || lat > 90.0 || lon < -180.0 || lon > 180.0) {
        return 0;
    }
    memset(out, 0, sizeof(*out));
    out->magic = kMacmonyGnssFixMagic;
    out->version = kMacmonyGnssFixVersion;
    out->flags = kMacmonyGnssFlagLatLon;
    out->latitude = lat;
    out->longitude = lon;
    if (json_get_double(json, "alt", &alt)) {
        out->altitude = alt;
        out->flags |= kMacmonyGnssFlagAltitude;
    }
    if (json_get_double(json, "speed", &speed) && speed >= 0.0) {
        out->speed = (float)speed;
        out->flags |= kMacmonyGnssFlagSpeed;
    }
    if (json_get_double(json, "bearing", &bearing) && bearing >= 0.0 && bearing <= 360.0) {
        out->bearing = (float)bearing;
        out->flags |= kMacmonyGnssFlagBearing;
    }
    if (json_get_double(json, "acc", &acc) && acc >= 0.0) {
        out->accuracy = (float)acc;
        out->flags |= kMacmonyGnssFlagAccuracy;
    }
    if (json_get_int64(json, "ts_ms", &ts_ms) && ts_ms > 0) {
        out->timestamp_ms = ts_ms;
    } else {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        out->timestamp_ms = (int64_t)ts.tv_sec * 1000ll + (int64_t)(ts.tv_nsec / 1000000ll);
    }
    return 1;
}

// ============================================================================
// HarmonyOS System Ability Bridges (TimeServiceClient & UiAppearanceAbilityClient)
// ============================================================================

// libc++ std::string layout on aarch64 little-endian:
// short string: byte 0 = (len << 1), bytes 1..23 = chars;
// long string:  cap|1, len, data pointer.
typedef struct {
    union {
        struct {
            unsigned long cap;
            unsigned long len;
            const char* p;
        } l;
        struct {
            unsigned char n;
            char s[23];
        } s;
    };
} LibcxxStr;

static void libcxx_str_view(LibcxxStr* out, const char* cstr) {
    memset(out, 0, sizeof(*out));
    size_t k = strlen(cstr);
    if (k <= 22) {
        out->s.n = (unsigned char)(k * 2);
        memcpy(out->s.s, cstr, k);
    } else {
        out->l.cap = (k + 16) | 1ul;
        out->l.len = k;
        out->l.p = cstr;
    }
}

struct OhosSyncApis {
    void* time_lib;
    void* time_client;
    int (*time_get_tz)(void*, LibcxxStr*);
    int (*time_set_tz)(void*, const LibcxxStr*, int*);

    void* ui_lib;
    void* ui_client;
    int (*ui_set_dark_mode)(void*, int);
    int (*ui_get_dark_mode)(void*);
};

#ifdef __linux__
static void* call_sptr_get_instance(void* fn) {
    if (!fn) return NULL;
    void* room[4] = { NULL, NULL, NULL, NULL };
    register void* x8 __asm__("x8") = room;
    register void* x9 __asm__("x9") = fn;
    __asm__ volatile(
        "blr x9"
        : "+r"(x8), "+r"(x9)
        :
        : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7",
          "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "x18", "x30",
          "memory", "cc",
          "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7",
          "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23",
          "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31");
    return room[0];
}
#else
static void* call_sptr_get_instance(void* fn) {
    (void)fn;
    return NULL;
}
#endif

static void load_time_api(struct OhosSyncApis* a) {
    if (a->time_lib) return;
    a->time_lib = dlopen("/system/lib64/platformsdk/libtime_client.z.so", RTLD_NOW | RTLD_LOCAL);
    if (!a->time_lib) a->time_lib = dlopen("libtime_client.z.so", RTLD_NOW | RTLD_LOCAL);
    if (!a->time_lib) return;
    void* get_inst = dlsym(a->time_lib, "_ZN4OHOS12MiscServices17TimeServiceClient11GetInstanceEv");
    *(void**)(&a->time_get_tz) = dlsym(a->time_lib,
        "_ZN4OHOS12MiscServices17TimeServiceClient11GetTimeZoneERNSt3__h12basic_stringIcNS2_11char_traitsIcEENS2_9allocatorIcEEEE");
    *(void**)(&a->time_set_tz) = dlsym(a->time_lib,
        "_ZN4OHOS12MiscServices17TimeServiceClient11SetTimeZoneERKNSt3__h12basic_stringIcNS2_11char_traitsIcEENS2_9allocatorIcEEEERi");
    if (get_inst) a->time_client = call_sptr_get_instance(get_inst);
}

static void load_ui_api(struct OhosSyncApis* a) {
    if (a->ui_lib) return;
    a->ui_lib = dlopen("/system/lib64/platformsdk/libui_appearance_client.z.so", RTLD_NOW | RTLD_LOCAL);
    if (!a->ui_lib) a->ui_lib = dlopen("libui_appearance_client.z.so", RTLD_NOW | RTLD_LOCAL);
    if (!a->ui_lib) return;
    void* get_inst = dlsym(a->ui_lib,
        "_ZN4OHOS5ArkUi12UiAppearance25UiAppearanceAbilityClient11GetInstanceEv");
    *(void**)(&a->ui_set_dark_mode) = dlsym(a->ui_lib,
        "_ZN4OHOS5ArkUi12UiAppearance25UiAppearanceAbilityClient11SetDarkModeENS1_8DarkModeE");
    *(void**)(&a->ui_get_dark_mode) = dlsym(a->ui_lib,
        "_ZN4OHOS5ArkUi12UiAppearance25UiAppearanceAbilityClient11GetDarkModeEv");
    if (get_inst) a->ui_client = call_sptr_get_instance(get_inst);
}

// Returns 1 on success (or already set), 0 if service not ready yet (caller retries).
static int apply_timezone_sa(struct OhosSyncApis* a, const char* tz) {
    load_time_api(a);
    if (!a->time_client && a->time_lib) {
        void* get_inst = dlsym(a->time_lib, "_ZN4OHOS12MiscServices17TimeServiceClient11GetInstanceEv");
        if (get_inst) a->time_client = call_sptr_get_instance(get_inst);
    }
    if (!a->time_client || !a->time_get_tz || !a->time_set_tz) return 0;

    LibcxxStr cur;
    memset(&cur, 0, sizeof(cur));
    int grc = a->time_get_tz(a->time_client, &cur);
    const char* cur_p = (cur.s.n & 1u) ? cur.l.p : cur.s.s;
    if (grc != 0 || !cur_p || !cur_p[0]) return 0;
    if (strcmp(cur_p, tz) == 0) return 1;

    LibcxxStr target;
    libcxx_str_view(&target, tz);
    int err = 0;
    int rc = a->time_set_tz(a->time_client, &target, &err);
    sys_log("MACMONY_SYSD_TZ %s -> %s rc=%d err=%d", cur_p, tz, rc, err);
    return (err == 0) ? 1 : 0;
}

// OpenHarmony UiAppearance::DarkMode: MODE_DARK = 0, MODE_LIGHT = 1.
static int apply_appearance_sa(struct OhosSyncApis* a, int dark) {
    load_ui_api(a);
    if (!a->ui_client && a->ui_lib) {
        void* get_inst = dlsym(a->ui_lib,
            "_ZN4OHOS5ArkUi12UiAppearance25UiAppearanceAbilityClient11GetInstanceEv");
        if (get_inst) a->ui_client = call_sptr_get_instance(get_inst);
    }
    if (!a->ui_client || !a->ui_set_dark_mode) return 0;
    int mode = dark ? 0 : 1;
    int cur = a->ui_get_dark_mode ? a->ui_get_dark_mode(a->ui_client) : -1;
    if (cur == mode) {
        sys_log("MACMONY_SYSD_APPEARANCE dark=%d mode=%d prev=%d rc=0 (already_set)", dark, mode, cur);
        return 1;
    }
    int rc = a->ui_set_dark_mode(a->ui_client, mode);
    sys_log("MACMONY_SYSD_APPEARANCE dark=%d mode=%d prev=%d rc=%d", dark, mode, cur, rc);
    return (rc == 0) ? 1 : 0;
}

// ============================================================================
// Filesystem / FIFO / Socket I/O
// ============================================================================

static int write_text_file(const char* path, const char* content, size_t len) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return 0;
    const char* p = content;
    size_t rem = len;
    while (rem > 0) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return 0;
        }
        p += w;
        rem -= (size_t)w;
    }
    close(fd);
    return 1;
}

static int write_text_atomic(const char* path, const char* content, size_t len) {
    char tmp[256];
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    if (!write_text_file(tmp, content, len)) {
        return write_text_file(path, content, len);
    }
    if (rename(tmp, path) != 0) {
        unlink(tmp);
        return write_text_file(path, content, len);
    }
    return 1;
}

static void poke_sync_fifo(char cmd) {
    int fd = open(MACMONY_SYS_SYNC_FIFO_PATH, O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return;
    char buf[2] = { cmd, '\n' };
    ssize_t r = write(fd, buf, 2);
    (void)r;
    close(fd);
}

static int send_all(int fd, const void* data, size_t len) {
    const uint8_t* p = (const uint8_t*)data;
    size_t rem = len;
    while (rem > 0) {
        ssize_t w = send(fd, p, rem, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                struct pollfd pfd = { fd, POLLOUT, 0 };
                if (poll(&pfd, 1, 50) <= 0) return 0;
                continue;
            }
            return 0;
        }
        p += w;
        rem -= (size_t)w;
    }
    return 1;
}

static int connect_host_vsock(uint32_t port) {
#ifdef __linux__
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
    int flags = fcntl(s, F_GETFL, 0);
    if (flags >= 0) fcntl(s, F_SETFL, flags | O_NONBLOCK);
    return s;
#else
    (void)port;
    return -1;
#endif
}

static int create_gnss_listener(void) {
    unlink(MACMONY_GNSS_SOCK_PATH);
    int s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (s < 0) return -1;
    struct sockaddr_un un;
    memset(&un, 0, sizeof(un));
    un.sun_family = AF_UNIX;
    snprintf(un.sun_path, sizeof(un.sun_path), "%s", MACMONY_GNSS_SOCK_PATH);
    if (bind(s, (struct sockaddr*)&un, sizeof(un)) < 0) {
        close(s);
        return -1;
    }
    chmod(MACMONY_GNSS_SOCK_PATH, 0666);
    if (listen(s, 4) < 0) {
        close(s);
        return -1;
    }
    return s;
}

// ============================================================================
// Daemon State & Message Handlers
// ============================================================================

struct SysdState {
    struct OhosSyncApis apis;
    uint64_t uevent_seq;

    int has_battery;
    struct BatteryParams last_battery;

    int has_net;
    int last_net_kind;
    char last_wifi_blob[512];

    char desired_tz[64];
    int tz_applied;
    uint64_t last_tz_try_ms;

    int has_appearance;
    int desired_dark;
    int appearance_applied;
    uint64_t last_appearance_try_ms;

    int gnss_listen_fd;
    int gnss_client_fd;
    int gnss_enabled;
};

static void apply_battery_sysfs(struct SysdState* st, const struct BatteryParams* b) {
    if (st->has_battery &&
        st->last_battery.capacity == b->capacity &&
        st->last_battery.ac_online == b->ac_online &&
        st->last_battery.temp_deci_c == b->temp_deci_c &&
        st->last_battery.voltage_uv == b->voltage_uv &&
        strcmp(st->last_battery.status, b->status) == 0) {
        return;
    }
    st->last_battery = *b;
    st->has_battery = 1;

    mkdir("/sys/class/power_supply", 0755);
    mkdir("/sys/class/power_supply/battery", 0755);
    mkdir("/sys/class/power_supply/usb", 0755);

    char num[64];
    int n;
    write_text_file("/sys/class/power_supply/battery/type", "Battery\n", 8);
    write_text_file("/sys/class/power_supply/battery/present", "1\n", 2);
    write_text_file("/sys/class/power_supply/battery/health", "Good\n", 5);
    write_text_file("/sys/class/power_supply/battery/technology", "Li-ion\n", 7);
    write_text_file("/sys/class/power_supply/battery/charge_full", "4000000\n", 8);
    write_text_file("/sys/class/power_supply/battery/current_avg", "0\n", 2);

    n = snprintf(num, sizeof(num), "%s\n", b->status);
    write_text_file("/sys/class/power_supply/battery/status", num, (size_t)n);
    n = snprintf(num, sizeof(num), "%d\n", b->capacity);
    write_text_file("/sys/class/power_supply/battery/capacity", num, (size_t)n);
    n = snprintf(num, sizeof(num), "%d\n", b->temp_deci_c);
    write_text_file("/sys/class/power_supply/battery/temp", num, (size_t)n);
    n = snprintf(num, sizeof(num), "%lld\n", (long long)b->voltage_uv);
    write_text_file("/sys/class/power_supply/battery/voltage_now", num, (size_t)n);
    n = snprintf(num, sizeof(num), "%lld\n", (long long)b->current_ua);
    write_text_file("/sys/class/power_supply/battery/current_now", num, (size_t)n);
    n = snprintf(num, sizeof(num), "%lld\n", (long long)b->charge_now_uah);
    write_text_file("/sys/class/power_supply/battery/charge_now", num, (size_t)n);
    write_text_file("/sys/class/power_supply/battery/charge_counter", num, (size_t)n);

    write_text_file("/sys/class/power_supply/usb/type", "Mains\n", 6);
    n = snprintf(num, sizeof(num), "%d\n", b->ac_online);
    write_text_file("/sys/class/power_supply/usb/online", num, (size_t)n);

    char uev[1024];
    int ulen = format_battery_uevent(b, ++st->uevent_seq, uev, sizeof(uev));
    if (ulen > 0 && (size_t)ulen < sizeof(uev)) {
        write_text_atomic(MACMONY_SYS_UEVENT_NEXT_PATH, uev, (size_t)ulen);
        poke_sync_fifo('u');
    }
    sys_log("MACMONY_SYSD_BATTERY cap=%d status=%s ac=%d temp=%d uv=%lld seq=%llu",
            b->capacity, b->status, b->ac_online, b->temp_deci_c,
            (long long)b->voltage_uv, (unsigned long long)st->uevent_seq);
}

static void handle_host_line(struct SysdState* st, const char* line) {
    char type[32];
    if (!json_get_string(line, "type", type, sizeof(type))) return;

    if (strcmp(type, "battery") == 0) {
        int64_t present = 1, capacity = 100, ac = 1, temp = 250, voltage = 4200;
        char status[32] = {0};
        (void)json_get_int64(line, "present", &present);
        (void)json_get_int64(line, "capacity", &capacity);
        (void)json_get_int64(line, "ac", &ac);
        (void)json_get_int64(line, "temp", &temp);
        (void)json_get_int64(line, "voltage", &voltage);
        (void)json_get_string(line, "status", status, sizeof(status));

        struct BatteryParams bp;
        normalize_battery((int)present, (int)capacity, status, (int)ac, (int)temp, (int)voltage, &bp);
        apply_battery_sysfs(st, &bp);
        return;
    }

    if (strcmp(type, "network") == 0) {
        char kind_str[32] = {0};
        int64_t connected = 0;
        (void)json_get_string(line, "kind", kind_str, sizeof(kind_str));
        (void)json_get_int64(line, "connected", &connected);
        int kind = parse_network_kind(kind_str, (int)connected);

        char wifi_blob[512];
        wifi_blob[0] = '\0';
        int wifi_len = 0;
        if (kind == 2) {
            char ssid[64] = {0};
            char bssid[32] = {0};
            int64_t rssi = -50, freq = 5180, speed = 866, sec = 2, std = 6;
            (void)json_get_string(line, "ssid", ssid, sizeof(ssid));
            (void)json_get_string(line, "bssid", bssid, sizeof(bssid));
            (void)json_get_int64(line, "rssi", &rssi);
            (void)json_get_int64(line, "freq", &freq);
            (void)json_get_int64(line, "speed", &speed);
            (void)json_get_int64(line, "security", &sec);
            (void)json_get_int64(line, "standard", &std);
            wifi_len = format_wifi_file(ssid, bssid, (int)rssi, (int)freq, (int)speed,
                                        (int)sec, (int)std, wifi_blob, sizeof(wifi_blob));
            if (wifi_len < 0) wifi_len = 0;
            if ((size_t)wifi_len >= sizeof(wifi_blob)) wifi_len = (int)sizeof(wifi_blob) - 1;
        }

        if (st->has_net && st->last_net_kind == kind && strcmp(st->last_wifi_blob, wifi_blob) == 0) {
            return;
        }
        int kind_changed = (!st->has_net || st->last_net_kind != kind);
        st->has_net = 1;
        st->last_net_kind = kind;
        snprintf(st->last_wifi_blob, sizeof(st->last_wifi_blob), "%s", wifi_blob);

        write_text_atomic(MACMONY_SYS_WIFI_PATH, wifi_blob, (size_t)wifi_len);
        if (kind == 2) {
            char log_ssid[64] = {0};
            char log_bssid[32] = {0};
            int64_t log_rssi = -50, log_freq = 5180, log_speed = 866, log_sec = 2, log_std = 6;
            (void)json_get_string(line, "ssid", log_ssid, sizeof(log_ssid));
            (void)json_get_string(line, "bssid", log_bssid, sizeof(log_bssid));
            (void)json_get_int64(line, "rssi", &log_rssi);
            (void)json_get_int64(line, "freq", &log_freq);
            (void)json_get_int64(line, "speed", &log_speed);
            (void)json_get_int64(line, "security", &log_sec);
            (void)json_get_int64(line, "standard", &log_std);
            sys_log("MACMONY_SYSD_WIFI ssid=%s bssid=%s rssi=%lld freq=%lld speed=%lld sec=%lld std=%lld",
                    log_ssid[0] ? log_ssid : "Mac Wi-Fi",
                    log_bssid[0] ? log_bssid : "02:6d:73:68:00:aa",
                    (long long)log_rssi, (long long)log_freq, (long long)log_speed,
                    (long long)log_sec, (long long)log_std);
        }
        if (kind_changed) {
            char mode_buf[8];
            int mlen = snprintf(mode_buf, sizeof(mode_buf), "%d\n", kind);
            write_text_atomic(MACMONY_SYS_NET_MODE_PATH, mode_buf, (size_t)mlen);
            poke_sync_fifo('n');
            sys_log("MACMONY_SYSD_NET kind=%d(%s) connected=%lld wifi_bytes=%d",
                    kind, kind_str, (long long)connected, wifi_len);
        }
        return;
    }

    if (strcmp(type, "timezone") == 0) {
        char tz[64] = {0};
        if (!json_get_string(line, "tz", tz, sizeof(tz)) || !is_valid_iana_tz(tz)) return;
        if (strcmp(st->desired_tz, tz) == 0 && st->tz_applied) return;

        snprintf(st->desired_tz, sizeof(st->desired_tz), "%s", tz);
        char zline[80];
        int zlen = snprintf(zline, sizeof(zline), "%s\n", tz);
        write_text_atomic(MACMONY_SYS_ZONE_PATH, zline, (size_t)zlen);

        st->last_tz_try_ms = mono_ms();
        st->tz_applied = apply_timezone_sa(&st->apis, st->desired_tz);
        return;
    }

    if (strcmp(type, "appearance") == 0) {
        int64_t dark = 0;
        if (!json_get_int64(line, "dark", &dark)) return;
        int want = dark ? 1 : 0;
        if (st->has_appearance && st->desired_dark == want && st->appearance_applied) return;

        st->has_appearance = 1;
        st->desired_dark = want;
        st->last_appearance_try_ms = mono_ms();
        st->appearance_applied = apply_appearance_sa(&st->apis, want);
        return;
    }

    if (strcmp(type, "location") == 0) {
        struct MacmonyGnssFix fix;
        if (!parse_location_fix(line, &fix)) return;
        if (st->gnss_client_fd >= 0) {
            if (!send_all(st->gnss_client_fd, &fix, sizeof(fix))) {
                close(st->gnss_client_fd);
                st->gnss_client_fd = -1;
            }
        }
        return;
    }

    if (strcmp(type, "shutdown") == 0) {
        sys_log("MACMONY_SYSD_SHUTDOWN triggering direct graceful guest shutdown");
        poke_sync_fifo('s');
        return;
    }
}

static void send_location_req(int vsock_fd, int enable) {
    if (vsock_fd < 0) return;
    char msg[64];
    int n = snprintf(msg, sizeof(msg), "{\"type\":\"location_req\",\"enable\":%d}\n", enable ? 1 : 0);
    (void)send_all(vsock_fd, msg, (size_t)n);
    sys_log("MACMONY_SYSD_LOCATION_REQ enable=%d", enable ? 1 : 0);
}

static void retry_deferred_sa_updates(struct SysdState* st) {
    uint64_t now = mono_ms();
    if (st->desired_tz[0] && !st->tz_applied && (now - st->last_tz_try_ms) >= 2000ull) {
        st->last_tz_try_ms = now;
        st->tz_applied = apply_timezone_sa(&st->apis, st->desired_tz);
    }
    if (st->has_appearance && !st->appearance_applied && (now - st->last_appearance_try_ms) >= 2000ull) {
        st->last_appearance_try_ms = now;
        st->appearance_applied = apply_appearance_sa(&st->apis, st->desired_dark);
    }
}

// ============================================================================
// Unit Tests (--unit-test, runnable on host macOS or Linux under ASan/UBSan)
// ============================================================================

static int run_unit_tests(void) {
    // 1. JSON string / int / double extraction (incl. escapes & negatives)
    const char* sample = "{\"type\":\"network\",\"kind\":\"wifi\",\"connected\":1,\"ssid\":\"Cafe \\\"5G\\\"\",\"bssid\":\"aa:bb:cc:dd:ee:ff\",\"rssi\":-58,\"freq\":5180,\"speed\":866}";
    char s[64];
    int64_t iv = 0;
    double dv = 0.0;
    if (!json_get_string(sample, "type", s, sizeof(s)) || strcmp(s, "network") != 0) return 1;
    if (!json_get_string(sample, "ssid", s, sizeof(s)) || strcmp(s, "Cafe \"5G\"") != 0) return 2;
    if (!json_get_int64(sample, "rssi", &iv) || iv != -58) return 3;
    if (!json_get_int64(sample, "connected", &iv) || iv != 1) return 4;

    // 2. Battery clamping (>= 2% floor for MacBook, 100% Full for Desktop Mac)
    struct BatteryParams bp;
    normalize_battery(1, 0, "discharging", 0, 315, 11400, &bp);
    if (bp.present != 1 || bp.capacity != 2 || strcmp(bp.status, "Discharging") != 0 ||
        bp.ac_online != 0 || bp.temp_deci_c != 315 || bp.voltage_uv != 11400000) return 5;

    normalize_battery(0, 0, "discharging", 0, 0, 0, &bp);
    if (bp.present != 1 || bp.capacity != 100 || strcmp(bp.status, "Full") != 0 ||
        bp.ac_online != 1 || bp.voltage_uv != 4200000) return 6;

    normalize_battery(1, 85, "charging", 1, 290, 12600, &bp);
    char uev[1024];
    int ulen = format_battery_uevent(&bp, 7, uev, sizeof(uev));
    if (ulen <= 0 || !strstr(uev, "SEQNUM=7\n") || !strstr(uev, "POWER_SUPPLY_CAPACITY=85\n") ||
        !strstr(uev, "POWER_SUPPLY_STATUS=Charging\n")) return 7;

    // 3. Adaptive Wi-Fi / Ethernet / Offline formatting & sanitization
    if (parse_network_kind("wifi", 1) != 2) return 8;
    if (parse_network_kind("ethernet", 1) != 1) return 9;
    if (parse_network_kind("wifi", 0) != 0) return 10;
    if (parse_network_kind("offline", 1) != 0) return 11;

    char wf[512];
    int wlen = format_wifi_file("My\nBad\rSSID", "not-a-mac", 5, 99999, -1, 2, 6, wf, sizeof(wf));
    if (wlen <= 0 || !strstr(wf, "ssid=MyBadSSID\n") || !strstr(wf, "bssid=02:6d:73:68:00:aa\n") ||
        !strstr(wf, "rssi=-50\n") || !strstr(wf, "freq=5180\n") || !strstr(wf, "speed=866\n")) return 12;

    // 4. Timezone validation (reject path traversal & empty)
    if (!is_valid_iana_tz("Asia/Shanghai") || !is_valid_iana_tz("America/Argentina/Buenos_Aires") ||
        !is_valid_iana_tz("Etc/GMT+8")) return 13;
    if (is_valid_iana_tz("") || is_valid_iana_tz("../etc/passwd") ||
        is_valid_iana_tz("/UTC") || is_valid_iana_tz("Asia/Shang hai")) return 14;

    // 5. Location fix parsing & bounds validation
    struct MacmonyGnssFix fix;
    const char* loc = "{\"type\":\"location\",\"lat\":31.2304,\"lon\":121.4737,\"alt\":12.5,\"acc\":15.0,\"speed\":1.2,\"bearing\":90.0,\"ts_ms\":1767081600000}";
    if (!parse_location_fix(loc, &fix)) return 15;
    if (fix.magic != kMacmonyGnssFixMagic || fix.version != kMacmonyGnssFixVersion) return 16;
    if (fabs(fix.latitude - 31.2304) > 1e-6 || fabs(fix.longitude - 121.4737) > 1e-6 ||
        fabs(fix.altitude - 12.5) > 1e-6 || fix.timestamp_ms != 1767081600000ll) return 17;
    if ((fix.flags & (kMacmonyGnssFlagLatLon | kMacmonyGnssFlagAltitude | kMacmonyGnssFlagSpeed |
                      kMacmonyGnssFlagBearing | kMacmonyGnssFlagAccuracy)) != 0x1Fu) return 18;
    if (parse_location_fix("{\"type\":\"location\",\"lat\":95.0,\"lon\":121.0}", &fix)) return 19;
    if (!json_get_double("{\"x\":-0.25}", "x", &dv) || fabs(dv + 0.25) > 1e-9) return 20;

    printf("SYSD_UNIT_TEST_PASS (20/20 checks)\n");
    return 0;
}

int main(int argc, char** argv) {
    signal(SIGPIPE, SIG_IGN);

    uint32_t port = kMacmonySysDefaultPort;
    const char* env_port = getenv("MACMONY_SYS_VSOCK_PORT");
    if (env_port && env_port[0]) {
        unsigned long parsed = strtoul(env_port, NULL, 10);
        if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
    }
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--unit-test")) {
            return run_unit_tests();
        } else if (!strcmp(argv[i], "--port") && i + 1 < argc) {
            unsigned long parsed = strtoul(argv[++i], NULL, 10);
            if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
        }
    }

    void* hilog_lib = dlopen("/system/lib64/platformsdk/libhilog.so", RTLD_NOW | RTLD_LOCAL);
    if (!hilog_lib) hilog_lib = dlopen("/system/lib64/chipset-pub-sdk/libhilog.so", RTLD_NOW | RTLD_LOCAL);
    if (hilog_lib) {
        *(void**)(&g_hilog_print) = dlsym(hilog_lib, "HiLogPrint");
    }
    if (!g_hilog_print) {
        *(void**)(&g_hilog_print) = dlsym(RTLD_DEFAULT, "HiLogPrint");
    }

    struct SysdState st;
    memset(&st, 0, sizeof(st));
    st.gnss_listen_fd = create_gnss_listener();
    st.gnss_client_fd = -1;

    sys_log("MACMONY_SYSD_READY port=%u gnss_fd=%d", (unsigned)port, st.gnss_listen_fd);

    int vsock_fd = -1;
    uint64_t last_connect_try_ms = 0;
    char rx_buf[kMacmonySysMaxLineBytes + 1];
    size_t rx_len = 0;

    for (;;) {
        uint64_t now = mono_ms();
        if (vsock_fd < 0 && (now - last_connect_try_ms) >= 500ull) {
            last_connect_try_ms = now;
            vsock_fd = connect_host_vsock(port);
            if (vsock_fd >= 0) {
                rx_len = 0;
                const char* hello = "{\"type\":\"hello\",\"version\":1}\n";
                if (!send_all(vsock_fd, hello, strlen(hello))) {
                    close(vsock_fd);
                    vsock_fd = -1;
                } else {
                    sys_log("MACMONY_SYSD_CONNECTED port=%u", (unsigned)port);
                    if (st.gnss_enabled) {
                        send_location_req(vsock_fd, 1);
                    }
                }
            }
        }

        struct pollfd pfds[3];
        int nfds = 0;
        int idx_vsock = -1, idx_gnss_listen = -1, idx_gnss_client = -1;

        if (vsock_fd >= 0) {
            idx_vsock = nfds;
            pfds[nfds++] = (struct pollfd){ vsock_fd, POLLIN, 0 };
        }
        if (st.gnss_listen_fd >= 0) {
            idx_gnss_listen = nfds;
            pfds[nfds++] = (struct pollfd){ st.gnss_listen_fd, POLLIN, 0 };
        }
        if (st.gnss_client_fd >= 0) {
            idx_gnss_client = nfds;
            pfds[nfds++] = (struct pollfd){ st.gnss_client_fd, POLLIN, 0 };
        }

        int pr = poll(pfds, (nfds_t)nfds, 500);
        if (pr < 0) {
            if (errno == EINTR) continue;
            usleep(100000);
            continue;
        }

        if (idx_vsock >= 0 && (pfds[idx_vsock].revents & (POLLIN | POLLHUP | POLLERR))) {
            for (;;) {
                if (rx_len >= kMacmonySysMaxLineBytes) {
                    // Discard oversized malformed line cleanly.
                    rx_len = 0;
                }
                ssize_t n = recv(vsock_fd, rx_buf + rx_len, kMacmonySysMaxLineBytes - rx_len, 0);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    close(vsock_fd);
                    vsock_fd = -1;
                    rx_len = 0;
                    break;
                }
                if (n == 0) {
                    close(vsock_fd);
                    vsock_fd = -1;
                    rx_len = 0;
                    break;
                }
                rx_len += (size_t)n;
                rx_buf[rx_len] = '\0';

                char* start = rx_buf;
                char* nl = NULL;
                while ((nl = strchr(start, '\n')) != NULL) {
                    *nl = '\0';
                    if (nl > start && nl[-1] == '\r') nl[-1] = '\0';
                    if (*start) handle_host_line(&st, start);
                    start = nl + 1;
                }
                size_t rem = (size_t)(rx_buf + rx_len - start);
                if (rem > 0 && start != rx_buf) {
                    memmove(rx_buf, start, rem);
                }
                rx_len = rem;
            }
        }

        if (idx_gnss_listen >= 0 && (pfds[idx_gnss_listen].revents & POLLIN)) {
            int cfd = accept(st.gnss_listen_fd, NULL, NULL);
            if (cfd >= 0) {
                int fl = fcntl(cfd, F_GETFL, 0);
                if (fl >= 0) fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
                if (st.gnss_client_fd >= 0) close(st.gnss_client_fd);
                st.gnss_client_fd = cfd;
                sys_log("MACMONY_SYSD_GNSS_CLIENT_CONNECTED fd=%d", cfd);
            }
        }

        if (idx_gnss_client >= 0 && (pfds[idx_gnss_client].revents & (POLLIN | POLLHUP | POLLERR))) {
            char gbuf[64];
            ssize_t gn = recv(st.gnss_client_fd, gbuf, sizeof(gbuf) - 1, 0);
            if (gn <= 0) {
                if (gn == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                    close(st.gnss_client_fd);
                    st.gnss_client_fd = -1;
                    if (st.gnss_enabled) {
                        st.gnss_enabled = 0;
                        send_location_req(vsock_fd, 0);
                    }
                }
            } else {
                gbuf[gn] = '\0';
                for (ssize_t i = 0; i < gn; ++i) {
                    if (gbuf[i] == '1' && !st.gnss_enabled) {
                        st.gnss_enabled = 1;
                        send_location_req(vsock_fd, 1);
                    } else if (gbuf[i] == '0' && st.gnss_enabled) {
                        st.gnss_enabled = 0;
                        send_location_req(vsock_fd, 0);
                    }
                }
            }
        }

        retry_deferred_sa_updates(&st);
    }

    return 0;
}
