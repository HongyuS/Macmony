// Host unit test for drivers/gnss/vendor_gnss.cc exercising the real Unix
// domain socket round-trip, on-demand start/stop signaling, and exact 88-byte
// HarmonyOS GnssLocation callback delivery under ASan + UBSan.
#include <atomic>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

extern "C" int HiLogPrint(int, int, unsigned, const char*, const char*, ...) { return 0; }

#include "../../../drivers/gnss/vendor_gnss.cc"

namespace {
std::atomic<int> g_loc_count{0};
std::atomic<int> g_status_last{0};
GnssLocation g_last_loc{};

void test_loc_cb(GnssLocation* loc) {
    assert(loc != nullptr);
    assert(loc->size == sizeof(GnssLocation));
    g_last_loc = *loc;
    g_loc_count.fetch_add(1, std::memory_order_release);
}

void test_status_cb(uint16_t* st) {
    assert(st != nullptr);
    g_status_last.store((int)*st, std::memory_order_release);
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
    assert(listen(lfd, 2) == 0);

    // 1. Verify exported GnssVendorInterface device + table
    assert(GnssVendorInterface.size == sizeof(GnssVendorDevice));
    assert(GnssVendorInterface.get_gnss_interface != nullptr);
    const GnssVendorIface* iface = GnssVendorInterface.get_gnss_interface();
    assert(iface != nullptr);
    assert(iface->size == sizeof(GnssVendorIface));

    GnssCallbackStruct cb{};
    cb.size = sizeof(cb);
    cb.gnssCallback.size = sizeof(cb.gnssCallback);
    cb.gnssCallback.locationUpdate = test_loc_cb;
    cb.gnssCallback.gnssWorkingStatusUpdate = test_status_cb;
    cb.gnssCacheCallback.size = sizeof(cb.gnssCacheCallback);

    assert(iface->enable_gnss(&cb) == 0);
    assert(g_status_last.load() == 3); // ENGINE_ON

    int cfd = accept(lfd, nullptr, nullptr);
    assert(cfd >= 0);

    // 2. StartGnss -> verify '1' sent over Unix socket
    assert(iface->start_gnss(1) == 0);
    assert(g_status_last.load() == 1); // SESSION_BEGIN
    char req[8]{};
    ssize_t rn = recv(cfd, req, sizeof(req), 0);
    assert(rn >= 1 && req[0] == '1');

    // 3. Send a binary MacmonyGnssFix -> verify GnssLocation callback receives exact coordinates
    MacmonyGnssFix fix{};
    fix.magic = kMacmonyGnssFixMagic;
    fix.version = kMacmonyGnssFixVersion;
    fix.flags = kMacmonyGnssFlagLatLon | kMacmonyGnssFlagAltitude | kMacmonyGnssFlagSpeed |
                kMacmonyGnssFlagBearing | kMacmonyGnssFlagAccuracy;
    fix.latitude = 31.2304;
    fix.longitude = 121.4737;
    fix.altitude = 12.5;
    fix.speed = 1.5f;
    fix.bearing = 90.0f;
    fix.accuracy = 10.0f;
    fix.timestamp_ms = 1767081600000ll;
    assert(send(cfd, &fix, sizeof(fix), 0) == (ssize_t)sizeof(fix));

    for (int i = 0; i < 100 && g_loc_count.load(std::memory_order_acquire) == 0; ++i) {
        usleep(10000);
    }
    assert(g_loc_count.load(std::memory_order_acquire) == 1);
    assert(std::fabs(g_last_loc.latitude - 31.2304) < 1e-6);
    assert(std::fabs(g_last_loc.longitude - 121.4737) < 1e-6);
    assert(std::fabs(g_last_loc.altitude - 12.5) < 1e-6);
    assert(std::fabs(g_last_loc.horizontalAccuracy - 10.0f) < 1e-4f);
    assert(g_last_loc.timeForFix == 1767081600000ll);
    assert(g_last_loc.fieldValidity == 0x1Fu);

    // 4. StopGnss -> verify '0' sent over Unix socket
    assert(iface->stop_gnss(1) == 0);
    assert(g_status_last.load() == 2); // SESSION_END
    rn = recv(cfd, req, sizeof(req), 0);
    assert(rn >= 1 && req[0] == '0');

    // 5. DisableGnss -> clean thread join & ENGINE_OFF
    assert(iface->disable_gnss() == 0);
    assert(g_status_last.load() == 4); // ENGINE_OFF

    close(cfd);
    close(lfd);
    unlink(sock_path);
    printf("VENDOR_GNSS_UNIT_TEST_PASS (all 5 ABI & socket cases)\n");
    return 0;
}
