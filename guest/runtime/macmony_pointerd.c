// HarmonyOS guest PC mouse/pointer bridge daemon.
// Runs inside the msh runtime and translates host absolute cursor coordinates
// (EV_ABS ABS_X/ABS_Y + EV_KEY BTN_* + EV_REL REL_*WHEEL* + EV_SYN) forwarded
// by macmony_inputd over /dev/msh/pointer.fifo into native hardware mouse
// events (EV_REL REL_X/REL_Y + EV_KEY BTN_* + EV_REL REL_*WHEEL* + EV_SYN) on
// /dev/input/event3.
//
// Routing all mouse motion, buttons, and wheel events through /dev/input/event3
// ensures HarmonyOS mmi_service runs its complete genuine hardware mouse
// pipeline (libinput -> EventNormalizeHandler -> MouseTransformProcessor with
// TOOL_TYPE_MOUSE -> InputWindowsManager hover/enter/leave/hit-test ->
// UpdateHardwareCursor) with zero per-move Binder IPC overhead.
//
// Exact 1:1 zero-drift coordinate fidelity is maintained by:
//   1. Valid linear MouseDynamic (standard_ppi=220.0) + flat fallback mouse curves
//      in pointer_motion_acceleration_config.json (cached once at boot, zero
//      per-move JSON disk I/O, immune to velocity & pointer speed settings).
//   2. One-shot InputManager::SetPointerLocation anchoring on initial motion and
//      after any display resize published in /dev/msh/display_info.
//   3. Exact sub-pixel error-diffused EV_REL conversion matching MMI's
//      factor * (displayPPI / 220.0) math, advancing tracked position only on
//      confirmed successful writes to /dev/input/event3.
//   4. Lockless closed-loop feedback from /dev/msh/cursor_pos.shm (published by
//      composer_host on visible UpdateHardwareCursor updates): quiescent snap
//      after idle/re-entry/trackpad gestures, time-aligned ring-buffer drift
//      correction during sustained continuous motion, and idle residual verify.
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "vsock_input.h"

struct LinuxInputEvent {
    int64_t tv_sec;
    int64_t tv_usec;
    uint16_t type;
    uint16_t code;
    int32_t value;
};
_Static_assert(sizeof(struct LinuxInputEvent) == 24, "LinuxInputEvent must be 24 bytes");

enum {
    kEvSyn = 0x00,
    kEvKey = 0x01,
    kEvRel = 0x02,
    kEvAbs = 0x03,

    kSynReport = 0x00,
    kRelX = 0x00,
    kRelY = 0x01,
    kAbsX = 0x00,
    kAbsY = 0x01,

    kRelHWheel = 0x06,
    kRelWheel = 0x08,
    kRelWheelHiRes = 0x0B,
    kRelHWheelHiRes = 0x0C,

    kHistCap = 32,
};

typedef int (*HiLogPrintFn)(unsigned int, unsigned int, unsigned int, const char*, const char*, ...);
static HiLogPrintFn g_hilog_print = NULL;

struct OhosPointerApi {
    void* ohinput_lib;
    void* mmi_client_lib;
    void* dm_lib;

    int32_t (*SetPointerVisible)(bool);
    void* (*InputManager_GetInstance)(void);
    int32_t (*InputManager_SetPointerLocation)(void*, int32_t, int32_t, int32_t);
    void* (*ScreenManager_GetInstance)(void);
    void* ScreenManager_GetScreenById;
    int32_t (*Screen_SetResolution)(const void*, uint32_t, uint32_t, uint32_t);
    int32_t (*Screen_SetScreenActiveMode)(void*, uint32_t);
};

struct DisplayGeom {
    uint32_t gen;
    int32_t width;
    int32_t height;
    int32_t dpi;
    uint32_t phy_w_mm;
    uint32_t phy_h_mm;
    int32_t mode_w;
    int32_t mode_h;
    uint32_t mode_id;
    double mmi_scale;
};

struct MotionSample {
    uint64_t mono_ns;
    double est_x;
    double est_y;
};

static void ptr_log(const char* fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    printf("%s\n", msg);
    fflush(stdout);
    if (g_hilog_print) {
        g_hilog_print(3u, 5u, 0xD001400u, "mshptr", "%{public}s", msg);
    }
}

static double my_sqrt(double x) {
    if (x <= 0.0) return 0.0;
    double r = x;
    for (int i = 0; i < 24; ++i) {
        r = 0.5 * (r + x / r);
    }
    return r;
}

static double my_fabs(double x) {
    return (x < 0.0) ? -x : x;
}

static int32_t round_i32(double v) {
    if (v >= 0.0) return (int32_t)(v + 0.5);
    return (int32_t)(v - 0.5);
}

// Matches HarmonyOS MouseTransformProcessor::UpdateMouseMoveLocation +
// PointerMotionAcceleration::DynamicAccelerateMouse + CalcDynamicMouseGain
// with our flat MouseDynamic curve (standard_ppi = 320.0, speeds = 1.0).
// Choosing standard_ppi = 320.0 keeps scale <= 1.0 across 160..320 DPI so every
// pixel is reachable with <= 0.5 px quantization error (1:1 exact at 320 DPI).
static double compute_mmi_scale(int32_t w, int32_t h, uint32_t phy_w_mm, uint32_t phy_h_mm) {
    if (w <= 0 || h <= 0 || phy_w_mm == 0u || phy_h_mm == 0u) return 1.0;
    double dw_px = (double)w;
    double dh_px = (double)h;
    double dw_mm = (double)phy_w_mm;
    double dh_mm = (double)phy_h_mm;
    double diag_px = my_sqrt(dw_px * dw_px + dh_px * dh_px);
    double diag_mm = my_sqrt(dw_mm * dw_mm + dh_mm * dh_mm);
    if (diag_mm <= 0.0) return 1.0;
    const double mm_per_in = 25.399999618530273;
    double display_ppi = (diag_px * mm_per_in) / diag_mm;
    int diag_in = (int)(diag_mm / mm_per_in);
    double factor = 1.0;
    if (diag_in >= 1 && diag_in < 8) factor = 0.699999988079071;      // 0.7f
    else if (diag_in >= 18 && diag_in < 27) factor = 1.2000000476837158; // 1.2f
    else if (diag_in >= 27 && diag_in < 55) factor = 1.600000023841858;  // 1.6f
    else if (diag_in >= 55) factor = 2.4000000953674316;                 // 2.4f
    double gain = display_ppi / 320.0;
    double total = factor * gain;
    if (total < 0.05 || total > 20.0) return 1.0;
    return total;
}

static int read_display_geom(struct DisplayGeom* g) {
    int fd = open("/dev/msh/display_info", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    char buf[128];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = '\0';

    unsigned gen = 0, pw = 0, ph = 0, mid = 0;
    int w = 0, h = 0, dpi = 0, mw = 0, mh = 0;
    int parsed = sscanf(buf, "%u %d %d %d %u %u %d %d %u",
                        &gen, &w, &h, &dpi, &pw, &ph, &mw, &mh, &mid);
    if (parsed < 6) {
        return 0;
    }
    if (w <= 0 || h <= 0) return 0;
    if (parsed < 9 || mw <= 0 || mh <= 0) {
        mw = w;
        mh = h;
        mid = 0u;
    }
    int changed = (gen != g->gen || w != g->width || h != g->height ||
                   dpi != g->dpi || pw != g->phy_w_mm || ph != g->phy_h_mm ||
                   mw != g->mode_w || mh != g->mode_h || mid != g->mode_id);
    g->gen = gen;
    g->width = w;
    g->height = h;
    g->dpi = dpi;
    g->phy_w_mm = pw;
    g->phy_h_mm = ph;
    g->mode_w = mw;
    g->mode_h = mh;
    g->mode_id = mid;
    // HarmonyOS mmi_service computes display_ppi from the active physical mode's
    // pixel dimensions divided by the boot physical panel mm reported at init.
    g->mmi_scale = compute_mmi_scale(mw, mh, pw, ph);
    return changed ? 2 : 1;
}

static int ptr_api_init(struct OhosPointerApi* api) {
    memset(api, 0, sizeof(*api));
    api->mmi_client_lib = dlopen("/system/lib64/platformsdk/libmmi-client.z.so", RTLD_NOW | RTLD_LOCAL);
    if (!api->mmi_client_lib) {
        fprintf(stderr, "MACMONY_POINTERD_ERR dlopen libmmi-client.z.so: %s\n", dlerror());
        return 0;
    }
    if (!g_hilog_print) {
        *(void**)(&g_hilog_print) = dlsym(RTLD_DEFAULT, "HiLogPrint");
    }

    *(void**)(&api->InputManager_GetInstance) =
        dlsym(api->mmi_client_lib, "_ZN4OHOS3MMI12InputManager11GetInstanceEv");
    *(void**)(&api->InputManager_SetPointerLocation) =
        dlsym(api->mmi_client_lib, "_ZN4OHOS3MMI12InputManager18SetPointerLocationEiii");

    if (!api->InputManager_GetInstance || !api->InputManager_SetPointerLocation) {
        fprintf(stderr, "MACMONY_POINTERD_ERR missing InputManager::SetPointerLocation\n");
        dlclose(api->mmi_client_lib);
        api->mmi_client_lib = NULL;
        return 0;
    }

    api->ohinput_lib = dlopen("/system/lib64/ndk/libohinput.so", RTLD_NOW | RTLD_LOCAL);
    if (api->ohinput_lib) {
        *(void**)(&api->SetPointerVisible) = dlsym(api->ohinput_lib, "OH_Input_SetPointerVisible");
    }

    api->dm_lib = dlopen("/system/lib64/libdm.z.so", RTLD_NOW | RTLD_LOCAL);
    if (api->dm_lib) {
        *(void**)(&api->ScreenManager_GetInstance) =
            dlsym(api->dm_lib, "_ZN4OHOS5Rosen13ScreenManager11GetInstanceEv");
        api->ScreenManager_GetScreenById =
            dlsym(api->dm_lib, "_ZN4OHOS5Rosen13ScreenManager13GetScreenByIdEm");
        *(void**)(&api->Screen_SetResolution) =
            dlsym(api->dm_lib, "_ZNK4OHOS5Rosen6Screen13SetResolutionEjjj");
        *(void**)(&api->Screen_SetScreenActiveMode) =
            dlsym(api->dm_lib, "_ZN4OHOS5Rosen6Screen19SetScreenActiveModeEj");
    }
    return 1;
}

static void ptr_api_destroy(struct OhosPointerApi* api) {
    if (api->dm_lib) dlclose(api->dm_lib);
    if (api->ohinput_lib) dlclose(api->ohinput_lib);
    if (api->mmi_client_lib) dlclose(api->mmi_client_lib);
    memset(api, 0, sizeof(*api));
}

static void* dm_get_screen_by_id(struct OhosPointerApi* api, uint64_t screen_id) {
    if (!api || !api->ScreenManager_GetInstance || !api->ScreenManager_GetScreenById) return NULL;
    void* mgr = api->ScreenManager_GetInstance();
    if (!mgr) return NULL;
    void* sptr_room[2] = { NULL, NULL };
    register void* x0 __asm__("x0") = mgr;
    register uint64_t x1 __asm__("x1") = screen_id;
    register void* x8 __asm__("x8") = sptr_room;
    register void* x9 __asm__("x9") = api->ScreenManager_GetScreenById;
    __asm__ volatile(
        "blr x9"
        : "+r"(x0), "+r"(x1), "+r"(x8), "+r"(x9)
        :
        : "x2", "x3", "x4", "x5", "x6", "x7", "x10", "x11", "x12", "x13",
          "x14", "x15", "x16", "x17", "x18", "x30", "memory", "cc",
          "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7",
          "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23",
          "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31");
    return sptr_room[0];
}

static int32_t apply_screen_resolution(struct OhosPointerApi* api,
                                       uint32_t mode_id,
                                       int32_t w,
                                       int32_t h,
                                       int32_t dpi) {
    if (!api || !api->Screen_SetResolution || w <= 0 || h <= 0) return -999;
    static void* cached_screen0 = NULL;
    static uint32_t cur_mode = 0u;
    if (!cached_screen0) {
        cached_screen0 = dm_get_screen_by_id(api, 0u);
    }
    if (!cached_screen0) return -998;
    if (api->Screen_SetScreenActiveMode && mode_id != cur_mode) {
        int32_t mrc = api->Screen_SetScreenActiveMode(cached_screen0, mode_id);
        ptr_log("MACMONY_POINTERD_SET_MODE mode=%u rc=%d", mode_id, mrc);
        if (mrc == 0) cur_mode = mode_id;
    }
    uint32_t eff_dpi = (dpi >= 80 && dpi <= 1000) ? (uint32_t)dpi : 220u;
    return api->Screen_SetResolution(cached_screen0, (uint32_t)w, (uint32_t)h, eff_dpi);
}

static int32_t set_cursor_location(struct OhosPointerApi* api, int32_t x, int32_t y) {
    void* mgr = api->InputManager_GetInstance();
    if (!mgr) return -1;
    return api->InputManager_SetPointerLocation(mgr, x, y, 0);
}

static int write_evdev_events(int fd, const struct LinuxInputEvent* evs, size_t count) {
    if (fd < 0 || count == 0) return 0;
    const uint8_t* p = (const uint8_t*)evs;
    size_t rem = count * sizeof(struct LinuxInputEvent);
    int retries = 0;
    while (rem > 0) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN && retries++ < 25) {
                struct pollfd pfd = { fd, POLLOUT, 0 };
                (void)poll(&pfd, 1, 10);
                continue;
            }
            return 0;
        }
        p += w;
        rem -= (size_t)w;
    }
    return 1;
}

static int run_selftest(void) {
    struct OhosPointerApi api;
    if (!ptr_api_init(&api)) return 1;
    int32_t vis_rc = api.SetPointerVisible ? api.SetPointerVisible(true) : -999;
    int32_t set1 = set_cursor_location(&api, 320, 220);
    int32_t set2 = set_cursor_location(&api, 640, 400);
    struct DisplayGeom g;
    memset(&g, 0, sizeof(g));
    g.mmi_scale = 1.0;
    int has_geom = read_display_geom(&g);
    ptr_log("POINTERD_SELFTEST vis=%d set1=%d set2=%d geom=%d(%dx%d@%ddpi phy=%ux%u scale=%.4f)",
            vis_rc, set1, set2, has_geom, g.width, g.height, g.dpi, g.phy_w_mm, g.phy_h_mm, g.mmi_scale);
    ptr_api_destroy(&api);
    return (set1 == 0 && set2 == 0) ? 0 : 1;
}

struct MouseFrame {
    int has_x;
    int has_y;
    int32_t x;
    int32_t y;
    int has_btn;
    uint16_t btn_code;
    int32_t btn_val;
    int32_t wheel_v;
    int32_t wheel_v_hires;
    int32_t wheel_h;
    int32_t wheel_h_hires;
};

static uint64_t mono_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

struct PtrProfBucket {
    uint32_t vals[256];
    uint32_t count;
    uint32_t head;
};

static void ptr_prof_push(struct PtrProfBucket* b, uint64_t ns) {
    b->vals[b->head & 255u] = (uint32_t)(ns / 1000ull);
    b->head++;
    if (b->count < 256u) b->count++;
}

static void ptr_prof_pct(const struct PtrProfBucket* b, uint32_t* p50, uint32_t* p95, uint32_t* mx) {
    *p50 = *p95 = *mx = 0;
    if (!b->count) return;
    uint32_t tmp[256];
    for (uint32_t i = 0; i < b->count; i++) tmp[i] = b->vals[i];
    for (uint32_t i = 1; i < b->count; i++) {
        uint32_t v = tmp[i], j = i;
        while (j > 0 && tmp[j - 1] > v) { tmp[j] = tmp[j - 1]; j--; }
        tmp[j] = v;
    }
    *p50 = tmp[(b->count - 1) * 50 / 100];
    *p95 = tmp[(b->count - 1) * 95 / 100];
    *mx = tmp[b->count - 1];
}

static int ptr_prof_on(void) {
    static int en = -1;
    if (en < 0) {
        const char* e = getenv("MACMONY_FRAME_PROFILE");
        en = (e && e[0] && strcmp(e, "0") != 0) ? 1 : 0;
    }
    return en;
}

static struct PtrProfBucket g_prof_evrel;
static uint64_t g_prof_win_ns = 0;
static uint32_t g_prof_anchors = 0;

struct PointerState {
    struct DisplayGeom geom;
    uint64_t last_geom_check_ns;
    const struct MacmonyCursorPosShm* cursor_shm;
    uint64_t last_shm_open_ns;

    int32_t last_tx;
    int32_t last_ty;
    int have_target;
    double cur_x;
    double cur_y;
    int anchored;
    int visible_sent;

    uint64_t move_count;
    uint64_t last_motion_write_ns;
    uint32_t last_seen_cursor_gen;
    uint32_t continuous_err_streak;
    uint32_t reconcile_count;
    uint32_t write_fail_count;

    int needs_idle_verify;
    int idle_fix_attempts;
    int idle_wait_ticks;

    struct MotionSample hist[kHistCap];
    uint32_t hist_head;
    uint32_t hist_count;

    // Sub-detent REL_WHEEL_HI_RES remainder accumulator for senders that emit
    // hi-res wheel events without discrete REL_WHEEL detents.
    int32_t hires_rem_v;
    int32_t hires_rem_h;
    uint64_t last_hires_scroll_ns;
};

static int32_t clamp_i32(int32_t v, int32_t lo, int32_t hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static double clamp_f64(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static void hist_reset(struct PointerState* st) {
    st->hist_head = 0;
    st->hist_count = 0;
    st->continuous_err_streak = 0;
}

static void hist_push(struct PointerState* st, uint64_t ts_ns, double x, double y) {
    st->hist[st->hist_head & (kHistCap - 1u)] = (struct MotionSample){ ts_ns, x, y };
    st->hist_head++;
    if (st->hist_count < kHistCap) st->hist_count++;
}

static void hist_shift(struct PointerState* st, double dx, double dy) {
    double max_x = (st->geom.width > 0) ? (double)(st->geom.width - 1) : 100000.0;
    double max_y = (st->geom.height > 0) ? (double)(st->geom.height - 1) : 100000.0;
    for (uint32_t i = 0; i < st->hist_count; ++i) {
        uint32_t idx = (st->hist_head - 1u - i) & (kHistCap - 1u);
        st->hist[idx].est_x = clamp_f64(st->hist[idx].est_x + dx, 0.0, max_x);
        st->hist[idx].est_y = clamp_f64(st->hist[idx].est_y + dy, 0.0, max_y);
    }
}

static int read_cursor_pos_shm(struct PointerState* st, uint64_t now_ns, struct MacmonyCursorPosShm* out) {
    if (!st->cursor_shm) {
        if (now_ns - st->last_shm_open_ns < 500000000ull) return 0;
        st->last_shm_open_ns = now_ns;
        int fd = open(MACMONY_CURSOR_POS_SHM_PATH, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return 0;
        void* mm = mmap(NULL, sizeof(struct MacmonyCursorPosShm), PROT_READ, MAP_SHARED, fd, 0);
        close(fd);
        if (mm == MAP_FAILED) return 0;
        st->cursor_shm = (const struct MacmonyCursorPosShm*)mm;
    }
    const struct MacmonyCursorPosShm* shm = st->cursor_shm;
    for (int attempt = 0; attempt < 4; ++attempt) {
        uint32_t s1 = __atomic_load_n(&shm->seq, __ATOMIC_ACQUIRE);
        if (s1 & 1u) continue;
        struct MacmonyCursorPosShm snap;
        memcpy(&snap, shm, sizeof(snap));
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        uint32_t s2 = __atomic_load_n(&shm->seq, __ATOMIC_ACQUIRE);
        if (s1 != s2) continue;
        if (snap.magic != MACMONY_CURSOR_POS_SHM_MAGIC ||
            snap.version != MACMONY_CURSOR_POS_SHM_VERSION) {
            return 0;
        }
        if ((snap.flags & MACMONY_CURSOR_POS_FLAG_VISIBLE) == 0u) return 0;
        if (st->geom.width > 0 && st->geom.height > 0) {
            if (snap.disp_gen != st->geom.gen ||
                snap.disp_w != st->geom.width ||
                snap.disp_h != st->geom.height) {
                return 0;
            }
            if (snap.x < 0 || snap.x >= st->geom.width ||
                snap.y < 0 || snap.y >= st->geom.height) {
                return 0;
            }
        }
        *out = snap;
        return 1;
    }
    return 0;
}

static void refresh_geom_if_needed(struct OhosPointerApi* api,
                                   struct PointerState* st,
                                   uint64_t now_ns,
                                   int force) {
    if (!force && st->geom.width > 0 && (now_ns - st->last_geom_check_ns) < 50000000ull) {
        return;
    }
    st->last_geom_check_ns = now_ns;
    int rc = read_display_geom(&st->geom);
    if (rc == 2) {
        ptr_log("MACMONY_POINTERD_GEOM gen=%u %dx%d@%ddpi mode=%u(%dx%d) phy=%ux%umm scale=%.4f",
                st->geom.gen, st->geom.width, st->geom.height, st->geom.dpi,
                st->geom.mode_id, st->geom.mode_w, st->geom.mode_h,
                st->geom.phy_w_mm, st->geom.phy_h_mm, st->geom.mmi_scale);
        if (st->geom.gen > 1u && api) {
            int32_t sres = apply_screen_resolution(api, st->geom.mode_id,
                                                   st->geom.width, st->geom.height, st->geom.dpi);
            ptr_log("MACMONY_POINTERD_SET_RES gen=%u %dx%d@%ddpi rc=%d",
                    st->geom.gen, st->geom.width, st->geom.height, st->geom.dpi, sres);
        }
        // Re-anchor after a display resize so HarmonyOS's clamped cursor position
        // matches our tracker with zero offset.
        st->anchored = 0;
        st->needs_idle_verify = 0;
        st->idle_fix_attempts = 0;
        hist_reset(st);
    }
}

static void reconcile_before_move(struct PointerState* st, uint64_t now_ns) {
    if (!st->anchored) return;
    struct MacmonyCursorPosShm snap;
    if (!read_cursor_pos_shm(st, now_ns, &snap)) return;

    int gen_advanced = (snap.update_gen != st->last_seen_cursor_gen);
    uint64_t since_write_ns = (now_ns >= st->last_motion_write_ns)
                                  ? (now_ns - st->last_motion_write_ns)
                                  : 0ull;

    // 1. Quiescent snap: once >= 35 ms have elapsed since our last EV_REL write,
    //    all prior writes have drained through libinput -> mmi_service ->
    //    UpdateHardwareCursor. Trust HarmonyOS's exact live hotspot directly,
    //    instantly healing any external displacement (trackpad event4, edge
    //    clamp, window exit/re-entry, or OS cursor warp) before computing delta.
    if (since_write_ns >= 35000000ull) {
        if (st->last_motion_write_ns > 0 && snap.mono_ns < st->last_motion_write_ns) {
            return;
        }
        double dx = (double)snap.x - st->cur_x;
        double dy = (double)snap.y - st->cur_y;
        if (my_fabs(dx) >= 1.5 || my_fabs(dy) >= 1.5) {
            st->reconcile_count++;
            if (st->reconcile_count <= 24) {
                ptr_log("MACMONY_POINTERD_RECONCILE kind=quiescent #%u cur=(%.1f,%.1f)->actual=(%d,%d) err=(%.1f,%.1f)",
                        st->reconcile_count, st->cur_x, st->cur_y, snap.x, snap.y, dx, dy);
            }
            st->cur_x = (double)snap.x;
            st->cur_y = (double)snap.y;
        }
        st->last_seen_cursor_gen = snap.update_gen;
        hist_reset(st);
        return;
    }

    // 2. Active continuous-motion reconciliation: check the latest visible
    //    UpdateHardwareCursor sample against ALL predicted positions within the
    //    causal latency window [snap.mono_ns - 60ms, snap.mono_ns + 5ms].
    //    If actual matches any entry in the window (pure pipeline latency),
    //    there is zero drift. Only if actual diverges from EVERY causal entry
    //    for 3 consecutive updates do we apply the closest-match correction,
    //    eliminating sustained-sweep drift with zero false latency triggers.
    if (!gen_advanced) return;
    st->last_seen_cursor_gen = snap.update_gen;
    if (st->hist_count == 0) return;

    int found = 0;
    double best_l1 = 1e18;
    double best_ex = 0.0, best_ey = 0.0;
    for (uint32_t i = 0; i < st->hist_count; ++i) {
        uint32_t idx = (st->hist_head - 1u - i) & (kHistCap - 1u);
        uint64_t ts = st->hist[idx].mono_ns;
        if (ts > snap.mono_ns + 5000000ull) continue;
        if (snap.mono_ns > ts + 60000000ull) break;
        double cex = (double)snap.x - st->hist[idx].est_x;
        double cey = (double)snap.y - st->hist[idx].est_y;
        double l1 = my_fabs(cex) + my_fabs(cey);
        if (!found || l1 < best_l1) {
            found = 1;
            best_l1 = l1;
            best_ex = cex;
            best_ey = cey;
        }
    }
    if (!found) return;

    if (my_fabs(best_ex) >= 4.0 || my_fabs(best_ey) >= 4.0) {
        st->continuous_err_streak++;
        if (st->continuous_err_streak >= 3u) {
            double max_x = (st->geom.width > 0) ? (double)(st->geom.width - 1) : 100000.0;
            double max_y = (st->geom.height > 0) ? (double)(st->geom.height - 1) : 100000.0;
            double old_x = st->cur_x;
            double old_y = st->cur_y;
            st->cur_x = clamp_f64(st->cur_x + best_ex, 0.0, max_x);
            st->cur_y = clamp_f64(st->cur_y + best_ey, 0.0, max_y);
            hist_shift(st, best_ex, best_ey);
            st->continuous_err_streak = 0;
            st->reconcile_count++;
            if (st->reconcile_count <= 24) {
                ptr_log("MACMONY_POINTERD_RECONCILE kind=continuous #%u cur=(%.1f,%.1f)->(%.1f,%.1f) actual=(%d,%d) err=(%.1f,%.1f)",
                        st->reconcile_count, old_x, old_y, st->cur_x, st->cur_y, snap.x, snap.y, best_ex, best_ey);
            }
        }
    } else {
        st->continuous_err_streak = 0;
    }
}

static void reconcile_on_idle(int mouse_fd, struct PointerState* st) {
    if (!st->anchored || !st->have_target || !st->needs_idle_verify) return;
    uint64_t now_ns = mono_ns();
    if (now_ns < st->last_motion_write_ns ||
        (now_ns - st->last_motion_write_ns) < 25000000ull) {
        return;
    }
    struct MacmonyCursorPosShm snap;
    if (!read_cursor_pos_shm(st, now_ns, &snap)) {
        if (++st->idle_wait_ticks >= 6) {
            st->needs_idle_verify = 0;
            st->idle_wait_ticks = 0;
        }
        return;
    }
    // Never reconcile against a cursor snapshot older than our last write:
    // wait briefly for UpdateHardwareCursor to catch up, and give up cleanly
    // rather than double-applying the move against stale pre-write feedback.
    if (snap.mono_ns + 2000000ull < st->last_motion_write_ns) {
        if (++st->idle_wait_ticks >= 8) {
            st->needs_idle_verify = 0;
            st->idle_wait_ticks = 0;
        }
        return;
    }
    st->idle_wait_ticks = 0;
    st->last_seen_cursor_gen = snap.update_gen;
    st->cur_x = (double)snap.x;
    st->cur_y = (double)snap.y;
    hist_reset(st);

    // HarmonyOS UpdateAndAdjustMouseLocation clamps the cursor at [0, W-5] x [0, H-5].
    int32_t eff_tx = st->last_tx;
    int32_t eff_ty = st->last_ty;
    if (st->geom.width > 8 && eff_tx > st->geom.width - 5) eff_tx = st->geom.width - 5;
    if (st->geom.height > 8 && eff_ty > st->geom.height - 5) eff_ty = st->geom.height - 5;

    double err_x = (double)eff_tx - (double)snap.x;
    double err_y = (double)eff_ty - (double)snap.y;
    if ((my_fabs(err_x) < 2.0 && my_fabs(err_y) < 2.0) || st->idle_fix_attempts >= 2) {
        st->needs_idle_verify = 0;
        st->idle_fix_attempts = 0;
        return;
    }

    double scale = (st->geom.mmi_scale > 0.05) ? st->geom.mmi_scale : 1.0;
    int32_t rx = round_i32(err_x / scale);
    int32_t ry = round_i32(err_y / scale);
    if (rx == 0 && ry == 0) {
        st->needs_idle_verify = 0;
        st->idle_fix_attempts = 0;
        return;
    }

    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    int64_t sec = (int64_t)ts.tv_sec;
    int64_t usec = (int64_t)(ts.tv_nsec / 1000);
    struct LinuxInputEvent evs[4];
    size_t n = 0;
    if (rx != 0) evs[n++] = (struct LinuxInputEvent){ sec, usec, kEvRel, kRelX, rx };
    if (ry != 0) evs[n++] = (struct LinuxInputEvent){ sec, usec, kEvRel, kRelY, ry };
    evs[n++] = (struct LinuxInputEvent){ sec, usec, kEvSyn, kSynReport, 0 };

    if (write_evdev_events(mouse_fd, evs, n)) {
        double nx = st->cur_x + (double)rx * scale;
        double ny = st->cur_y + (double)ry * scale;
        if (st->geom.width > 0 && st->geom.height > 0) {
            nx = clamp_f64(nx, 0.0, (double)(st->geom.width - 1));
            ny = clamp_f64(ny, 0.0, (double)(st->geom.height - 1));
        }
        st->cur_x = nx;
        st->cur_y = ny;
        st->last_motion_write_ns = mono_ns();
        hist_push(st, st->last_motion_write_ns, st->cur_x, st->cur_y);
        st->idle_fix_attempts++;
        st->reconcile_count++;
        if (st->reconcile_count <= 24) {
            ptr_log("MACMONY_POINTERD_RECONCILE kind=idle_fix #%u actual=(%d,%d) target=(%d,%d) fix_evrel=(%d,%d)",
                    st->reconcile_count, snap.x, snap.y, st->last_tx, st->last_ty, rx, ry);
        }
    } else {
        st->write_fail_count++;
        st->needs_idle_verify = 0;
    }
}

static void normalize_wheel_axis(int32_t in_wheel,
                                 int32_t in_hires,
                                 int32_t* rem,
                                 int32_t* out_wheel,
                                 int32_t* out_hires) {
    *out_wheel = 0;
    *out_hires = 0;
    if (in_wheel != 0) {
        // Explicit discrete detent supersedes any fractional sub-detent remainder.
        // HarmonyOS mmi_service only consumes LIBINPUT_EVENT_POINTER_AXIS (from
        // REL_WHEEL/REL_HWHEEL) AND HarmonyOS libinput gates wheel emission behind
        // abs(hi_res) >= 60 (half a detent) whenever REL_WHEEL_HI_RES is advertised.
        // Guarantee matching-sign hi_res with magnitude >= abs(wheel) * 120 so
        // every single click (even slow isolated ticks >500ms apart) scrolls immediately.
        *rem = 0;
        int64_t min_hires = (int64_t)in_wheel * 120ll;
        int64_t hires = (int64_t)in_hires;
        if (in_wheel > 0) {
            if (hires < min_hires) hires = min_hires;
        } else {
            if (hires > min_hires) hires = min_hires;
        }
        if (hires > INT32_MAX) hires = INT32_MAX;
        if (hires < INT32_MIN) hires = INT32_MIN;
        *out_wheel = in_wheel;
        *out_hires = (int32_t)hires;
        return;
    }
    if (in_hires != 0) {
        // Bare hi-res-only input (no REL_WHEEL): HarmonyOS mmi_service ignores
        // LIBINPUT_EVENT_POINTER_SCROLL_WHEEL, so accumulate into full 120-unit
        // detents and emit matched REL_WHEEL + REL_WHEEL_HI_RES pairs.
        if ((in_hires > 0 && *rem < 0) || (in_hires < 0 && *rem > 0)) {
            *rem = 0;
        }
        int64_t sum = (int64_t)(*rem) + (int64_t)in_hires;
        if (sum > INT32_MAX) sum = INT32_MAX;
        if (sum < INT32_MIN) sum = INT32_MIN;
        int32_t detents = (int32_t)(sum / 120ll);
        *rem = (int32_t)(sum - (int64_t)detents * 120ll);
        if (detents != 0) {
            int64_t hires = (int64_t)detents * 120ll;
            if (hires > INT32_MAX) hires = INT32_MAX;
            if (hires < INT32_MIN) hires = INT32_MIN;
            *out_wheel = detents;
            *out_hires = (int32_t)hires;
        }
    }
}

static void normalize_mouse_wheel(struct PointerState* st,
                                  uint64_t now_ns,
                                  int32_t in_v,
                                  int32_t in_v_hires,
                                  int32_t in_h,
                                  int32_t in_h_hires,
                                  int32_t* out_v,
                                  int32_t* out_v_hires,
                                  int32_t* out_h,
                                  int32_t* out_h_hires) {
    if (st->last_hires_scroll_ns > 0 && now_ns > st->last_hires_scroll_ns &&
        (now_ns - st->last_hires_scroll_ns) > 250000000ull) {
        st->hires_rem_v = 0;
        st->hires_rem_h = 0;
    }
    normalize_wheel_axis(in_v, in_v_hires, &st->hires_rem_v, out_v, out_v_hires);
    normalize_wheel_axis(in_h, in_h_hires, &st->hires_rem_h, out_h, out_h_hires);
    st->last_hires_scroll_ns = now_ns;
}

static void dispatch_frame(struct OhosPointerApi* api,
                           int mouse_fd,
                           const struct MouseFrame* f,
                           struct PointerState* st) {
    uint64_t t0 = mono_ns();
    refresh_geom_if_needed(api, st, t0, !st->anchored);

    if (!st->visible_sent && api->SetPointerVisible) {
        int32_t vrc = api->SetPointerVisible(true);
        if (vrc == 0) st->visible_sent = 1;
        ptr_log("MACMONY_POINTERD_VISIBLE rc=%d", vrc);
    }

    int32_t wheel_v = 0, wheel_v_hires = 0, wheel_h = 0, wheel_h_hires = 0;
    if (f->wheel_v != 0 || f->wheel_v_hires != 0 ||
        f->wheel_h != 0 || f->wheel_h_hires != 0) {
        normalize_mouse_wheel(st, t0,
                              f->wheel_v, f->wheel_v_hires,
                              f->wheel_h, f->wheel_h_hires,
                              &wheel_v, &wheel_v_hires,
                              &wheel_h, &wheel_h_hires);
    }
    int has_scroll = (wheel_v != 0 || wheel_v_hires != 0 ||
                      wheel_h != 0 || wheel_h_hires != 0);
    int has_pos = (f->has_x || f->has_y);

    int32_t tx = f->has_x ? f->x : st->last_tx;
    int32_t ty = f->has_y ? f->y : st->last_ty;
    if (has_pos && st->geom.width > 0 && st->geom.height > 0) {
        tx = clamp_i32(tx, 0, st->geom.width - 1);
        ty = clamp_i32(ty, 0, st->geom.height - 1);
    }
    if (has_pos) {
        st->last_tx = tx;
        st->last_ty = ty;
        st->have_target = 1;
    }

    if (has_pos && st->anchored) {
        reconcile_before_move(st, t0);
    }

    int32_t rx = 0;
    int32_t ry = 0;
    int32_t anchor_rc = 0;
    int did_anchor = 0;
    double scale = (st->geom.mmi_scale > 0.05) ? st->geom.mmi_scale : 1.0;

    if (has_pos) {
        if (!st->anchored) {
            // Anchor HarmonyOS's internal mouse coordinate 1 step away from target
            // so the immediately following EV_REL event moves directly onto (tx, ty)
            // through mmi_service's full native hardware mouse pipeline.
            int32_t step = round_i32(scale);
            if (step < 1) step = 1;
            int32_t ax = (tx >= step) ? (tx - step) : (tx + step);
            int32_t ay = ty;
            anchor_rc = set_cursor_location(api, ax, ay);
            if (anchor_rc == 0) {
                st->cur_x = (double)ax;
                st->cur_y = (double)ay;
                st->anchored = 1;
                did_anchor = 1;
                g_prof_anchors++;
                hist_reset(st);
            } else {
                ptr_log("MACMONY_POINTERD_ANCHOR_ERR rc=%d target=(%d,%d)", anchor_rc, tx, ty);
            }
        }
        if (st->anchored) {
            rx = round_i32(((double)tx - st->cur_x) / scale);
            ry = round_i32(((double)ty - st->cur_y) / scale);
        }
    }

    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    int64_t sec = (int64_t)ts.tv_sec;
    int64_t usec = (int64_t)(ts.tv_nsec / 1000);

    struct LinuxInputEvent evs[12];
    size_t n = 0;

    int emit_motion = (rx != 0 || ry != 0);
    if (emit_motion) {
        if (rx != 0) evs[n++] = (struct LinuxInputEvent){ sec, usec, kEvRel, kRelX, rx };
        if (ry != 0) evs[n++] = (struct LinuxInputEvent){ sec, usec, kEvRel, kRelY, ry };
        evs[n++] = (struct LinuxInputEvent){ sec, usec, kEvSyn, kSynReport, 0 };
    }

    if (f->has_btn || has_scroll) {
        int64_t asec = sec;
        int64_t ausec = usec;
        if (emit_motion) {
            ausec += 1;
            if (ausec >= 1000000) { asec += 1; ausec -= 1000000; }
        }
        if (f->has_btn) {
            evs[n++] = (struct LinuxInputEvent){ asec, ausec, kEvKey, f->btn_code, f->btn_val };
        }
        if (wheel_v != 0) {
            evs[n++] = (struct LinuxInputEvent){ asec, ausec, kEvRel, kRelWheel, wheel_v };
        }
        if (wheel_v_hires != 0) {
            evs[n++] = (struct LinuxInputEvent){ asec, ausec, kEvRel, kRelWheelHiRes, wheel_v_hires };
        }
        if (wheel_h != 0) {
            evs[n++] = (struct LinuxInputEvent){ asec, ausec, kEvRel, kRelHWheel, wheel_h };
        }
        if (wheel_h_hires != 0) {
            evs[n++] = (struct LinuxInputEvent){ asec, ausec, kEvRel, kRelHWheelHiRes, wheel_h_hires };
        }
        evs[n++] = (struct LinuxInputEvent){ asec, ausec, kEvSyn, kSynReport, 0 };
    }

    int ok = 1;
    uint64_t t_pre_write = mono_ns();
    if (n > 0) {
        ok = write_evdev_events(mouse_fd, evs, n);
    }
    uint64_t t1 = mono_ns();

    // Advance tracked position ONLY after write_evdev_events confirms delivery
    // to /dev/input/event3; a failed write must never inject permanent drift.
    if (emit_motion) {
        if (ok) {
            double nx = st->cur_x + (double)rx * scale;
            double ny = st->cur_y + (double)ry * scale;
            if (st->geom.width > 0 && st->geom.height > 0) {
                nx = clamp_f64(nx, 0.0, (double)(st->geom.width - 1));
                ny = clamp_f64(ny, 0.0, (double)(st->geom.height - 1));
            }
            st->cur_x = nx;
            st->cur_y = ny;
            st->last_motion_write_ns = t_pre_write;
            st->needs_idle_verify = 1;
            st->idle_fix_attempts = 0;
            st->idle_wait_ticks = 0;
            hist_push(st, t_pre_write, st->cur_x, st->cur_y);
        } else {
            st->write_fail_count++;
            st->needs_idle_verify = 1;
            st->idle_fix_attempts = 0;
        }
    }

    if (emit_motion || did_anchor) {
        st->move_count++;
        if (ptr_prof_on()) {
            ptr_prof_push(&g_prof_evrel, t1 - t0);
            if (!g_prof_win_ns) g_prof_win_ns = t1;
            if (t1 - g_prof_win_ns >= 2000000000ull && g_prof_evrel.count > 0) {
                uint32_t p50, p95, mx;
                ptr_prof_pct(&g_prof_evrel, &p50, &p95, &mx);
                ptr_log("MACMONY_PTR_PROFILE n=%u anchors=%u reconcile=%u wfail=%u evrel(p50=%u.%02u p95=%u.%02u max=%u.%02ums)",
                        g_prof_evrel.count, g_prof_anchors, st->reconcile_count, st->write_fail_count,
                        p50 / 1000, (p50 % 1000) / 10,
                        p95 / 1000, (p95 % 1000) / 10,
                        mx / 1000, (mx % 1000) / 10);
                g_prof_evrel.count = g_prof_evrel.head = 0;
                g_prof_win_ns = t1;
            }
        }
        if (st->move_count <= 8 || !ok || did_anchor) {
            ptr_log("MACMONY_POINTERD_MOVE #%llu evrel=(%d,%d) target=(%d,%d) cur=(%.1f,%.1f) scale=%.4f anchor=%d ok=%d",
                    (unsigned long long)st->move_count, rx, ry, tx, ty,
                    st->cur_x, st->cur_y, scale, did_anchor, ok);
        }
    }

    if ((f->has_btn || has_scroll) && (st->move_count <= 24 || !ok)) {
        ptr_log("MACMONY_POINTERD_EVDEV ok=%d btn=0x%x(%d) scroll=(%d/%d,%d/%d) xy=(%d,%d)",
                ok, (unsigned)f->btn_code, f->btn_val,
                wheel_v, wheel_v_hires, wheel_h, wheel_h_hires, tx, ty);
    }
}

static int run_unit_tests(void) {
    struct PointerState st;
    memset(&st, 0, sizeof(st));
    int32_t ov = 0, ovh = 0, oh = 0, ohh = 0;
    uint64_t t = 1000000000ull;

    // 1. Slow notched click where macOS reports small hi_res (-12 < 60 libinput gate)
    normalize_mouse_wheel(&st, t, -1, -12, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != -1 || ovh != -120 || oh != 0 || ohh != 0) return 1;

    // 2. Discrete click with missing hi_res (0) -> synthesize +/-120 per detent
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, 2, 0, -1, 0, &ov, &ovh, &oh, &ohh);
    if (ov != 2 || ovh != 240 || oh != -1 || ohh != -120) return 2;

    // 3. Opposite-sign hi_res mismatch -> enforce matching sign >= 120 * wheel
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, -1, 30, 1, -20, &ov, &ovh, &oh, &ohh);
    if (ov != -1 || ovh != -120 || oh != 1 || ohh != 120) return 3;

    // 4. Bare hi-res-only accumulation (no REL_WHEEL): 3 x -40 -> 0, 0, (-1, -120)
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, 0, -40, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != 0 || ovh != 0 || st.hires_rem_v != -40) return 4;
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, 0, -40, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != 0 || ovh != 0 || st.hires_rem_v != -80) return 5;
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, 0, -40, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != -1 || ovh != -120 || st.hires_rem_v != 0) return 6;

    // 5. Direction reversal clears remainder
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, 0, -80, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != 0 || st.hires_rem_v != -80) return 7;
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, 0, 60, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != 0 || st.hires_rem_v != 60) return 8;
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, 0, 60, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != 1 || ovh != 120 || st.hires_rem_v != 0) return 9;

    // 6. Idle >250ms clears stale remainder
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, 0, -80, 0, 0, &ov, &ovh, &oh, &ohh);
    if (st.hires_rem_v != -80) return 10;
    t += 300000000ull;
    normalize_mouse_wheel(&st, t, 0, -60, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != 0 || ovh != 0 || st.hires_rem_v != -60) return 11;

    // 7. Explicit discrete tick clears stale remainder and enforces >= 120 * wheel
    t += 20000000ull;
    normalize_mouse_wheel(&st, t, -1, -18, 0, 0, &ov, &ovh, &oh, &ohh);
    if (ov != -1 || ovh != -120 || st.hires_rem_v != 0) return 12;

    printf("POINTERD_UNIT_TEST_PASS (7/7 scroll cases)\n");
    return 0;
}

int main(int argc, char** argv) {
    signal(SIGPIPE, SIG_IGN);

    const char* fifo_path = "/dev/msh/pointer.fifo";
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--selftest")) {
            return run_selftest();
        } else if (!strcmp(argv[i], "--unit-test")) {
            return run_unit_tests();
        } else if (!strcmp(argv[i], "--fifo") && i + 1 < argc) {
            fifo_path = argv[++i];
        }
    }

    struct OhosPointerApi api;
    int ready = 0;
    for (int i = 0; i < 60 && !ready; ++i) {
        if (ptr_api_init(&api)) {
            ready = 1;
            break;
        }
        usleep(500000);
    }
    if (!ready) {
        fprintf(stderr, "MACMONY_POINTERD_ERR failed to initialize libmmi-client.z.so\n");
        return 1;
    }

    int fd = -1;
    for (int i = 0; i < 60 && fd < 0; ++i) {
        fd = open(fifo_path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) usleep(250000);
    }
    if (fd < 0) {
        ptr_log("MACMONY_POINTERD_ERR failed to open %s errno=%d", fifo_path, errno);
        ptr_api_destroy(&api);
        return 1;
    }

    int mouse_fd = open("/dev/input/event3", O_RDWR | O_NONBLOCK | O_CLOEXEC);

    struct PointerState st;
    memset(&st, 0, sizeof(st));
    st.geom.mmi_scale = 1.0;
    (void)read_display_geom(&st.geom);

    ptr_log("MACMONY_POINTERD_READY fifo=%s mouse_fd=%d mode=evrel_closedloop has_vis=%d geom=%dx%d@%ddpi scale=%.4f",
            fifo_path, mouse_fd, api.SetPointerVisible ? 1 : 0,
            st.geom.width, st.geom.height, st.geom.dpi, st.geom.mmi_scale);

    uint8_t rbuf[sizeof(struct MacmonyInputPacket) * 128];
    size_t rlen = 0;
    struct MouseFrame cur;
    memset(&cur, 0, sizeof(cur));

    for (;;) {
        struct pollfd pfd = { fd, POLLIN, 0 };
        int timeout_ms = st.needs_idle_verify ? 25 : 60;
        int pr = poll(&pfd, 1, timeout_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            usleep(100000);
            continue;
        }
        if (pr == 0) {
            refresh_geom_if_needed(&api, &st, mono_ns(), 0);
            reconcile_on_idle(mouse_fd, &st);
            continue;
        }

        int pending_move = 0;
        struct MouseFrame move_frame;
        memset(&move_frame, 0, sizeof(move_frame));

        for (int drain_reads = 0; drain_reads < 64; drain_reads++) {
            ssize_t n = read(fd, rbuf + rlen, sizeof(rbuf) - rlen);
            if (n < 0) {
                if (errno == EINTR) continue;
                if (errno == EAGAIN) break;
                break;
            }
            if (n == 0) break;
            rlen += (size_t)n;

            size_t pos = 0;
            while (rlen - pos >= sizeof(struct MacmonyInputPacket)) {
                struct MacmonyInputPacket pkt;
                memcpy(&pkt, rbuf + pos, sizeof(pkt));
                pos += sizeof(pkt);
                if (!minput_validate_packet(&pkt)) {
                    pos -= sizeof(pkt) - 1;
                    continue;
                }
                if (pkt.ev_type == kEvAbs) {
                    if (pkt.ev_code == kAbsX) { cur.has_x = 1; cur.x = pkt.ev_value; }
                    else if (pkt.ev_code == kAbsY) { cur.has_y = 1; cur.y = pkt.ev_value; }
                } else if (pkt.ev_type == kEvKey) {
                    cur.has_btn = 1;
                    cur.btn_code = pkt.ev_code;
                    cur.btn_val = pkt.ev_value;
                } else if (pkt.ev_type == kEvRel) {
                    if (pkt.ev_code == kRelWheel) cur.wheel_v += pkt.ev_value;
                    else if (pkt.ev_code == kRelWheelHiRes) cur.wheel_v_hires += pkt.ev_value;
                    else if (pkt.ev_code == kRelHWheel) cur.wheel_h += pkt.ev_value;
                    else if (pkt.ev_code == kRelHWheelHiRes) cur.wheel_h_hires += pkt.ev_value;
                } else if (pkt.ev_type == kEvSyn && pkt.ev_code == kSynReport) {
                    int is_pure_move = !cur.has_btn &&
                                       cur.wheel_v == 0 && cur.wheel_v_hires == 0 &&
                                       cur.wheel_h == 0 && cur.wheel_h_hires == 0;
                    if (is_pure_move) {
                        if (cur.has_x) { move_frame.has_x = 1; move_frame.x = cur.x; }
                        if (cur.has_y) { move_frame.has_y = 1; move_frame.y = cur.y; }
                        pending_move = 1;
                    } else {
                        if (pending_move) {
                            dispatch_frame(&api, mouse_fd, &move_frame, &st);
                            pending_move = 0;
                            memset(&move_frame, 0, sizeof(move_frame));
                        }
                        dispatch_frame(&api, mouse_fd, &cur, &st);
                    }
                    memset(&cur, 0, sizeof(cur));
                }
            }
            if (pos > 0) {
                memmove(rbuf, rbuf + pos, rlen - pos);
                rlen -= pos;
            }
            if (rlen == sizeof(rbuf)) rlen = 0;
        }
        if (pending_move) {
            dispatch_frame(&api, mouse_fd, &move_frame, &st);
        }
    }

    if (st.cursor_shm) munmap((void*)st.cursor_shm, sizeof(struct MacmonyCursorPosShm));
    if (mouse_fd >= 0) close(mouse_fd);
    close(fd);
    ptr_api_destroy(&api);
    return 0;
}
