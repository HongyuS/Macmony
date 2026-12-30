// Live host-display luminance & HDR headroom plugin (libluminance_ext.z.so).
// Loaded by HarmonyOS render_service via RSLuminanceControl::LoadLibrary()
// using dlopen("system/lib64/libluminance_ext.z.so") + dlsym("Create"/"Destroy").
//
// Reads live host display parameters (current/potential EDR headroom, SDR white
// nits, peak luminance nits, EDR enable state) from the seqlock-protected shared
// memory file published by composer_host (/dev/msh/display_caps) so HarmonyOS
// tone-maps HDR video/photos and dims SDR layers to match the real Mac panel.
#include "ohos.h"
#include "vsock_disp.h"
#include <fcntl.h>
#include <math.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define EXPORT extern "C" __attribute__((visibility("default")))
#define LOG(l, ...) HiLogPrint(3, l, 0xD001406, "mshlum", __VA_ARGS__)

namespace {

// Exact linear EDR gain returned to RSUniRenderThread's OnDraw() via
// GetHdrBrightnessRatio(screenId, 0) on this thread, read by vulkan.msh.so
// when releasing that thread's rendered BufferHandle.
static __thread float g_tls_draw_edr_gain = 1.0f;

// Matches OHOS::Rosen::BrightnessInfo (4-float HFA returned in s0..s3).
struct BrightnessInfo {
    float currentHeadroom;
    float maxHeadroom;
    float sdrNits;
    float reserved;
};
static_assert(sizeof(BrightnessInfo) == 16, "BrightnessInfo must be 16 bytes");

// Matches OHOS::Rosen::RsScreenBrightnessData.
struct RsScreenBrightnessData {
    uint64_t screenId;
    uint32_t sdrLevel;
    float sdrNits;
};

static inline float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

// Exact 35-slot vtable layout matching OHOS::Rosen::RSLuminanceControlInterface
// in librender_service_base.z.so (slots 0..34, offsets 0x000..0x110).
class MacmonyLuminanceControl {
public:
    virtual ~MacmonyLuminanceControl() {
        if (shm_) {
            munmap((void*)shm_, sizeof(MacmonyDispCapsShm));
            shm_ = nullptr;
        }
    }

    // slot 2 (0x010)
    virtual bool Init() {
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        pthread_mutex_unlock(&mu_);
        return true;
    }

    // slot 3 (0x018)
    virtual void UpdateScreenStatus(uint64_t screenId, uint32_t powerStatus) {
        (void)screenId;
        (void)powerStatus;
    }

    // slot 4 (0x020)
    virtual bool SetHdrStatus(uint64_t screenId, uint32_t hdrStatus) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        bool want = (hdrStatus != 0u) && !force_close_hdr_ && edr_enabled_locked();
        float new_target = want ? max_headroom_locked() : 1.0f;
        bool changed = (want != hdr_active_) || (fabsf(new_target - target_headroom_) > 0.01f);
        hdr_active_ = want;
        target_headroom_ = new_target;
        // Drop immediately when leaving HDR or when host headroom decreases to avoid clipping.
        if (!want || active_headroom_ > target_headroom_) {
            active_headroom_ = target_headroom_;
        }
        if (changed) {
            brightness_info_dirty_ = true;
            static uint32_t hdr_logs;
            if (hdr_logs++ < 64) {
                LOG(5, "SetHdrStatus status=0x%{public}x active=%{public}d target=%{public}.2fx cur=%{public}.2fx sdr=%{public}.0fnits peak=%{public}.0fnits",
                    hdrStatus, hdr_active_ ? 1 : 0, (double)target_headroom_, (double)active_headroom_,
                    (double)caps_.sdr_white_nits, (double)caps_.peak_luminance_nits);
            }
        }
        pthread_mutex_unlock(&mu_);
        return changed;
    }

    // slot 5 (0x028)
    virtual bool IsHdrOn(uint64_t screenId) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        bool on = hdr_active_ && edr_enabled_locked() && active_headroom_ > 1.01f;
        pthread_mutex_unlock(&mu_);
        return on;
    }

    // slot 6 (0x030)
    virtual bool IsDimmingOn(uint64_t screenId) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        bool dimming = fabsf(active_headroom_ - target_headroom_) > 0.005f;
        pthread_mutex_unlock(&mu_);
        return dimming;
    }

    // slot 7 (0x038)
    virtual void DimmingIncrease(uint64_t screenId) {
        // Headroom advancement happens in SetNowHdrLuminance(level) so
        // render_service's GetHdrBrightnessRatio stays frame-locked to the
        // exact backlight level delivered to composer_host::SetDisplayBacklight.
        (void)screenId;
    }

    // slot 8 (0x040)
    virtual void SetSdrLuminance(const RsScreenBrightnessData& data) {
        (void)data;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        pthread_mutex_unlock(&mu_);
    }

    // slot 9 (0x048)
    virtual uint32_t GetNewHdrLuminance(uint64_t screenId) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        float next = next_headroom_locked();
        uint32_t lvl = headroom_to_level(next);
        pthread_mutex_unlock(&mu_);
        return lvl;
    }

    // slot 10 (0x050)
    virtual void SetNowHdrLuminance(uint64_t screenId, uint32_t level) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        now_level_ = level;
        float decoded = mdisp_backlight_level_to_headroom(level);
        if (decoded >= 1.0f && fabsf(decoded - active_headroom_) > 0.001f) {
            active_headroom_ = decoded;
            brightness_info_dirty_ = true;
        }
        pthread_mutex_unlock(&mu_);
    }

    // slot 11 (0x058)
    virtual bool IsNeedUpdateLuminance(uint64_t screenId) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        bool need = (fabsf(active_headroom_ - target_headroom_) > 0.005f) ||
                    (headroom_to_level(target_headroom_) != now_level_);
        pthread_mutex_unlock(&mu_);
        return need;
    }

    // slot 12 (0x060)
    virtual float GetSdrDisplayNits(uint64_t screenId) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        float sdr = caps_.sdr_white_nits;
        pthread_mutex_unlock(&mu_);
        return sdr;
    }

    // slot 13 (0x068)
    virtual float GetDisplayNits(uint64_t screenId) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        float sdr = caps_.sdr_white_nits;
        float disp = (hdr_active_ && edr_enabled_locked()) ? (sdr * active_headroom_) : sdr;
        if (disp > caps_.peak_luminance_nits) disp = caps_.peak_luminance_nits;
        if (disp < sdr) disp = sdr;
        pthread_mutex_unlock(&mu_);
        return disp;
    }

    // slot 14 (0x070)
    virtual double GetHdrBrightnessRatio(uint64_t screenId, uint32_t mode) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        float gain = 1.0f;
        double ratio = 1.0;
        if (hdr_active_ && edr_enabled_locked() && active_headroom_ > 1.001f) {
            gain = active_headroom_;
            // Exact HarmonyOS gamma-2.2 ratio: (sdrNits / displayNits)^(1 / 2.2)
            ratio = pow(1.0 / (double)gain, 1.0 / 2.2);
        }
        pthread_mutex_unlock(&mu_);
        if (mode == 0u) {
            g_tls_draw_edr_gain = gain;
        }
        return ratio;
    }

    // slot 15 (0x078)
    virtual float CalAIHDRScaler(const void* node, const float& sdrNits, uint32_t hdrStatus) {
        (void)node;
        (void)hdrStatus;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        float out = sdrNits * max_headroom_locked();
        pthread_mutex_unlock(&mu_);
        return out;
    }

    // slot 16 (0x080)
    virtual float CalScaler(const float& maxCll, const void* dynMeta, const float& sdrNits, uint32_t hdrStatus) {
        (void)dynMeta;
        (void)hdrStatus;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        float max_nits = sdrNits * max_headroom_locked();
        float out = (maxCll > sdrNits && maxCll < max_nits) ? maxCll : max_nits;
        pthread_mutex_unlock(&mu_);
        return out;
    }

    // slot 17 (0x088)
    virtual float GetSurfaceNodeMaxScaler(void* node, uint64_t screenId, uint32_t hdrStatus) {
        (void)node;
        (void)screenId;
        (void)hdrStatus;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        float h = max_headroom_locked();
        pthread_mutex_unlock(&mu_);
        return h;
    }

    // slot 18 (0x090)
    virtual bool IsHdrPictureOn() {
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        bool on = !force_close_hdr_ && edr_enabled_locked();
        pthread_mutex_unlock(&mu_);
        return on;
    }

    // slot 19 (0x098)
    virtual bool IsForceCloseHdr() {
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        bool closed = force_close_hdr_ || !edr_enabled_locked();
        pthread_mutex_unlock(&mu_);
        return closed;
    }

    // slot 20 (0x0a0)
    virtual void ForceCloseHdr(uint32_t closeHdrSceneId, bool forceClose) {
        pthread_mutex_lock(&mu_);
        if (forceClose) {
            force_close_mask_ |= (1u << (closeHdrSceneId & 31u));
        } else {
            force_close_mask_ &= ~(1u << (closeHdrSceneId & 31u));
        }
        force_close_hdr_ = (force_close_mask_ != 0u);
        if (force_close_hdr_) {
            hdr_active_ = false;
            target_headroom_ = 1.0f;
            active_headroom_ = 1.0f;
            brightness_info_dirty_ = true;
        }
        pthread_mutex_unlock(&mu_);
    }

    // slot 21 (0x0a8)
    virtual bool IsHardwareHdrDisabled(bool checkBrightnessRatio, uint64_t screenId) const {
        (void)checkBrightnessRatio;
        (void)screenId;
        return false;
    }

    // slot 22 (0x0b0)
    virtual bool IsScreenNoHeadroom(uint64_t screenId) const {
        (void)screenId;
        auto* self = const_cast<MacmonyLuminanceControl*>(this);
        pthread_mutex_lock(&self->mu_);
        self->refresh_caps_locked();
        bool no_hr = !self->edr_enabled_locked();
        pthread_mutex_unlock(&self->mu_);
        return no_hr;
    }

    // slot 23 (0x0b8)
    virtual double GetMaxScaler(uint64_t screenId) const {
        (void)screenId;
        auto* self = const_cast<MacmonyLuminanceControl*>(this);
        pthread_mutex_lock(&self->mu_);
        self->refresh_caps_locked();
        double h = (double)self->max_headroom_locked();
        pthread_mutex_unlock(&self->mu_);
        return h;
    }

    // slot 24 (0x0c0)
    virtual BrightnessInfo GetBrightnessInfo(uint64_t screenId) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        BrightnessInfo info = {
            hdr_active_ && edr_enabled_locked() ? active_headroom_ : 1.0f,
            max_headroom_locked(),
            caps_.sdr_white_nits,
            0.0f
        };
        brightness_info_dirty_ = false;
        pthread_mutex_unlock(&mu_);
        return info;
    }

    // slot 25 (0x0c8)
    virtual bool IsBrightnessInfoChanged(uint64_t screenId) {
        (void)screenId;
        pthread_mutex_lock(&mu_);
        refresh_caps_locked();
        bool dirty = brightness_info_dirty_;
        pthread_mutex_unlock(&mu_);
        return dirty;
    }

    // slot 26 (0x0d0)
    virtual void HandleGamutSpecialRender(void* gamutsVec) {
        (void)gamutsVec;
    }

    // slot 27 (0x0d8)
    virtual uint32_t ConvertScalerFromFloatToLevel(float& scaler) const {
        if (scaler <= 1.01f) return 0u;
        uint32_t lvl = (uint32_t)((scaler - 1.0f) * 2.0f + 0.5f);
        return lvl > 6u ? 6u : lvl;
    }

    // slot 28 (0x0e0)
    virtual float ConvertScalerFromLevelToFloat(uint32_t& level) const {
        if (level == 0u) return 1.0f;
        uint32_t clamped = level > 6u ? 6u : level;
        return 1.0f + 0.5f * (float)clamped;
    }

    // slot 29 (0x0e8)
    virtual void SetCurDisplayHdrBrightnessScaler(uint64_t screenId, const void* map) {
        (void)screenId;
        (void)map;
    }

    // slot 30 (0x0f0)
    virtual double GetConfigScaler(uint64_t screenId, uint32_t hdrStatus) const {
        (void)hdrStatus;
        return GetMaxScaler(screenId);
    }

    // slot 31 (0x0f8)
    virtual void SetDualScreenStatus(uint64_t screenId, uint32_t status) {
        (void)screenId;
        (void)status;
    }

    // slot 32 (0x100)
    virtual float HdrDimmingProcess(uint64_t screenId, const void* surfaceNode) {
        (void)screenId;
        (void)surfaceNode;
        return 1.0f;
    }

    // slot 33 (0x108)
    virtual void HdrDimmingPostProcess(uint64_t screenId) {
        (void)screenId;
    }

    // slot 34 (0x110)
    virtual void UpdateMetadataBasedOnScaler(const void* surfaceBuffer, float scaler, uint32_t hdrStatus) {
        (void)surfaceBuffer;
        (void)scaler;
        (void)hdrStatus;
    }

private:
    static uint32_t headroom_to_level(float h) {
        return mdisp_headroom_to_backlight_level(h);
    }

    bool edr_enabled_locked() const {
        return (caps_.flags & MDISP_CAPS_EDR_ENABLED) != 0u &&
               caps_.current_edr_headroom > 1.01f;
    }

    float max_headroom_locked() const {
        if (!edr_enabled_locked()) return 1.0f;
        float by_nits = caps_.peak_luminance_nits / (caps_.sdr_white_nits > 10.0f ? caps_.sdr_white_nits : 250.0f);
        float h = caps_.current_edr_headroom;
        if (by_nits > 1.0f && by_nits < h) h = by_nits;
        // Cap at 8.0x so 10-bit RGBA_1010102 SDR UI keeps > 8.6 bits of precision.
        return clampf(h, 1.0f, 8.0f);
    }

    float next_headroom_locked() const {
        float diff = target_headroom_ - active_headroom_;
        if (fabsf(diff) <= 0.02f) return target_headroom_;
        // Fast ~6-frame ramp (~100ms at 60Hz) instead of stock 160-frame 2.7s lag.
        float step = diff * 0.35f;
        if (fabsf(step) < 0.05f) step = diff > 0.0f ? 0.05f : -0.05f;
        float next = active_headroom_ + step;
        if ((diff > 0.0f && next > target_headroom_) || (diff < 0.0f && next < target_headroom_)) {
            next = target_headroom_;
        }
        return next;
    }

    void step_headroom_locked() {
        float next = next_headroom_locked();
        if (fabsf(next - active_headroom_) > 0.001f) {
            active_headroom_ = next;
            brightness_info_dirty_ = true;
        }
    }

    void refresh_caps_locked() {
        if (!shm_) {
            int fd = open(kMacmonyDispCapsShmPath, O_RDONLY | O_CLOEXEC);
            if (fd >= 0) {
                void* mm = mmap(nullptr, sizeof(MacmonyDispCapsShm), PROT_READ, MAP_SHARED, fd, 0);
                close(fd);
                if (mm != MAP_FAILED) {
                    shm_ = (const MacmonyDispCapsShm*)mm;
                }
            }
        }
        if (!shm_) return;
        for (int tries = 0; tries < 4; ++tries) {
            uint32_t s1 = __atomic_load_n(&shm_->seq, __ATOMIC_ACQUIRE);
            if (s1 & 1u) continue;
            uint32_t magic = shm_->magic;
            uint32_t ver = shm_->version;
            uint32_t gen = shm_->generation;
            MacmonyDispCapabilities snap = shm_->caps;
            uint32_t s2 = __atomic_load_n(&shm_->seq, __ATOMIC_ACQUIRE);
            if (s1 != s2) continue;
            if (magic == kMacmonyDispCapsShmMagic && ver == kMacmonyDispCapsShmVersion && gen != last_gen_) {
                last_gen_ = gen;
                caps_ = snap;
                float new_target = (hdr_active_ && !force_close_hdr_ && edr_enabled_locked()) ? max_headroom_locked() : 1.0f;
                target_headroom_ = new_target;
                if (!edr_enabled_locked() || active_headroom_ > target_headroom_) {
                    active_headroom_ = target_headroom_;
                }
                brightness_info_dirty_ = true;
                static uint32_t cap_logs;
                if (cap_logs++ < 32) {
                    LOG(5, "caps gen=%{public}u flags=0x%{public}x edr=%{public}.2f/%{public}.2f sdr=%{public}.0fnits peak=%{public}.0fnits",
                        gen, caps_.flags, (double)caps_.current_edr_headroom, (double)caps_.potential_edr_headroom,
                        (double)caps_.sdr_white_nits, (double)caps_.peak_luminance_nits);
                }
            }
            break;
        }
    }

    pthread_mutex_t mu_ = PTHREAD_MUTEX_INITIALIZER;
    const MacmonyDispCapsShm* shm_ = nullptr;
    uint32_t last_gen_ = 0u;
    MacmonyDispCapabilities caps_ = {
        MDISP_CAPS_EDR_ENABLED | MDISP_CAPS_SUPPORTS_P3 | MDISP_CAPS_SUPPORTS_HDR_EDR | MDISP_CAPS_BUILTIN,
        60u, 0u, 0u, 4.0f, 4.0f, 0.0f, 250.0f, 1000.0f, 600.0f, 0.0f, 2.0f
    };
    bool hdr_active_ = false;
    bool force_close_hdr_ = false;
    uint32_t force_close_mask_ = 0u;
    float target_headroom_ = 1.0f;
    float active_headroom_ = 1.0f;
    uint32_t now_level_ = kMacmonyHdrBacklightMagic | kMacmonyHdrBacklightScale;
    bool brightness_info_dirty_ = true;
};

pthread_mutex_t g_inst_mu = PTHREAD_MUTEX_INITIALIZER;
MacmonyLuminanceControl* g_inst = nullptr;

} // namespace

EXPORT void* Create() {
    pthread_mutex_lock(&g_inst_mu);
    if (!g_inst) {
        g_inst = new MacmonyLuminanceControl();
        g_inst->Init();
        LOG(5, "libluminance_ext live host-caps controller created");
    }
    void* out = g_inst;
    pthread_mutex_unlock(&g_inst_mu);
    return out;
}

EXPORT void Destroy() {
    pthread_mutex_lock(&g_inst_mu);
    if (g_inst) {
        delete g_inst;
        g_inst = nullptr;
    }
    pthread_mutex_unlock(&g_inst_mu);
}

EXPORT float macmony_luminance_last_draw_edr_gain() {
    return g_tls_draw_edr_gain;
}
