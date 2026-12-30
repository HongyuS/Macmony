// Direct Linux kernel ALSA PCM backend for virtual sound devices (/dev/snd/pcmC0D0*)
// with automatic fallback to the legacy Unix shared-ring PCM backend (protocol/pcm.h).
// Zero external dependencies (no libasound); uses <sound/asound.h> ioctls directly.
#pragma once

#include <limits.h>
#include <poll.h>
#include <sound/asound.h>
#include <sys/ioctl.h>

// Include protocol/pcm.h in global scope while renaming its struct Pcm to UnixPcm
// so drivers/audio/audio.cc can dispatch transparently between ALSA and Unix PCM
// without modifying protocol/pcm.h.
#define Pcm UnixPcm
#include "pcm.h"
#undef Pcm

struct AlsaPcm {
    int fd = -1;
    u32 rate = 0, ch = 0, fb = 0, period = 0;
    u32 hw_ch = 0, hw_fb = 0, hw_period = 0, hw_buffer = 0;
    AudioFormatVdi app_fmt = AUDIO_VDI_FORMAT_TYPE_PCM_16_BIT;
    snd_pcm_format_t hw_fmt = SNDRV_PCM_FORMAT_S16_LE;
    bool capture = false;
    u64 xrun_count = 0;
    u8* conv = nullptr;
    size_t conv_cap = 0;

    static void mask_set(struct snd_mask* m, unsigned int bit) {
        if (bit < SNDRV_MASK_MAX) m->bits[bit / 32u] |= (1u << (bit % 32u));
    }

    static void mask_only(struct snd_pcm_hw_params* hp, int param, unsigned int bit) {
        struct snd_mask* m = &hp->masks[param - SNDRV_PCM_HW_PARAM_FIRST_MASK];
        memset(m, 0, sizeof(*m));
        mask_set(m, bit);
    }

    static struct snd_interval* iv_of(struct snd_pcm_hw_params* hp, int param) {
        return &hp->intervals[param - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL];
    }

    static void iv_set_range(struct snd_pcm_hw_params* hp, int param, unsigned int lo, unsigned int hi) {
        struct snd_interval* iv = iv_of(hp, param);
        iv->min = lo;
        iv->max = hi;
        iv->openmin = 0;
        iv->openmax = 0;
        iv->integer = 1;
        iv->empty = 0;
    }

    static void iv_set_exact(struct snd_pcm_hw_params* hp, int param, unsigned int val) {
        iv_set_range(hp, param, val, val);
    }

    static void hw_params_any(struct snd_pcm_hw_params* hp) {
        memset(hp, 0, sizeof(*hp));
        constexpr size_t nmasks = SNDRV_PCM_HW_PARAM_LAST_MASK - SNDRV_PCM_HW_PARAM_FIRST_MASK + 1;
        constexpr size_t nivs = SNDRV_PCM_HW_PARAM_LAST_INTERVAL - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL + 1;
        for (size_t i = 0; i < nmasks; ++i) {
            memset(hp->masks[i].bits, 0xFF, sizeof(hp->masks[i].bits));
        }
        for (size_t i = 0; i < nivs; ++i) {
            hp->intervals[i].min = 0;
            hp->intervals[i].max = ~0u;
            hp->intervals[i].openmin = 0;
            hp->intervals[i].openmax = 0;
            hp->intervals[i].integer = 0;
            hp->intervals[i].empty = 0;
        }
        hp->rmask = ~0u;
        hp->cmask = 0;
        hp->info = ~0u;
    }

    static u32 hw_fmt_bytes(snd_pcm_format_t f) {
        switch (f) {
        case SNDRV_PCM_FORMAT_S16_LE:   return 2;
        case SNDRV_PCM_FORMAT_S24_3LE:  return 3;
        case SNDRV_PCM_FORMAT_S32_LE:
        case SNDRV_PCM_FORMAT_FLOAT_LE: return 4;
        default:                        return 0;
        }
    }

    static snd_pcm_format_t app_to_hw_fmt(AudioFormatVdi f) {
        switch (f) {
        case AUDIO_VDI_FORMAT_TYPE_PCM_16_BIT: return SNDRV_PCM_FORMAT_S16_LE;
        case AUDIO_VDI_FORMAT_TYPE_PCM_24_BIT: return SNDRV_PCM_FORMAT_S24_3LE;
        case AUDIO_VDI_FORMAT_TYPE_PCM_32_BIT: return SNDRV_PCM_FORMAT_S32_LE;
        case AUDIO_VDI_FORMAT_TYPE_PCM_FLOAT:  return SNDRV_PCM_FORMAT_FLOAT_LE;
        default:                               return SNDRV_PCM_FORMAT_S16_LE;
        }
    }

    bool try_configure(int pfd, snd_pcm_format_t fmt, u32 req_rate, u32 req_ch, u32 want_period) {
        struct snd_pcm_hw_params hp;
        hw_params_any(&hp);
        mask_only(&hp, SNDRV_PCM_HW_PARAM_ACCESS, SNDRV_PCM_ACCESS_RW_INTERLEAVED);
        mask_only(&hp, SNDRV_PCM_HW_PARAM_SUBFORMAT, SNDRV_PCM_SUBFORMAT_STD);
        mask_only(&hp, SNDRV_PCM_HW_PARAM_FORMAT, (unsigned int)fmt);
        iv_set_exact(&hp, SNDRV_PCM_HW_PARAM_CHANNELS, req_ch);
        iv_set_exact(&hp, SNDRV_PCM_HW_PARAM_RATE, req_rate);

        if (ioctl(pfd, SNDRV_PCM_IOCTL_HW_REFINE, &hp) < 0) return false;

        const struct snd_interval* p_iv = iv_of(&hp, SNDRV_PCM_HW_PARAM_PERIOD_SIZE);
        u32 p_min = p_iv->min ? p_iv->min : 64u;
        u32 p_max = p_iv->max ? p_iv->max : want_period;
        u32 chosen_period = want_period;
        if (chosen_period < p_min) chosen_period = p_min;
        if (chosen_period > p_max) chosen_period = p_max;
        iv_set_range(&hp, SNDRV_PCM_HW_PARAM_PERIOD_SIZE, chosen_period, p_max);

        const struct snd_interval* n_iv = iv_of(&hp, SNDRV_PCM_HW_PARAM_PERIODS);
        u32 n_min = n_iv->min >= 2u ? n_iv->min : 2u;
        u32 n_max = n_iv->max ? n_iv->max : 16u;
        // Request deep ring buffer headroom (8..16 periods = 160..320 ms at 20 ms/period)
        // so desktop + 4K video bursts never starve virtio-snd into XRUN loops.
        u32 want_min_periods = capture ? 4u : 8u;
        u32 want_max_periods = capture ? 8u : 16u;
        if (want_min_periods < n_min) want_min_periods = n_min;
        if (want_min_periods > n_max) want_min_periods = n_max;
        if (want_max_periods < want_min_periods) want_max_periods = want_min_periods;
        if (want_max_periods > n_max) want_max_periods = n_max;
        iv_set_range(&hp, SNDRV_PCM_HW_PARAM_PERIODS, want_min_periods, want_max_periods);

        hp.rmask = ~0u;
        if (ioctl(pfd, SNDRV_PCM_IOCTL_HW_PARAMS, &hp) < 0) {
            // Retry without period/buffer pinning so the driver selects its preferred framing.
            hw_params_any(&hp);
            mask_only(&hp, SNDRV_PCM_HW_PARAM_ACCESS, SNDRV_PCM_ACCESS_RW_INTERLEAVED);
            mask_only(&hp, SNDRV_PCM_HW_PARAM_SUBFORMAT, SNDRV_PCM_SUBFORMAT_STD);
            mask_only(&hp, SNDRV_PCM_HW_PARAM_FORMAT, (unsigned int)fmt);
            iv_set_exact(&hp, SNDRV_PCM_HW_PARAM_CHANNELS, req_ch);
            iv_set_exact(&hp, SNDRV_PCM_HW_PARAM_RATE, req_rate);
            if (ioctl(pfd, SNDRV_PCM_IOCTL_HW_PARAMS, &hp) < 0) return false;
        }

        u32 actual_period = iv_of(&hp, SNDRV_PCM_HW_PARAM_PERIOD_SIZE)->min;
        u32 actual_buffer = iv_of(&hp, SNDRV_PCM_HW_PARAM_BUFFER_SIZE)->min;
        if (!actual_period) actual_period = want_period;
        if (!actual_buffer || actual_buffer < actual_period) actual_buffer = actual_period * 2u;

        // Pre-buffer 3 periods (60 ms) before starting playback (and after any XRUN recovery)
        // to absorb guest scheduling jitter without re-entering XRUN immediately.
        u32 start_thr = 1u;
        if (!capture) {
            start_thr = actual_period * 3u;
            if (actual_buffer > actual_period && start_thr > actual_buffer - actual_period) {
                start_thr = actual_buffer - actual_period;
            }
            if (start_thr < actual_period) start_thr = actual_period;
        }

        struct snd_pcm_sw_params sp;
        memset(&sp, 0, sizeof(sp));
        sp.tstamp_mode = SNDRV_PCM_TSTAMP_NONE;
        sp.period_step = 1;
        sp.avail_min = actual_period;
        sp.start_threshold = start_thr;
        sp.stop_threshold = actual_buffer;
        sp.silence_threshold = 0;
        sp.silence_size = 0;
        snd_pcm_uframes_t boundary = actual_buffer;
        while (boundary <= (snd_pcm_uframes_t)(LONG_MAX / 2) - actual_buffer) {
            boundary *= 2u;
        }
        sp.boundary = boundary;
        if (ioctl(pfd, SNDRV_PCM_IOCTL_SW_PARAMS, &sp) < 0 ||
            ioctl(pfd, SNDRV_PCM_IOCTL_PREPARE) < 0) {
            ioctl(pfd, SNDRV_PCM_IOCTL_HW_FREE);
            return false;
        }

        hw_fmt = fmt;
        hw_ch = req_ch;
        hw_fb = req_ch * hw_fmt_bytes(fmt);
        hw_period = actual_period;
        hw_buffer = actual_buffer;
        return true;
    }

    static const char* default_dev(bool is_capture) {
        const char* env = getenv(is_capture ? "MACMONY_ALSA_CAPTURE_DEV" : "MACMONY_ALSA_PLAYBACK_DEV");
        if (env && env[0]) return env;
        return is_capture ? "/dev/snd/pcmC0D0c" : "/dev/snd/pcmC0D0p";
    }

    bool open_(const AudioSampleAttributesVdi& a, u32 kind = D_AUDIO) {
        int b = bytes_of(a.format);
        if (!b || !a.channelCount || a.channelCount > 8 || a.sampleRate < 8000) return false;
        capture = (kind == D_MIC);
        const char* dev = default_dev(capture);
        int pfd = ::open(dev, O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (pfd < 0) return false;

        u32 want_period = a.sampleRate / 50u;
        if (want_period < 64u) want_period = 64u;

        // Try exact requested format first, then safe fallback PCM formats supported by virtio-snd.
        snd_pcm_format_t primary = app_to_hw_fmt(a.format);
        const snd_pcm_format_t fmts[4] = {
            primary,
            SNDRV_PCM_FORMAT_S16_LE,
            SNDRV_PCM_FORMAT_FLOAT_LE,
            SNDRV_PCM_FORMAT_S32_LE,
        };
        const u32 ch_candidates[2] = { a.channelCount, 2u };
        const int n_ch = (a.channelCount != 2u) ? 2 : 1;

        bool configured = false;
        for (int ci = 0; ci < n_ch && !configured; ++ci) {
            for (int fi = 0; fi < 4 && !configured; ++fi) {
                if (fi > 0 && fmts[fi] == primary) continue;
                configured = try_configure(pfd, fmts[fi], a.sampleRate, ch_candidates[ci], want_period);
            }
        }
        if (!configured) {
            LOG(6, "ALSA open %s failed for %{public}u Hz %{public}u ch fmt %{public}d (errno=%{public}d)",
                dev, a.sampleRate, a.channelCount, (int)a.format, errno);
            ::close(pfd);
            return false;
        }

        fd = pfd;
        rate = a.sampleRate;
        ch = a.channelCount;
        fb = ch * (u32)b;
        period = want_period;
        app_fmt = a.format;
        xrun_count = 0;
        LOG(5, "ALSA %s ready: %{public}s %{public}u Hz %{public}u->%{public}u ch fmt %{public}d->%{public}d period=%{public}u buf=%{public}u",
            capture ? "capture" : "playback", dev, rate, ch, hw_ch, (int)app_fmt, (int)hw_fmt, hw_period, hw_buffer);
        return true;
    }

    void shut() {
        if (fd >= 0) {
            if (xrun_count > 0) {
                LOG(5, "ALSA %s closing: total_xruns=%{public}llu", capture ? "capture" : "playback", (unsigned long long)xrun_count);
            }
            ::close(fd);
            fd = -1;
        }
        free(conv);
        conv = nullptr;
        conv_cap = 0;
    }

    bool ensure_conv(size_t bytes) {
        if (conv_cap >= bytes) return true;
        u8* p = (u8*)realloc(conv, bytes);
        if (!p) return false;
        conv = p;
        conv_cap = bytes;
        return true;
    }

    static float read_sample_norm(const u8* p, AudioFormatVdi f) {
        switch (f) {
        case AUDIO_VDI_FORMAT_TYPE_PCM_16_BIT: {
            int16_t v;
            memcpy(&v, p, 2);
            return (float)v / 32768.0f;
        }
        case AUDIO_VDI_FORMAT_TYPE_PCM_24_BIT: {
            i32 v = (i32)(((u32)p[0] << 8) | ((u32)p[1] << 16) | ((u32)p[2] << 24)) >> 8;
            return (float)v / 8388608.0f;
        }
        case AUDIO_VDI_FORMAT_TYPE_PCM_32_BIT: {
            i32 v;
            memcpy(&v, p, 4);
            return (float)((double)v / 2147483648.0);
        }
        case AUDIO_VDI_FORMAT_TYPE_PCM_FLOAT: {
            float v;
            memcpy(&v, p, 4);
            return v;
        }
        default:
            return 0.0f;
        }
    }

    static void write_sample_hw(u8* dst, snd_pcm_format_t f, float s) {
        if (s > 1.0f) s = 1.0f;
        if (s < -1.0f) s = -1.0f;
        switch (f) {
        case SNDRV_PCM_FORMAT_S16_LE: {
            float scaled = s * 32767.0f;
            int16_t v = (int16_t)scaled;
            memcpy(dst, &v, 2);
            break;
        }
        case SNDRV_PCM_FORMAT_S32_LE: {
            i32 v = (i32)(s * 2147483647.0);
            memcpy(dst, &v, 4);
            break;
        }
        case SNDRV_PCM_FORMAT_FLOAT_LE: {
            memcpy(dst, &s, 4);
            break;
        }
        case SNDRV_PCM_FORMAT_S24_3LE: {
            i32 v = (i32)(s * 8388607.0f);
            dst[0] = (u8)(v & 0xFF);
            dst[1] = (u8)((v >> 8) & 0xFF);
            dst[2] = (u8)((v >> 16) & 0xFF);
            break;
        }
        default:
            break;
        }
    }

    static float read_sample_hw(const u8* src, snd_pcm_format_t f) {
        switch (f) {
        case SNDRV_PCM_FORMAT_S16_LE: {
            int16_t v;
            memcpy(&v, src, 2);
            return (float)v / 32768.0f;
        }
        case SNDRV_PCM_FORMAT_S32_LE: {
            i32 v;
            memcpy(&v, src, 4);
            return (float)((double)v / 2147483648.0);
        }
        case SNDRV_PCM_FORMAT_FLOAT_LE: {
            float v;
            memcpy(&v, src, 4);
            return v;
        }
        case SNDRV_PCM_FORMAT_S24_3LE: {
            i32 v = (i32)(((u32)src[0] << 8) | ((u32)src[1] << 16) | ((u32)src[2] << 24)) >> 8;
            return (float)v / 8388608.0f;
        }
        default:
            return 0.0f;
        }
    }

    static void write_sample_app(u8* dst, AudioFormatVdi f, float s) {
        if (s > 1.0f) s = 1.0f;
        if (s < -1.0f) s = -1.0f;
        switch (f) {
        case AUDIO_VDI_FORMAT_TYPE_PCM_16_BIT: {
            int16_t v = (int16_t)(s * 32767.0f);
            memcpy(dst, &v, 2);
            break;
        }
        case AUDIO_VDI_FORMAT_TYPE_PCM_24_BIT: {
            i32 v = (i32)(s * 8388607.0f);
            dst[0] = (u8)(v & 0xFF);
            dst[1] = (u8)((v >> 8) & 0xFF);
            dst[2] = (u8)((v >> 16) & 0xFF);
            break;
        }
        case AUDIO_VDI_FORMAT_TYPE_PCM_32_BIT: {
            i32 v = (i32)(s * 2147483647.0);
            memcpy(dst, &v, 4);
            break;
        }
        case AUDIO_VDI_FORMAT_TYPE_PCM_FLOAT: {
            memcpy(dst, &s, 4);
            break;
        }
        default:
            break;
        }
    }

    bool needs_convert() const {
        return hw_fmt != app_to_hw_fmt(app_fmt) || hw_ch != ch;
    }

    bool recover(int err) {
        if (err == EPIPE) {
            xrun_count++;
            if (xrun_count <= 8 || (xrun_count & 31u) == 0u) {
                LOG(5, "ALSA %s xrun #%{public}llu (period=%{public}u buf=%{public}u)",
                    capture ? "capture" : "playback", (unsigned long long)xrun_count, hw_period, hw_buffer);
            }
            return ioctl(fd, SNDRV_PCM_IOCTL_PREPARE) == 0;
        }
        if (err == ESTRPIPE) {
            for (int i = 0; i < 20; ++i) {
                if (ioctl(fd, SNDRV_PCM_IOCTL_RESUME) == 0) return true;
                if (errno != EAGAIN) break;
                usleep(10000);
            }
            return ioctl(fd, SNDRV_PCM_IOCTL_PREPARE) == 0;
        }
        return false;
    }

    bool write(const u8* p, u32 frames) {
        if (fd < 0 || !frames) return fd >= 0;
        const u8* src = p;
        if (needs_convert()) {
            size_t out_bytes = (size_t)frames * hw_fb;
            if (!ensure_conv(out_bytes)) return false;
            u32 in_sb = (u32)bytes_of(app_fmt);
            u32 out_sb = hw_fmt_bytes(hw_fmt);
            if (ch == 6u && hw_ch == 2u) {
                // ITU-R BS.775 5.1 (FL, FR, FC, LFE, RL, RR) -> stereo downmix
                for (u32 i = 0; i < frames; ++i) {
                    const u8* fi = p + (size_t)i * fb;
                    u8* fo = conv + (size_t)i * hw_fb;
                    float fl = read_sample_norm(fi + 0 * in_sb, app_fmt);
                    float fr = read_sample_norm(fi + 1 * in_sb, app_fmt);
                    float fc = read_sample_norm(fi + 2 * in_sb, app_fmt);
                    float rl = read_sample_norm(fi + 4 * in_sb, app_fmt);
                    float rr = read_sample_norm(fi + 5 * in_sb, app_fmt);
                    float l = (fl + 0.7071f * fc + 0.7071f * rl) * 0.62f;
                    float r = (fr + 0.7071f * fc + 0.7071f * rr) * 0.62f;
                    write_sample_hw(fo + 0 * out_sb, hw_fmt, l);
                    write_sample_hw(fo + 1 * out_sb, hw_fmt, r);
                }
            } else {
                for (u32 i = 0; i < frames; ++i) {
                    const u8* fi = p + (size_t)i * fb;
                    u8* fo = conv + (size_t)i * hw_fb;
                    for (u32 c = 0; c < hw_ch; ++c) {
                        u32 sc = c < ch ? c : 0u;
                        float s = read_sample_norm(fi + (size_t)sc * in_sb, app_fmt);
                        write_sample_hw(fo + (size_t)c * out_sb, hw_fmt, s);
                    }
                }
            }
            src = conv;
        }

        u32 rem = frames;
        int timeouts = 0;
        int xruns = 0;
        while (rem > 0) {
            struct snd_xferi x;
            x.result = 0;
            x.buf = (void*)src;
            x.frames = rem;
            if (ioctl(fd, SNDRV_PCM_IOCTL_WRITEI_FRAMES, &x) == 0) {
                if (x.result <= 0) return false;
                u32 wrote = (u32)x.result;
                src += (size_t)wrote * hw_fb;
                rem -= wrote;
                timeouts = 0;
                continue;
            }
            int e = errno;
            if (e == EINTR) continue;
            if (e == EAGAIN) {
                struct pollfd pfd = { fd, POLLOUT, 0 };
                int pr = poll(&pfd, 1, 200);
                if (pr < 0) {
                    if (errno == EINTR) continue;
                    return false;
                }
                if (pr == 0) {
                    if (++timeouts > 5) return false;
                    continue;
                }
                if (pfd.revents & (POLLERR | POLLNVAL | POLLHUP)) {
                    if (++xruns <= 8 && recover(EPIPE)) continue;
                    return false;
                }
                continue;
            }
            if ((e == EPIPE || e == ESTRPIPE) && ++xruns <= 8 && recover(e)) continue;
            return false;
        }
        return true;
    }

    bool read(u8* p, u32 frames) {
        if (fd < 0 || !frames) return fd >= 0;
        u8* dst = p;
        bool conv_needed = needs_convert();
        if (conv_needed) {
            size_t in_bytes = (size_t)frames * hw_fb;
            if (!ensure_conv(in_bytes)) return false;
            dst = conv;
        }

        u8* cur = dst;
        u32 rem = frames;
        int timeouts = 0;
        int xruns = 0;
        while (rem > 0) {
            struct snd_xferi x;
            x.result = 0;
            x.buf = cur;
            x.frames = rem;
            if (ioctl(fd, SNDRV_PCM_IOCTL_READI_FRAMES, &x) == 0) {
                if (x.result <= 0) return false;
                u32 got = (u32)x.result;
                cur += (size_t)got * hw_fb;
                rem -= got;
                timeouts = 0;
                continue;
            }
            int e = errno;
            if (e == EINTR) continue;
            if (e == EAGAIN) {
                struct pollfd pfd = { fd, POLLIN, 0 };
                int pr = poll(&pfd, 1, 200);
                if (pr < 0) {
                    if (errno == EINTR) continue;
                    return false;
                }
                if (pr == 0) {
                    if (++timeouts > 5) return false;
                    continue;
                }
                if (pfd.revents & (POLLERR | POLLNVAL | POLLHUP)) {
                    if (++xruns <= 3 && recover(EPIPE)) continue;
                    return false;
                }
                continue;
            }
            if ((e == EPIPE || e == ESTRPIPE) && ++xruns <= 3 && recover(e)) continue;
            return false;
        }

        if (conv_needed) {
            u32 in_sb = hw_fmt_bytes(hw_fmt);
            u32 out_sb = (u32)bytes_of(app_fmt);
            for (u32 i = 0; i < frames; ++i) {
                const u8* fi = conv + (size_t)i * hw_fb;
                u8* fo = p + (size_t)i * fb;
                for (u32 c = 0; c < ch; ++c) {
                    u32 sc = c < hw_ch ? c : 0u;
                    float s = read_sample_hw(fi + (size_t)sc * in_sb, hw_fmt);
                    write_sample_app(fo + (size_t)c * out_sb, app_fmt, s);
                }
            }
        }
        return true;
    }

    u32 queued() {
        if (fd < 0) return 0;
        snd_pcm_sframes_t d = 0;
        if (ioctl(fd, SNDRV_PCM_IOCTL_DELAY, &d) == 0 && d > 0) return (u32)d;
        return 0;
    }

    u32 delay() {
        if (fd < 0 || !rate) return 40;
        u32 q = queued();
        if (q) return (u32)((u64)q * 1000u / rate);
        return (u32)((u64)hw_period * 1000u / rate);
    }

    void drain() {
        if (fd < 0) return;
        if (ioctl(fd, SNDRV_PCM_IOCTL_DRAIN) == 0) return;
        if (errno != EAGAIN) return;
        i64 deadline = ns() + 300000000ll;
        while (ns() < deadline) {
            struct pollfd pfd = { fd, POLLOUT, 0 };
            int pr = poll(&pfd, 1, 20);
            if (pr > 0) {
                struct snd_pcm_status st;
                memset(&st, 0, sizeof(st));
                if (ioctl(fd, SNDRV_PCM_IOCTL_STATUS, &st) != 0 ||
                    st.state != SNDRV_PCM_STATE_DRAINING) {
                    break;
                }
            }
        }
    }

    void drop() {
        if (fd >= 0) ioctl(fd, SNDRV_PCM_IOCTL_DROP);
    }

    void prepare() {
        if (fd >= 0) ioctl(fd, SNDRV_PCM_IOCTL_PREPARE);
    }
};

struct Pcm {
    int fd = -1;
    u32 fb = 0;
    bool use_alsa = false;
    AlsaPcm alsa;
    UnixPcm unix_p;

    static bool prefer_alsa(u32 kind) {
        const char* tr = getenv("MACMONY_AUDIO_TRANSPORT");
        if (tr && !strcmp(tr, "unix")) return false;
        if (tr && !strcmp(tr, "alsa")) return true;
        return access(AlsaPcm::default_dev(kind == D_MIC), F_OK) == 0;
    }

    bool open_(const AudioSampleAttributesVdi& a, u32 kind = D_AUDIO) {
        const char* tr = getenv("MACMONY_AUDIO_TRANSPORT");
        bool force_alsa = tr && !strcmp(tr, "alsa");
        if (prefer_alsa(kind)) {
            if (alsa.open_(a, kind)) {
                use_alsa = true;
                fd = alsa.fd;
                fb = alsa.fb;
                return true;
            }
            if (force_alsa) return false;
        }
        if (unix_p.open_(a, kind)) {
            use_alsa = false;
            fd = unix_p.fd;
            fb = unix_p.fb;
            return true;
        }
        return false;
    }

    void shut() {
        if (use_alsa) alsa.shut();
        else unix_p.shut();
        fd = -1;
        use_alsa = false;
    }

    bool write(const u8* p, u32 frames) {
        return use_alsa ? alsa.write(p, frames) : unix_p.write(p, frames);
    }

    bool read(u8* p, u32 frames) {
        return use_alsa ? alsa.read(p, frames) : unix_p.read(p, frames);
    }

    u32 delay() { return use_alsa ? alsa.delay() : unix_p.delay(); }
    u32 queued() { return use_alsa ? alsa.queued() : unix_p.queued(); }
    void drain() { if (use_alsa) alsa.drain(); else unix_p.drain(); }
    void drop() { if (use_alsa) alsa.drop(); else unix_p.drop(); }
    void prepare() { if (use_alsa) alsa.prepare(); else unix_p.prepare(); }
};
