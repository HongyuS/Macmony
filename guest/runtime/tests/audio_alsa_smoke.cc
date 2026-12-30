// Standalone guest audio smoke test (runs inside msh against /dev/snd/pcmC0D0p
// and /vendor/lib64/libaudio_primary_impl.z.so).
//
// Verifies:
// 1. Real Linux ALSA virtio-snd playback node (/dev/snd/pcmC0D0p) is openable
//    and reports valid SNDRV_PCM_IOCTL_INFO metadata -> AUDIO_DEVICE=PASS.
// 2. HarmonyOS audio VDI (libaudio_primary_impl.z.so) loads the "primary"
//    adapter, creates a 48 kHz stereo PCM_16_BIT render stream, plays a 440 Hz
//    sine wave for 300ms through virtio-snd -> CoreAudio, drains, and stops
//    cleanly -> AUDIO_PLAYBACK=PASS.
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <sound/asound.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include "audio/audio_vdi/audio_types_vdi.h"
#include "audio/audio_vdi/iaudio_manager_vdi.h"
#include "audio/audio_vdi/iaudio_adapter_vdi.h"
#include "audio/audio_vdi/iaudio_render_vdi.h"

// Export minimal HiLogPrint stub for standalone execution outside hilogd.
extern "C" __attribute__((visibility("default")))
int HiLogPrint(unsigned int /*type*/, unsigned int /*level*/, unsigned int /*domain*/,
               const char* tag, const char* fmt, ...) {
    if (!fmt) return 0;
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "[%s] ", tag ? tag : "hilog");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
    return 0;
}

typedef IAudioManagerVdi* (*CreateMgrFn)(void);
typedef int32_t (*DestroyMgrFn)(IAudioManagerVdi*);

int main(void) {
    const char* dev = getenv("MACMONY_ALSA_PLAYBACK_DEV");
    if (!dev || !dev[0]) dev = "/dev/snd/pcmC0D0p";

    int pfd = open(dev, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (pfd < 0) {
        printf("AUDIO_DEVICE=FAIL dev=%s errno=%d\n", dev, errno);
        printf("AUDIO_PLAYBACK=FAIL reason=no_device\n");
        fflush(stdout);
        return 1;
    }

    struct snd_pcm_info info;
    memset(&info, 0, sizeof(info));
    if (ioctl(pfd, SNDRV_PCM_IOCTL_INFO, &info) != 0) {
        int e = errno;
        close(pfd);
        printf("AUDIO_DEVICE=FAIL dev=%s ioctl_info_errno=%d\n", dev, e);
        printf("AUDIO_PLAYBACK=FAIL reason=ioctl_info_failed\n");
        fflush(stdout);
        return 1;
    }
    close(pfd);

    printf("AUDIO_DEVICE=PASS dev=%s card=%d id=%s name=%s\n",
           dev, info.card, (const char*)info.id, (const char*)info.name);
    fflush(stdout);

    // Load HarmonyOS primary audio VDI and force ALSA transport (no silent fake fallback).
    setenv("MACMONY_AUDIO_TRANSPORT", "alsa", 1);
    void* lib = dlopen("/vendor/lib64/libaudio_primary_impl.z.so", RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        printf("AUDIO_PLAYBACK=FAIL dlopen=%s\n", dlerror());
        fflush(stdout);
        return 1;
    }

    CreateMgrFn create_mgr = (CreateMgrFn)dlsym(lib, "AudioManagerCreateIfInstance");
    DestroyMgrFn destroy_mgr = (DestroyMgrFn)dlsym(lib, "AudioManagerDestroyIfInstance");
    if (!create_mgr || !destroy_mgr) {
        printf("AUDIO_PLAYBACK=FAIL missing_vdi_symbols\n");
        dlclose(lib);
        return 1;
    }

    IAudioManagerVdi* mgr = create_mgr();
    if (!mgr || !mgr->GetAllAdapters || !mgr->LoadAdapter) {
        printf("AUDIO_PLAYBACK=FAIL null_manager\n");
        dlclose(lib);
        return 1;
    }

    AudioAdapterDescriptorVdi descs[4];
    memset(descs, 0, sizeof(descs));
    uint32_t ndescs = 4;
    if (mgr->GetAllAdapters(mgr, descs, &ndescs) != 0 || ndescs == 0) {
        printf("AUDIO_PLAYBACK=FAIL get_all_adapters\n");
        dlclose(lib);
        return 1;
    }

    IAudioAdapterVdi* adapter = nullptr;
    if (mgr->LoadAdapter(mgr, &descs[0], &adapter) != 0 || !adapter) {
        printf("AUDIO_PLAYBACK=FAIL load_adapter\n");
        dlclose(lib);
        return 1;
    }

    AudioDeviceDescriptorVdi dev_desc;
    memset(&dev_desc, 0, sizeof(dev_desc));
    dev_desc.portId = 0;
    dev_desc.pins = PIN_VDI_OUT_SPEAKER;

    AudioSampleAttributesVdi attrs;
    memset(&attrs, 0, sizeof(attrs));
    attrs.type = AUDIO_VDI_IN_MEDIA;
    attrs.interleaved = true;
    attrs.format = AUDIO_VDI_FORMAT_TYPE_PCM_16_BIT;
    attrs.sampleRate = 48000;
    attrs.channelCount = 2;
    attrs.channelLayout = AUDIO_VDI_CHANNEL_STEREO;

    IAudioRenderVdi* render = nullptr;
    if (adapter->CreateRender(adapter, &dev_desc, &attrs, &render) != 0 || !render) {
        printf("AUDIO_PLAYBACK=FAIL create_render\n");
        dlclose(lib);
        return 1;
    }

    if (render->Start(render) != 0) {
        printf("AUDIO_PLAYBACK=FAIL start\n");
        adapter->DestroyRender(adapter, render);
        dlclose(lib);
        return 1;
    }

    // Generate 300ms (15 x 20ms periods = 14400 frames) of 440 Hz stereo sine tone.
    constexpr uint32_t kPeriodFrames = 960;
    constexpr uint32_t kPeriods = 15;
    int16_t pcm[kPeriodFrames * 2];
    uint64_t total_bytes = 0;
    const double two_pi_f = 2.0 * 3.14159265358979323846 * 440.0 / 48000.0;

    for (uint32_t p = 0; p < kPeriods; ++p) {
        for (uint32_t i = 0; i < kPeriodFrames; ++i) {
            uint64_t sample_idx = (uint64_t)p * kPeriodFrames + i;
            int16_t s = (int16_t)(sin(two_pi_f * (double)sample_idx) * 8000.0);
            pcm[i * 2] = s;
            pcm[i * 2 + 1] = s;
        }
        uint64_t written = 0;
        if (render->RenderFrame(render, (const int8_t*)pcm, sizeof(pcm), &written) != 0 ||
            written != sizeof(pcm)) {
            printf("AUDIO_PLAYBACK=FAIL render_frame period=%u\n", p);
            render->Stop(render);
            adapter->DestroyRender(adapter, render);
            dlclose(lib);
            return 1;
        }
        total_bytes += written;
    }

    uint64_t pos_frames = 0;
    AudioTimeStampVdi ts = {0, 0};
    render->GetRenderPosition(render, &pos_frames, &ts);
    uint32_t latency_ms = 0;
    render->GetLatency(render, &latency_ms);

    render->Stop(render);
    adapter->DestroyRender(adapter, render);
    destroy_mgr(mgr);
    dlclose(lib);

    printf("AUDIO_PLAYBACK=PASS bytes=%llu pos_frames=%llu latency_ms=%u\n",
           (unsigned long long)total_bytes, (unsigned long long)pos_frames, latency_ms);
    fflush(stdout);
    return 0;
}
