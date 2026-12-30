// HarmonyOS guest bidirectional rich clipboard sync (plain UTF-8 text, HTML
// rich text, and PNG images via OH_PixelmapNative) and IME text commit daemon
// over AF_VSOCK (VMADDR_CID_HOST = 2, default port 5002).
// Runs inside the msh runtime using official OpenHarmony C NDK libraries:
//   libpasteboard.so, libudmf.so, libpixelmap.so, libimage_source.so, libimage_packer.so
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "vsock_clip.h"

// Linux input_event (64-bit) for Ctrl+V injection into /dev/input/event2
struct LinuxInputEvent {
    int64_t tv_sec;
    int64_t tv_usec;
    uint16_t type;
    uint16_t code;
    int32_t value;
};
_Static_assert(sizeof(struct LinuxInputEvent) == 24, "LinuxInputEvent must be 24 bytes");

enum {
    kEvSyn = 0,
    kEvKey = 1,
    kSynReport = 0,
    kKeyLeftCtrl = 29,
    kKeyV = 47,
};

// OpenHarmony NDK opaque types (libpasteboard.so, libudmf.so, libpixelmap.so,
// libimage_source.so, libimage_packer.so)
typedef struct OH_Pasteboard OH_Pasteboard;
typedef struct OH_UdmfData OH_UdmfData;
typedef struct OH_UdmfRecord OH_UdmfRecord;
typedef struct OH_UdsPlainText OH_UdsPlainText;
typedef struct OH_UdsHtml OH_UdsHtml;
typedef struct OH_UdsPixelMap OH_UdsPixelMap;
typedef struct OH_PixelmapNative OH_PixelmapNative;
typedef struct OH_Pixelmap_InitializationOptions OH_Pixelmap_InitializationOptions;
typedef struct OH_ImageSourceNative OH_ImageSourceNative;
typedef struct OH_DecodingOptions OH_DecodingOptions;
typedef struct OH_ImagePackerNative OH_ImagePackerNative;
typedef struct OH_PackingOptions OH_PackingOptions;

struct Image_MimeType {
    char* data;
    size_t size;
};

struct OhosPasteboardApi {
    void* pb_lib;
    void* udmf_lib;
    void* pm_lib;
    void* img_src_lib;
    void* img_pack_lib;
    OH_Pasteboard* pb;
    int has_html_api;
    int has_image_api;

    // Pasteboard
    OH_Pasteboard* (*PB_Create)(void);
    void (*PB_Destroy)(OH_Pasteboard*);
    uint32_t (*PB_GetChangeCount)(OH_Pasteboard*);
    OH_UdmfData* (*PB_GetData)(OH_Pasteboard*, int*);
    int (*PB_SetData)(OH_Pasteboard*, OH_UdmfData*);
    bool (*PB_HasData)(OH_Pasteboard*);

    // UDMF core + plain text
    OH_UdmfData* (*Data_Create)(void);
    void (*Data_Destroy)(OH_UdmfData*);
    int (*Data_AddRecord)(OH_UdmfData*, OH_UdmfRecord*);
    int (*Data_GetPrimaryPlainText)(OH_UdmfData*, OH_UdsPlainText*);
    int (*Data_GetPrimaryHtml)(OH_UdmfData*, OH_UdsHtml*);
    OH_UdmfRecord** (*Data_GetRecords)(OH_UdmfData*, unsigned int*);

    OH_UdmfRecord* (*Rec_Create)(void);
    void (*Rec_Destroy)(OH_UdmfRecord*);
    int (*Rec_AddPlainText)(OH_UdmfRecord*, OH_UdsPlainText*);
    int (*Rec_GetPlainText)(OH_UdmfRecord*, OH_UdsPlainText*);
    int (*Rec_AddHtml)(OH_UdmfRecord*, OH_UdsHtml*);
    int (*Rec_GetHtml)(OH_UdmfRecord*, OH_UdsHtml*);
    int (*Rec_AddPixelMap)(OH_UdmfRecord*, OH_UdsPixelMap*);
    int (*Rec_GetPixelMap)(OH_UdmfRecord*, OH_UdsPixelMap*);

    OH_UdsPlainText* (*Text_Create)(void);
    void (*Text_Destroy)(OH_UdsPlainText*);
    int (*Text_SetContent)(OH_UdsPlainText*, const char*);
    const char* (*Text_GetContent)(OH_UdsPlainText*);

    // UDMF HTML
    OH_UdsHtml* (*Html_Create)(void);
    void (*Html_Destroy)(OH_UdsHtml*);
    int (*Html_SetContent)(OH_UdsHtml*, const char*);
    const char* (*Html_GetContent)(OH_UdsHtml*);
    int (*Html_SetPlainContent)(OH_UdsHtml*, const char*);
    const char* (*Html_GetPlainContent)(OH_UdsHtml*);

    // UDMF PixelMap + ImageSource + ImagePacker
    OH_UdsPixelMap* (*UdsPm_Create)(void);
    void (*UdsPm_Destroy)(OH_UdsPixelMap*);
    int (*UdsPm_SetPixelMap)(OH_UdsPixelMap*, OH_PixelmapNative*);
    void (*UdsPm_GetPixelMap)(OH_UdsPixelMap*, OH_PixelmapNative*);

    int (*PmOpts_Create)(OH_Pixelmap_InitializationOptions**);
    int (*PmOpts_SetWidth)(OH_Pixelmap_InitializationOptions*, uint32_t);
    int (*PmOpts_SetHeight)(OH_Pixelmap_InitializationOptions*, uint32_t);
    int (*PmOpts_Release)(OH_Pixelmap_InitializationOptions*);
    int (*Pm_CreateEmpty)(OH_Pixelmap_InitializationOptions*, OH_PixelmapNative**);
    int (*Pm_Release)(OH_PixelmapNative*);

    int (*ImgSrc_CreateFromData)(uint8_t*, size_t, OH_ImageSourceNative**);
    int (*ImgSrc_CreatePixelmap)(OH_ImageSourceNative*, OH_DecodingOptions*, OH_PixelmapNative**);
    int (*ImgSrc_Release)(OH_ImageSourceNative*);
    int (*DecOpts_Create)(OH_DecodingOptions**);
    int (*DecOpts_Release)(OH_DecodingOptions*);

    int (*Packer_Create)(OH_ImagePackerNative**);
    int (*Packer_PackToData)(OH_ImagePackerNative*, OH_PackingOptions*, OH_PixelmapNative*, uint8_t*, size_t*);
    int (*Packer_Release)(OH_ImagePackerNative*);
    int (*PackOpts_Create)(OH_PackingOptions**);
    int (*PackOpts_SetMimeType)(OH_PackingOptions*, struct Image_MimeType*);
    int (*PackOpts_SetQuality)(OH_PackingOptions*, uint32_t);
    int (*PackOpts_Release)(OH_PackingOptions*);
};

typedef int (*HiLogPrintFn)(unsigned int, unsigned int, unsigned int, const char*, const char*, ...);
static HiLogPrintFn g_hilog_print = NULL;

static void clip_log(const char* fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    printf("%s\n", msg);
    fflush(stdout);
    if (g_hilog_print) {
        g_hilog_print(3u, 5u, 0xD001400u, "mshclip", "%{public}s", msg);
    }
}

static int pb_api_init(struct OhosPasteboardApi* api) {
    memset(api, 0, sizeof(*api));
    api->udmf_lib = dlopen("/system/lib64/ndk/libudmf.so", RTLD_NOW | RTLD_GLOBAL);
    if (!api->udmf_lib) {
        fprintf(stderr, "MACMONY_CLIPD_ERR dlopen libudmf.so: %s\n", dlerror());
        return 0;
    }
    api->pb_lib = dlopen("/system/lib64/ndk/libpasteboard.so", RTLD_NOW | RTLD_LOCAL);
    if (!api->pb_lib) {
        fprintf(stderr, "MACMONY_CLIPD_ERR dlopen libpasteboard.so: %s\n", dlerror());
        dlclose(api->udmf_lib);
        api->udmf_lib = NULL;
        return 0;
    }
    if (!g_hilog_print) {
        *(void**)(&g_hilog_print) = dlsym(RTLD_DEFAULT, "HiLogPrint");
    }

#define LOAD_SYM(lib, field, name) \
    do { \
        *(void**)(&api->field) = dlsym(api->lib, name); \
        if (!api->field) { \
            fprintf(stderr, "MACMONY_CLIPD_ERR missing symbol %s\n", name); \
            return 0; \
        } \
    } while (0)

#define LOAD_OPT(lib, field, name) \
    do { *(void**)(&api->field) = (api->lib) ? dlsym(api->lib, name) : NULL; } while (0)

    LOAD_SYM(pb_lib, PB_Create, "OH_Pasteboard_Create");
    LOAD_SYM(pb_lib, PB_Destroy, "OH_Pasteboard_Destroy");
    LOAD_SYM(pb_lib, PB_GetChangeCount, "OH_Pasteboard_GetChangeCount");
    LOAD_SYM(pb_lib, PB_GetData, "OH_Pasteboard_GetData");
    LOAD_SYM(pb_lib, PB_SetData, "OH_Pasteboard_SetData");
    LOAD_SYM(pb_lib, PB_HasData, "OH_Pasteboard_HasData");

    LOAD_SYM(udmf_lib, Data_Create, "OH_UdmfData_Create");
    LOAD_SYM(udmf_lib, Data_Destroy, "OH_UdmfData_Destroy");
    LOAD_SYM(udmf_lib, Data_AddRecord, "OH_UdmfData_AddRecord");
    LOAD_SYM(udmf_lib, Data_GetRecords, "OH_UdmfData_GetRecords");
    LOAD_OPT(udmf_lib, Data_GetPrimaryPlainText, "OH_UdmfData_GetPrimaryPlainText");
    LOAD_OPT(udmf_lib, Data_GetPrimaryHtml, "OH_UdmfData_GetPrimaryHtml");

    LOAD_SYM(udmf_lib, Rec_Create, "OH_UdmfRecord_Create");
    LOAD_SYM(udmf_lib, Rec_Destroy, "OH_UdmfRecord_Destroy");
    LOAD_SYM(udmf_lib, Rec_AddPlainText, "OH_UdmfRecord_AddPlainText");
    LOAD_SYM(udmf_lib, Rec_GetPlainText, "OH_UdmfRecord_GetPlainText");
    LOAD_OPT(udmf_lib, Rec_AddHtml, "OH_UdmfRecord_AddHtml");
    LOAD_OPT(udmf_lib, Rec_GetHtml, "OH_UdmfRecord_GetHtml");
    LOAD_OPT(udmf_lib, Rec_AddPixelMap, "OH_UdmfRecord_AddPixelMap");
    LOAD_OPT(udmf_lib, Rec_GetPixelMap, "OH_UdmfRecord_GetPixelMap");

    LOAD_SYM(udmf_lib, Text_Create, "OH_UdsPlainText_Create");
    LOAD_SYM(udmf_lib, Text_Destroy, "OH_UdsPlainText_Destroy");
    LOAD_SYM(udmf_lib, Text_SetContent, "OH_UdsPlainText_SetContent");
    LOAD_SYM(udmf_lib, Text_GetContent, "OH_UdsPlainText_GetContent");

    LOAD_OPT(udmf_lib, Html_Create, "OH_UdsHtml_Create");
    LOAD_OPT(udmf_lib, Html_Destroy, "OH_UdsHtml_Destroy");
    LOAD_OPT(udmf_lib, Html_SetContent, "OH_UdsHtml_SetContent");
    LOAD_OPT(udmf_lib, Html_GetContent, "OH_UdsHtml_GetContent");
    LOAD_OPT(udmf_lib, Html_SetPlainContent, "OH_UdsHtml_SetPlainContent");
    LOAD_OPT(udmf_lib, Html_GetPlainContent, "OH_UdsHtml_GetPlainContent");

    api->has_html_api = api->Rec_AddHtml && api->Rec_GetHtml && api->Html_Create &&
                        api->Html_Destroy && api->Html_SetContent && api->Html_GetContent;

    LOAD_OPT(udmf_lib, UdsPm_Create, "OH_UdsPixelMap_Create");
    LOAD_OPT(udmf_lib, UdsPm_Destroy, "OH_UdsPixelMap_Destroy");
    LOAD_OPT(udmf_lib, UdsPm_SetPixelMap, "OH_UdsPixelMap_SetPixelMap");
    LOAD_OPT(udmf_lib, UdsPm_GetPixelMap, "OH_UdsPixelMap_GetPixelMap");

    api->pm_lib = dlopen("/system/lib64/ndk/libpixelmap.so", RTLD_NOW | RTLD_GLOBAL);
    api->img_src_lib = dlopen("/system/lib64/ndk/libimage_source.so", RTLD_NOW | RTLD_LOCAL);
    api->img_pack_lib = dlopen("/system/lib64/ndk/libimage_packer.so", RTLD_NOW | RTLD_LOCAL);

    LOAD_OPT(pm_lib, PmOpts_Create, "OH_PixelmapInitializationOptions_Create");
    LOAD_OPT(pm_lib, PmOpts_SetWidth, "OH_PixelmapInitializationOptions_SetWidth");
    LOAD_OPT(pm_lib, PmOpts_SetHeight, "OH_PixelmapInitializationOptions_SetHeight");
    LOAD_OPT(pm_lib, PmOpts_Release, "OH_PixelmapInitializationOptions_Release");
    LOAD_OPT(pm_lib, Pm_CreateEmpty, "OH_PixelmapNative_CreateEmptyPixelmap");
    LOAD_OPT(pm_lib, Pm_Release, "OH_PixelmapNative_Release");

    LOAD_OPT(img_src_lib, ImgSrc_CreateFromData, "OH_ImageSourceNative_CreateFromData");
    LOAD_OPT(img_src_lib, ImgSrc_CreatePixelmap, "OH_ImageSourceNative_CreatePixelmap");
    LOAD_OPT(img_src_lib, ImgSrc_Release, "OH_ImageSourceNative_Release");
    LOAD_OPT(img_src_lib, DecOpts_Create, "OH_DecodingOptions_Create");
    LOAD_OPT(img_src_lib, DecOpts_Release, "OH_DecodingOptions_Release");

    LOAD_OPT(img_pack_lib, Packer_Create, "OH_ImagePackerNative_Create");
    LOAD_OPT(img_pack_lib, Packer_PackToData, "OH_ImagePackerNative_PackToDataFromPixelmap");
    LOAD_OPT(img_pack_lib, Packer_Release, "OH_ImagePackerNative_Release");
    LOAD_OPT(img_pack_lib, PackOpts_Create, "OH_PackingOptions_Create");
    LOAD_OPT(img_pack_lib, PackOpts_SetMimeType, "OH_PackingOptions_SetMimeType");
    LOAD_OPT(img_pack_lib, PackOpts_SetQuality, "OH_PackingOptions_SetQuality");
    LOAD_OPT(img_pack_lib, PackOpts_Release, "OH_PackingOptions_Release");

    api->has_image_api = api->Rec_AddPixelMap && api->Rec_GetPixelMap &&
                         api->UdsPm_Create && api->UdsPm_Destroy &&
                         api->UdsPm_SetPixelMap && api->UdsPm_GetPixelMap &&
                         api->PmOpts_Create && api->PmOpts_SetWidth && api->PmOpts_SetHeight &&
                         api->PmOpts_Release && api->Pm_CreateEmpty && api->Pm_Release &&
                         api->ImgSrc_CreateFromData && api->ImgSrc_CreatePixelmap &&
                         api->ImgSrc_Release && api->DecOpts_Create && api->DecOpts_Release &&
                         api->Packer_Create && api->Packer_PackToData && api->Packer_Release &&
                         api->PackOpts_Create && api->PackOpts_SetMimeType &&
                         api->PackOpts_SetQuality && api->PackOpts_Release;
#undef LOAD_SYM
#undef LOAD_OPT

    api->pb = api->PB_Create();
    if (!api->pb) {
        fprintf(stderr, "MACMONY_CLIPD_ERR OH_Pasteboard_Create returned NULL\n");
        return 0;
    }
    return 1;
}

static void pb_api_destroy(struct OhosPasteboardApi* api) {
    if (api->pb && api->PB_Destroy) api->PB_Destroy(api->pb);
    api->pb = NULL;
    if (api->img_pack_lib) dlclose(api->img_pack_lib);
    if (api->img_src_lib) dlclose(api->img_src_lib);
    if (api->pm_lib) dlclose(api->pm_lib);
    if (api->pb_lib) dlclose(api->pb_lib);
    if (api->udmf_lib) dlclose(api->udmf_lib);
    memset(api, 0, sizeof(*api));
}

static int pb_set_text(struct OhosPasteboardApi* api, const char* text, size_t len) {
    if (!api || !api->pb || !text) return 0;
    char* nul = (char*)malloc(len + 1);
    if (!nul) return 0;
    if (len > 0) memcpy(nul, text, len);
    nul[len] = '\0';

    OH_UdsPlainText* pt = api->Text_Create();
    OH_UdmfRecord* rec = api->Rec_Create();
    OH_UdmfData* data = api->Data_Create();
    int r1 = -999, r2 = -999, r3 = -999, r4 = -999;
    int ok = 0;
    if (pt && rec && data) {
        r1 = api->Text_SetContent(pt, nul);
        if (r1 == 0) r2 = api->Rec_AddPlainText(rec, pt);
        if (r2 == 0) r3 = api->Data_AddRecord(data, rec);
        if (r3 == 0) r4 = api->PB_SetData(api->pb, data);
        if (r4 == 0) ok = 1;
    }
    if (!ok) {
        clip_log("MACMONY_CLIPD_WARN pb_set_text failed r1=%d r2=%d r3=%d r4=%d", r1, r2, r3, r4);
    }
    if (data) api->Data_Destroy(data);
    if (rec) api->Rec_Destroy(rec);
    if (pt) api->Text_Destroy(pt);
    free(nul);
    return ok;
}

static char* pb_get_text(struct OhosPasteboardApi* api, size_t* out_len) {
    if (out_len) *out_len = 0;
    if (!api || !api->pb) return NULL;
    int status = -999;
    OH_UdmfData* data = api->PB_GetData(api->pb, &status);
    if (!data || status != 0) {
        if (data) api->Data_Destroy(data);
        return NULL;
    }

    char* result = NULL;
    OH_UdsPlainText* pt = api->Text_Create();
    if (pt) {
        int got = 0;
        if (api->Data_GetPrimaryPlainText && api->Data_GetPrimaryPlainText(data, pt) == 0) {
            got = 1;
        } else {
            unsigned int count = 0;
            OH_UdmfRecord** recs = api->Data_GetRecords(data, &count);
            if (recs && count > 0 && recs[0] && api->Rec_GetPlainText(recs[0], pt) == 0) {
                got = 1;
            }
        }
        if (got) {
            const char* content = api->Text_GetContent(pt);
            if (content) {
                size_t len = strlen(content);
                if (len > kMacmonyClipMaxPayload) len = kMacmonyClipMaxPayload;
                result = (char*)malloc(len + 1);
                if (result) {
                    memcpy(result, content, len);
                    result[len] = '\0';
                    if (out_len) *out_len = len;
                }
            }
        }
        api->Text_Destroy(pt);
    }
    api->Data_Destroy(data);
    return result;
}

static int pb_set_html(struct OhosPasteboardApi* api,
                       const char* html, size_t html_len,
                       const char* plain, size_t plain_len) {
    if (!api || !api->pb || !api->has_html_api) return 0;
    char* hnul = (char*)malloc(html_len + 1);
    char* pnul = (char*)malloc(plain_len + 1);
    if (!hnul || !pnul) {
        free(hnul);
        free(pnul);
        return 0;
    }
    if (html_len > 0 && html) memcpy(hnul, html, html_len);
    hnul[html_len] = '\0';
    if (plain_len > 0 && plain) memcpy(pnul, plain, plain_len);
    pnul[plain_len] = '\0';

    OH_UdsHtml* uh = api->Html_Create();
    OH_UdsPlainText* pt = (plain_len > 0) ? api->Text_Create() : NULL;
    OH_UdmfRecord* rec = api->Rec_Create();
    OH_UdmfData* data = api->Data_Create();
    int r1 = -999, r2 = -999, r3 = -999, r4 = -999;
    int ok = 0;
    if (uh && rec && data) {
        r1 = api->Html_SetContent(uh, hnul);
        if (r1 == 0 && api->Html_SetPlainContent && plain_len > 0) {
            api->Html_SetPlainContent(uh, pnul);
        }
        if (r1 == 0) r2 = api->Rec_AddHtml(rec, uh);
        if (r2 == 0 && pt && plain_len > 0) {
            if (api->Text_SetContent(pt, pnul) == 0) {
                api->Rec_AddPlainText(rec, pt);
            }
        }
        if (r2 == 0) r3 = api->Data_AddRecord(data, rec);
        if (r3 == 0) r4 = api->PB_SetData(api->pb, data);
        if (r4 == 0) ok = 1;
    }
    if (!ok) {
        clip_log("MACMONY_CLIPD_WARN pb_set_html failed r1=%d r2=%d r3=%d r4=%d", r1, r2, r3, r4);
    }
    if (data) api->Data_Destroy(data);
    if (rec) api->Rec_Destroy(rec);
    if (pt) api->Text_Destroy(pt);
    if (uh) api->Html_Destroy(uh);
    free(hnul);
    free(pnul);
    return ok;
}

// Encodes HarmonyOS pasteboard HTML (+ optional plain fallback) directly into a
// heap-allocated MCLP_SET_HTML payload (MacmonyClipHtmlHeader + html + plain).
static uint8_t* pb_get_html_payload(struct OhosPasteboardApi* api, size_t* out_len) {
    if (out_len) *out_len = 0;
    if (!api || !api->pb || !api->has_html_api) return NULL;
    int status = -999;
    OH_UdmfData* data = api->PB_GetData(api->pb, &status);
    if (!data || status != 0) {
        if (data) api->Data_Destroy(data);
        return NULL;
    }

    uint8_t* payload = NULL;
    OH_UdsHtml* uh = api->Html_Create();
    if (uh) {
        int got = 0;
        if (api->Data_GetPrimaryHtml && api->Data_GetPrimaryHtml(data, uh) == 0) {
            got = 1;
        } else {
            unsigned int count = 0;
            OH_UdmfRecord** recs = api->Data_GetRecords(data, &count);
            if (recs && count > 0 && recs[0] && api->Rec_GetHtml(recs[0], uh) == 0) {
                got = 1;
            }
        }
        if (got) {
            const char* hc = api->Html_GetContent(uh);
            const char* pc = api->Html_GetPlainContent ? api->Html_GetPlainContent(uh) : NULL;
            size_t hlen = hc ? strlen(hc) : 0;
            size_t plen = pc ? strlen(pc) : 0;
            if (hlen > 0 && sizeof(struct MacmonyClipHtmlHeader) + hlen + plen <= kMacmonyClipMaxPayload) {
                size_t total = sizeof(struct MacmonyClipHtmlHeader) + hlen + plen;
                payload = (uint8_t*)malloc(total);
                if (payload) {
                    struct MacmonyClipHtmlHeader hh;
                    hh.html_len = (uint32_t)hlen;
                    hh.plain_len = (uint32_t)plen;
                    memcpy(payload, &hh, sizeof(hh));
                    memcpy(payload + sizeof(hh), hc, hlen);
                    if (plen > 0) memcpy(payload + sizeof(hh) + hlen, pc, plen);
                    if (out_len) *out_len = total;
                }
            }
        }
        api->Html_Destroy(uh);
    }
    api->Data_Destroy(data);
    return payload;
}

static int pb_set_image_png(struct OhosPasteboardApi* api, const uint8_t* png, size_t png_len) {
    if (!api || !api->pb || !api->has_image_api || !png || png_len == 0) return 0;
    // OH_ImageSourceNative_CreateFromData takes a non-const uint8_t*; make a writable copy.
    uint8_t* copy = (uint8_t*)malloc(png_len);
    if (!copy) return 0;
    memcpy(copy, png, png_len);

    OH_ImageSourceNative* src = NULL;
    OH_DecodingOptions* dec_opts = NULL;
    OH_PixelmapNative* pm = NULL;
    OH_UdsPixelMap* uds_pm = NULL;
    OH_UdmfRecord* rec = NULL;
    OH_UdmfData* data = NULL;
    int r1 = -999, r2 = -999, r3 = -999, r4 = -999, r5 = -999, r6 = -999;
    int ok = 0;

    r1 = api->ImgSrc_CreateFromData(copy, png_len, &src);
    if (r1 == 0 && src) {
        api->DecOpts_Create(&dec_opts);
        r2 = api->ImgSrc_CreatePixelmap(src, dec_opts, &pm);
    }
    if (r2 == 0 && pm) {
        uds_pm = api->UdsPm_Create();
        rec = api->Rec_Create();
        data = api->Data_Create();
        if (uds_pm && rec && data) {
            r3 = api->UdsPm_SetPixelMap(uds_pm, pm);
            if (r3 == 0) r4 = api->Rec_AddPixelMap(rec, uds_pm);
            if (r4 == 0) r5 = api->Data_AddRecord(data, rec);
            if (r5 == 0) r6 = api->PB_SetData(api->pb, data);
            if (r6 == 0) ok = 1;
        }
    }
    if (!ok) {
        clip_log("MACMONY_CLIPD_WARN pb_set_image_png failed r1=%d r2=%d r3=%d r4=%d r5=%d r6=%d len=%zu",
                 r1, r2, r3, r4, r5, r6, png_len);
    }
    if (data) api->Data_Destroy(data);
    if (rec) api->Rec_Destroy(rec);
    if (uds_pm) api->UdsPm_Destroy(uds_pm);
    if (pm) api->Pm_Release(pm);
    if (dec_opts) api->DecOpts_Release(dec_opts);
    if (src) api->ImgSrc_Release(src);
    free(copy);
    return ok;
}

static uint8_t* pb_get_image_png(struct OhosPasteboardApi* api, size_t* out_len) {
    if (out_len) *out_len = 0;
    if (!api || !api->pb || !api->has_image_api) return NULL;
    int status = -999;
    OH_UdmfData* data = api->PB_GetData(api->pb, &status);
    if (!data || status != 0) {
        if (data) api->Data_Destroy(data);
        return NULL;
    }

    uint8_t* png_out = NULL;
    OH_UdsPixelMap* uds_pm = api->UdsPm_Create();
    if (uds_pm) {
        unsigned int count = 0;
        OH_UdmfRecord** recs = api->Data_GetRecords(data, &count);
        int got = 0;
        for (unsigned int i = 0; recs && i < count; ++i) {
            if (recs[i] && api->Rec_GetPixelMap(recs[i], uds_pm) == 0) {
                got = 1;
                break;
            }
        }
        if (got) {
            // OH_UdsPixelMap_GetPixelMap overwrites an existing OH_PixelmapNative object in place.
            OH_Pixelmap_InitializationOptions* pm_opts = NULL;
            OH_PixelmapNative* pm = NULL;
            if (api->PmOpts_Create(&pm_opts) == 0 && pm_opts) {
                api->PmOpts_SetWidth(pm_opts, 1u);
                api->PmOpts_SetHeight(pm_opts, 1u);
                if (api->Pm_CreateEmpty(pm_opts, &pm) == 0 && pm) {
                    api->UdsPm_GetPixelMap(uds_pm, pm);

                    OH_ImagePackerNative* packer = NULL;
                    OH_PackingOptions* pack_opts = NULL;
                    if (api->Packer_Create(&packer) == 0 && packer &&
                        api->PackOpts_Create(&pack_opts) == 0 && pack_opts) {
                        char mime_buf[] = "image/png";
                        struct Image_MimeType mime = { mime_buf, 9u };
                        api->PackOpts_SetMimeType(pack_opts, &mime);
                        api->PackOpts_SetQuality(pack_opts, 95u);

                        // Try 4 MiB first, then 16 MiB if the image is large.
                        size_t caps[2] = { 4u * 1024u * 1024u, kMacmonyClipMaxPayload };
                        for (int ci = 0; ci < 2; ++ci) {
                            size_t cap = caps[ci];
                            uint8_t* buf = (uint8_t*)malloc(cap);
                            if (!buf) break;
                            size_t actual = cap;
                            int pr = api->Packer_PackToData(packer, pack_opts, pm, buf, &actual);
                            if (pr == 0 && actual > 0 && actual <= cap) {
                                png_out = buf;
                                if (out_len) *out_len = actual;
                                break;
                            }
                            free(buf);
                        }
                    }
                    if (pack_opts) api->PackOpts_Release(pack_opts);
                    if (packer) api->Packer_Release(packer);
                    api->Pm_Release(pm);
                }
                api->PmOpts_Release(pm_opts);
            }
        }
        api->UdsPm_Destroy(uds_pm);
    }
    api->Data_Destroy(data);
    return png_out;
}

// Strip macOS AppKit Private Use Area function/arrow key scalars (U+E000..U+F8FF)
// and ASCII control chars (except \t, \n, \r) as defense-in-depth on MCLP_COMMIT_TEXT.
static size_t sanitize_commit_utf8(char* s, size_t len) {
    size_t i = 0, w = 0;
    while (i < len) {
        uint8_t b0 = (uint8_t)s[i];
        if (b0 < 0x80u) {
            if (b0 >= 0x20u && b0 != 0x7Fu) {
                s[w++] = (char)b0;
            } else if (b0 == '\t' || b0 == '\n' || b0 == '\r') {
                s[w++] = (char)b0;
            }
            i += 1;
        } else if ((b0 & 0xE0u) == 0xC0u && i + 1 < len) {
            s[w++] = s[i]; s[w++] = s[i + 1];
            i += 2;
        } else if ((b0 & 0xF0u) == 0xE0u && i + 2 < len) {
            uint8_t b1 = (uint8_t)s[i + 1], b2 = (uint8_t)s[i + 2];
            uint32_t cp = ((uint32_t)(b0 & 0x0Fu) << 12) | ((uint32_t)(b1 & 0x3Fu) << 6) | (uint32_t)(b2 & 0x3Fu);
            if (!(cp >= 0xE000u && cp <= 0xF8FFu)) {
                s[w++] = s[i]; s[w++] = s[i + 1]; s[w++] = s[i + 2];
            }
            i += 3;
        } else if ((b0 & 0xF8u) == 0xF0u && i + 3 < len) {
            s[w++] = s[i]; s[w++] = s[i + 1]; s[w++] = s[i + 2]; s[w++] = s[i + 3];
            i += 4;
        } else {
            i += 1;
        }
    }
    s[w] = '\0';
    return w;
}

static int inject_ctrl_v(int kbd_fd) {
    if (kbd_fd < 0) return 0;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    const int64_t sec = (int64_t)ts.tv_sec;
    const int64_t usec = (int64_t)(ts.tv_nsec / 1000);

    struct LinuxInputEvent evs[8] = {
        { sec, usec, kEvKey, kKeyLeftCtrl, 1 },
        { sec, usec, kEvSyn, kSynReport, 0 },
        { sec, usec, kEvKey, kKeyV, 1 },
        { sec, usec, kEvSyn, kSynReport, 0 },
        { sec, usec, kEvKey, kKeyV, 0 },
        { sec, usec, kEvSyn, kSynReport, 0 },
        { sec, usec, kEvKey, kKeyLeftCtrl, 0 },
        { sec, usec, kEvSyn, kSynReport, 0 },
    };
    const uint8_t* p = (const uint8_t*)evs;
    size_t rem = sizeof(evs);
    while (rem > 0) {
        ssize_t w = write(kbd_fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        p += w;
        rem -= (size_t)w;
    }
    return 1;
}

static int connect_host_vsock(uint32_t port) {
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
    return s;
}

static int send_packet(int sock, uint16_t type, uint32_t flags, const void* payload, uint32_t len) {
    struct MacmonyClipHeader hdr;
    hdr.magic = kMacmonyClipMagic;
    hdr.version = kMacmonyClipVersion;
    hdr.type = type;
    hdr.payload_len = len;
    hdr.flags = flags;
    if (!mclip_send_all(sock, &hdr, sizeof(hdr))) return 0;
    if (len > 0 && payload && !mclip_send_all(sock, payload, len)) return 0;
    return 1;
}

// Valid 1x1 red RGBA PNG (69 bytes) for self-testing HarmonyOS PixelMap <-> PNG round-trip.
static const uint8_t kSelftestPng[69] = {
    0x89,0x50,0x4E,0x47,0x0D,0x0A,0x1A,0x0A,0x00,0x00,0x00,0x0D,0x49,0x48,0x44,0x52,
    0x00,0x00,0x00,0x01,0x00,0x00,0x00,0x01,0x08,0x06,0x00,0x00,0x00,0x1F,0x15,0xC4,
    0x89,0x00,0x00,0x00,0x0C,0x49,0x44,0x41,0x54,0x78,0x9C,0x63,0xF8,0xCF,0xC0,0xF0,
    0x1F,0x00,0x05,0x00,0x01,0xFF,0x89,0x99,0x3D,0x1D,0x00,0x00,0x00,0x00,0x49,0x45,
    0x4E,0x44,0xAE,0x42,0x60,
};

static int run_selftest_ohos(void) {
    struct OhosPasteboardApi api;
    if (!pb_api_init(&api)) return 1;

    // 1. Plain text round-trip
    const char* probe = "macmony-ohos-pasteboard-selftest-你好";
    int text_ok = 0;
    if (pb_set_text(&api, probe, strlen(probe))) {
        size_t got_len = 0;
        char* got = pb_get_text(&api, &got_len);
        text_ok = got && got_len == strlen(probe) && memcmp(got, probe, got_len) == 0;
        free(got);
    }

    // 2. HTML rich text round-trip
    const char* html_probe = "<b>Macmony</b> <i>HTML</i> 你好";
    const char* plain_probe = "Macmony HTML 你好";
    int html_ok = 0;
    if (api.has_html_api && pb_set_html(&api, html_probe, strlen(html_probe), plain_probe, strlen(plain_probe))) {
        size_t hplen = 0;
        uint8_t* hp = pb_get_html_payload(&api, &hplen);
        uint32_t hl = 0, pl = 0;
        if (hp && mclip_validate_html_payload(hp, (uint32_t)hplen, &hl, &pl)) {
            html_ok = (hl == strlen(html_probe) &&
                       memcmp(hp + sizeof(struct MacmonyClipHtmlHeader), html_probe, hl) == 0);
        }
        free(hp);
    }

    // 3. PNG image <-> OH_PixelmapNative round-trip
    int img_ok = 0;
    size_t png_out_len = 0;
    if (api.has_image_api && pb_set_image_png(&api, kSelftestPng, sizeof(kSelftestPng))) {
        uint8_t* png_out = pb_get_image_png(&api, &png_out_len);
        if (png_out && png_out_len > 24 && memcmp(png_out, "\x89PNG\r\n\x1a\n", 8) == 0) {
            img_ok = 1;
        }
        free(png_out);
    }

    int all_ok = text_ok && html_ok && img_ok;
    printf("OHOS_PASTEBOARD_SELFTEST=%s text=%d html=%d img=%d png_out_bytes=%zu\n",
           all_ok ? "PASS" : "FAIL", text_ok, html_ok, img_ok, png_out_len);
    fflush(stdout);
    pb_api_destroy(&api);
    return all_ok ? 0 : 1;
}

static int run_smoke_vsock(uint32_t port) {
    int sock = -1;
    for (int i = 0; i < 30 && sock < 0; ++i) {
        sock = connect_host_vsock(port);
        if (sock < 0) usleep(100000);
    }
    if (sock < 0) {
        printf("CLIPBOARD_H2G=FAIL reason=vsock_connect_failed port=%u errno=%d\n", (unsigned)port, errno);
        printf("CLIPBOARD_G2H=FAIL reason=vsock_connect_failed\n");
        fflush(stdout);
        return 1;
    }

    int h2g_ok = 0;
    int g2h_ok = 0;
    int ime_ok = 0;
    char saved[256];
    snprintf(saved, sizeof(saved), "macmony-clip-smoke-%d", (int)getpid());

    if (send_packet(sock, MCLP_SET_TEXT, 0u, saved, (uint32_t)strlen(saved))) {
        for (int tries = 0; tries < 4 && !g2h_ok; ++tries) {
            struct pollfd pfd = { sock, POLLIN, 0 };
            if (poll(&pfd, 1, 2000) <= 0 || !(pfd.revents & POLLIN)) break;
            struct MacmonyClipHeader hdr;
            if (!mclip_recv_all(sock, &hdr, sizeof(hdr)) || !mclip_validate_header(&hdr)) break;
            if (hdr.type == MCLP_ACK && hdr.flags == 0u) {
                g2h_ok = 1;
            } else if (hdr.type == MCLP_SET_TEXT || hdr.type == MCLP_COMMIT_TEXT) {
                char* buf = (char*)malloc(hdr.payload_len + 1);
                if (buf && (hdr.payload_len == 0 || mclip_recv_all(sock, buf, hdr.payload_len))) {
                    buf[hdr.payload_len] = '\0';
                    if (hdr.payload_len > 0) {
                        h2g_ok = 1;
                        if (hdr.type == MCLP_COMMIT_TEXT) ime_ok = 1;
                        snprintf(saved, sizeof(saved), "%.*s", (int)sizeof(saved) - 1, buf);
                    }
                    send_packet(sock, MCLP_ACK, 0u, NULL, 0u);
                }
                free(buf);
            } else if (hdr.type == MCLP_GET_TEXT) {
                send_packet(sock, MCLP_SET_TEXT, 0u, saved, (uint32_t)strlen(saved));
            } else if (hdr.payload_len > 0) {
                mclip_drain(sock, hdr.payload_len);
            }
        }
    }

    if (!h2g_ok && send_packet(sock, MCLP_GET_TEXT, 0u, NULL, 0u)) {
        for (int tries = 0; tries < 4 && !h2g_ok; ++tries) {
            struct pollfd pfd = { sock, POLLIN, 0 };
            if (poll(&pfd, 1, 2000) <= 0 || !(pfd.revents & POLLIN)) break;
            struct MacmonyClipHeader hdr;
            if (!mclip_recv_all(sock, &hdr, sizeof(hdr)) || !mclip_validate_header(&hdr)) break;
            if (hdr.type == MCLP_SET_TEXT || hdr.type == MCLP_COMMIT_TEXT) {
                char* buf = (char*)malloc(hdr.payload_len + 1);
                if (buf && (hdr.payload_len == 0 || mclip_recv_all(sock, buf, hdr.payload_len))) {
                    buf[hdr.payload_len] = '\0';
                    if (hdr.payload_len > 0) {
                        h2g_ok = 1;
                        if (hdr.type == MCLP_COMMIT_TEXT) ime_ok = 1;
                        printf("CLIPBOARD_H2G_TEXT=%s\n", buf);
                    }
                }
                free(buf);
            } else if (hdr.type == MCLP_GET_TEXT) {
                send_packet(sock, MCLP_SET_TEXT, 0u, saved, (uint32_t)strlen(saved));
            } else if (hdr.type == MCLP_ACK) {
                if (hdr.flags == 0u) g2h_ok = 1;
            } else if (hdr.payload_len > 0) {
                mclip_drain(sock, hdr.payload_len);
            }
        }
    }

    close(sock);
    printf("CLIPBOARD_H2G=%s\n", h2g_ok ? "PASS" : "FAIL");
    printf("CLIPBOARD_G2H=%s\n", g2h_ok ? "PASS" : "FAIL");
    if (ime_ok) printf("INPUT_IME=PASS\n");
    fflush(stdout);
    return (h2g_ok && g2h_ok) ? 0 : 1;
}

int main(int argc, char** argv) {
    signal(SIGPIPE, SIG_IGN);

    uint32_t port = kMacmonyClipDefaultPort;
    const char* env_port = getenv("MACMONY_CLIP_VSOCK_PORT");
    if (env_port && env_port[0]) {
        unsigned long parsed = strtoul(env_port, NULL, 10);
        if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
    }

    int selftest_ohos = 0;
    int smoke_vsock = 0;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--port") && i + 1 < argc) {
            unsigned long parsed = strtoul(argv[++i], NULL, 10);
            if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
        } else if (!strcmp(argv[i], "--selftest-ohos")) {
            selftest_ohos = 1;
        } else if (!strcmp(argv[i], "--smoke-vsock")) {
            smoke_vsock = 1;
        }
    }

    if (selftest_ohos) return run_selftest_ohos();
    if (smoke_vsock) return run_smoke_vsock(port);

    struct OhosPasteboardApi api;
    int pb_ready = 0;
    for (int i = 0; i < 60 && !pb_ready; ++i) {
        if (pb_api_init(&api)) {
            pb_ready = 1;
            break;
        }
        usleep(500000);
    }
    if (!pb_ready) {
        fprintf(stderr, "MACMONY_CLIPD_ERR failed to initialize HarmonyOS pasteboard API\n");
        return 1;
    }

    int kbd_fd = open("/dev/input/event2", O_RDWR | O_NONBLOCK | O_CLOEXEC);
    uint16_t last_type = 0u;
    uint32_t last_len = 0u;
    uint64_t last_hash = 0u;
    uint32_t last_change_count = api.PB_GetChangeCount(api.pb);
    int connected_once = 0;

    for (;;) {
        int sock = connect_host_vsock(port);
        if (sock < 0) {
            usleep(250000);
            continue;
        }
        if (!connected_once) {
            connected_once = 1;
            clip_log("MACMONY_CLIPD_READY port=%u kbd_fd=%d change_count=%u rich_html=%d rich_img=%d",
                     (unsigned)port, kbd_fd, (unsigned)last_change_count,
                     api.has_html_api, api.has_image_api);
        }

        for (;;) {
            struct pollfd pfd = { sock, POLLIN, 0 };
            int pr = poll(&pfd, 1, 250);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (pr > 0) {
                if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) break;
                if (pfd.revents & POLLIN) {
                    struct MacmonyClipHeader hdr;
                    if (!mclip_recv_all(sock, &hdr, sizeof(hdr))) break;
                    if (!mclip_validate_header(&hdr)) {
                        fprintf(stderr, "MACMONY_CLIPD_WARN bad header magic=0x%x ver=%u type=%u len=%u\n",
                                (unsigned)hdr.magic, (unsigned)hdr.version, (unsigned)hdr.type, (unsigned)hdr.payload_len);
                        break;
                    }

                    if (hdr.type == MCLP_SET_TEXT || hdr.type == MCLP_COMMIT_TEXT) {
                        char* text = (char*)malloc(hdr.payload_len + 1);
                        if (!text) {
                            mclip_drain(sock, hdr.payload_len);
                            send_packet(sock, MCLP_ACK, 1u, NULL, 0u);
                            continue;
                        }
                        if (hdr.payload_len > 0 && !mclip_recv_all(sock, text, hdr.payload_len)) {
                            free(text);
                            break;
                        }
                        text[hdr.payload_len] = '\0';
                        size_t eff_len = hdr.payload_len;
                        if (hdr.type == MCLP_COMMIT_TEXT) {
                            eff_len = sanitize_commit_utf8(text, eff_len);
                            if (eff_len == 0) {
                                free(text);
                                if (!send_packet(sock, MCLP_ACK, 0u, NULL, 0u)) break;
                                continue;
                            }
                        }

                        int ok = pb_set_text(&api, text, eff_len);
                        if (ok) {
                            last_type = MCLP_SET_TEXT;
                            last_len = (uint32_t)eff_len;
                            last_hash = mclip_fnv1a64(MCLP_SET_TEXT, text, eff_len);
                            last_change_count = api.PB_GetChangeCount(api.pb);
                            if (hdr.type == MCLP_COMMIT_TEXT) {
                                usleep(15000);
                                int pasted = inject_ctrl_v(kbd_fd);
                                clip_log("INPUT_IME=%s bytes=%zu", pasted ? "PASS" : "FAIL", eff_len);
                                ok = pasted;
                            } else {
                                clip_log("CLIPBOARD_H2G=PASS kind=text bytes=%zu", eff_len);
                            }
                        }
                        free(text);
                        if (!send_packet(sock, MCLP_ACK, ok ? 0u : 1u, NULL, 0u)) break;
                    } else if (hdr.type == MCLP_SET_IMAGE) {
                        uint8_t* img = (hdr.payload_len > 0) ? (uint8_t*)malloc(hdr.payload_len) : NULL;
                        if (hdr.payload_len > 0 && !img) {
                            mclip_drain(sock, hdr.payload_len);
                            send_packet(sock, MCLP_ACK, 1u, NULL, 0u);
                            continue;
                        }
                        if (hdr.payload_len > 0 && !mclip_recv_all(sock, img, hdr.payload_len)) {
                            free(img);
                            break;
                        }
                        int ok = (hdr.payload_len > 0) ? pb_set_image_png(&api, img, hdr.payload_len) : 0;
                        if (ok) {
                            last_type = MCLP_SET_IMAGE;
                            last_len = hdr.payload_len;
                            last_hash = mclip_fnv1a64(MCLP_SET_IMAGE, img, hdr.payload_len);
                            last_change_count = api.PB_GetChangeCount(api.pb);
                            clip_log("CLIPBOARD_H2G=PASS kind=image bytes=%u", (unsigned)hdr.payload_len);
                        }
                        free(img);
                        if (!send_packet(sock, MCLP_ACK, ok ? 0u : 1u, NULL, 0u)) break;
                    } else if (hdr.type == MCLP_SET_HTML) {
                        uint8_t* buf = (hdr.payload_len > 0) ? (uint8_t*)malloc(hdr.payload_len) : NULL;
                        if (hdr.payload_len > 0 && !buf) {
                            mclip_drain(sock, hdr.payload_len);
                            send_packet(sock, MCLP_ACK, 1u, NULL, 0u);
                            continue;
                        }
                        if (hdr.payload_len > 0 && !mclip_recv_all(sock, buf, hdr.payload_len)) {
                            free(buf);
                            break;
                        }
                        uint32_t hlen = 0, plen = 0;
                        int ok = 0;
                        if (hdr.payload_len > 0 && mclip_validate_html_payload(buf, hdr.payload_len, &hlen, &plen)) {
                            const char* html_p = (const char*)(buf + sizeof(struct MacmonyClipHtmlHeader));
                            const char* plain_p = html_p + hlen;
                            ok = pb_set_html(&api, html_p, hlen, plain_p, plen);
                            if (ok) {
                                last_type = MCLP_SET_HTML;
                                last_len = hdr.payload_len;
                                last_hash = mclip_fnv1a64(MCLP_SET_HTML, buf, hdr.payload_len);
                                last_change_count = api.PB_GetChangeCount(api.pb);
                                clip_log("CLIPBOARD_H2G=PASS kind=html html_bytes=%u plain_bytes=%u",
                                         (unsigned)hlen, (unsigned)plen);
                            }
                        }
                        free(buf);
                        if (!send_packet(sock, MCLP_ACK, ok ? 0u : 1u, NULL, 0u)) break;
                    } else if (hdr.type == MCLP_GET_TEXT) {
                        size_t cur_len = 0;
                        char* cur = pb_get_text(&api, &cur_len);
                        int sent = send_packet(sock, MCLP_SET_TEXT, 0u, cur ? cur : "", (uint32_t)cur_len);
                        if (sent && cur_len > 0) {
                            clip_log("CLIPBOARD_G2H=PASS kind=text bytes=%zu", cur_len);
                        }
                        free(cur);
                        if (!sent) break;
                    } else if (hdr.type == MCLP_GET_IMAGE) {
                        size_t cur_len = 0;
                        uint8_t* cur = pb_get_image_png(&api, &cur_len);
                        int sent = send_packet(sock, MCLP_SET_IMAGE, 0u, cur, (uint32_t)cur_len);
                        if (sent && cur_len > 0) {
                            clip_log("CLIPBOARD_G2H=PASS kind=image bytes=%zu", cur_len);
                        }
                        free(cur);
                        if (!sent) break;
                    } else if (hdr.type == MCLP_GET_HTML) {
                        size_t cur_len = 0;
                        uint8_t* cur = pb_get_html_payload(&api, &cur_len);
                        int sent = send_packet(sock, MCLP_SET_HTML, 0u, cur, (uint32_t)cur_len);
                        if (sent && cur_len > 0) {
                            clip_log("CLIPBOARD_G2H=PASS kind=html bytes=%zu", cur_len);
                        }
                        free(cur);
                        if (!sent) break;
                    } else if (hdr.type == MCLP_ACK) {
                        // Ack from host for our G2H push.
                    }
                }
            }

            // Poll HarmonyOS pasteboard for guest-originated clipboard updates.
            // Dispatch priority (single packet per change): HTML -> Image (PNG) -> Plain Text.
            uint32_t cur_count = api.PB_GetChangeCount(api.pb);
            if (cur_count != last_change_count) {
                last_change_count = cur_count;
                uint16_t send_type = 0u;
                uint8_t* payload = NULL;
                size_t payload_len = 0;

                if (api.has_html_api) {
                    payload = pb_get_html_payload(&api, &payload_len);
                    if (payload && payload_len > 0) send_type = MCLP_SET_HTML;
                }
                if (!payload && api.has_image_api) {
                    payload = pb_get_image_png(&api, &payload_len);
                    if (payload && payload_len > 0) send_type = MCLP_SET_IMAGE;
                }
                if (!payload) {
                    char* txt = pb_get_text(&api, &payload_len);
                    if (txt && payload_len > 0) {
                        payload = (uint8_t*)txt;
                        send_type = MCLP_SET_TEXT;
                    } else {
                        free(txt);
                    }
                }

                if (payload && payload_len > 0 && send_type != 0u) {
                    uint64_t h = mclip_fnv1a64(send_type, payload, payload_len);
                    int same = (send_type == last_type && payload_len == last_len && h == last_hash);
                    if (!same) {
                        if (!send_packet(sock, send_type, 0u, payload, (uint32_t)payload_len)) {
                            free(payload);
                            break;
                        }
                        last_type = send_type;
                        last_len = (uint32_t)payload_len;
                        last_hash = h;
                        const char* kind = (send_type == MCLP_SET_HTML) ? "html" :
                                           (send_type == MCLP_SET_IMAGE) ? "image" : "text";
                        clip_log("CLIPBOARD_G2H=PASS kind=%s bytes=%zu", kind, payload_len);
                    }
                }
                free(payload);
            }
        }

        close(sock);
        usleep(250000);
    }

    if (kbd_fd >= 0) close(kbd_fd);
    pb_api_destroy(&api);
    return 0;
}
