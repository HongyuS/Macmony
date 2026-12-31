#ifndef MACMONY_IMAGE_UNPACKER_H
#define MACMONY_IMAGE_UNPACKER_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Extracts a directory subtree from an EROFS filesystem image file descriptor.
///
/// When `from_dir` is non-empty (for example, `"app/WPSOfficeHm"`), extracted files
/// are written under `<out_dir>/<from_dir>/`. When `from_dir` is `NULL` or `""`, the
/// image root is extracted directly into `out_dir`.
///
/// Returns `0` on success, or a non-zero status on failure with a NUL-terminated
/// error message written to `err_buf` (when `err_buf != NULL && err_cap > 0`).
int macmony_erofs_unpack_dir(
    int fd,
    const char *from_dir,
    const char *out_dir,
    char *err_buf,
    size_t err_cap
);

#ifdef __cplusplus
}
#endif

#endif /* MACMONY_IMAGE_UNPACKER_H */
