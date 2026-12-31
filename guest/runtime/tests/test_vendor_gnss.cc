// Host and guest unit test for drivers/gnss/vendor_gnss.cc exercising:
//  (a) Non-reentrant caller lock around enable/disable/start/stop (matching
//      libgnss_interface_service_2.0.z.so's mutex) — aborts on any synchronous
//      gnssWorkingStatusUpdate callback and verifies no AB-BA deadlock during
//      concurrent locationUpdate + disable_gnss().
//  (b) GnssVendorIface vtable +40 (inject_reference_info) and +48
//      (set_gnss_config_para) slot offsets and invocations.
//  (c) get_gnss_module_iface(1/2/3) valid static tables and unknown ID == nullptr.
//  (d) Full Unix socket round-trip, partial-read reassembly, filtering while
//      stopped, re-enable cycle, and exact 88-byte GnssLocation delivery.
#include <atomic>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

extern "C" int HiLogPrint(int, int, unsigned, const char*, const char*, ...) { return 0; }

#include "../../../drivers/gnss/vendor_gnss.cc"

namespace {

std::mutex g_caller_mu;
std::atomic<bool> g_in_lifecycle_call{false};
std::atomic<int> g_status_count{0};
std::atomic<int> g_loc_count{0};
std::atomic<bool> g_hold_loc_cb{false};
std::atomic<bool> g_entered_loc_cb{false};
std::atomic<bool> g_release_loc_cb{false};
GnssLocation g_last_loc{};

// Simulates libgnss_interface_service_2.0.z.so holding its non-recursive
// callback mutex across lifecycle calls.
struct CallerLockGuard {
    std::unique_lock<std::mutex> lock;
    CallerLockGuard() : lock(g_caller_mu) {
        g_in_lifecycle_call.store(true, std::memory_order_release);
    }
    ~CallerLockGuard() {
        g_in_lifecycle_call.store(false, std::memory_order_release);
    }
};

void test_loc_cb(GnssLocation* loc) {
    assert(loc != nullptr);
    assert(loc->size == sizeof(GnssLocation));
    if (g_hold_loc_cb.load(std::memory_order_acquire)) {
        g_entered_loc_cb.store(true, std::memory_order_release);
        while (!g_release_loc_cb.load(std::memory_order_acquire)) {
            usleep(1000);
        }
    }
    std::lock_guard<std::mutex> lock(g_caller_mu);
    g_last_loc = *loc;
    g_loc_count.fetch_add(1, std::memory_order_release);
}

void test_status_cb(uint16_t* st) {
    (void)st;
    // libgnss_interface_service_2.0.z.so locks its non-recursive mutex here;
    // firing synchronously inside enable/disable/start/stop is a guaranteed
    // self-deadlock.
    if (g_in_lifecycle_call.load(std::memory_order_acquire)) {
        fprintf(stderr, "FATAL: synchronous gnssWorkingStatusUpdate inside lifecycle call\n");
        abort();
    }
    if (!g_caller_mu.try_lock()) {
        fprintf(stderr, "FATAL: gnssWorkingStatusUpdate attempted recursive lock\n");
        abort();
    }
    g_caller_mu.unlock();
    g_status_count.fetch_add(1, std::memory_order_release);
}

char recv_cmd_byte(int fd) {
    char ch = 0;
    for (int i = 0; i < 16; ++i) {
        ssize_t n = recv(fd, &ch, 1, 0);
        assert(n == 1);
        if (ch != '\n' && ch != '\r') return ch;
    }
    assert(false && "expected command byte");
    return 0;
}

MacmonyGnssFix make_fix(double lat, double lon, double alt, int64_t ts_ms) {
    MacmonyGnssFix fix{};
    fix.magic = kMacmonyGnssFixMagic;
    fix.version = kMacmonyGnssFixVersion;
    fix.flags = kMacmonyGnssFlagLatLon | kMacmonyGnssFlagAltitude | kMacmonyGnssFlagSpeed |
                kMacmonyGnssFlagBearing | kMacmonyGnssFlagAccuracy;
    fix.latitude = lat;
    fix.longitude = lon;
    fix.altitude = alt;
    fix.speed = 1.5f;
    fix.bearing = 90.0f;
    fix.accuracy = 10.0f;
    fix.timestamp_ms = ts_ms;
    return fix;
}

void test_vtable_abi_and_slots(const GnssVendorIface* iface) {
    assert(GnssVendorInterface.size == sizeof(GnssVendorDevice));
    assert(GnssVendorInterface.get_gnss_interface != nullptr);
    assert(iface != nullptr);
    assert(iface->size == sizeof(GnssVendorIface));
    assert(iface->size == 96);

    // Verify raw byte offsets +40 (inject_reference_info) and +48 (set_gnss_config_para)
    const auto* raw = reinterpret_cast<const uint8_t*>(iface);
    int (*slot40)(int, GnssReferenceInfo*) = nullptr;
    int (*slot48)(GnssConfigParameter*) = nullptr;
    memcpy(&slot40, raw + 40, sizeof(slot40));
    memcpy(&slot48, raw + 48, sizeof(slot48));
    assert(slot40 != nullptr);
    assert(slot48 != nullptr);
    assert(slot40 == iface->inject_reference_info);
    assert(slot48 == iface->set_gnss_config_para);
    assert(reinterpret_cast<const void*>(slot40) != reinterpret_cast<const void*>(slot48));

    // Invoke all auxiliary vtable slots directly
    assert(slot40(1, nullptr) == 0);
    GnssConfigParameter cfg{};
    cfg.size = sizeof(cfg);
    cfg.startCategory = 1;
    cfg.u.gnssBasicConfig.size = sizeof(cfg.u.gnssBasicConfig);
    cfg.u.gnssBasicConfig.minInterval = 1000;
    cfg.u.gnssBasicConfig.gnssMode = 1;
    assert(slot48(&cfg) == 0);
    assert(slot48(nullptr) == 0);
    assert(iface->delete_auxiliary_data != nullptr);
    iface->delete_auxiliary_data(0xFFFFu);
    assert(iface->inject_predict_gnss_data != nullptr);
    assert(iface->inject_predict_gnss_data(nullptr, 0) == 0);
    assert(iface->get_cached_locations_size != nullptr);
    assert(iface->get_cached_locations_size() == 0);
    assert(iface->flush_cached_gnss_locations != nullptr);
    iface->flush_cached_gnss_locations();
    assert(iface->get_gnss_module_iface != nullptr);
}

void test_module_ifaces(const GnssVendorIface* iface) {
    // Module 1: AGNSS (0x30 bytes)
    const auto* agnss = static_cast<const AgnssModuleInterface*>(iface->get_gnss_module_iface(1));
    assert(agnss != nullptr);
    assert(agnss->size == 0x30);
    assert(agnss->setAgnssCallback != nullptr);
    assert(agnss->setAgnssReferenceInfo != nullptr);
    assert(agnss->setSetid != nullptr);
    assert(agnss->setAgnssServer != nullptr);
    assert(agnss->onNetworkStateChange != nullptr);
    assert(agnss->setAgnssCallback(nullptr) == true);
    assert(agnss->setAgnssReferenceInfo(nullptr) == true);
    assert(agnss->setSetid(1, "", 0) == true);
    assert(agnss->setAgnssServer(1, "", 0, 0) == true);
    agnss->onNetworkStateChange(nullptr);

    // Module 2: Geofence (0x20 bytes)
    const auto* geo = static_cast<const GeofenceModuleInterface*>(iface->get_gnss_module_iface(2));
    assert(geo != nullptr);
    assert(geo->size == 0x20);
    assert(geo->setCallback != nullptr);
    assert(geo->addGnssGeofence != nullptr);
    assert(geo->deleteGnssGeofence != nullptr);
    assert(geo->setCallback(nullptr) == true);
    assert(geo->addGnssGeofence(1, 31.2304, 121.4737, 50.0, 1) == false);
    assert(geo->deleteGnssGeofence(1) == true);

    // Module 3: NI (0x20 bytes)
    const auto* ni = static_cast<const GnssNetInitiatedInterface*>(iface->get_gnss_module_iface(3));
    assert(ni != nullptr);
    assert(ni->size == 0x20);
    assert(ni->setCallback != nullptr);
    assert(ni->sendUserResponse != nullptr);
    assert(ni->sendNetworkInitiatedMsg != nullptr);
    ni->setCallback(nullptr);
    ni->sendUserResponse(1, 1);
    ni->sendNetworkInitiatedMsg(nullptr, 0);

    // Unknown module IDs must return nullptr
    assert(iface->get_gnss_module_iface(0) == nullptr);
    assert(iface->get_gnss_module_iface(-1) == nullptr);
    assert(iface->get_gnss_module_iface(4) == nullptr);
    assert(iface->get_gnss_module_iface(99) == nullptr);
}

} // namespace

int main() {
    char sock_path[128];
    snprintf(sock_path, sizeof(sock_path), "/tmp/macmony_gnss_test_%d.sock", (int)getpid());
    unlink(sock_path);
    setenv("MACMONY_GNSS_SOCK", sock_path, 1);

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(lfd >= 0);
    struct sockaddr_un un{};
    un.sun_family = AF_UNIX;
    snprintf(un.sun_path, sizeof(un.sun_path), "%s", sock_path);
    assert(bind(lfd, (struct sockaddr*)&un, sizeof(un)) == 0);
    assert(listen(lfd, 4) == 0);

    const GnssVendorIface* iface = GnssVendorInterface.get_gnss_interface();

    // 1. Verify vtable ABI, +40/+48 offsets, auxiliary slots, and module stubs
    test_vtable_abi_and_slots(iface);
    test_module_ifaces(iface);

    // Null callback table must be rejected cleanly
    {
        CallerLockGuard guard;
        assert(iface->enable_gnss(nullptr) == -1);
    }

    GnssCallbackStruct cb{};
    cb.size = sizeof(cb);
    cb.gnssCallback.size = sizeof(cb.gnssCallback);
    cb.gnssCallback.locationUpdate = test_loc_cb;
    cb.gnssCallback.gnssWorkingStatusUpdate = test_status_cb;
    cb.gnssCacheCallback.size = sizeof(cb.gnssCacheCallback);

    // 2. EnableGnss under non-reentrant caller lock (must NOT fire status callback)
    {
        CallerLockGuard guard;
        assert(iface->enable_gnss(&cb) == 0);
    }
    assert(g_status_count.load(std::memory_order_acquire) == 0);

    int cfd = accept(lfd, nullptr, nullptr);
    assert(cfd >= 0);

    // 3. StartGnss under caller lock -> verify '1' sent and no synchronous status callback
    {
        CallerLockGuard guard;
        assert(iface->start_gnss(1) == 0);
    }
    assert(g_status_count.load(std::memory_order_acquire) == 0);
    assert(recv_cmd_byte(cfd) == '1');

    // 4. Send corrupted-magic fix (ignored), then valid fix split across two writes
    MacmonyGnssFix bad_fix = make_fix(1.0, 2.0, 3.0, 100);
    bad_fix.magic = 0xDEADBEEFu;
    assert(send(cfd, &bad_fix, sizeof(bad_fix), 0) == (ssize_t)sizeof(bad_fix));

    MacmonyGnssFix fix = make_fix(31.2304, 121.4737, 12.5, 1767081600000ll);
    const auto* raw_fix = reinterpret_cast<const uint8_t*>(&fix);
    assert(send(cfd, raw_fix, 20, 0) == 20);
    usleep(5000);
    assert(send(cfd, raw_fix + 20, sizeof(fix) - 20, 0) == (ssize_t)(sizeof(fix) - 20));

    for (int i = 0; i < 100 && g_loc_count.load(std::memory_order_acquire) == 0; ++i) {
        usleep(10000);
    }
    assert(g_loc_count.load(std::memory_order_acquire) == 1);
    {
        std::lock_guard<std::mutex> lock(g_caller_mu);
        assert(g_last_loc.size == 88);
        assert(std::fabs(g_last_loc.latitude - 31.2304) < 1e-6);
        assert(std::fabs(g_last_loc.longitude - 121.4737) < 1e-6);
        assert(std::fabs(g_last_loc.altitude - 12.5) < 1e-6);
        assert(std::fabs(g_last_loc.speed - 1.5f) < 1e-4f);
        assert(std::fabs(g_last_loc.bearing - 90.0f) < 1e-4f);
        assert(std::fabs(g_last_loc.horizontalAccuracy - 10.0f) < 1e-4f);
        assert(g_last_loc.timeForFix == 1767081600000ll);
        assert(g_last_loc.timeSinceBoot > 0);
        assert(g_last_loc.timeUncertainty == 0);
        assert(g_last_loc.fieldValidity == 0x1Fu);
    }

    // 5. StopGnss under caller lock -> verify '0' sent and fixes suppressed while stopped
    {
        CallerLockGuard guard;
        assert(iface->stop_gnss(1) == 0);
    }
    assert(g_status_count.load(std::memory_order_acquire) == 0);
    assert(recv_cmd_byte(cfd) == '0');

    MacmonyGnssFix suppressed = make_fix(10.0, 20.0, 5.0, 1767081601000ll);
    assert(send(cfd, &suppressed, sizeof(suppressed), 0) == (ssize_t)sizeof(suppressed));
    usleep(30000);
    assert(g_loc_count.load(std::memory_order_acquire) == 1);

    // 6. DisableGnss under caller lock (no status callback, no deadlock)
    {
        CallerLockGuard guard;
        assert(iface->disable_gnss() == 0);
    }
    assert(g_status_count.load(std::memory_order_acquire) == 0);
    close(cfd);

    // 7. Re-enable cycle + concurrent in-flight locationUpdate vs DisableGnss
    //    (proves DisableGnss while holding caller lock does not AB-BA deadlock
    //    with a reader thread delivering a location callback).
    {
        CallerLockGuard guard;
        assert(iface->enable_gnss(&cb) == 0);
    }
    int cfd2 = accept(lfd, nullptr, nullptr);
    assert(cfd2 >= 0);

    {
        CallerLockGuard guard;
        assert(iface->start_gnss(1) == 0);
    }
    assert(recv_cmd_byte(cfd2) == '1');

    g_entered_loc_cb.store(false, std::memory_order_release);
    g_release_loc_cb.store(false, std::memory_order_release);
    g_hold_loc_cb.store(true, std::memory_order_release);
    MacmonyGnssFix fix2 = make_fix(39.9042, 116.4074, 43.5, 1767081602000ll);
    assert(send(cfd2, &fix2, sizeof(fix2), 0) == (ssize_t)sizeof(fix2));

    for (int i = 0; i < 100 && !g_entered_loc_cb.load(std::memory_order_acquire); ++i) {
        usleep(5000);
    }
    assert(g_entered_loc_cb.load(std::memory_order_acquire));

    // DisableGnss directly while started and while locationUpdate is in flight
    // waiting on g_caller_mu (would AB-BA deadlock if disable_gnss joined the thread).
    {
        CallerLockGuard guard;
        g_release_loc_cb.store(true, std::memory_order_release);
        usleep(5000);
        assert(iface->disable_gnss() == 0);
    }
    g_hold_loc_cb.store(false, std::memory_order_release);
    assert(recv_cmd_byte(cfd2) == '0');

    for (int i = 0; i < 100 && g_loc_count.load(std::memory_order_acquire) < 2; ++i) {
        usleep(10000);
    }
    assert(g_loc_count.load(std::memory_order_acquire) == 2);
    {
        std::lock_guard<std::mutex> lock(g_caller_mu);
        assert(std::fabs(g_last_loc.latitude - 39.9042) < 1e-6);
        assert(std::fabs(g_last_loc.longitude - 116.4074) < 1e-6);
        assert(std::fabs(g_last_loc.altitude - 43.5) < 1e-6);
    }
    assert(g_status_count.load(std::memory_order_acquire) == 0);

    close(cfd2);
    close(lfd);
    unlink(sock_path);
    printf("VENDOR_GNSS_UNIT_TEST_PASS (all 7 ABI, deadlock, module, & socket cases)\n");
    return 0;
}
