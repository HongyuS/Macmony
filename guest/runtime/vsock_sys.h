// Shared wire constants and IPC structs for the Macmony guest ecosystem sync
// daemon (AF_VSOCK port 5005) and HarmonyOS GNSS vendor adapter.
#ifndef MACMONY_VSOCK_SYS_H
#define MACMONY_VSOCK_SYS_H

#include <stdint.h>
#include <stddef.h>

enum {
    kMacmonySysDefaultPort = 5005u,
    kMacmonySysMaxLineBytes = 8192u,
    kMacmonySysProtoVersion = 1u,
};

#define MACMONY_GNSS_SOCK_PATH "/dev/msh/gnss.sock"
#define MACMONY_SYS_SYNC_FIFO_PATH "/dev/msh/sys_sync.fifo"
#define MACMONY_SYS_UEVENT_NEXT_PATH "/dev/msh/uevent.next"
#define MACMONY_SYS_NET_MODE_PATH "/dev/msh/net_mode"
#define MACMONY_SYS_WIFI_PATH "/dev/msh/wifi"
#define MACMONY_SYS_ZONE_PATH "/dev/msh/zone"

enum {
    kMacmonyGnssFixMagic = 0x4D474E53u, // "MGNS"
    kMacmonyGnssFixVersion = 1u,
    kMacmonyGnssFlagLatLon = 1u << 0,
    kMacmonyGnssFlagAltitude = 1u << 1,
    kMacmonyGnssFlagSpeed = 1u << 2,
    kMacmonyGnssFlagBearing = 1u << 3,
    kMacmonyGnssFlagAccuracy = 1u << 4,
};

struct MacmonyGnssFix {
    uint32_t magic;
    uint32_t version;
    uint32_t flags;
    uint32_t reserved;
    double latitude;
    double longitude;
    double altitude;
    float speed;
    float bearing;
    float accuracy;
    float reserved_f;
    int64_t timestamp_ms;
};

#ifdef __cplusplus
static_assert(sizeof(MacmonyGnssFix) == 64, "MacmonyGnssFix must be 64 bytes");
#else
_Static_assert(sizeof(struct MacmonyGnssFix) == 64, "MacmonyGnssFix must be 64 bytes");
#endif

#endif // MACMONY_VSOCK_SYS_H
