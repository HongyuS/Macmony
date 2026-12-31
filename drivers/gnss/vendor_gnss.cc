// HarmonyOS GNSS vendor adapter (vendorGnssAdapter.so).
// Loaded via dlopen("vendorGnssAdapter.so") + dlsym("GnssVendorInterface") by
// vendor/lib64/libgnss_interface_service_2.0.z.so inside location_host.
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

// OpenHarmony HDI Location::Gnss::V2_0 vendor C ABI (location_vendor_lib.h).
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
    uint64_t timeSinceBoot;     // +72
    uint64_t timeUncertainty;   // +80
};
static_assert(sizeof(GnssLocation) == 88, "GnssLocation must be 88 bytes");
static_assert(offsetof(GnssLocation, fieldValidity) == 8, "fieldValidity offset");
static_assert(offsetof(GnssLocation, latitude) == 16, "latitude offset");
static_assert(offsetof(GnssLocation, longitude) == 24, "longitude offset");
static_assert(offsetof(GnssLocation, altitude) == 32, "altitude offset");
static_assert(offsetof(GnssLocation, speed) == 40, "speed offset");
static_assert(offsetof(GnssLocation, bearing) == 44, "bearing offset");
static_assert(offsetof(GnssLocation, horizontalAccuracy) == 48, "horizontalAccuracy offset");
static_assert(offsetof(GnssLocation, verticalAccuracy) == 52, "verticalAccuracy offset");
static_assert(offsetof(GnssLocation, speedAccuracy) == 56, "speedAccuracy offset");
static_assert(offsetof(GnssLocation, bearingAccuracy) == 60, "bearingAccuracy offset");
static_assert(offsetof(GnssLocation, timeForFix) == 64, "timeForFix offset");
static_assert(offsetof(GnssLocation, timeSinceBoot) == 72, "timeSinceBoot offset");
static_assert(offsetof(GnssLocation, timeUncertainty) == 80, "timeUncertainty offset");

struct GnssBasicConfigPara {
    size_t size;
    uint32_t minInterval;
    int gnssMode;
};

struct GnssCachingConfig {
    size_t size;
    uint32_t interval;
    bool fifoFullNotify;
};

struct GnssConfigParameter {
    size_t size;
    uint32_t startCategory;
    union {
        GnssBasicConfigPara gnssBasicConfig;
        GnssCachingConfig gnssCacheConfig;
    } u;
};

struct GnssReferenceInfo;
struct AgnssCallbackIfaces;
struct AgnssReferenceInfo;
struct NetworkState;
struct GeofenceCallbackIfaces;
struct GnssNetInitiatedCallbacks;

struct AgnssModuleInterface {
    size_t size;
    bool (*setAgnssCallback)(AgnssCallbackIfaces* callbacks);
    bool (*setAgnssReferenceInfo)(const AgnssReferenceInfo* refInfo);
    bool (*setSetid)(uint16_t type, const char* setid, size_t len);
    bool (*setAgnssServer)(uint16_t type, const char* server, size_t len, int32_t port);
    void (*onNetworkStateChange)(const NetworkState* state);
};
static_assert(sizeof(AgnssModuleInterface) == 0x30, "AgnssModuleInterface must be 48 bytes");
static_assert(offsetof(AgnssModuleInterface, setAgnssCallback) == 0x08, "setAgnssCallback offset");
static_assert(offsetof(AgnssModuleInterface, setAgnssReferenceInfo) == 0x10, "setAgnssReferenceInfo offset");
static_assert(offsetof(AgnssModuleInterface, setSetid) == 0x18, "setSetid offset");
static_assert(offsetof(AgnssModuleInterface, setAgnssServer) == 0x20, "setAgnssServer offset");
static_assert(offsetof(AgnssModuleInterface, onNetworkStateChange) == 0x28, "onNetworkStateChange offset");

struct GeofenceModuleInterface {
    size_t size;
    bool (*setCallback)(GeofenceCallbackIfaces* callbacks);
    bool (*addGnssGeofence)(int32_t fenceId, double latitude, double longitude, double radius, int32_t monitorEvent);
    bool (*deleteGnssGeofence)(int32_t fenceId);
};
static_assert(sizeof(GeofenceModuleInterface) == 0x20, "GeofenceModuleInterface must be 32 bytes");
static_assert(offsetof(GeofenceModuleInterface, setCallback) == 0x08, "setCallback offset");
static_assert(offsetof(GeofenceModuleInterface, addGnssGeofence) == 0x10, "addGnssGeofence offset");
static_assert(offsetof(GeofenceModuleInterface, deleteGnssGeofence) == 0x18, "deleteGnssGeofence offset");

struct GnssNetInitiatedInterface {
    size_t size;
    void (*setCallback)(GnssNetInitiatedCallbacks* callbacks);
    void (*sendUserResponse)(int32_t notifId, int32_t userResponse);
    void (*sendNetworkInitiatedMsg)(uint8_t* msg, size_t length);
};
static_assert(sizeof(GnssNetInitiatedInterface) == 0x20, "GnssNetInitiatedInterface must be 32 bytes");
static_assert(offsetof(GnssNetInitiatedInterface, setCallback) == 0x08, "setCallback offset");
static_assert(offsetof(GnssNetInitiatedInterface, sendUserResponse) == 0x10, "sendUserResponse offset");
static_assert(offsetof(GnssNetInitiatedInterface, sendNetworkInitiatedMsg) == 0x18, "sendNetworkInitiatedMsg offset");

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
    size_t size;                                                 // +0
    int (*enable_gnss)(GnssCallbackStruct* callbacks);           // +8
    int (*disable_gnss)(void);                                   // +16
    int (*start_gnss)(uint32_t type);                            // +24
    int (*stop_gnss)(uint32_t type);                             // +32
    int (*inject_reference_info)(int type, GnssReferenceInfo*);  // +40
    int (*set_gnss_config_para)(GnssConfigParameter* para);      // +48
    void (*delete_auxiliary_data)(uint16_t flags);               // +56
    int (*inject_predict_gnss_data)(char* data, int length);     // +64
    int (*get_cached_locations_size)(void);                      // +72
    void (*flush_cached_gnss_locations)(void);                   // +80
    const void* (*get_gnss_module_iface)(int module);            // +88
};
static_assert(sizeof(GnssVendorIface) == 96, "GnssVendorIface must be 96 bytes");
static_assert(offsetof(GnssVendorIface, enable_gnss) == 8, "enable_gnss offset");
static_assert(offsetof(GnssVendorIface, disable_gnss) == 16, "disable_gnss offset");
static_assert(offsetof(GnssVendorIface, start_gnss) == 24, "start_gnss offset");
static_assert(offsetof(GnssVendorIface, stop_gnss) == 32, "stop_gnss offset");
static_assert(offsetof(GnssVendorIface, inject_reference_info) == 40, "inject_reference_info offset");
static_assert(offsetof(GnssVendorIface, set_gnss_config_para) == 48, "set_gnss_config_para offset");
static_assert(offsetof(GnssVendorIface, delete_auxiliary_data) == 56, "delete_auxiliary_data offset");
static_assert(offsetof(GnssVendorIface, inject_predict_gnss_data) == 64, "inject_predict_gnss_data offset");
static_assert(offsetof(GnssVendorIface, get_cached_locations_size) == 72, "get_cached_locations_size offset");
static_assert(offsetof(GnssVendorIface, flush_cached_gnss_locations) == 80, "flush_cached_gnss_locations offset");
static_assert(offsetof(GnssVendorIface, get_gnss_module_iface) == 88, "get_gnss_module_iface offset");

struct GnssVendorDevice {
    size_t size;
    const GnssVendorIface* (*get_gnss_interface)(void);
};
static_assert(sizeof(GnssVendorDevice) == 16, "GnssVendorDevice must be 16 bytes");

namespace {

enum {
    kGnssModuleAgnss = 1,
    kGnssModuleGeofence = 2,
    kGnssModuleNi = 3,
};

pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
pthread_cond_t g_cv = PTHREAD_COND_INITIALIZER;
GnssCallbackStruct g_cb = {};
bool g_enabled = false;
bool g_started = false;
bool g_thread_running = false;
int g_sock_fd = -1;
bool g_sock_closing = false;

int connect_sysd_gnss() {
    const char* path = getenv("MACMONY_GNSS_SOCK");
    if (!path || !path[0]) path = MACMONY_GNSS_SOCK_PATH;
    int s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (s < 0) return -1;
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    struct sockaddr_un un;
    memset(&un, 0, sizeof(un));
    un.sun_family = AF_UNIX;
    snprintf(un.sun_path, sizeof(un.sun_path), "%s", path);
    int cr;
    do {
        cr = connect(s, (struct sockaddr*)&un, sizeof(un));
    } while (cr < 0 && errno == EINTR);
    if (cr < 0) {
        close(s);
        return -1;
    }
    return s;
}

void send_enable_locked(bool on) {
    if (g_sock_fd < 0 || g_sock_closing) return;
    char cmd[2] = { on ? '1' : '0', '\n' };
    ssize_t w;
    do {
        w = send(g_sock_fd, cmd, 2, MSG_NOSIGNAL | MSG_DONTWAIT);
    } while (w < 0 && errno == EINTR);
    (void)w;
}

void timed_wait_ms_locked(int ms) {
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) return;
    ts.tv_sec += ms / 1000;
    long nsec = ts.tv_nsec + static_cast<long>(ms % 1000) * 1000000l;
    if (nsec >= 1000000000l) {
        ts.tv_sec += nsec / 1000000000l;
        nsec %= 1000000000l;
    }
    ts.tv_nsec = nsec;
    pthread_cond_timedwait(&g_cv, &g_mu, &ts);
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
    if (clock_gettime(CLOCK_BOOTTIME, &ts) == 0 && ts.tv_sec >= 0 && ts.tv_nsec >= 0) {
        out->timeSinceBoot = static_cast<uint64_t>(ts.tv_sec) * 1000000000ull +
                             static_cast<uint64_t>(ts.tv_nsec);
    }
    out->timeUncertainty = 0;
}

void* gnss_reader_thread(void*) {
    uint8_t buf[sizeof(MacmonyGnssFix)];
    size_t got = 0;

    for (;;) {
        pthread_mutex_lock(&g_mu);
        while (!g_enabled) {
            if (g_sock_fd >= 0) {
                close(g_sock_fd);
                g_sock_fd = -1;
                g_sock_closing = false;
                got = 0;
            }
            pthread_cond_wait(&g_cv, &g_mu);
        }
        if (g_sock_fd >= 0 && g_sock_closing) {
            close(g_sock_fd);
            g_sock_fd = -1;
            g_sock_closing = false;
            got = 0;
        }
        int fd = g_sock_fd;
        pthread_mutex_unlock(&g_mu);

        if (fd < 0) {
            int ns = connect_sysd_gnss();
            if (ns < 0) {
                pthread_mutex_lock(&g_mu);
                if (g_enabled) timed_wait_ms_locked(500);
                pthread_mutex_unlock(&g_mu);
                continue;
            }
            pthread_mutex_lock(&g_mu);
            if (!g_enabled) {
                close(ns);
                pthread_mutex_unlock(&g_mu);
                continue;
            }
            g_sock_fd = ns;
            g_sock_closing = false;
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
            bool intentional = g_sock_closing || !g_enabled;
            if (g_sock_fd == fd) {
                close(g_sock_fd);
                g_sock_fd = -1;
                g_sock_closing = false;
            }
            got = 0;
            if (!intentional && g_enabled) timed_wait_ms_locked(250);
            pthread_mutex_unlock(&g_mu);
            continue;
        }
        got += static_cast<size_t>(n);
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
    }
    return nullptr;
}

// libgnss_interface_service_2.0.z.so holds its own non-recursive mutex across
// enable_gnss() and disable_gnss(), and acquires that same mutex inside
// GnssWorkingStatusUpdate() and LocationUpdate(). Never invoke status callbacks
// synchronously or block joining the reader thread from lifecycle hooks.
int enable_gnss(GnssCallbackStruct* callbacks) {
    if (!callbacks) return -1;
    pthread_mutex_lock(&g_mu);
    g_cb = *callbacks;
    g_enabled = true;
    if (!g_thread_running) {
        pthread_t tid;
        if (pthread_create(&tid, nullptr, gnss_reader_thread, nullptr) != 0) {
            g_enabled = false;
            memset(&g_cb, 0, sizeof(g_cb));
            pthread_mutex_unlock(&g_mu);
            return -1;
        }
        pthread_detach(tid);
        g_thread_running = true;
    }
    pthread_cond_signal(&g_cv);
    pthread_mutex_unlock(&g_mu);
    LOG("MACMONY_GNSS_ENABLED");
    return 0;
}

int disable_gnss() {
    pthread_mutex_lock(&g_mu);
    bool was_started = g_started;
    g_started = false;
    g_enabled = false;
    memset(&g_cb, 0, sizeof(g_cb));
    if (g_sock_fd >= 0 && !g_sock_closing) {
        if (was_started) send_enable_locked(false);
        g_sock_closing = true;
        shutdown(g_sock_fd, SHUT_RD);
    }
    pthread_cond_signal(&g_cv);
    pthread_mutex_unlock(&g_mu);
    LOG("MACMONY_GNSS_DISABLED");
    return 0;
}

int start_gnss(uint32_t type) {
    (void)type;
    pthread_mutex_lock(&g_mu);
    g_started = true;
    if (g_enabled) send_enable_locked(true);
    pthread_mutex_unlock(&g_mu);
    LOG("MACMONY_GNSS_STARTED");
    return 0;
}

int stop_gnss(uint32_t type) {
    (void)type;
    pthread_mutex_lock(&g_mu);
    g_started = false;
    send_enable_locked(false);
    pthread_mutex_unlock(&g_mu);
    LOG("MACMONY_GNSS_STOPPED");
    return 0;
}

int inject_reference_info(int, GnssReferenceInfo*) { return 0; }
int set_gnss_config_para(GnssConfigParameter*) { return 0; }
void delete_auxiliary_data(uint16_t) {}
int inject_predict_gnss_data(char*, int) { return 0; }
int get_cached_locations_size() { return 0; }
void flush_cached_gnss_locations() {}

// Minimal AGNSS (1), Geofence (2), and NI (3) module interfaces so
// GnssAbility::ConnectHdi() and companion HDI services initialize cleanly.
bool agnss_set_cb(AgnssCallbackIfaces*) { return true; }
bool agnss_set_ref(const AgnssReferenceInfo*) { return true; }
bool agnss_set_id(uint16_t, const char*, size_t) { return true; }
bool agnss_set_srv(uint16_t, const char*, size_t, int32_t) { return true; }
void agnss_net_state(const NetworkState*) {}
const AgnssModuleInterface g_agnss = {
    sizeof(AgnssModuleInterface),
    agnss_set_cb,
    agnss_set_ref,
    agnss_set_id,
    agnss_set_srv,
    agnss_net_state,
};

bool geo_set_cb(GeofenceCallbackIfaces*) { return true; }
bool geo_add(int32_t, double, double, double, int32_t) { return false; }
bool geo_del(int32_t) { return true; }
const GeofenceModuleInterface g_geofence = {
    sizeof(GeofenceModuleInterface),
    geo_set_cb,
    geo_add,
    geo_del,
};

void ni_set_cb(GnssNetInitiatedCallbacks*) {}
void ni_user_resp(int32_t, int32_t) {}
void ni_send_msg(uint8_t*, size_t) {}
const GnssNetInitiatedInterface g_ni = {
    sizeof(GnssNetInitiatedInterface),
    ni_set_cb,
    ni_user_resp,
    ni_send_msg,
};

const void* get_gnss_module_iface(int module) {
    if (module == kGnssModuleAgnss) return &g_agnss;
    if (module == kGnssModuleGeofence) return &g_geofence;
    if (module == kGnssModuleNi) return &g_ni;
    return nullptr;
}

const GnssVendorIface g_iface = {
    sizeof(GnssVendorIface),
    enable_gnss,
    disable_gnss,
    start_gnss,
    stop_gnss,
    inject_reference_info,
    set_gnss_config_para,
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
