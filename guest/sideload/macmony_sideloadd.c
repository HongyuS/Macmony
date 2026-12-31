// Guest root daemon for HarmonyOS PC `.hap` sideloading over AF_VSOCK (port 5004)
// and VirtioFS (`/mnt/sideload`).
//
// Two execution modes:
//   1. Pre-boot trust registration (run before msh/init):
//        macmony_sideloadd --apply-trust <ohos_root> <trust_json_path>
//      Idempotently registers the host's per-machine sideload Root CA in
//      <ohos_root>/system/etc/security/trusted_root_ca.json and
//      <ohos_root>/system/etc/security/trusted_apps_sources.json while preserving
//      all stock Huawei and OpenHarmony publishers.
//
//   2. Runtime RPC daemon (run alongside macmony_inputd):
//        macmony_sideloadd <rootfs_dir> [--port 5004] [--sideload-dir /mnt/sideload]
//                          [--msh <path>] [--unix-sock <path>] [--once]
//      Connects to host AF_VSOCK port 5004 (or Unix socket in tests), speaks
//      newline-delimited JSON RPC (ping, install, launch, list, dump, uninstall),
//      stages files from /mnt/sideload into <root>/data/local/tmp/, invokes
//      HarmonyOS `bm` / `aa` through `msh`, and streams structured progress/results.

#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#ifdef __linux__
#include <linux/vm_sockets.h>
#endif
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum {
    kDefaultSideloadPort = 5004,
    kProtocolVersion = 1,
    kMaxLineLen = 256 * 1024,
    kMaxPaths = 128,
    kMaxFilterBundles = 2048,
    kCmdBufSize = 64 * 1024,
    kMaxDumpBufSize = 2 * 1024 * 1024,
    kDefaultInstallTimeoutSec = 300,
    kMinInstallTimeoutSec = 1,
    kMaxInstallTimeoutSec = 600,
};

// MARK: - Dynamic string buffer

typedef struct {
    char* data;
    size_t len;
    size_t cap;
} StrBuf;

static int sb_reserve(StrBuf* sb, size_t extra) {
    if (sb->len + extra + 1 <= sb->cap) return 1;
    size_t ncap = sb->cap ? sb->cap * 2 : 1024;
    while (ncap < sb->len + extra + 1) ncap *= 2;
    char* p = (char*)realloc(sb->data, ncap);
    if (!p) return 0;
    sb->data = p;
    sb->cap = ncap;
    return 1;
}

static int sb_append_n(StrBuf* sb, const char* s, size_t n) {
    if (!sb_reserve(sb, n)) return 0;
    memcpy(sb->data + sb->len, s, n);
    sb->len += n;
    sb->data[sb->len] = '\0';
    return 1;
}

static int sb_append(StrBuf* sb, const char* s) {
    return sb_append_n(sb, s, strlen(s));
}

static int sb_append_ch(StrBuf* sb, char c) {
    return sb_append_n(sb, &c, 1);
}

static int sb_append_json_str(StrBuf* sb, const char* s) {
    if (!sb_append_ch(sb, '"')) return 0;
    if (s) {
        for (const unsigned char* p = (const unsigned char*)s; *p; p++) {
            unsigned char c = *p;
            switch (c) {
                case '"':  if (!sb_append(sb, "\\\"")) return 0; break;
                case '\\': if (!sb_append(sb, "\\\\")) return 0; break;
                case '\b': if (!sb_append(sb, "\\b"))  return 0; break;
                case '\f': if (!sb_append(sb, "\\f"))  return 0; break;
                case '\n': if (!sb_append(sb, "\\n"))  return 0; break;
                case '\r': if (!sb_append(sb, "\\r"))  return 0; break;
                case '\t': if (!sb_append(sb, "\\t"))  return 0; break;
                default:
                    if (c < 0x20) {
                        char esc[8];
                        snprintf(esc, sizeof(esc), "\\u%04x", (unsigned)c);
                        if (!sb_append(sb, esc)) return 0;
                    } else {
                        if (!sb_append_ch(sb, (char)c)) return 0;
                    }
                    break;
            }
        }
    }
    return sb_append_ch(sb, '"');
}

static void sb_free(StrBuf* sb) {
    free(sb->data);
    sb->data = NULL;
    sb->len = 0;
    sb->cap = 0;
}

typedef struct {
    char** items;
    size_t count;
    size_t cap;
} StrList;

static void sl_free(StrList* sl) {
    for (size_t i = 0; i < sl->count; i++) {
        free(sl->items[i]);
    }
    free(sl->items);
    sl->items = NULL;
    sl->count = 0;
    sl->cap = 0;
}

static int sl_contains(const StrList* sl, const char* s) {
    for (size_t i = 0; i < sl->count; i++) {
        if (!strcmp(sl->items[i], s)) return 1;
    }
    return 0;
}

static int sl_push_unique(StrList* sl, const char* s) {
    if (sl_contains(sl, s)) return 1;
    if (sl->count == sl->cap) {
        size_t ncap = sl->cap ? sl->cap * 2 : 32;
        char** p = (char**)realloc(sl->items, ncap * sizeof(*p));
        if (!p) return 0;
        sl->items = p;
        sl->cap = ncap;
    }
    char* dup = strdup(s);
    if (!dup) return 0;
    sl->items[sl->count++] = dup;
    return 1;
}

// MARK: - File I/O helpers

static char* read_file_all(const char* path, size_t* out_len) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) < 0 || st.st_size < 0 || st.st_size > 16 * 1024 * 1024) {
        close(fd);
        return NULL;
    }
    size_t sz = (size_t)st.st_size;
    char* buf = (char*)malloc(sz + 1);
    if (!buf) {
        close(fd);
        return NULL;
    }
    size_t got = 0;
    while (got < sz) {
        ssize_t n = read(fd, buf + got, sz - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(buf);
            close(fd);
            return NULL;
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(fd);
    buf[got] = '\0';
    if (out_len) *out_len = got;
    return buf;
}

static int write_file_atomic(const char* path, const char* data, size_t len, mode_t mode) {
    char tmp[1024];
    int n = snprintf(tmp, sizeof(tmp), "%s.new.%d", path, (int)getpid());
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return -1;
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode);
    if (fd < 0) return -1;
    size_t pos = 0;
    while (pos < len) {
        ssize_t w = write(fd, data + pos, len - pos);
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            unlink(tmp);
            return -1;
        }
        pos += (size_t)w;
    }
    fchmod(fd, mode);
    fsync(fd);
    close(fd);
    if (rename(tmp, path) < 0) {
        unlink(tmp);
        return -1;
    }
    return 0;
}

static int copy_file(const char* src, const char* dst, mode_t mode) {
    int in = open(src, O_RDONLY | O_CLOEXEC);
    if (in < 0) return -1;
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode);
    if (out < 0) {
        close(in);
        return -1;
    }
    char buf[65536];
    int rc = 0;
    for (;;) {
        ssize_t r = read(in, buf, sizeof(buf));
        if (r < 0) {
            if (errno == EINTR) continue;
            rc = -1;
            break;
        }
        if (r == 0) break;
        size_t pos = 0;
        while (pos < (size_t)r) {
            ssize_t w = write(out, buf + pos, (size_t)r - pos);
            if (w < 0) {
                if (errno == EINTR) continue;
                rc = -1;
                break;
            }
            pos += (size_t)w;
        }
        if (rc < 0) break;
    }
    fchmod(out, mode);
    close(in);
    close(out);
    if (rc < 0) unlink(dst);
    return rc;
}

static void rm_rf_at(int parent_fd, const char* name) {
    // Atomically unlink non-directory entries (files, symlinks, FIFOs) without following symlinks.
    if (unlinkat(parent_fd, name, 0) == 0 || errno == ENOENT) return;
    if (errno != EISDIR && errno != EPERM) return;

    // Open the directory without following symlinks so a concurrent swap cannot escape.
    int dir_fd = openat(parent_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dir_fd < 0) return;

    DIR* d = fdopendir(dir_fd);
    if (!d) {
        close(dir_fd);
        return;
    }
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
        rm_rf_at(dirfd(d), ent->d_name);
    }
    closedir(d);
    unlinkat(parent_fd, name, AT_REMOVEDIR);
}

static void rm_rf(const char* path) {
    if (!path || !*path) return;
    rm_rf_at(AT_FDCWD, path);
}

static void mkdir_p(const char* path, mode_t mode) {
    char tmp[1024];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) return;
    memcpy(tmp, path, len + 1);
    for (char* p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, mode);
            *p = '/';
        }
    }
    mkdir(tmp, mode);
}

static void ensure_fd_owner_perm(int fd, mode_t need_bits) {
    struct stat st;
    if (fstat(fd, &st) != 0) return;
    mode_t mode = st.st_mode & 07777;
    if ((mode & need_bits) != need_bits) {
        (void)fchmod(fd, mode | need_bits);
    }
}

static void ensure_profile_tree_perms_fd(int dfd, int depth) {
    if (dfd < 0) return;
    ensure_fd_owner_perm(dfd, 0700);
    if (depth > 2) {
        close(dfd);
        return;
    }
    DIR* d = fdopendir(dfd);
    if (!d) {
        close(dfd);
        return;
    }
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
        int child_fd = openat(dirfd(d), ent->d_name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
        if (child_fd < 0) continue;
        struct stat st;
        if (fstat(child_fd, &st) != 0) {
            close(child_fd);
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            if (depth < 2) {
                ensure_profile_tree_perms_fd(child_fd, depth + 1);
            } else {
                ensure_fd_owner_perm(child_fd, 0700);
                close(child_fd);
            }
        } else if (S_ISREG(st.st_mode)) {
            ensure_fd_owner_perm(child_fd, 0600);
            close(child_fd);
        } else {
            close(child_fd);
        }
    }
    closedir(d);
}

// Ensures /data/service/el1/public/profiles/{debug,release} exist and stay owner-accessible
// before invoking `bm install`, matching HarmonyOS code-sign expectations.
static void ensure_profile_dirs(const char* ohos_root) {
    char pub[1024];
    int n = snprintf(pub, sizeof(pub), "%s/data/service/el1/public", ohos_root);
    if (n <= 0 || (size_t)n >= sizeof(pub)) return;

    int pub_fd = open(pub, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (pub_fd < 0) return;
    ensure_fd_owner_perm(pub_fd, 0700);

    if (mkdirat(pub_fd, "profiles", 0755) != 0 && errno != EEXIST) {
        close(pub_fd);
        return;
    }
    int prof_fd = openat(pub_fd, "profiles", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    close(pub_fd);
    if (prof_fd < 0) return;
    ensure_fd_owner_perm(prof_fd, 0700);

    static const char* const kSubdirs[] = {"debug", "release"};
    for (size_t i = 0; i < sizeof(kSubdirs) / sizeof(kSubdirs[0]); i++) {
        if (mkdirat(prof_fd, kSubdirs[i], 0755) != 0 && errno != EEXIST) continue;
        int sub_fd = openat(prof_fd, kSubdirs[i], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (sub_fd < 0) continue;
        ensure_profile_tree_perms_fd(sub_fd, 1);
    }
    close(prof_fd);
}

// Removes orphaned macmony-* staging directories left in /data/local/tmp after an abrupt shutdown.
static void sweep_orphan_tmp_dirs(const char* ohos_root) {
    char tmp_dir[1024];
    int n = snprintf(tmp_dir, sizeof(tmp_dir), "%s/data/local/tmp", ohos_root);
    if (n <= 0 || (size_t)n >= sizeof(tmp_dir)) return;

    int dfd = open(tmp_dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) return;
    DIR* d = fdopendir(dfd);
    if (!d) {
        close(dfd);
        return;
    }
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "macmony-", 8) != 0) continue;
        rm_rf_at(dirfd(d), ent->d_name);
    }
    closedir(d);
}

// MARK: - Minimal JSON parser helpers (string/bool/array/object extraction)

static const char* skip_ws(const char* p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    return p;
}

// Reads a JSON string starting at `*p == '"'`, unescaping into `out`, and returns
// pointer immediately past closing quote (or NULL on malformed input).
static const char* parse_json_string(const char* p, char* out, size_t out_cap) {
    if (*p != '"') return NULL;
    p++;
    size_t pos = 0;
    while (*p && *p != '"') {
        char c = *p++;
        if (c == '\\') {
            if (!*p) return NULL;
            char e = *p++;
            switch (e) {
                case '"':  c = '"';  break;
                case '\\': c = '\\'; break;
                case '/':  c = '/';  break;
                case 'b':  c = '\b'; break;
                case 'f':  c = '\f'; break;
                case 'n':  c = '\n'; break;
                case 'r':  c = '\r'; break;
                case 't':  c = '\t'; break;
                case 'u': {
                    unsigned v = 0;
                    for (int i = 0; i < 4; i++) {
                        if (!isxdigit((unsigned char)p[i])) return NULL;
                        char h = p[i];
                        v <<= 4;
                        if (h >= '0' && h <= '9') v |= (unsigned)(h - '0');
                        else if (h >= 'a' && h <= 'f') v |= (unsigned)(h - 'a' + 10);
                        else v |= (unsigned)(h - 'A' + 10);
                    }
                    p += 4;
                    c = (v < 0x80) ? (char)v : '?';
                    break;
                }
                default: c = e; break;
            }
        }
        if (out && pos + 1 < out_cap) out[pos++] = c;
    }
    if (*p != '"') return NULL;
    if (out && out_cap > 0) out[pos] = '\0';
    return p + 1;
}

// Skips any JSON value starting at `p`, returning pointer right after it.
static const char* skip_json_value(const char* p) {
    p = skip_ws(p);
    if (*p == '"') {
        return parse_json_string(p, NULL, 0);
    } else if (*p == '{' || *p == '[') {
        char open_ch = *p;
        char close_ch = (open_ch == '{') ? '}' : ']';
        int depth = 1;
        p++;
        while (*p && depth > 0) {
            if (*p == '"') {
                p = parse_json_string(p, NULL, 0);
                if (!p) return NULL;
                continue;
            }
            if (*p == open_ch) depth++;
            else if (*p == close_ch) depth--;
            p++;
        }
        return (depth == 0) ? p : NULL;
    } else {
        while (*p && *p != ',' && *p != '}' && *p != ']' && !isspace((unsigned char)*p)) p++;
        return p;
    }
}

// Finds the value pointer for top-level key `want_key` inside a JSON object string `obj`.
static const char* find_json_key(const char* obj, const char* want_key) {
    const char* p = skip_ws(obj);
    if (*p != '{') return NULL;
    p = skip_ws(p + 1);
    while (*p && *p != '}') {
        char key[256];
        p = parse_json_string(p, key, sizeof(key));
        if (!p) return NULL;
        p = skip_ws(p);
        if (*p != ':') return NULL;
        p = skip_ws(p + 1);
        if (!strcmp(key, want_key)) return p;
        p = skip_json_value(p);
        if (!p) return NULL;
        p = skip_ws(p);
        if (*p == ',') p = skip_ws(p + 1);
    }
    return NULL;
}

static int json_get_string(const char* obj, const char* key, char* out, size_t out_cap) {
    const char* v = find_json_key(obj, key);
    if (!v || *v != '"') return 0;
    return parse_json_string(v, out, out_cap) != NULL;
}

static int json_get_bool(const char* obj, const char* key, int default_val) {
    const char* v = find_json_key(obj, key);
    if (!v) return default_val;
    if (!strncmp(v, "true", 4)) return 1;
    if (!strncmp(v, "false", 5)) return 0;
    return default_val;
}

static int json_get_int(const char* obj, const char* key, int default_val, int* found) {
    if (found) *found = 0;
    const char* v = find_json_key(obj, key);
    if (!v) return default_val;
    if (*v != '-' && !isdigit((unsigned char)*v)) return default_val;
    char* end = NULL;
    errno = 0;
    long parsed = strtol(v, &end, 10);
    if (end == v) return default_val;
    if (found) *found = 1;
    if (errno == ERANGE) return (parsed < 0) ? INT_MIN : INT_MAX;
    if (parsed < INT_MIN) return INT_MIN;
    if (parsed > INT_MAX) return INT_MAX;
    return (int)parsed;
}

// Parses a JSON string array for `key`.
// Returns element count (>= 0), -1 if array exceeds `max_items`, or -2 if malformed.
static int json_get_string_array_checked(const char* obj, const char* key,
                                         char (*out)[512], int max_items, int* present) {
    if (present) *present = 0;
    const char* v = find_json_key(obj, key);
    if (!v) return 0;
    if (*v != '[') return -2;
    if (present) *present = 1;
    const char* p = skip_ws(v + 1);
    int count = 0;
    while (*p && *p != ']') {
        if (*p != '"') return -2;
        if (count >= max_items) return -1;
        p = parse_json_string(p, out[count], 512);
        if (!p) return -2;
        count++;
        p = skip_ws(p);
        if (*p == ',') {
            p = skip_ws(p + 1);
            if (*p == ']') return -2;
        } else if (*p != ']') {
            return -2;
        }
    }
    if (*p != ']') return -2;
    return count;
}

// Parses an optional JSON string array for `key` into a dynamic StrList.
// Returns 0 on success (`*has_filter` = 0 if absent or null, 1 if array parsed),
// -1 if malformed or exceeding `max_items`.
static int json_get_string_list(const char* obj, const char* key, StrList* out,
                                size_t max_items, int* has_filter) {
    *has_filter = 0;
    const char* v = find_json_key(obj, key);
    if (!v || !strncmp(v, "null", 4)) return 0;
    if (*v != '[') return -1;
    *has_filter = 1;
    const char* p = skip_ws(v + 1);
    size_t count = 0;
    while (*p && *p != ']') {
        if (*p != '"') return -1;
        if (count >= max_items) return -1;
        char item[512] = {0};
        p = parse_json_string(p, item, sizeof(item));
        if (!p) return -1;
        if (!sl_push_unique(out, item)) return -1;
        count++;
        p = skip_ws(p);
        if (*p == ',') {
            p = skip_ws(p + 1);
            if (*p == ']') return -1;
        } else if (*p != ']') {
            return -1;
        }
    }
    if (*p != ']') return -1;
    return 0;
}

static int json_get_raw_object(const char* obj, const char* key, char* out, size_t out_cap) {
    const char* v = find_json_key(obj, key);
    if (!v || *v != '{') return 0;
    const char* end = skip_json_value(v);
    if (!end) return 0;
    size_t len = (size_t)(end - v);
    if (len + 1 > out_cap) return 0;
    memcpy(out, v, len);
    out[len] = '\0';
    return 1;
}

// MARK: - Pre-boot Trust CA Registration (`--apply-trust`)

static int update_trusted_root_ca(const char* path, const char* subject, const char* pem, int* changed) {
    size_t flen = 0;
    char* text = read_file_all(path, &flen);
    if (!text) return -1;

    const char* p = skip_ws(text);
    if (*p != '{') {
        free(text);
        return -1;
    }
    p = skip_ws(p + 1);

    StrBuf out = {0};
    sb_append(&out, "{\n");
    int first = 1;
    int already_same = 0;

    while (*p && *p != '}') {
        char k[512];
        char v[8192];
        p = parse_json_string(p, k, sizeof(k));
        if (!p) { sb_free(&out); free(text); return -1; }
        p = skip_ws(p);
        if (*p != ':') { sb_free(&out); free(text); return -1; }
        p = skip_ws(p + 1);
        p = parse_json_string(p, v, sizeof(v));
        if (!p) { sb_free(&out); free(text); return -1; }

        if (!strcmp(k, subject)) {
            if (!strcmp(v, pem)) already_same = 1;
        } else {
            if (!first) sb_append(&out, ",\n");
            first = 0;
            sb_append(&out, "    ");
            sb_append_json_str(&out, k);
            sb_append(&out, ": ");
            sb_append_json_str(&out, v);
        }

        p = skip_ws(p);
        if (*p == ',') p = skip_ws(p + 1);
    }

    if (!first) sb_append(&out, ",\n");
    sb_append(&out, "    ");
    sb_append_json_str(&out, subject);
    sb_append(&out, ": ");
    sb_append_json_str(&out, pem);
    sb_append(&out, "\n}\n");

    free(text);
    if (already_same) {
        sb_free(&out);
        return 0;
    }
    int rc = write_file_atomic(path, out.data, out.len, 0644);
    sb_free(&out);
    if (rc == 0) *changed = 1;
    return rc;
}

static int update_trusted_apps_sources(const char* path, const char* source_name, const char* source_entry_raw, int* changed) {
    size_t flen = 0;
    char* text = read_file_all(path, &flen);
    if (!text) return -1;

    const char* arr = find_json_key(text, "trust-app-source");
    if (!arr || *arr != '[') {
        free(text);
        return -1;
    }
    const char* arr_end = skip_json_value(arr);
    if (!arr_end || *(arr_end - 1) != ']') {
        free(text);
        return -1;
    }

    StrBuf out = {0};
    sb_append_n(&out, text, (size_t)(arr - text));
    sb_append(&out, "[\n");

    const char* p = skip_ws(arr + 1);
    int first = 1;
    int already_same = 0;

    while (p < arr_end - 1 && *p != ']') {
        if (*p != '{') break;
        const char* elem_end = skip_json_value(p);
        if (!elem_end) { sb_free(&out); free(text); return -1; }
        size_t elem_len = (size_t)(elem_end - p);

        char* elem = (char*)malloc(elem_len + 1);
        if (!elem) { sb_free(&out); free(text); return -1; }
        memcpy(elem, p, elem_len);
        elem[elem_len] = '\0';

        char ename[256] = {0};
        int is_ours = json_get_string(elem, "name", ename, sizeof(ename)) && !strcmp(ename, source_name);
        if (is_ours) {
            if (!strcmp(elem, source_entry_raw)) already_same = 1;
        } else {
            if (!first) sb_append(&out, ",\n");
            first = 0;
            sb_append(&out, "        ");
            sb_append_n(&out, elem, elem_len);
        }
        free(elem);

        p = skip_ws(elem_end);
        if (*p == ',') p = skip_ws(p + 1);
    }

    if (!first) sb_append(&out, ",\n");
    sb_append(&out, "        ");
    sb_append(&out, source_entry_raw);
    sb_append(&out, "\n    ]");
    sb_append(&out, arr_end);

    free(text);
    if (already_same) {
        sb_free(&out);
        return 0;
    }
    int rc = write_file_atomic(path, out.data, out.len, 0644);
    sb_free(&out);
    if (rc == 0) *changed = 1;
    return rc;
}

static int apply_trust_file(const char* ohos_root, const char* trust_json_path) {
    char* trust_text = read_file_all(trust_json_path, NULL);
    if (!trust_text) {
        fprintf(stderr, "MACMONY_SIDELOAD_TRUST error=cannot_read_trust_file path=%s\n", trust_json_path);
        return 1;
    }

    char subject[512] = {0};
    char pem[8192] = {0};
    char source_entry[4096] = {0};
    char source_name[256] = {0};

    if (!json_get_string(trust_text, "root_subject", subject, sizeof(subject)) ||
        !json_get_string(trust_text, "root_pem", pem, sizeof(pem)) ||
        !json_get_raw_object(trust_text, "source_entry", source_entry, sizeof(source_entry)) ||
        !json_get_string(source_entry, "name", source_name, sizeof(source_name))) {
        fprintf(stderr, "MACMONY_SIDELOAD_TRUST error=malformed_trust_json\n");
        free(trust_text);
        return 1;
    }
    free(trust_text);

    char root_ca_path[1024];
    char apps_src_path[1024];
    snprintf(root_ca_path, sizeof(root_ca_path), "%s/system/etc/security/trusted_root_ca.json", ohos_root);
    snprintf(apps_src_path, sizeof(apps_src_path), "%s/system/etc/security/trusted_apps_sources.json", ohos_root);

    int changed = 0;
    if (update_trusted_root_ca(root_ca_path, subject, pem, &changed) != 0) {
        fprintf(stderr, "MACMONY_SIDELOAD_TRUST error=update_root_ca_failed path=%s\n", root_ca_path);
        return 1;
    }
    if (update_trusted_apps_sources(apps_src_path, source_name, source_entry, &changed) != 0) {
        fprintf(stderr, "MACMONY_SIDELOAD_TRUST error=update_apps_sources_failed path=%s\n", apps_src_path);
        return 1;
    }

    printf("MACMONY_SIDELOAD_TRUST status=%s subject=\"%s\"\n",
           changed ? "applied" : "already_trusted", subject);
    fflush(stdout);
    return 0;
}

// MARK: - Subprocess execution through msh (no shell interpolation)

static int run_exec_capture_sb(char* const argv[], int timeout_sec, StrBuf* sb, size_t max_bytes) {
    if (sb) {
        sb->len = 0;
        if (sb->data) sb->data[0] = '\0';
    }
    int pfd[2];
    if (pipe(pfd) < 0) return -1;

    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]);
        close(pfd[1]);
        return -1;
    }
    if (pid == 0) {
        close(pfd[0]);
        dup2(pfd[1], STDOUT_FILENO);
        dup2(pfd[1], STDERR_FILENO);
        close(pfd[1]);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            close(devnull);
        }
        execv(argv[0], argv);
        _exit(127);
    }

    close(pfd[1]);
    int flags = fcntl(pfd[0], F_GETFL, 0);
    if (flags >= 0) fcntl(pfd[0], F_SETFL, flags | O_NONBLOCK);

    struct timespec start_ts;
    clock_gettime(CLOCK_MONOTONIC, &start_ts);
    int timed_out = 0;

    for (;;) {
        struct timespec now_ts;
        clock_gettime(CLOCK_MONOTONIC, &now_ts);
        int64_t elapsed_ms = (int64_t)(now_ts.tv_sec - start_ts.tv_sec) * 1000 +
                             (int64_t)(now_ts.tv_nsec - start_ts.tv_nsec) / 1000000;
        int64_t rem_ms = (int64_t)timeout_sec * 1000 - elapsed_ms;
        if (rem_ms <= 0) {
            timed_out = 1;
            kill(pid, SIGKILL);
            break;
        }

        struct pollfd pf;
        pf.fd = pfd[0];
        pf.events = POLLIN;
        pf.revents = 0;
        int pr = poll(&pf, 1, rem_ms > 500 ? 500 : (int)rem_ms);
        if (pr > 0) {
            int eof = 0;
            for (;;) {
                char chunk[8192];
                ssize_t r = read(pfd[0], chunk, sizeof(chunk));
                if (r > 0) {
                    if (sb && max_bytes > 0 && sb->len < max_bytes) {
                        size_t take = (size_t)r;
                        if (sb->len + take > max_bytes) take = max_bytes - sb->len;
                        sb_append_n(sb, chunk, take);
                    }
                } else if (r == 0) {
                    eof = 1;
                    break;
                } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    break;
                } else if (errno == EINTR) {
                    continue;
                } else {
                    eof = 1;
                    break;
                }
            }
            if (eof) break;
        } else if (pr == 0) {
            int st = 0;
            if (waitpid(pid, &st, WNOHANG) == pid) {
                close(pfd[0]);
                return WIFEXITED(st) ? WEXITSTATUS(st) : 128;
            }
        }
    }

    close(pfd[0]);
    int status = 0;
    waitpid(pid, &status, 0);
    if (timed_out) return 124;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128;
}

static int run_exec_capture(char* const argv[], int timeout_sec, char* out, size_t out_cap) {
    if (out && out_cap > 0) out[0] = '\0';
    StrBuf sb = {0};
    size_t max_bytes = (out && out_cap > 1) ? (out_cap - 1) : 0;
    int rc = run_exec_capture_sb(argv, timeout_sec, &sb, max_bytes);
    if (out && out_cap > 0) {
        size_t copy_len = sb.len < out_cap - 1 ? sb.len : out_cap - 1;
        if (sb.data && copy_len > 0) memcpy(out, sb.data, copy_len);
        out[copy_len] = '\0';
    }
    sb_free(&sb);
    return rc;
}

// Reads HarmonyOS developer shell ("hdcd") AccessToken ID from
// <ohos_root>/data/service/el0/access_token/nativetoken.json so msh invokes
// `bm` and `aa` with the official developer-shell token (`T<tokenId>:<root>`).
static uint64_t lookup_hdcd_token_id(const char* ohos_root) {
    char path[1024];
    snprintf(path, sizeof(path), "%s/data/service/el0/access_token/nativetoken.json", ohos_root);
    char* text = read_file_all(path, NULL);
    if (!text) return 0;

    uint64_t found = 0;
    const char* p = text;
    while ((p = strchr(p, '{')) != NULL) {
        const char* end = skip_json_value(p);
        if (!end) break;
        size_t len = (size_t)(end - p);
        char* obj = (char*)malloc(len + 1);
        if (!obj) break;
        memcpy(obj, p, len);
        obj[len] = '\0';

        char proc[128] = {0};
        if (json_get_string(obj, "processName", proc, sizeof(proc)) && !strcmp(proc, "hdcd")) {
            const char* tv = find_json_key(obj, "tokenId");
            if (tv && isdigit((unsigned char)*tv)) {
                found = strtoull(tv, NULL, 10);
            }
        }
        free(obj);
        if (found != 0) break;
        p = end;
    }

    free(text);
    return found;
}

static int run_msh_tool_sb(const char* msh_bin, const char* ohos_root, const char* tool,
                           const char* const extra_args[], int extra_count,
                           int timeout_sec, StrBuf* sb, size_t max_bytes) {
    char root_arg[768];
    uint64_t token = lookup_hdcd_token_id(ohos_root);
    if (token != 0) {
        snprintf(root_arg, sizeof(root_arg), "T%llu:%s", (unsigned long long)token, ohos_root);
    } else {
        snprintf(root_arg, sizeof(root_arg), "%s", ohos_root);
    }

    char* argv[32];
    int argc = 0;
    argv[argc++] = (char*)msh_bin;
    argv[argc++] = root_arg;
    argv[argc++] = (char*)tool;
    argv[argc++] = (char*)tool;
    for (int i = 0; i < extra_count && argc < 30; i++) {
        argv[argc++] = (char*)extra_args[i];
    }
    argv[argc] = NULL;
    return run_exec_capture_sb(argv, timeout_sec, sb, max_bytes);
}

static int run_msh_tool(const char* msh_bin, const char* ohos_root, const char* tool,
                        const char* const extra_args[], int extra_count,
                        int timeout_sec, char* out, size_t out_cap) {
    char root_arg[768];
    uint64_t token = lookup_hdcd_token_id(ohos_root);
    if (token != 0) {
        snprintf(root_arg, sizeof(root_arg), "T%llu:%s", (unsigned long long)token, ohos_root);
    } else {
        snprintf(root_arg, sizeof(root_arg), "%s", ohos_root);
    }

    char* argv[32];
    int argc = 0;
    argv[argc++] = (char*)msh_bin;
    argv[argc++] = root_arg;
    argv[argc++] = (char*)tool;
    argv[argc++] = (char*)tool;
    for (int i = 0; i < extra_count && argc < 30; i++) {
        argv[argc++] = (char*)extra_args[i];
    }
    argv[argc] = NULL;
    return run_exec_capture(argv, timeout_sec, out, out_cap);
}

// MARK: - String & validation helpers

static int contains_icase(const char* haystack, const char* needle) {
    if (!haystack || !needle || !*needle) return 0;
    size_t nlen = strlen(needle);
    for (const char* p = haystack; *p; p++) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == nlen) return 1;
    }
    return 0;
}

static int is_signature_conflict(const char* bm_output) {
    static const char* const kNeedles[] = {
        "9568332", "sign info inconsistent", "signature inconsistent",
    };
    for (size_t i = 0; i < sizeof(kNeedles) / sizeof(kNeedles[0]); i++) {
        if (contains_icase(bm_output, kNeedles[i])) return 1;
    }
    return 0;
}

static int is_signature_untrusted(const char* bm_output) {
    if (is_signature_conflict(bm_output)) return 0;
    static const char* const kNeedles[] = {
        "signature", "not trusted", "pkcs7", "provision", "unauthorized", "certificate",
        "9568257", "9568258", "9568259", "9568260", "9568261", "9568262",
        "9568263", "9568264", "9568265", "9568266",
        "9568320", "9568321", "9568322", "9568323", "9568324",
        "9568325", "9568326", "9568327", "9568328", "9568329",
        "9568404", "9568423",
    };
    for (size_t i = 0; i < sizeof(kNeedles) / sizeof(kNeedles[0]); i++) {
        if (contains_icase(bm_output, kNeedles[i])) return 1;
    }
    return 0;
}

static int is_valid_rel_path(const char* rel) {
    if (!rel || !rel[0] || rel[0] == '/') return 0;
    if (strstr(rel, "..") != NULL) return 0;
    for (const char* p = rel; *p; p++) {
        unsigned char c = (unsigned char)*p;
        if (!(isalnum(c) || c == '.' || c == '_' || c == '-' || c == '/')) return 0;
    }
    return 1;
}

static int is_valid_identifier(const char* s) {
    if (!s || !s[0] || strlen(s) > 192) return 0;
    for (const char* p = s; *p; p++) {
        unsigned char c = (unsigned char)*p;
        if (!(isalnum(c) || c == '.' || c == '_' || c == '-' || c == ':')) return 0;
    }
    return 1;
}

static void extract_main_ability_from_dump(const char* dump, char* out, size_t out_cap) {
    out[0] = '\0';
    static const char* const kKeys[] = {
        "\"mainAbility\"", "\"mainElementName\"", "\"mainElement\""
    };
    for (size_t i = 0; i < sizeof(kKeys) / sizeof(kKeys[0]); i++) {
        const char* p = strstr(dump, kKeys[i]);
        while (p) {
            p += strlen(kKeys[i]);
            p = skip_ws(p);
            if (*p == ':') {
                p = skip_ws(p + 1);
                if (*p == '"') {
                    char candidate[256] = {0};
                    if (parse_json_string(p, candidate, sizeof(candidate)) && candidate[0]) {
                        snprintf(out, out_cap, "%s", candidate);
                        return;
                    }
                }
            }
            p = strstr(p, kKeys[i]);
        }
    }
}

static int extract_version_fields_from_object(const char* obj, int64_t* out_code, int* has_code,
                                              char* out_name, size_t out_name_cap) {
    int found_any = 0;
    const char* vc = find_json_key(obj, "versionCode");
    if (vc) {
        if (*vc == '"') {
            char num_str[64] = {0};
            if (parse_json_string(vc, num_str, sizeof(num_str)) &&
                (num_str[0] == '-' || isdigit((unsigned char)num_str[0]))) {
                *out_code = strtoll(num_str, NULL, 10);
                *has_code = 1;
                found_any = 1;
            }
        } else if (*vc == '-' || isdigit((unsigned char)*vc)) {
            *out_code = strtoll(vc, NULL, 10);
            *has_code = 1;
            found_any = 1;
        }
    }
    if (json_get_string(obj, "versionName", out_name, out_name_cap)) {
        found_any = 1;
    }
    return found_any;
}

static int extract_bundle_version_from_dump(const char* dump, int64_t* out_code,
                                            char* out_name, size_t out_name_cap) {
    *out_code = 0;
    if (out_name && out_name_cap > 0) out_name[0] = '\0';
    if (!dump) return 0;

    const char* root = strchr(dump, '{');
    if (!root) return 0;

    int has_code = 0;
    extract_version_fields_from_object(root, out_code, &has_code, out_name, out_name_cap);

    if (!has_code || !out_name[0]) {
        const char* app_info = find_json_key(root, "applicationInfo");
        if (app_info && *app_info == '{') {
            int64_t sub_code = 0;
            int sub_has_code = 0;
            char sub_name[256] = {0};
            extract_version_fields_from_object(app_info, &sub_code, &sub_has_code, sub_name, sizeof(sub_name));
            if (!has_code && sub_has_code) {
                *out_code = sub_code;
                has_code = 1;
            }
            if (!out_name[0] && sub_name[0]) {
                snprintf(out_name, out_name_cap, "%s", sub_name);
            }
        }
    }
    return has_code || out_name[0] != '\0';
}

// MARK: - Socket transport

static int write_all_fd(int fd, const char* data, size_t len) {
    size_t pos = 0;
    while (pos < len) {
        ssize_t w = write(fd, data + pos, len - pos);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        pos += (size_t)w;
    }
    return 0;
}

static void send_json_line(int sock, const StrBuf* sb) {
    if (sb->data && sb->len > 0) {
        write_all_fd(sock, sb->data, sb->len);
    }
    write_all_fd(sock, "\n", 1);
}

static void send_progress(int sock, const char* id, const char* stage, const char* detail) {
    StrBuf sb = {0};
    sb_append(&sb, "{\"id\":");
    sb_append_json_str(&sb, id);
    sb_append(&sb, ",\"type\":\"progress\",\"stage\":");
    sb_append_json_str(&sb, stage);
    sb_append(&sb, ",\"detail\":");
    sb_append_json_str(&sb, detail);
    sb_append(&sb, "}");
    send_json_line(sock, &sb);
    sb_free(&sb);
}

static int connect_host_vsock(uint32_t port) {
#ifdef __linux__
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
#else
    (void)port;
    errno = EAFNOSUPPORT;
    return -1;
#endif
}

static int connect_unix_sock(const char* path) {
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0) return -1;
    int fdflags = fcntl(s, F_GETFD, 0);
    if (fdflags >= 0) fcntl(s, F_SETFD, fdflags | FD_CLOEXEC);
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", path);
    if (connect(s, (struct sockaddr*)&sa, sizeof(sa)) < 0) {
        close(s);
        return -1;
    }
    return s;
}

// MARK: - RPC Handlers

typedef struct {
    char rootfs[512];
    char ohos_root[600];
    char msh_bin[600];
    char sideload_dir[512];
    int trust_applied;
} DaemonCtx;

static int is_trimmed_one(const char* s) {
    if (!s) return 0;
    const char* p = skip_ws(s);
    return p[0] == '1' && *skip_ws(p + 1) == '\0';
}

static int json_array_contains_string(const char* arr, const char* needle) {
    if (!arr || *arr != '[') return 0;
    const char* p = skip_ws(arr + 1);
    while (*p && *p != ']') {
        if (*p != '"') return 0;
        char item[512] = {0};
        p = parse_json_string(p, item, sizeof(item));
        if (!p) return 0;
        if (!strcmp(item, needle)) return 1;
        p = skip_ws(p);
        if (*p == ',') p = skip_ws(p + 1);
    }
    return 0;
}

static int check_oobe_disabled_in_bundle_user_info(const char* ohos_root) {
    char path[1024];
    int n = snprintf(path, sizeof(path),
                     "%s/data/service/el1/public/bms/bundle_manager_service/bundle_user_info.json",
                     ohos_root);
    if (n <= 0 || (size_t)n >= sizeof(path)) return 0;

    char* text = read_file_all(path, NULL);
    if (!text) return 0;

    int disabled = 0;
    const char* key = "com.huawei.hmos.hwstartupguide_100";
    const char* entry = find_json_key(text, key);
    if (!entry) {
        const char* quoted_key = "\"com.huawei.hmos.hwstartupguide_100\"";
        const char* pos = strstr(text, quoted_key);
        while (pos) {
            const char* p = skip_ws(pos + strlen(quoted_key));
            if (*p == ':') {
                p = skip_ws(p + 1);
                if (*p == '{') {
                    entry = p;
                    break;
                }
            }
            pos = strstr(pos + 1, quoted_key);
        }
    }
    if (entry && *entry == '{') {
        const char* arr = find_json_key(entry, "disabledAbilities");
        if (arr && json_array_contains_string(arr, "com.huawei.hmos.hwstartupguide.MainAbility")) {
            disabled = 1;
        }
    }
    free(text);
    return disabled;
}

static int check_oobe_settings_db(const DaemonCtx* ctx) {
    static const char* const kDbPath =
        "/data/app/el1/0/database/com.ohos.settingsdata/entry/rdb/settingsdata.db";
    char out1[128] = {0};
    const char* args1[] = {
        "-readonly", kDbPath,
        "SELECT VALUE FROM SETTINGSDATA WHERE KEYWORD='device_provisioned';"
    };
    int rc1 = run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/sqlite3",
                           args1, 3, 3, out1, sizeof(out1));
    if (rc1 != 0 || !is_trimmed_one(out1)) return 0;

    char out2[128] = {0};
    const char* args2[] = {
        "-readonly", kDbPath,
        "SELECT VALUE FROM USER_SETTINGSDATA_SECURE_100 WHERE KEYWORD='user_setup_complete';"
    };
    int rc2 = run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/sqlite3",
                           args2, 3, 3, out2, sizeof(out2));
    return rc2 == 0 && is_trimmed_one(out2);
}

// Determines whether HarmonyOS OOBE (HwStartupGuide) has completed:
// 1. Not completed while boot_completed is false.
// 2. Definitively false when persist.sys.abilityms.if_startup_ready == "false".
// 3. True when /system/app/HwStartupGuide does not exist (non-OOBE image).
// 4. Fast path: true if bundle_user_info.json disables HwStartupGuide MainAbility.
// 5. Fallback: true if settingsdata.db reports device_provisioned=1 and user_setup_complete=1.
// 6. Otherwise false.
static int detect_oobe_completed(const DaemonCtx* ctx, int boot_ok) {
    if (!boot_ok) return 0;

    char out[256] = {0};
    const char* args[] = {"get", "persist.sys.abilityms.if_startup_ready"};
    run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/param", args, 2, 5, out, sizeof(out));
    if (contains_icase(out, "false")) return 0;

    char oobe_app[1024];
    int n = snprintf(oobe_app, sizeof(oobe_app), "%s/system/app/HwStartupGuide", ctx->ohos_root);
    if (n > 0 && (size_t)n < sizeof(oobe_app) && access(oobe_app, F_OK) != 0) {
        return 1;
    }

    if (check_oobe_disabled_in_bundle_user_info(ctx->ohos_root)) return 1;
    if (check_oobe_settings_db(ctx)) return 1;
    return 0;
}

static void handle_ping(int sock, const DaemonCtx* ctx, const char* id) {
    char out[256] = {0};
    const char* args1[] = {"get", "bootevent.boot.completed"};
    run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/param", args1, 2, 5, out, sizeof(out));
    int boot_ok = (strstr(out, "true") != NULL);

    out[0] = '\0';
    const char* args2[] = {"get", "bootevent.bms.main.bundles.ready"};
    run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/param", args2, 2, 5, out, sizeof(out));
    int bms_ok = (strstr(out, "true") != NULL) || boot_ok;

    out[0] = '\0';
    const char* args3[] = {"get", "const.ohos.apiversion"};
    int api_rc = run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/param", args3, 2, 5, out, sizeof(out));
    int api_version = 0;
    if (api_rc == 0) {
        const char* p = skip_ws(out);
        if (isdigit((unsigned char)*p)) {
            char* end = NULL;
            long v = strtol(p, &end, 10);
            if (end && *skip_ws(end) == '\0' && v > 0 && v < 10000) {
                api_version = (int)v;
            }
        }
    }

    int oobe_ok = detect_oobe_completed(ctx, boot_ok);

    StrBuf sb = {0};
    sb_append(&sb, "{\"id\":");
    sb_append_json_str(&sb, id);
    sb_append(&sb, ",\"type\":\"result\",\"ok\":true,\"boot_completed\":");
    sb_append(&sb, boot_ok ? "true" : "false");
    sb_append(&sb, ",\"bms_ready\":");
    sb_append(&sb, bms_ok ? "true" : "false");
    sb_append(&sb, ",\"api_version\":");
    if (api_version > 0) {
        char num[32];
        snprintf(num, sizeof(num), "%d", api_version);
        sb_append(&sb, num);
    } else {
        sb_append(&sb, "null");
    }
    sb_append(&sb, ",\"oobe_completed\":");
    sb_append(&sb, oobe_ok ? "true" : "false");
    sb_append(&sb, ",\"error\":\"\"}");
    send_json_line(sock, &sb);
    sb_free(&sb);
}

static void handle_install(int sock, const DaemonCtx* ctx, const char* id, const char* req) {
    char (*paths)[512] = (char (*)[512])calloc(kMaxPaths, sizeof(*paths));
    int paths_present = 0;
    int npaths = paths ? json_get_string_array_checked(req, "paths", paths, kMaxPaths, &paths_present) : -2;
    int replace = json_get_bool(req, "replace", 1);
    int do_launch = json_get_bool(req, "launch", 0);
    int timeout_found = 0;
    int install_timeout = json_get_int(req, "timeout_sec", kDefaultInstallTimeoutSec, &timeout_found);
    if (timeout_found) {
        if (install_timeout < kMinInstallTimeoutSec) install_timeout = kMinInstallTimeoutSec;
        if (install_timeout > kMaxInstallTimeoutSec) install_timeout = kMaxInstallTimeoutSec;
    } else {
        install_timeout = kDefaultInstallTimeoutSec;
    }
    char bundle[256] = {0};
    char ability[256] = {0};
    json_get_string(req, "bundle", bundle, sizeof(bundle));
    json_get_string(req, "ability", ability, sizeof(ability));

    char* bm_out = (char*)calloc(1, kCmdBufSize);
    StrBuf dump_sb = {0};
    char* aa_out = (char*)calloc(1, 8192);
    char err_msg[512] = {0};
    int installed = 0;
    int verified = 0;
    int launched = 0;
    int untrusted = 0;
    int sig_conflict = 0;

    if (!paths || !bm_out || !aa_out) {
        snprintf(err_msg, sizeof(err_msg), "out of memory");
        goto respond;
    }
    if (npaths == -1) {
        snprintf(err_msg, sizeof(err_msg), "too many staged paths (maximum %d)", kMaxPaths);
        goto respond;
    }
    if (npaths == -2) {
        snprintf(err_msg, sizeof(err_msg), "malformed paths array");
        goto respond;
    }
    if (npaths <= 0) {
        snprintf(err_msg, sizeof(err_msg), "no staged paths provided");
        goto respond;
    }

    char safe_id[64] = {0};
    size_t si = 0;
    for (const char* p = id; *p && si + 1 < sizeof(safe_id); p++) {
        if (isalnum((unsigned char)*p)) safe_id[si++] = *p;
    }
    if (si == 0) snprintf(safe_id, sizeof(safe_id), "req");

    char host_tmp_dir[1280];
    char guest_tmp_dir[256];
    int gn = snprintf(guest_tmp_dir, sizeof(guest_tmp_dir), "/data/local/tmp/macmony-%s-%ld", safe_id, (long)time(NULL));
    int hn = snprintf(host_tmp_dir, sizeof(host_tmp_dir), "%s%s", ctx->ohos_root, guest_tmp_dir);
    if (gn <= 0 || (size_t)gn >= sizeof(guest_tmp_dir) || hn <= 0 || (size_t)hn >= sizeof(host_tmp_dir)) {
        snprintf(err_msg, sizeof(err_msg), "staging directory path too long");
        goto respond;
    }
    mkdir_p(host_tmp_dir, 0777);
    int tmp_dfd = open(host_tmp_dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (tmp_dfd >= 0) {
        fchmod(tmp_dfd, 0777);
        close(tmp_dfd);
    }

    send_progress(sock, id, "copying", "Copying staged HAP into /data/local/tmp");

    char first_guest_file[768] = {0};
    for (int i = 0; i < npaths; i++) {
        if (!is_valid_rel_path(paths[i])) {
            snprintf(err_msg, sizeof(err_msg), "invalid staged path: %.256s", paths[i]);
            rm_rf(host_tmp_dir);
            goto respond;
        }
        char src[1280];
        int sn = snprintf(src, sizeof(src), "%s/%s", ctx->sideload_dir, paths[i]);
        const char* base = strrchr(paths[i], '/');
        base = base ? base + 1 : paths[i];
        char dst[1800];
        int dn = snprintf(dst, sizeof(dst), "%s/%s", host_tmp_dir, base);
        if (sn <= 0 || (size_t)sn >= sizeof(src) || dn <= 0 || (size_t)dn >= sizeof(dst)) {
            snprintf(err_msg, sizeof(err_msg), "staged path too long");
            rm_rf(host_tmp_dir);
            goto respond;
        }
        if (copy_file(src, dst, 0644) != 0) {
            snprintf(err_msg, sizeof(err_msg), "failed to copy %.256s (errno=%d)", paths[i], errno);
            rm_rf(host_tmp_dir);
            goto respond;
        }
        if (i == 0) {
            int fn = snprintf(first_guest_file, sizeof(first_guest_file), "%s/%s", guest_tmp_dir, base);
            if (fn <= 0 || (size_t)fn >= sizeof(first_guest_file)) {
                snprintf(err_msg, sizeof(err_msg), "guest file path too long");
                rm_rf(host_tmp_dir);
                goto respond;
            }
        }
    }

    ensure_profile_dirs(ctx->ohos_root);

    send_progress(sock, id, "installing", "Running bm install");
    const char* target_arg = (npaths == 1) ? first_guest_file : guest_tmp_dir;
    const char* bm_args[5];
    int bmc = 0;
    bm_args[bmc++] = "install";
    if (replace) bm_args[bmc++] = "-r";
    bm_args[bmc++] = "-p";
    bm_args[bmc++] = target_arg;

    int bm_rc = run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/bm", bm_args, bmc, install_timeout, bm_out, kCmdBufSize);
    rm_rf(host_tmp_dir);

    installed = contains_icase(bm_out, "successfully");
    if (!installed) {
        sig_conflict = is_signature_conflict(bm_out);
        untrusted = sig_conflict ? 0 : is_signature_untrusted(bm_out);
        char flat[384];
        size_t fi = 0;
        for (const char* p = bm_out; *p && fi + 1 < sizeof(flat); p++) {
            char c = *p;
            flat[fi++] = (c == '\r' || c == '\n' || c == '\t') ? ' ' : c;
        }
        flat[fi] = '\0';
        snprintf(err_msg, sizeof(err_msg), "bm install failed (rc=%d): %s", bm_rc, flat);
        printf("SIDELOAD_INSTALL=FAIL bundle=%s rc=%d untrusted=%d conflict=%d detail=%s\n",
               bundle, bm_rc, untrusted, sig_conflict, flat);
        fflush(stdout);
        goto respond;
    }

    printf("SIDELOAD_INSTALL=PASS bundle=%s\n", bundle);
    fflush(stdout);

    if (bundle[0] && is_valid_identifier(bundle)) {
        send_progress(sock, id, "verifying", "Running bm dump");
        const char* dump_args[] = {"dump", "-n", bundle};
        int dump_rc = run_msh_tool_sb(ctx->msh_bin, ctx->ohos_root, "/system/bin/bm", dump_args, 3, 30, &dump_sb, kMaxDumpBufSize);
        verified = (dump_rc == 0 && dump_sb.data && strstr(dump_sb.data, bundle) != NULL);
        if (!ability[0] && verified) {
            extract_main_ability_from_dump(dump_sb.data, ability, sizeof(ability));
        }
        printf("SIDELOAD_DUMP=%s bundle=%s ability=%s\n", verified ? "PASS" : "FAIL", bundle, ability);
        fflush(stdout);
    }

    if (do_launch && bundle[0] && is_valid_identifier(bundle)) {
        if (!ability[0]) snprintf(ability, sizeof(ability), "EntryAbility");
        if (!is_valid_identifier(ability)) {
            snprintf(err_msg, sizeof(err_msg), "invalid ability name");
            goto respond;
        }
        send_progress(sock, id, "launching", "Running aa start");
        const char* aa_args[] = {"start", "-b", bundle, "-a", ability};
        int aa_rc = run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/aa", aa_args, 5, 30, aa_out, 8192);
        launched = (aa_rc == 0) && (contains_icase(aa_out, "successfully") || !contains_icase(aa_out, "error"));
        char aa_flat[256];
        size_t ai = 0;
        for (const char* p = aa_out; *p && ai + 1 < sizeof(aa_flat); p++) {
            char c = *p;
            aa_flat[ai++] = (c == '\r' || c == '\n' || c == '\t') ? ' ' : c;
        }
        aa_flat[ai] = '\0';
        printf("SIDELOAD_LAUNCH=%s bundle=%s ability=%s rc=%d detail=%s\n",
               launched ? "PASS" : "FAIL", bundle, ability, aa_rc, aa_flat);
        fflush(stdout);
        if (!launched) {
            snprintf(err_msg, sizeof(err_msg), "aa start failed (rc=%d): %s", aa_rc, aa_flat);
        }
    }

respond:
    {
        int ok = installed && (!bundle[0] || verified) && (!do_launch || launched);
        StrBuf sb = {0};
        sb_append(&sb, "{\"id\":");
        sb_append_json_str(&sb, id);
        sb_append(&sb, ",\"type\":\"result\",\"ok\":");
        sb_append(&sb, ok ? "true" : "false");
        sb_append(&sb, ",\"bundle\":");
        sb_append_json_str(&sb, bundle);
        sb_append(&sb, ",\"ability\":");
        sb_append_json_str(&sb, ability);
        sb_append(&sb, ",\"installed\":");
        sb_append(&sb, installed ? "true" : "false");
        sb_append(&sb, ",\"verified\":");
        sb_append(&sb, verified ? "true" : "false");
        sb_append(&sb, ",\"launched\":");
        sb_append(&sb, launched ? "true" : "false");
        sb_append(&sb, ",\"signature_untrusted\":");
        sb_append(&sb, untrusted ? "true" : "false");
        sb_append(&sb, ",\"signature_conflict\":");
        sb_append(&sb, sig_conflict ? "true" : "false");
        sb_append(&sb, ",\"bm_output\":");
        sb_append_json_str(&sb, bm_out ? bm_out : "");
        sb_append(&sb, ",\"aa_output\":");
        sb_append_json_str(&sb, aa_out ? aa_out : "");
        sb_append(&sb, ",\"error\":");
        sb_append_json_str(&sb, err_msg);
        sb_append(&sb, "}");
        send_json_line(sock, &sb);
        sb_free(&sb);
    }
    free(paths);
    free(bm_out);
    sb_free(&dump_sb);
    free(aa_out);
}

static void handle_launch(int sock, const DaemonCtx* ctx, const char* id, const char* req) {
    char bundle[256] = {0};
    char ability[256] = {0};
    json_get_string(req, "bundle", bundle, sizeof(bundle));
    json_get_string(req, "ability", ability, sizeof(ability));

    char aa_out[8192] = {0};
    char err_msg[256] = {0};
    int ok = 0;

    if (!is_valid_identifier(bundle)) {
        snprintf(err_msg, sizeof(err_msg), "invalid bundle name");
    } else {
        if (!ability[0]) {
            char* dump_out = (char*)calloc(1, kCmdBufSize);
            if (dump_out) {
                const char* dargs[] = {"dump", "-n", bundle};
                run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/bm", dargs, 3, 20, dump_out, kCmdBufSize);
                extract_main_ability_from_dump(dump_out, ability, sizeof(ability));
                free(dump_out);
            }
            if (!ability[0]) snprintf(ability, sizeof(ability), "EntryAbility");
        }
        if (!is_valid_identifier(ability)) {
            snprintf(err_msg, sizeof(err_msg), "invalid ability name");
        } else {
            const char* aa_args[] = {"start", "-b", bundle, "-a", ability};
            int rc = run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/aa", aa_args, 5, 30, aa_out, sizeof(aa_out));
            ok = (rc == 0) && (contains_icase(aa_out, "successfully") || !contains_icase(aa_out, "error"));
            printf("SIDELOAD_LAUNCH=%s bundle=%s ability=%s rc=%d\n",
                   ok ? "PASS" : "FAIL", bundle, ability, rc);
            fflush(stdout);
            if (!ok) snprintf(err_msg, sizeof(err_msg), "aa start failed (rc=%d)", rc);
        }
    }

    StrBuf sb = {0};
    sb_append(&sb, "{\"id\":");
    sb_append_json_str(&sb, id);
    sb_append(&sb, ",\"type\":\"result\",\"ok\":");
    sb_append(&sb, ok ? "true" : "false");
    sb_append(&sb, ",\"bundle\":");
    sb_append_json_str(&sb, bundle);
    sb_append(&sb, ",\"ability\":");
    sb_append_json_str(&sb, ability);
    sb_append(&sb, ",\"aa_output\":");
    sb_append_json_str(&sb, aa_out);
    sb_append(&sb, ",\"error\":");
    sb_append_json_str(&sb, err_msg);
    sb_append(&sb, "}");
    send_json_line(sock, &sb);
    sb_free(&sb);
}

static void handle_list(int sock, const DaemonCtx* ctx, const char* id) {
    StrBuf out_sb = {0};
    const char* args[] = {"dump", "-a"};
    int rc = run_msh_tool_sb(ctx->msh_bin, ctx->ohos_root, "/system/bin/bm", args, 2, 20, &out_sb, kMaxDumpBufSize);

    StrBuf sb = {0};
    sb_append(&sb, "{\"id\":");
    sb_append_json_str(&sb, id);
    sb_append(&sb, ",\"type\":\"result\",\"ok\":");
    sb_append(&sb, rc == 0 ? "true" : "false");
    sb_append(&sb, ",\"bundles\":[");

    int first = 1;
    if (rc == 0 && out_sb.data) {
        char* saveptr = NULL;
        for (char* line = strtok_r(out_sb.data, "\r\n", &saveptr); line; line = strtok_r(NULL, "\r\n", &saveptr)) {
            while (*line == ' ' || *line == '\t') line++;
            size_t len = strlen(line);
            while (len > 0 && (line[len - 1] == ' ' || line[len - 1] == '\t')) line[--len] = '\0';
            if (strchr(line, '.') && isalpha((unsigned char)line[0]) && is_valid_identifier(line)) {
                if (!first) sb_append_ch(&sb, ',');
                first = 0;
                sb_append_json_str(&sb, line);
            }
        }
    }
    sb_append(&sb, "],\"error\":");
    sb_append_json_str(&sb, rc == 0 ? "" : "bm dump -a failed");
    sb_append(&sb, "}");
    send_json_line(sock, &sb);
    sb_free(&sb);
    sb_free(&out_sb);
}

static void handle_versions(int sock, const DaemonCtx* ctx, const char* id, const char* req) {
    StrList filter = {0};
    StrList matched = {0};
    StrBuf list_sb = {0};
    int has_filter = 0;
    int ok = 0;
    char err_msg[256] = {0};

    if (json_get_string_list(req, "bundles", &filter, kMaxFilterBundles, &has_filter) != 0) {
        snprintf(err_msg, sizeof(err_msg), "malformed bundles filter");
        goto respond;
    }

    {
        const char* args[] = {"dump", "-a"};
        int rc = run_msh_tool_sb(ctx->msh_bin, ctx->ohos_root, "/system/bin/bm", args, 2, 20, &list_sb, kMaxDumpBufSize);
        if (rc != 0) {
            snprintf(err_msg, sizeof(err_msg), "bm dump -a failed (rc=%d)", rc);
            goto respond;
        }
    }

    if (list_sb.data) {
        char* saveptr = NULL;
        for (char* line = strtok_r(list_sb.data, "\r\n", &saveptr); line; line = strtok_r(NULL, "\r\n", &saveptr)) {
            while (*line == ' ' || *line == '\t') line++;
            size_t len = strlen(line);
            while (len > 0 && (line[len - 1] == ' ' || line[len - 1] == '\t')) line[--len] = '\0';
            if (!(strchr(line, '.') && isalpha((unsigned char)line[0]) && is_valid_identifier(line))) continue;
            if (!has_filter || sl_contains(&filter, line)) {
                if (!sl_push_unique(&matched, line)) {
                    snprintf(err_msg, sizeof(err_msg), "out of memory");
                    goto respond;
                }
            }
        }
    }

    ok = 1;

respond:
    {
        StrBuf sb = {0};
        sb_append(&sb, "{\"id\":");
        sb_append_json_str(&sb, id);
        sb_append(&sb, ",\"type\":\"result\",\"ok\":");
        sb_append(&sb, ok ? "true" : "false");
        sb_append(&sb, ",\"installed\":{");

        if (ok) {
            int first = 1;
            for (size_t i = 0; i < matched.count; i++) {
                StrBuf dump_sb = {0};
                const char* dargs[] = {"dump", "-n", matched.items[i]};
                int drc = run_msh_tool_sb(ctx->msh_bin, ctx->ohos_root, "/system/bin/bm",
                                          dargs, 3, 20, &dump_sb, kMaxDumpBufSize);
                if (drc == 0 && dump_sb.data) {
                    int64_t vcode = 0;
                    char vname[256] = {0};
                    if (extract_bundle_version_from_dump(dump_sb.data, &vcode, vname, sizeof(vname))) {
                        if (!first) sb_append_ch(&sb, ',');
                        first = 0;
                        sb_append_json_str(&sb, matched.items[i]);
                        sb_append(&sb, ":{\"version_code\":");
                        char num[64];
                        snprintf(num, sizeof(num), "%lld", (long long)vcode);
                        sb_append(&sb, num);
                        sb_append(&sb, ",\"version_name\":");
                        sb_append_json_str(&sb, vname);
                        sb_append_ch(&sb, '}');
                    }
                }
                sb_free(&dump_sb);
            }
        }

        sb_append(&sb, "},\"error\":");
        sb_append_json_str(&sb, err_msg);
        sb_append(&sb, "}");
        send_json_line(sock, &sb);
        sb_free(&sb);
    }
    sl_free(&filter);
    sl_free(&matched);
    sb_free(&list_sb);
}

static void handle_dump(int sock, const DaemonCtx* ctx, const char* id, const char* req) {
    char bundle[256] = {0};
    json_get_string(req, "bundle", bundle, sizeof(bundle));
    char* out = (char*)calloc(1, kCmdBufSize);
    char ability[256] = {0};
    int ok = 0;
    if (is_valid_identifier(bundle)) {
        const char* args[] = {"dump", "-n", bundle};
        int rc = run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/bm", args, 3, 20, out, kCmdBufSize);
        ok = (rc == 0 && strstr(out, bundle) != NULL);
        if (ok) extract_main_ability_from_dump(out, ability, sizeof(ability));
    }

    StrBuf sb = {0};
    sb_append(&sb, "{\"id\":");
    sb_append_json_str(&sb, id);
    sb_append(&sb, ",\"type\":\"result\",\"ok\":");
    sb_append(&sb, ok ? "true" : "false");
    sb_append(&sb, ",\"bundle\":");
    sb_append_json_str(&sb, bundle);
    sb_append(&sb, ",\"ability\":");
    sb_append_json_str(&sb, ability);
    sb_append(&sb, ",\"dump\":");
    sb_append_json_str(&sb, out);
    sb_append(&sb, ",\"error\":");
    sb_append_json_str(&sb, ok ? "" : "bundle not found");
    sb_append(&sb, "}");
    send_json_line(sock, &sb);
    sb_free(&sb);
    free(out);
}

static void handle_uninstall(int sock, const DaemonCtx* ctx, const char* id, const char* req) {
    char bundle[256] = {0};
    json_get_string(req, "bundle", bundle, sizeof(bundle));
    char out[8192] = {0};
    int ok = 0;
    if (is_valid_identifier(bundle)) {
        const char* args[] = {"uninstall", "-n", bundle};
        int rc = run_msh_tool(ctx->msh_bin, ctx->ohos_root, "/system/bin/bm", args, 3, 60, out, sizeof(out));
        ok = (rc == 0 && contains_icase(out, "successfully"));
    }

    StrBuf sb = {0};
    sb_append(&sb, "{\"id\":");
    sb_append_json_str(&sb, id);
    sb_append(&sb, ",\"type\":\"result\",\"ok\":");
    sb_append(&sb, ok ? "true" : "false");
    sb_append(&sb, ",\"bundle\":");
    sb_append_json_str(&sb, bundle);
    sb_append(&sb, ",\"bm_output\":");
    sb_append_json_str(&sb, out);
    sb_append(&sb, ",\"error\":");
    sb_append_json_str(&sb, ok ? "" : "bm uninstall failed");
    sb_append(&sb, "}");
    send_json_line(sock, &sb);
    sb_free(&sb);
}

static void dispatch_line(int sock, const DaemonCtx* ctx, const char* line) {
    char id[64] = {0};
    char op[64] = {0};
    if (!json_get_string(line, "id", id, sizeof(id)) || !json_get_string(line, "op", op, sizeof(op))) {
        return;
    }

    if (!strcmp(op, "ping")) {
        handle_ping(sock, ctx, id);
    } else if (!strcmp(op, "install")) {
        handle_install(sock, ctx, id, line);
    } else if (!strcmp(op, "launch")) {
        handle_launch(sock, ctx, id, line);
    } else if (!strcmp(op, "list")) {
        handle_list(sock, ctx, id);
    } else if (!strcmp(op, "versions")) {
        handle_versions(sock, ctx, id, line);
    } else if (!strcmp(op, "dump")) {
        handle_dump(sock, ctx, id, line);
    } else if (!strcmp(op, "uninstall")) {
        handle_uninstall(sock, ctx, id, line);
    } else {
        StrBuf sb = {0};
        sb_append(&sb, "{\"id\":");
        sb_append_json_str(&sb, id);
        sb_append(&sb, ",\"type\":\"result\",\"ok\":false,\"error\":\"unknown op\"}");
        send_json_line(sock, &sb);
        sb_free(&sb);
    }
}

static void serve_connection(int sock, const DaemonCtx* ctx) {
    StrBuf ready = {0};
    sb_append(&ready, "{\"type\":\"ready\",\"version\":1,\"sideload_dir\":");
    sb_append_json_str(&ready, ctx->sideload_dir);
    sb_append(&ready, ",\"trust_applied\":");
    sb_append(&ready, ctx->trust_applied ? "true" : "false");
    sb_append(&ready, "}");
    send_json_line(sock, &ready);
    sb_free(&ready);

    char* linebuf = (char*)malloc(kMaxLineLen + 1);
    if (!linebuf) return;
    size_t len = 0;

    for (;;) {
        char chunk[4096];
        ssize_t n = read(sock, chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;

        for (ssize_t i = 0; i < n; i++) {
            if (chunk[i] == '\n') {
                linebuf[len] = '\0';
                if (len > 0) dispatch_line(sock, ctx, linebuf);
                len = 0;
            } else if (len < kMaxLineLen) {
                linebuf[len++] = chunk[i];
            }
        }
    }
    free(linebuf);
}

int main(int argc, char** argv) {
    signal(SIGPIPE, SIG_IGN);

    // Pre-boot mode: macmony_sideloadd --apply-trust <ohos_root> <trust_json_path>
    if (argc >= 4 && !strcmp(argv[1], "--apply-trust")) {
        return apply_trust_file(argv[2], argv[3]);
    }

    DaemonCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    snprintf(ctx.rootfs, sizeof(ctx.rootfs), "%s", (argc >= 2 && argv[1][0] != '-') ? argv[1] : "/mnt/rootfs");
    snprintf(ctx.sideload_dir, sizeof(ctx.sideload_dir), "%s",
             getenv("MACMONY_SIDELOAD_DIR") ? getenv("MACMONY_SIDELOAD_DIR") : "/mnt/sideload");

    uint32_t port = kDefaultSideloadPort;
    const char* env_port = getenv("MACMONY_SIDELOAD_VSOCK_PORT");
    if (env_port && env_port[0]) {
        unsigned long parsed = strtoul(env_port, NULL, 10);
        if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (uint32_t)parsed;
    }

    const char* unix_sock = NULL;
    const char* custom_msh = NULL;
    int run_once = 0;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--port") && i + 1 < argc) {
            port = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (!strcmp(argv[i], "--sideload-dir") && i + 1 < argc) {
            snprintf(ctx.sideload_dir, sizeof(ctx.sideload_dir), "%s", argv[++i]);
        } else if (!strcmp(argv[i], "--msh") && i + 1 < argc) {
            custom_msh = argv[++i];
        } else if (!strcmp(argv[i], "--unix-sock") && i + 1 < argc) {
            unix_sock = argv[++i];
        } else if (!strcmp(argv[i], "--once")) {
            run_once = 1;
        }
    }

    snprintf(ctx.ohos_root, sizeof(ctx.ohos_root), "%s/root", ctx.rootfs);
    snprintf(ctx.msh_bin, sizeof(ctx.msh_bin), "%s", custom_msh ? custom_msh : "");
    if (!ctx.msh_bin[0]) {
        snprintf(ctx.msh_bin, sizeof(ctx.msh_bin), "%s/msh", ctx.rootfs);
    }

    char trust_path[1024];
    snprintf(trust_path, sizeof(trust_path), "%s/trust/sideload_trust.json", ctx.sideload_dir);
    if (access(trust_path, R_OK) == 0) {
        ctx.trust_applied = 1;
    }

    sweep_orphan_tmp_dirs(ctx.ohos_root);

    int connected_once = 0;
    for (;;) {
        int sock = unix_sock ? connect_unix_sock(unix_sock) : connect_host_vsock(port);
        if (sock < 0) {
            if (run_once) return 1;
            usleep(250000);
            continue;
        }
        if (!connected_once) {
            connected_once = 1;
            printf("MACMONY_SIDELOADD_READY port=%u sideload_dir=%s trust=%d\n",
                   (unsigned)port, ctx.sideload_dir, ctx.trust_applied);
            fflush(stdout);
        }
        serve_connection(sock, &ctx);
        close(sock);
        if (run_once) break;
        usleep(250000);
    }
    return 0;
}
