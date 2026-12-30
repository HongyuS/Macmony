// Freestanding pure helpers for USB storage uevent filtering, external mount
// option sanitization, and /proc/mounts root-prefix stripping. Shared by
// runtime/{net,sys,dev}.cc and host ASan/UBSan unit tests.
#pragma once

namespace msh_usb {

static inline bool eq(const char* a, const char* b) {
    while (*a && *a == *b) { a++; b++; }
    return *a == *b;
}

static inline bool pre(const char* s, const char* p) {
    while (*p) {
        if (*s++ != *p++) return false;
    }
    return true;
}

// Decide whether a raw NUL-delimited Linux kernel NETLINK_KOBJECT_UEVENT
// payload should be relayed to HarmonyOS listeners (storage_daemon, usb_service).
// Relays SUBSYSTEM=usb and SUBSYSTEM=block while excluding internal VM disks
// (vd*, loop*, ram*, zram*) so the Virtio-BLK rootfs is never exposed as removable.
static inline bool uev_want(const char* m, long n) {
    bool is_block = false, is_usb = false, skip_dev = false;
    for (long i = 0; i < n;) {
        const char* s = m + i;
        long e = i;
        while (e < n && m[e]) e++;
        if (e > i) {
            if (eq(s, "SUBSYSTEM=block")) is_block = true;
            else if (eq(s, "SUBSYSTEM=usb")) is_usb = true;
            else if (pre(s, "DEVNAME=")) {
                const char* d = s + 8;
                if (pre(d, "/dev/")) d += 5;
                if (pre(d, "vd") || pre(d, "loop") || pre(d, "ram") || pre(d, "zram")) {
                    skip_dev = true;
                }
            }
        }
        i = e + 1;
    }
    return is_usb || (is_block && !skip_dev);
}

// True when a cleaned HarmonyOS mount target belongs to removable/external storage.
static inline bool is_ext_mnt(const char* d) {
    return pre(d, "/mnt/data/external/") || pre(d, "/mnt/data/external_fuse/") ||
           pre(d, "/mnt/data/dvr/") || pre(d, "/mnt/data/voldata/");
}

// Strip SELinux context mount options (rejected with -EINVAL by non-SELinux kernels)
// from a comma-separated mount option string.
static inline void strip_se_opts(const char* in, char* out, int cap) {
    if (cap <= 0) return;
    int w = 0;
    const char* p = in;
    while (*p) {
        const char* c = p;
        while (*c && *c != ',') c++;
        int l = (int)(c - p);
        bool drop = (l >= 8 && pre(p, "context=")) ||
                    (l >= 10 && pre(p, "fscontext=")) ||
                    (l >= 11 && pre(p, "defcontext=")) ||
                    (l >= 12 && pre(p, "rootcontext="));
        if (!drop && l > 0 && w + l + (w ? 1 : 0) < cap) {
            if (w) out[w++] = ',';
            for (int k = 0; k < l; k++) out[w++] = p[k];
        }
        p = *c ? c + 1 : c;
    }
    out[w] = 0;
}

// Rewrite a single /proc/mounts line so device (col 0) and mountpoint (col 1)
// paths prefixed with `<root>/` appear at their guest `/` path.
static inline int strip_proc_mounts_line(const char* line, int ln, const char* root_path,
                                         int root_len, char* dst, int cap) {
    int w = 0, col = 0;
    for (int i = 0; i < ln;) {
        if (col < 2 && root_len > 0 && (i == 0 || line[i - 1] == ' ') &&
            ln - i > root_len && line[i + root_len] == '/') {
            bool match = true;
            for (int k = 0; k < root_len; k++) {
                if (line[i + k] != root_path[k]) { match = false; break; }
            }
            if (match) i += root_len;
        }
        if (line[i] == ' ') col++;
        if (w < cap) dst[w++] = line[i++];
        else i++;
    }
    return w;
}

}  // namespace msh_usb
