// HarmonyOS GNSS vendor adapter (vendorGnssAdapter.so).
// Loaded via dlopen("vendorGnssAdapter.so") + dlsym("GnssVendorInterface") by
// vendor/lib64/libgnss_interface_service_2.0.z.so.
//
// Connects on demand to macmony_sysd over /dev/msh/gnss.sock, sending '1' on
// StartGnss and '0' on StopGnss/DisableGnss so host macOS CoreLocation only
// activates while a HarmonyOS app actively requests location.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include "../../guest/runtime/vsock_sys.h"

#ifndef SOCK_CLOEXEC
#define SOCK_CLOEXEC 0
#endif
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif
#ifndef CLOCK_BOOTTIME
#define CLOCK_BOOTTIME CLOCK_MONOTONIC
#endif

extern "C" int HiLogPrint(int type, int level, unsigned domain, const char* tag, const char* fmt, ...);
#define LOG(...) HiLogPrint(3, 4, 0xD002300, "mshgnss", __VA_ARGS__)

// Exact OpenHarmony HDI Location::Gnss::V2_0 vendor C ABI verified against
// MateBook Pro 7.0.0.105 SP10 vendor/lib64/libgnss_interface_service_2.0.z.so.
struct GnssLocation {
    size_t size;                // +0  (88)
    uint32_t fieldValidity;     // +8
    uint32_t reserved0;         // +12
    double latitude;            // +16
    double longitude;           // +24
    double altitude;            // +32
    float speed;                // +40
    float bearing;              // +44
    float horizontalAccuracy;   // +48
    float verticalAccuracy;     // +52
    float speedAccuracy;        // +56
    float bearingAccuracy;      // +60
    int64_t timeForFix;         // +64
    int64_t timeSinceBoot;      // +72
    int64_t timeUncertainty;    // +80
};
static_assert(sizeof(GnssLocation) == 88, "GnssLocation must be 88 bytes");
static_assert(offsetof(GnssLocation, fieldValidity) == 8, "fieldValidity offset");
static_assert(offsetof(GnssLocation, latitude) == 16, "latitude offset");
static_assert(offsetof(GnssLocation, altitude) == 32, "altitude offset");
static_assert(offsetof(GnssLocation, speed) == 40, "speed offset");
static_assert(offsetof(GnssLocation, horizontalAccuracy) == 48, "horizontalAccuracy offset");
static_assert(offsetof(GnssLocation, timeForFix) == 64, "timeForFix offset");
static_assert(offsetof(GnssLocation, timeUncertainty) == 80, "timeUncertainty offset");

struct GnssBasicCallbackIfaces {
    size_t size;
    void (*locationUpdate)(GnssLocation* location);
    void (*gnssWorkingStatusUpdate)(uint16_t* status);
    void (*svStatusCallback)(void* svStatus);
    void (*nmeaCallback)(int64_t timestamp, const char* nmea, int length);
    void (*gnssCapabilitiesCallback)(uint32_t capabilities);
    void (*requestRefInfoCallback)(int type);
    void (*requestExtendedEphemerisCallback)(void);
};
static_assert(sizeof(GnssBasicCallbackIfaces) == 64, "GnssBasicCallbackIfaces must be 64 bytes");

struct GnssCacheCallbackIfaces {
    size_t size;
    void (*cachedLocationCallback)(const GnssLocation** locations, size_t size);
};
static_assert(sizeof(GnssCacheCallbackIfaces) == 16, "GnssCacheCallbackIfaces must be 16 bytes");

struct GnssCallbackStruct {
    size_t size;                                // +0  (88)
    GnssBasicCallbackIfaces gnssCallback;       // +8  (64)
    GnssCacheCallbackIfaces gnssCacheCallback;  // +72 (16)
};
static_assert(sizeof(GnssCallbackStruct) == 88, "GnssCallbackStruct must be 88 bytes");
static_assert(offsetof(GnssCallbackStruct, gnssCallback) == 8, "gnssCallback offset");
static_assert(offsetof(GnssCallbackStruct, gnssCacheCallback) == 72, "gnssCacheCallback offset");

struct GnssVendorIface {
    size_t size;                                          // +0
    int (*enable_gnss)(GnssCallbackStruct* callbacks);    // +8
    int (*disable_gnss)(void);                            // +16
    int (*start_gnss)(uint32_t type);                     // +24
    int (*stop_gnss)(uint32_t type);                      // +32
    int (*set_gnss_config_para)(const void* para);        // +40
    int (*inject_reference_info)(int type, const void*);  // +48
    int (*delete_auxiliary_data)(uint16_t flags);         // +56
    int (*inject_predict_gnss_data)(const char*, size_t); // +64
    int (*get_cached_locations_size)(void);               // +72
    int (*flush_cached_gnss_locations)(void);             // +80
    const void* (*get_gnss_module_iface)(int module);     // +88
};
static_assert(offsetof(GnssVendorIface, enable_gnss) == 8, "enable_gnss offset");
static_assert(offsetof(GnssVendorIface, disable_gnss) == 16, "disable_gnss offset");
static_assert(offsetof(GnssVendorIface, start_gnss) == 24, "start_gnss offset");
static_assert(offsetof(GnssVendorIface, stop_gnss) == 32, "stop_gnss offset");
static_assert(offsetof(GnssVendorIface, delete_auxiliary_data) == 56, "delete_auxiliary_data offset");
static_assert(offsetof(GnssVendorIface, get_cached_locations_size) == 72, "get_cached_locations_size offset");
static_assert(offsetof(GnssVendorIface, flush_cached_gnss_locations) == 80, "flush_cached_gnss_locations offset");

struct GnssVendorDevice {
    size_t size;
    const GnssVendorIface* (*get_gnss_interface)(void);
};

namespace {

pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
GnssCallbackStruct g_cb = {};
bool g_enabled = false;
bool g_started = false;
bool g_thread_running = false;
pthread_t g_thread;
int g_sock_fd = -1;

int connect_sysd_gnss() {
    const char* path = getenv("MACMONY_GNSS_SOCK");
    if (!path || !path[0]) path = MACMONY_GNSS_SOCK_PATH;
    int s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (s < 0) return -1;
    struct sockaddr_un un;
    memset(&un, 0, sizeof(un));
    un.sun_family = AF_UNIX;
    snprintf(un.sun_path, sizeof(un.sun_path), "%s", path);
    if (connect(s, (struct sockaddr*)&un, sizeof(un)) < 0) {
        close(s);
        return -1;
    }
    return s;
}

void send_enable_locked(bool on) {
    if (g_sock_fd < 0) return;
    char cmd[2] = { on ? '1' : '0', '\n' };
    ssize_t w = send(g_sock_fd, cmd, 2, MSG_NOSIGNAL);
    (void)w;
}

void fill_gnss_location(const MacmonyGnssFix& fix, GnssLocation* out) {
    memset(out, 0, sizeof(*out));
    out->size = sizeof(*out);
    out->fieldValidity = fix.flags;
    out->latitude = fix.latitude;
    out->longitude = fix.longitude;
    out->altitude = fix.altitude;
    out->speed = fix.speed;
    out->bearing = fix.bearing;
    out->horizontalAccuracy = fix.accuracy;
    out->timeForFix = fix.timestamp_ms;
    struct timespec ts;
    clock_gettime(CLOCK_BOOTTIME, &ts);
    out->timeSinceBoot = (int64_t)ts.tv_sec * 1000000000ll + (int64_t)ts.tv_nsec;
    out->timeUncertainty = 0;
}

void* gnss_reader_thread(void*) {
    uint8_t buf[sizeof(MacmonyGnssFix)];
    size_t got = 0;

    for (;;) {
        pthread_mutex_lock(&g_mu);
        bool keep_going = g_enabled;
        bool want_active = g_started;
        int fd = g_sock_fd;
        pthread_mutex_unlock(&g_mu);
        if (!keep_going) break;

        if (fd < 0) {
            int ns = connect_sysd_gnss();
            if (ns < 0) {
                usleep(500000);
                continue;
            }
            pthread_mutex_lock(&g_mu);
            if (!g_enabled) {
                close(ns);
                pthread_mutex_unlock(&g_mu);
                break;
            }
            g_sock_fd = ns;
            if (g_started) send_enable_locked(true);
            fd = ns;
            pthread_mutex_unlock(&g_mu);
            got = 0;
        }

        struct pollfd pfd = { fd, POLLIN, 0 };
        int pr = poll(&pfd, 1, 250);
        if (pr <= 0) continue;

        ssize_t n = recv(fd, buf + got, sizeof(buf) - got, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            pthread_mutex_lock(&g_mu);
            if (g_sock_fd == fd) {
                close(g_sock_fd);
                g_sock_fd = -1;
            }
            pthread_mutex_unlock(&g_mu);
            got = 0;
            usleep(250000);
            continue;
        }
        got += (size_t)n;
        if (got < sizeof(buf)) continue;
        got = 0;

        MacmonyGnssFix fix;
        memcpy(&fix, buf, sizeof(fix));
        if (fix.magic != kMacmonyGnssFixMagic || fix.version != kMacmonyGnssFixVersion) {
            continue;
        }

        pthread_mutex_lock(&g_mu);
        bool active = g_enabled && g_started;
        auto loc_cb = g_cb.gnssCallback.locationUpdate;
        pthread_mutex_unlock(&g_mu);

        if (active && loc_cb) {
            GnssLocation loc;
            fill_gnss_location(fix, &loc);
            loc_cb(&loc);
        }
        (void)want_active;
    }

    pthread_mutex_lock(&g_mu);
    if (g_sock_fd >= 0) {
        send_enable_locked(false);
        close(g_sock_fd);
        g_sock_fd = -1;
    }
    pthread_mutex_unlock(&g_mu);
    return nullptr;
}

int enable_gnss(GnssCallbackStruct* callbacks) {
    if (!callbacks) return -1;
    pthread_mutex_lock(&g_mu);
    g_cb = *callbacks;
    g_enabled = true;
    if (!g_thread_running) {
        if (pthread_create(&g_thread, nullptr, gnss_reader_thread, nullptr) == 0) {
            g_thread_running = true;
        }
    }
    auto status_cb = g_cb.gnssCallback.gnssWorkingStatusUpdate;
    pthread_mutex_unlock(&g_mu);
    if (status_cb) {
        uint16_t status = 3; // GNSS_WORKING_STATUS_ENGINE_ON
        status_cb(&status);
    }
    LOG("MACMONY_GNSS_ENABLED");
    return 0;
}

int disable_gnss() {
    pthread_mutex_lock(&g_mu);
    bool was_running = g_thread_running;
    g_started = false;
    g_enabled = false;
    send_enable_locked(false);
    g_thread_running = false;
    auto status_cb = g_cb.gnssCallback.gnssWorkingStatusUpdate;
    pthread_mutex_unlock(&g_mu);
    if (was_running) {
        pthread_join(g_thread, nullptr);
    }
    if (status_cb) {
        uint16_t status = 4; // GNSS_WORKING_STATUS_ENGINE_OFF
        status_cb(&status);
    }
    LOG("MACMONY_GNSS_DISABLED");
    return 0;
}

int start_gnss(uint32_t type) {
    (void)type;
    pthread_mutex_lock(&g_mu);
    g_started = true;
    send_enable_locked(true);
    auto status_cb = g_cb.gnssCallback.gnssWorkingStatusUpdate;
    pthread_mutex_unlock(&g_mu);
    if (status_cb) {
        uint16_t status = 1; // GNSS_WORKING_STATUS_SESSION_BEGIN
        status_cb(&status);
    }
    LOG("MACMONY_GNSS_STARTED");
    return 0;
}

int stop_gnss(uint32_t type) {
    (void)type;
    pthread_mutex_lock(&g_mu);
    g_started = false;
    send_enable_locked(false);
    auto status_cb = g_cb.gnssCallback.gnssWorkingStatusUpdate;
    pthread_mutex_unlock(&g_mu);
    if (status_cb) {
        uint16_t status = 2; // GNSS_WORKING_STATUS_SESSION_END
        status_cb(&status);
    }
    LOG("MACMONY_GNSS_STOPPED");
    return 0;
}

int set_gnss_config_para(const void*) { return 0; }
int inject_reference_info(int, const void*) { return 0; }
int delete_auxiliary_data(uint16_t) { return 0; }
int inject_predict_gnss_data(const char*, size_t) { return 0; }
int get_cached_locations_size() { return 0; }
int flush_cached_gnss_locations() { return 0; }
const void* get_gnss_module_iface(int) { return nullptr; }

const GnssVendorIface g_iface = {
    sizeof(GnssVendorIface),
    enable_gnss,
    disable_gnss,
    start_gnss,
    stop_gnss,
    set_gnss_config_para,
    inject_reference_info,
    delete_auxiliary_data,
    inject_predict_gnss_data,
    get_cached_locations_size,
    flush_cached_gnss_locations,
    get_gnss_module_iface,
};

const GnssVendorIface* get_gnss_interface() {
    return &g_iface;
}

} // namespace

extern "C" __attribute__((visibility("default")))
GnssVendorDevice GnssVendorInterface = {
    sizeof(GnssVendorDevice),
    get_gnss_interface,
};
