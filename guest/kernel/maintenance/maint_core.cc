#define _FILE_OFFSET_BITS 64

#include "maint_core.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fstream>
#include <sstream>

#include <openssl/bn.h>
#include <openssl/encoder.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <zlib.h>
#include <zstd.h>

namespace fs = std::filesystem;

namespace macmony::maint {

namespace {

constexpr uint32_t kElfMagic = 0x464C457Fu;
constexpr uint32_t kSvc0Insn = 0xD4000001u;
constexpr std::string_view kSerialAlphabet = "0123456789ABCDEFGHJKLMNPQRSTUVWXYZ";
constexpr std::string_view kSerialPrefix = "DRMY";
constexpr size_t kSerialRandomLen = 12;

const std::vector<std::string> kWantedPartitions = {
    "system",
    "chip_prod",
    "sys_prod",
    "vendor",
    "cust",
    "updater_ramdisk",
    "updater_ramdisk_a",
};

const std::vector<std::string> kRequiredPartitions = {
    "system",
    "vendor",
    "sys_prod",
    "chip_prod",
};

const std::vector<std::pair<std::string, std::string>> kRootfsSymlinks = {
    {"bin", "system/bin"},
    {"lib", "system/lib"},
    {"etc", "system/etc"},
    {"usr", "system/usr"},
    {"init", "system/bin/init"},
    {"chipset", "vendor"},
};

const std::vector<std::string> kRootfsDirs = {
    "data",
    "dev",
    "log",
    "mnt",
    "storage",
    "config",
    "tmp",
    "updater",
    "eng_system",
    "eng_chipset",
    "module_update",
};

inline uint16_t read_u16_le(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

inline uint32_t read_u32_le(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

inline uint64_t read_u64_le(const uint8_t* p) {
    return static_cast<uint64_t>(read_u32_le(p)) |
           (static_cast<uint64_t>(read_u32_le(p + 4)) << 32);
}

inline int64_t read_i64_le(const uint8_t* p) {
    uint64_t u = read_u64_le(p);
    int64_t s = 0;
    std::memcpy(&s, &u, sizeof(s));
    return s;
}

inline void write_u32_le(uint8_t* p, uint32_t v) {
    p[0] = static_cast<uint8_t>(v & 0xFFu);
    p[1] = static_cast<uint8_t>((v >> 8) & 0xFFu);
    p[2] = static_cast<uint8_t>((v >> 16) & 0xFFu);
    p[3] = static_cast<uint8_t>((v >> 24) & 0xFFu);
}

inline void append_u32_le(std::vector<uint8_t>& buf, uint32_t v) {
    uint8_t b[4];
    write_u32_le(b, v);
    buf.insert(buf.end(), b, b + 4);
}

inline void append_u64_le(std::vector<uint8_t>& buf, uint64_t v) {
    append_u32_le(buf, static_cast<uint32_t>(v & 0xFFFFFFFFu));
    append_u32_le(buf, static_cast<uint32_t>(v >> 32));
}

inline std::string bytes_to_hex(const uint8_t* data, size_t len) {
    static constexpr char kHex[] = "0123456789abcdef";
    std::string out;
    out.resize(len * 2);
    for (size_t i = 0; i < len; ++i) {
        out[2 * i] = kHex[data[i] >> 4];
        out[2 * i + 1] = kHex[data[i] & 0x0Fu];
    }
    return out;
}

inline std::string trim_ascii(std::string_view sv) {
    size_t b = 0;
    while (b < sv.size() && std::isspace(static_cast<unsigned char>(sv[b]))) ++b;
    size_t e = sv.size();
    while (e > b && std::isspace(static_cast<unsigned char>(sv[e - 1]))) --e;
    return std::string(sv.substr(b, e - b));
}

inline std::string strip_quotes(std::string_view sv) {
    size_t b = 0;
    size_t e = sv.size();
    while (b < e && sv[b] == '"') ++b;
    while (e > b && sv[e - 1] == '"') --e;
    return std::string(sv.substr(b, e - b));
}

bool read_all_bytes(const fs::path& path, std::vector<uint8_t>& out, std::string& err) {
    int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        err = "open(" + path.string() + "): " + std::strerror(errno);
        return false;
    }
    struct stat st {};
    if (::fstat(fd, &st) != 0) {
        err = "fstat(" + path.string() + "): " + std::strerror(errno);
        ::close(fd);
        return false;
    }
    out.clear();
    if (st.st_size > 0) {
        out.resize(static_cast<size_t>(st.st_size));
        size_t done = 0;
        while (done < out.size()) {
            ssize_t n = ::read(fd, out.data() + done, out.size() - done);
            if (n < 0) {
                if (errno == EINTR) continue;
                err = "read(" + path.string() + "): " + std::strerror(errno);
                ::close(fd);
                return false;
            }
            if (n == 0) {
                out.resize(done);
                break;
            }
            done += static_cast<size_t>(n);
        }
    }
    ::close(fd);
    return true;
}

bool read_all_text(const fs::path& path, std::string& out, std::string& err) {
    std::vector<uint8_t> bytes;
    if (!read_all_bytes(path, bytes, err)) return false;
    out.assign(reinterpret_cast<const char*>(bytes.data()), bytes.size());
    return true;
}

bool write_all_fd(int fd, const uint8_t* data, size_t len, std::string& err) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = ::write(fd, data + done, std::min<size_t>(len - done, 1u << 20));
        if (n < 0) {
            if (errno == EINTR) continue;
            err = std::string("write: ") + std::strerror(errno);
            return false;
        }
        done += static_cast<size_t>(n);
    }
    return true;
}

bool pwrite_all_fd(int fd, const uint8_t* data, size_t len, uint64_t offset, std::string& err) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = ::pwrite(fd, data + done, std::min<size_t>(len - done, 1u << 20),
                             static_cast<off_t>(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            err = std::string("pwrite: ") + std::strerror(errno);
            return false;
        }
        done += static_cast<size_t>(n);
    }
    return true;
}

bool pread_exact_fd(int fd, uint64_t offset, uint8_t* dst, size_t len, std::string& err) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = ::pread(fd, dst + done, len - done, static_cast<off_t>(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            err = std::string("pread: ") + std::strerror(errno);
            return false;
        }
        if (n == 0) {
            err = "short read at offset " + std::to_string(offset + done);
            return false;
        }
        done += static_cast<size_t>(n);
    }
    return true;
}

bool ensure_dirs(const fs::path& dir, std::string& err) {
    std::error_code ec;
    fs::create_directories(dir, ec);
    if (ec) {
        err = "mkdir(" + dir.string() + "): " + ec.message();
        return false;
    }
    return true;
}

bool write_file_bytes(const fs::path& path, const uint8_t* data, size_t len, mode_t mode, std::string& err) {
    if (path.has_parent_path() && !ensure_dirs(path.parent_path(), err)) return false;
    fs::path tmp = path;
    tmp += ".tmp." + std::to_string(::getpid());
    int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode);
    if (fd < 0) {
        err = "open(" + tmp.string() + "): " + std::strerror(errno);
        return false;
    }
    bool ok = write_all_fd(fd, data, len, err);
    if (ok && ::fchmod(fd, mode) != 0) {
        err = "fchmod(" + tmp.string() + "): " + std::strerror(errno);
        ok = false;
    }
    if (::close(fd) != 0 && ok) {
        err = "close(" + tmp.string() + "): " + std::strerror(errno);
        ok = false;
    }
    if (!ok) {
        ::unlink(tmp.c_str());
        return false;
    }
    if (::rename(tmp.c_str(), path.c_str()) != 0) {
        err = "rename(" + tmp.string() + " -> " + path.string() + "): " + std::strerror(errno);
        ::unlink(tmp.c_str());
        return false;
    }
    return true;
}

bool write_file_text(const fs::path& path, std::string_view text, mode_t mode, std::string& err) {
    return write_file_bytes(path, reinterpret_cast<const uint8_t*>(text.data()), text.size(), mode, err);
}

bool copy_file_with_mode(const fs::path& src, const fs::path& dst, std::optional<mode_t> mode_override, std::string& err) {
    struct stat st {};
    if (::lstat(src.c_str(), &st) != 0) {
        err = "lstat(" + src.string() + "): " + std::strerror(errno);
        return false;
    }
    if (dst.has_parent_path() && !ensure_dirs(dst.parent_path(), err)) return false;

    if (S_ISLNK(st.st_mode)) {
        std::vector<char> target(4096);
        ssize_t n = ::readlink(src.c_str(), target.data(), target.size() - 1);
        if (n < 0) {
            err = "readlink(" + src.string() + "): " + std::strerror(errno);
            return false;
        }
        target[static_cast<size_t>(n)] = '\0';
        ::unlink(dst.c_str());
        if (::symlink(target.data(), dst.c_str()) != 0) {
            err = "symlink(" + dst.string() + "): " + std::strerror(errno);
            return false;
        }
        return true;
    }

    int in_fd = ::open(src.c_str(), O_RDONLY | O_CLOEXEC);
    if (in_fd < 0) {
        err = "open(" + src.string() + "): " + std::strerror(errno);
        return false;
    }
    mode_t mode = mode_override.value_or(st.st_mode & 07777);
    fs::path tmp = dst;
    tmp += ".tmp." + std::to_string(::getpid());
    int out_fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode);
    if (out_fd < 0) {
        err = "open(" + tmp.string() + "): " + std::strerror(errno);
        ::close(in_fd);
        return false;
    }

    std::vector<uint8_t> buf(1u << 18);
    bool ok = true;
    while (ok) {
        ssize_t n = ::read(in_fd, buf.data(), buf.size());
        if (n < 0) {
            if (errno == EINTR) continue;
            err = "read(" + src.string() + "): " + std::strerror(errno);
            ok = false;
            break;
        }
        if (n == 0) break;
        ok = write_all_fd(out_fd, buf.data(), static_cast<size_t>(n), err);
    }
    if (ok && ::fchmod(out_fd, mode) != 0) {
        err = "fchmod(" + tmp.string() + "): " + std::strerror(errno);
        ok = false;
    }
    ::close(in_fd);
    if (::close(out_fd) != 0 && ok) {
        err = "close(" + tmp.string() + "): " + std::strerror(errno);
        ok = false;
    }
    if (!ok) {
        ::unlink(tmp.c_str());
        return false;
    }
    if (::rename(tmp.c_str(), dst.c_str()) != 0) {
        err = "rename(" + tmp.string() + " -> " + dst.string() + "): " + std::strerror(errno);
        ::unlink(tmp.c_str());
        return false;
    }
    return true;
}

bool copy_tree_overwrite(const fs::path& src_dir, const fs::path& dst_dir, std::string& err) {
    if (!ensure_dirs(dst_dir, err)) return false;
    std::error_code ec;
    for (const auto& entry : fs::recursive_directory_iterator(src_dir, ec)) {
        if (ec) {
            err = "iterate(" + src_dir.string() + "): " + ec.message();
            return false;
        }
        fs::path rel = fs::relative(entry.path(), src_dir, ec);
        if (ec) {
            err = "relative(" + entry.path().string() + "): " + ec.message();
            return false;
        }
        fs::path target = dst_dir / rel;
        struct stat st {};
        if (::lstat(entry.path().c_str(), &st) != 0) {
            err = "lstat(" + entry.path().string() + "): " + std::strerror(errno);
            return false;
        }
        if (S_ISDIR(st.st_mode)) {
            if (!ensure_dirs(target, err)) return false;
        } else if (S_ISREG(st.st_mode) || S_ISLNK(st.st_mode)) {
            if (!copy_file_with_mode(entry.path(), target, std::nullopt, err)) return false;
        }
    }
    return true;
}

bool ensure_symlink(const fs::path& link_path, std::string_view target, std::string& err) {
    struct stat st {};
    if (::lstat(link_path.c_str(), &st) == 0) {
        if (S_ISLNK(st.st_mode)) {
            std::vector<char> cur(4096);
            ssize_t n = ::readlink(link_path.c_str(), cur.data(), cur.size() - 1);
            if (n >= 0 && std::string_view(cur.data(), static_cast<size_t>(n)) == target) {
                return true;
            }
            ::unlink(link_path.c_str());
        } else if (S_ISREG(st.st_mode)) {
            ::unlink(link_path.c_str());
        } else {
            return true;
        }
    }
    if (link_path.has_parent_path() && !ensure_dirs(link_path.parent_path(), err)) return false;
    if (::symlink(std::string(target).c_str(), link_path.c_str()) != 0) {
        err = "symlink(" + link_path.string() + " -> " + std::string(target) + "): " + std::strerror(errno);
        return false;
    }
    return true;
}

bool is_all_zero(const uint8_t* p, size_t n) {
    size_t i = 0;
    while (i + 8 <= n) {
        uint64_t v = 0;
        std::memcpy(&v, p + i, 8);
        if (v != 0) return false;
        i += 8;
    }
    while (i < n) {
        if (p[i++] != 0) return false;
    }
    return true;
}

std::string openssl_last_error() {
    unsigned long code = ERR_get_error();
    if (code == 0) return "OpenSSL error";
    char buf[256];
    ERR_error_string_n(code, buf, sizeof(buf));
    return std::string(buf);
}

std::string utc_now_iso8601() {
    std::time_t now = std::time(nullptr);
    struct tm tm_utc {};
    gmtime_r(&now, &tm_utc);
    char buf[64];
    std::strftime(buf, sizeof(buf), "%Y-%m-%dT%H:%M:%SZ", &tm_utc);
    return std::string(buf);
}

bool path_exists_no_follow(const fs::path& p) {
    struct stat st {};
    return ::lstat(p.c_str(), &st) == 0;
}

std::string phase_for_partition(std::string_view name) {
    if (name == "system") return "unpack_system";
    if (name == "vendor") return "unpack_vendor";
    if (name == "sys_prod") return "unpack_sys_prod";
    if (name == "chip_prod") return "unpack_chip_prod";
    if (name == "cust") return "unpack_cust";
    if (name.rfind("updater_ramdisk", 0) == 0) return "unpack_recovery";
    return "inspect";
}

bool run_subprocess_capture(const std::vector<std::string>& args,
                            int& exit_code,
                            std::string& combined_output,
                            std::string& err) {
    int pipefd[2];
    if (::pipe(pipefd) != 0) {
        err = std::string("pipe: ") + std::strerror(errno);
        return false;
    }
    pid_t pid = ::fork();
    if (pid < 0) {
        err = std::string("fork: ") + std::strerror(errno);
        ::close(pipefd[0]);
        ::close(pipefd[1]);
        return false;
    }
    if (pid == 0) {
        ::close(pipefd[0]);
        ::dup2(pipefd[1], STDOUT_FILENO);
        ::dup2(pipefd[1], STDERR_FILENO);
        ::close(pipefd[1]);
        std::vector<char*> argv;
        argv.reserve(args.size() + 1);
        for (const auto& s : args) argv.push_back(const_cast<char*>(s.c_str()));
        argv.push_back(nullptr);
        ::execv(argv[0], argv.data());
        _exit(127);
    }
    ::close(pipefd[1]);
    combined_output.clear();
    char buf[4096];
    while (true) {
        ssize_t n = ::read(pipefd[0], buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        combined_output.append(buf, static_cast<size_t>(n));
    }
    ::close(pipefd[0]);
    int status = 0;
    while (::waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            err = std::string("waitpid: ") + std::strerror(errno);
            return false;
        }
    }
    if (WIFEXITED(status)) {
        exit_code = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        exit_code = 128 + WTERMSIG(status);
    } else {
        exit_code = 1;
    }
    return true;
}

bool inflate_raw_deflate_buffer(const uint8_t* src, size_t src_len, size_t max_out,
                                std::vector<uint8_t>& out, std::string& err) {
    z_stream zs {};
    if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
        err = "inflateInit2 failed";
        return false;
    }
    out.clear();
    zs.next_in = const_cast<Bytef*>(src);
    zs.avail_in = static_cast<uInt>(src_len);
    std::vector<uint8_t> chunk(16384);
    int ret = Z_OK;
    while (ret != Z_STREAM_END) {
        zs.next_out = chunk.data();
        zs.avail_out = static_cast<uInt>(chunk.size());
        ret = inflate(&zs, Z_NO_FLUSH);
        if (ret != Z_OK && ret != Z_STREAM_END) {
            inflateEnd(&zs);
            err = "zlib raw inflate failed (code " + std::to_string(ret) + ")";
            return false;
        }
        size_t got = chunk.size() - zs.avail_out;
        if (out.size() + got > max_out) {
            inflateEnd(&zs);
            err = "inflated metadata entry exceeded limit";
            return false;
        }
        out.insert(out.end(), chunk.data(), chunk.data() + got);
        if (ret == Z_OK && zs.avail_in == 0 && got == 0) {
            inflateEnd(&zs);
            err = "truncated deflate stream";
            return false;
        }
    }
    inflateEnd(&zs);
    return true;
}

bool set_x509_ext(X509* issuer, X509* subject, int nid, const char* value, std::string& err) {
    X509V3_CTX ctx;
    X509V3_set_ctx_nodb(&ctx);
    X509V3_set_ctx(&ctx, issuer, subject, nullptr, nullptr, 0);
    X509_EXTENSION* ext = X509V3_EXT_conf_nid(nullptr, &ctx, nid, value);
    if (!ext) {
        err = "X509V3_EXT_conf_nid failed: " + openssl_last_error();
        return false;
    }
    int rc = X509_add_ext(subject, ext, -1);
    X509_EXTENSION_free(ext);
    if (rc != 1) {
        err = "X509_add_ext failed: " + openssl_last_error();
        return false;
    }
    return true;
}

bool set_random_serial(X509* cert, std::string& err) {
    uint8_t serial_bytes[16];
    if (RAND_bytes(serial_bytes, sizeof(serial_bytes)) != 1) {
        err = "RAND_bytes failed: " + openssl_last_error();
        return false;
    }
    serial_bytes[0] &= 0x7Fu;
    if (serial_bytes[0] == 0) serial_bytes[0] = 0x01;
    BIGNUM* bn = BN_bin2bn(serial_bytes, sizeof(serial_bytes), nullptr);
    if (!bn) {
        err = "BN_bin2bn failed";
        return false;
    }
    ASN1_INTEGER* ai = BN_to_ASN1_INTEGER(bn, X509_get_serialNumber(cert));
    BN_free(bn);
    if (!ai) {
        err = "BN_to_ASN1_INTEGER failed";
        return false;
    }
    return true;
}

X509* create_signed_cert(EVP_PKEY* subject_key,
                         EVP_PKEY* issuer_key,
                         X509* issuer_cert,  // nullptr => self-signed root
                         const char* org,
                         const char* cn,
                         long days,
                         const EVP_MD* md,
                         std::string& err) {
    X509* cert = X509_new();
    if (!cert) {
        err = "X509_new failed";
        return nullptr;
    }
    bool ok = (X509_set_version(cert, 2) == 1) &&
              set_random_serial(cert, err) &&
              (X509_gmtime_adj(X509_getm_notBefore(cert), -86400L) != nullptr) &&
              (X509_gmtime_adj(X509_getm_notAfter(cert), days * 86400L) != nullptr) &&
              (X509_set_pubkey(cert, subject_key) == 1);
    if (ok) {
        X509_NAME* name = X509_get_subject_name(cert);
        ok = (X509_NAME_add_entry_by_txt(name, "O", MBSTRING_UTF8,
                                         reinterpret_cast<const unsigned char*>(org), -1, -1, 0) == 1) &&
             (X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_UTF8,
                                         reinterpret_cast<const unsigned char*>(cn), -1, -1, 0) == 1);
    }
    if (ok) {
        X509_NAME* iname = issuer_cert ? X509_get_subject_name(issuer_cert) : X509_get_subject_name(cert);
        ok = (X509_set_issuer_name(cert, iname) == 1);
    }
    X509* ctx_issuer = issuer_cert ? issuer_cert : cert;
    if (ok) ok = set_x509_ext(ctx_issuer, cert, NID_basic_constraints, "critical,CA:TRUE", err);
    if (ok) ok = set_x509_ext(ctx_issuer, cert, NID_key_usage, "critical,keyCertSign,cRLSign", err);
    if (ok) ok = set_x509_ext(ctx_issuer, cert, NID_subject_key_identifier, "hash", err);
    if (ok && issuer_cert != nullptr) {
        ok = set_x509_ext(ctx_issuer, cert, NID_authority_key_identifier, "keyid", err);
    }
    if (ok && X509_sign(cert, issuer_key, md) <= 0) {
        err = "X509_sign failed: " + openssl_last_error();
        ok = false;
    }
    if (!ok) {
        if (err.empty()) err = "create_signed_cert failed: " + openssl_last_error();
        X509_free(cert);
        return nullptr;
    }
    return cert;
}

bool write_cert_der(X509* cert, const fs::path& dst, std::string& err) {
    int len = i2d_X509(cert, nullptr);
    if (len <= 0) {
        err = "i2d_X509 sizing failed: " + openssl_last_error();
        return false;
    }
    std::vector<uint8_t> der(static_cast<size_t>(len));
    unsigned char* p = der.data();
    if (i2d_X509(cert, &p) != len) {
        err = "i2d_X509 encode failed: " + openssl_last_error();
        return false;
    }
    return write_file_bytes(dst, der.data(), der.size(), 0644, err);
}

bool write_traditional_key_der(EVP_PKEY* pkey, const fs::path& dst, std::string& err) {
    OSSL_ENCODER_CTX* ectx = OSSL_ENCODER_CTX_new_for_pkey(
        pkey,
        OSSL_KEYMGMT_SELECT_KEYPAIR | OSSL_KEYMGMT_SELECT_DOMAIN_PARAMETERS,
        "DER",
        "type-specific",
        nullptr);
    if (!ectx) {
        err = "OSSL_ENCODER_CTX_new_for_pkey failed: " + openssl_last_error();
        return false;
    }
    unsigned char* pdata = nullptr;
    size_t pdata_len = 0;
    int rc = OSSL_ENCODER_to_data(ectx, &pdata, &pdata_len);
    OSSL_ENCODER_CTX_free(ectx);
    if (rc != 1 || !pdata || pdata_len == 0) {
        OPENSSL_free(pdata);
        err = "OSSL_ENCODER_to_data failed: " + openssl_last_error();
        return false;
    }
    bool ok = write_file_bytes(dst, pdata, pdata_len, 0644, err);
    OPENSSL_free(pdata);
    return ok;
}

bool check_elf64_aarch64(const fs::path& path, std::string& detail) {
    int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        detail = "missing";
        return false;
    }
    uint8_t hdr[20];
    ssize_t n = ::read(fd, hdr, sizeof(hdr));
    ::close(fd);
    if (n != static_cast<ssize_t>(sizeof(hdr))) {
        detail = "truncated ELF header";
        return false;
    }
    if (read_u32_le(hdr) != kElfMagic) {
        detail = "not an ELF binary";
        return false;
    }
    uint8_t ei_class = hdr[4];
    uint16_t e_machine = read_u16_le(hdr + 18);
    if (ei_class != 2 || e_machine != 183) {
        detail = "unexpected ELF class=" + std::to_string(ei_class) +
                 " machine=" + std::to_string(e_machine);
        return false;
    }
    detail = "ELF64 AArch64";
    return true;
}

}  // namespace

// ---- Structured serial protocol ----

std::string format_progress_line(std::string_view phase, int percent, std::string_view detail) {
    int clamped = std::clamp(percent, 0, 100);
    std::string out = "MACMONY_MAINT_PROGRESS {\"phase\":\"";
    out += json_escape(phase);
    out += "\",\"percent\":";
    out += std::to_string(clamped);
    out += ",\"detail\":\"";
    out += json_escape(detail);
    out += "\"}";
    return out;
}

std::string format_result_line(const ResultFields& fields) {
    std::string out = "MACMONY_MAINT_RESULT {\"ok\":";
    out += fields.ok ? "true" : "false";
    out += ",\"op\":\"";
    out += json_escape(fields.op);
    out += "\"";
    if (fields.runtime_version.has_value()) {
        out += ",\"runtime_version\":\"";
        out += json_escape(*fields.runtime_version);
        out += "\"";
    }
    if (fields.trimmed_bytes.has_value()) {
        out += ",\"trimmed_bytes\":";
        out += std::to_string(*fields.trimmed_bytes);
    }
    if (fields.firmware_version.has_value()) {
        out += ",\"firmware_version\":\"";
        out += json_escape(*fields.firmware_version);
        out += "\"";
    }
    if (fields.firmware_version_code.has_value()) {
        out += ",\"firmware_version_code\":\"";
        out += json_escape(*fields.firmware_version_code);
        out += "\"";
    }
    if (fields.model.has_value()) {
        out += ",\"model\":\"";
        out += json_escape(*fields.model);
        out += "\"";
    }
    out += ",\"error\":\"";
    out += json_escape(fields.error);
    out += "\"}";
    return out;
}

std::string format_result_line(bool ok, std::string_view op, std::string_view runtime_version, std::string_view error) {
    ResultFields fields;
    fields.ok = ok;
    fields.op = std::string(op);
    fields.runtime_version = std::string(runtime_version);
    fields.error = std::string(error);
    return format_result_line(fields);
}

void emit_progress(std::string_view phase, int percent, std::string_view detail) {
    std::string line = format_progress_line(phase, percent, detail);
    std::fwrite(line.data(), 1, line.size(), stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
}

void emit_result(const ResultFields& fields) {
    std::string line = format_result_line(fields);
    std::fwrite(line.data(), 1, line.size(), stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
}

void emit_result(bool ok, std::string_view op, std::string_view runtime_version, std::string_view error) {
    std::string line = format_result_line(ok, op, runtime_version, error);
    std::fwrite(line.data(), 1, line.size(), stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
}

bool write_operation_metadata(const fs::path& path, const OperationMetadata& meta, std::string& err) {
    JsonValue doc = JsonValue::make_object();
    doc.set("runtime_version", meta.runtime_version);
    doc.set("firmware_version", meta.firmware_version);
    doc.set("firmware_version_code", meta.firmware_version_code);
    doc.set("model", meta.model);
    return write_file_text(path, doc.dump(-1, true) + "\n", 0644, err);
}

bool read_operation_metadata(const fs::path& path, OperationMetadata& out, std::string& err) {
    out = OperationMetadata{};
    std::string text;
    if (!read_all_text(path, text, err)) return false;
    JsonValue doc;
    if (!parse_json(text, doc, err) || !doc.is_object()) {
        err = "invalid operation metadata JSON";
        return false;
    }
    if (const auto* v = doc.find("runtime_version"); v && v->is_string()) out.runtime_version = v->as_string();
    if (const auto* v = doc.find("firmware_version"); v && v->is_string()) out.firmware_version = v->as_string();
    if (const auto* v = doc.find("firmware_version_code"); v && v->is_string()) out.firmware_version_code = v->as_string();
    if (const auto* v = doc.find("model"); v && v->is_string()) out.model = v->as_string();
    return true;
}

bool parse_fstrim_output(std::string_view output, uint64_t& trimmed_bytes_out, std::string& err) {
    auto extract_from_line = [](std::string_view line, bool require_trimmed, uint64_t& out) -> bool {
        static constexpr std::string_view kBytes = "bytes";
        size_t search_end = line.size();
        while (search_end >= kBytes.size()) {
            size_t pos = line.rfind(kBytes, search_end - kBytes.size());
            if (pos == std::string_view::npos) break;

            size_t after = pos + kBytes.size();
            bool right_ok = (after == line.size()) ||
                            std::isspace(static_cast<unsigned char>(line[after])) ||
                            line[after] == ')' || line[after] == ',' || line[after] == '.';
            if (right_ok && require_trimmed) {
                if (line.find("trimmed", after) == std::string_view::npos) {
                    right_ok = false;
                }
            }
            if (right_ok && pos > 0) {
                size_t ws = pos;
                while (ws > 0 && (line[ws - 1] == ' ' || line[ws - 1] == '\t')) --ws;
                if (ws < pos && ws > 0 && std::isdigit(static_cast<unsigned char>(line[ws - 1]))) {
                    size_t d_end = ws;
                    size_t d_start = d_end;
                    while (d_start > 0 && std::isdigit(static_cast<unsigned char>(line[d_start - 1]))) {
                        --d_start;
                    }
                    bool left_ok = (d_start == 0);
                    if (!left_ok) {
                        unsigned char prev = static_cast<unsigned char>(line[d_start - 1]);
                        left_ok = std::isspace(prev) || prev == '(' || prev == ':' || prev == '=' ||
                                  prev == ',' || prev == '[';
                    }
                    if (left_ok) {
                        std::string num_str(line.substr(d_start, d_end - d_start));
                        char* endp = nullptr;
                        errno = 0;
                        unsigned long long v = std::strtoull(num_str.c_str(), &endp, 10);
                        if (errno == 0 && endp && *endp == '\0') {
                            out = static_cast<uint64_t>(v);
                            return true;
                        }
                    }
                }
            }
            if (pos == 0) break;
            search_end = pos;
        }
        return false;
    };

    std::vector<std::string_view> lines;
    size_t start = 0;
    while (start <= output.size()) {
        size_t nl = output.find('\n', start);
        if (nl == std::string_view::npos) nl = output.size();
        std::string_view ln = output.substr(start, nl - start);
        if (!ln.empty() && ln.back() == '\r') ln.remove_suffix(1);
        if (!ln.empty()) lines.push_back(ln);
        if (nl == output.size()) break;
        start = nl + 1;
    }

    for (bool req_trimmed : {true, false}) {
        for (auto it = lines.rbegin(); it != lines.rend(); ++it) {
            uint64_t parsed = 0;
            if (extract_from_line(*it, req_trimmed, parsed)) {
                trimmed_bytes_out = parsed;
                return true;
            }
        }
    }

    err = "unable to parse trimmed byte count from fstrim output";
    return false;
}

// ---- SHA-256 ----

Sha256::Sha256() {
    EVP_MD_CTX* ctx = EVP_MD_CTX_new();
    if (!ctx || EVP_DigestInit_ex(ctx, EVP_sha256(), nullptr) != 1) {
        if (ctx) EVP_MD_CTX_free(ctx);
        std::abort();
    }
    ctx_ = ctx;
}

Sha256::~Sha256() {
    if (ctx_) EVP_MD_CTX_free(static_cast<EVP_MD_CTX*>(ctx_));
}

void Sha256::update(const uint8_t* data, size_t len) {
    if (len == 0) return;
    if (EVP_DigestUpdate(static_cast<EVP_MD_CTX*>(ctx_), data, len) != 1) {
        std::abort();
    }
}

std::string Sha256::final_hex() {
    uint8_t digest[EVP_MAX_MD_SIZE];
    unsigned int dlen = 0;
    if (EVP_DigestFinal_ex(static_cast<EVP_MD_CTX*>(ctx_), digest, &dlen) != 1) {
        std::abort();
    }
    return bytes_to_hex(digest, dlen);
}

std::string sha256_bytes_hex(const uint8_t* data, size_t len) {
    Sha256 h;
    h.update(data, len);
    return h.final_hex();
}

bool sha256_file_hex(const fs::path& path, std::string& out_hex, uint64_t* out_size, std::string& err) {
    int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        err = "open(" + path.string() + "): " + std::strerror(errno);
        return false;
    }
    Sha256 h;
    std::vector<uint8_t> buf(1u << 18);
    uint64_t total = 0;
    while (true) {
        ssize_t n = ::read(fd, buf.data(), buf.size());
        if (n < 0) {
            if (errno == EINTR) continue;
            err = "read(" + path.string() + "): " + std::strerror(errno);
            ::close(fd);
            return false;
        }
        if (n == 0) break;
        h.update(buf.data(), static_cast<size_t>(n));
        total += static_cast<uint64_t>(n);
    }
    ::close(fd);
    out_hex = h.final_hex();
    if (out_size) *out_size = total;
    return true;
}

// ---- Config & manifest ----

bool is_safe_filename(std::string_view name) {
    if (name.empty() || name.size() > 255 || name == "." || name == "..") return false;
    for (unsigned char c : name) {
        if (c == '/' || c == '\\' || c < 0x20 || c == 0x7F) return false;
    }
    return true;
}

bool is_safe_ext4_label(std::string_view label) {
    if (label.empty() || label.size() > 16) return false;
    for (unsigned char c : label) {
        if (!(std::isalnum(c) || c == '-' || c == '_' || c == '.')) return false;
    }
    return true;
}

bool is_safe_zone(std::string_view zone) {
    if (zone.empty() || zone.size() > 64) return false;
    for (unsigned char c : zone) {
        if (!(std::isalnum(c) || c == '/' || c == '_' || c == '-' || c == '+' || c == '.')) return false;
    }
    return true;
}

bool load_maint_config(const fs::path& path, MaintConfig& out, std::string& err) {
    out = MaintConfig{};
    if (!path_exists_no_follow(path)) return true;
    std::string text;
    if (!read_all_text(path, text, err)) return false;
    JsonValue doc;
    if (!parse_json(text, doc, err)) {
        err = "invalid maint_config.json: " + err;
        return false;
    }
    if (!doc.is_object()) {
        err = "maint_config.json root must be an object";
        return false;
    }
    if (const auto* v = doc.find("zip_filename"); v && v->is_string() && !v->as_string().empty()) {
        if (!is_safe_filename(v->as_string())) {
            err = "unsafe zip_filename in maint_config.json";
            return false;
        }
        out.zip_filename = v->as_string();
    }
    if (const auto* v = doc.find("serial"); v && v->is_string()) {
        if (!v->as_string().empty() && !validate_serial(v->as_string())) {
            err = "invalid serial in maint_config.json";
            return false;
        }
        out.serial = v->as_string();
    }
    if (const auto* v = doc.find("zone"); v && v->is_string() && !v->as_string().empty()) {
        if (!is_safe_zone(v->as_string())) {
            err = "invalid zone in maint_config.json";
            return false;
        }
        out.zone = v->as_string();
    }
    if (const auto* v = doc.find("include_llm"); v && v->is_bool()) {
        out.include_llm = v->as_bool();
    }
    if (const auto* v = doc.find("label"); v && v->is_string() && !v->as_string().empty()) {
        if (!is_safe_ext4_label(v->as_string())) {
            err = "invalid ext4 label in maint_config.json";
            return false;
        }
        out.label = v->as_string();
    }
    return true;
}

bool load_runtime_manifest(const fs::path& path, RuntimeManifest& out, std::string& err) {
    out = RuntimeManifest{};
    std::string text;
    if (!read_all_text(path, text, err)) return false;
    JsonValue doc;
    if (!parse_json(text, doc, err)) {
        err = "invalid runtime-manifest.json: " + err;
        return false;
    }
    if (!doc.is_object()) {
        err = "runtime-manifest.json root must be an object";
        return false;
    }
    if (const auto* v = doc.find("schemaVersion"); v && v->is_int()) out.schema_version = static_cast<int>(v->as_int());
    if (const auto* v = doc.find("runtimeVersion"); v && v->is_string()) out.runtime_version = v->as_string();
    if (const auto* v = doc.find("payloadSha256"); v && v->is_string()) out.payload_sha256 = v->as_string();
    if (const auto* v = doc.find("payloadBytes"); v && v->is_int() && v->as_int() >= 0) {
        out.payload_bytes = static_cast<uint64_t>(v->as_int());
    }
    if (const auto* v = doc.find("kernelSha256"); v && v->is_string()) out.kernel_sha256 = v->as_string();
    if (const auto* v = doc.find("initramfsSha256"); v && v->is_string()) out.initramfs_sha256 = v->as_string();
    if (const auto* v = doc.find("maintenanceInitramfsSha256"); v && v->is_string()) {
        out.maintenance_initramfs_sha256 = v->as_string();
    }
    if (const auto* v = doc.find("builtAt"); v && v->is_string()) out.built_at = v->as_string();
    return true;
}

// ---- ZIP64 + update.bin TLV ----

std::string format_version_code(std::string_view code) {
    std::string c = trim_ascii(code);
    if (c.size() == 8 && std::all_of(c.begin(), c.end(), [](unsigned char ch) { return std::isdigit(ch) != 0; })) {
        int a = std::stoi(c.substr(1, 2));
        int b = std::stoi(c.substr(3, 1));
        int d = std::stoi(c.substr(4, 1));
        int e = std::stoi(c.substr(5, 3));
        return std::to_string(a) + "." + std::to_string(b) + "." + std::to_string(d) + "." + std::to_string(e);
    }
    return c;
}

bool look_zip_file(const fs::path& zip_path, PackInfo& out, std::string& err) {
    out = PackInfo{};
    int fd = ::open(zip_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        err = "open(" + zip_path.string() + "): " + std::strerror(errno);
        return false;
    }
    struct stat st {};
    if (::fstat(fd, &st) != 0 || st.st_size < 22) {
        err = "not a valid ZIP archive (file too small)";
        ::close(fd);
        return false;
    }
    uint64_t file_size = static_cast<uint64_t>(st.st_size);
    size_t tail_len = static_cast<size_t>(std::min<uint64_t>(file_size, 70000));
    std::vector<uint8_t> tail(tail_len);
    if (!pread_exact_fd(fd, file_size - tail_len, tail.data(), tail_len, err)) {
        ::close(fd);
        return false;
    }

    int64_t eocd = -1;
    for (int64_t i = static_cast<int64_t>(tail_len) - 22; i >= 0; --i) {
        if (read_u32_le(tail.data() + i) == 0x06054B50u) {
            uint16_t comment_len = read_u16_le(tail.data() + i + 20);
            if (static_cast<size_t>(i) + 22u + comment_len == tail_len) {
                eocd = i;
                break;
            }
        }
    }
    if (eocd < 0) {
        err = "not a valid ZIP archive (EOCD signature not found)";
        ::close(fd);
        return false;
    }

    uint64_t count = read_u16_le(tail.data() + eocd + 10);
    uint64_t cd_size = read_u32_le(tail.data() + eocd + 12);
    uint64_t cd_offset = read_u32_le(tail.data() + eocd + 16);

    if (count == 0xFFFFu || cd_size == 0xFFFFFFFFu || cd_offset == 0xFFFFFFFFu) {
        if (eocd < 20 || read_u32_le(tail.data() + eocd - 20) != 0x07064B50u) {
            err = "ZIP64 EOCD locator missing";
            ::close(fd);
            return false;
        }
        uint64_t z64_off = read_u64_le(tail.data() + eocd - 12);
        if (z64_off > file_size || file_size - z64_off < 56) {
            err = "ZIP64 EOCD offset out of range";
            ::close(fd);
            return false;
        }
        uint8_t z64[56];
        if (!pread_exact_fd(fd, z64_off, z64, sizeof(z64), err)) {
            ::close(fd);
            return false;
        }
        if (read_u32_le(z64) != 0x06064B50u) {
            err = "ZIP64 EOCD record signature invalid";
            ::close(fd);
            return false;
        }
        count = read_u64_le(z64 + 32);
        cd_size = read_u64_le(z64 + 40);
        cd_offset = read_u64_le(z64 + 48);
    }

    if (cd_size > (1u << 20) || count > 1000 || cd_offset > file_size || cd_size > file_size - cd_offset) {
        err = "ZIP central directory bounds are out of range";
        ::close(fd);
        return false;
    }

    std::vector<uint8_t> cd(static_cast<size_t>(cd_size));
    if (!pread_exact_fd(fd, cd_offset, cd.data(), cd.size(), err)) {
        ::close(fd);
        return false;
    }

    size_t pos = 0;
    std::string info_text;
    bool have_update_bin = false;

    for (uint64_t idx = 0; idx < count; ++idx) {
        if (pos + 46 > cd.size() || read_u32_le(cd.data() + pos) != 0x02014B50u) {
            err = "damaged ZIP central directory entry";
            ::close(fd);
            return false;
        }
        uint16_t method = read_u16_le(cd.data() + pos + 10);
        uint64_t packed = read_u32_le(cd.data() + pos + 20);
        uint64_t plain = read_u32_le(cd.data() + pos + 24);
        uint16_t name_len = read_u16_le(cd.data() + pos + 28);
        uint16_t extra_len = read_u16_le(cd.data() + pos + 30);
        uint16_t comment_len = read_u16_le(cd.data() + pos + 32);
        uint64_t local_off = read_u32_le(cd.data() + pos + 42);

        if (pos + 46u + name_len + extra_len + comment_len > cd.size()) {
            err = "truncated ZIP central directory entry";
            ::close(fd);
            return false;
        }
        std::string name(reinterpret_cast<const char*>(cd.data() + pos + 46), name_len);
        size_t ex_pos = pos + 46u + name_len;
        size_t ex_end = ex_pos + extra_len;
        while (ex_pos + 4 <= ex_end) {
            uint16_t ex_id = read_u16_le(cd.data() + ex_pos);
            uint16_t ex_sz = read_u16_le(cd.data() + ex_pos + 2);
            if (ex_pos + 4u + ex_sz > ex_end) break;
            if (ex_id == 1) {
                size_t q = ex_pos + 4;
                size_t q_end = q + ex_sz;
                if (plain == 0xFFFFFFFFu && q + 8 <= q_end) {
                    plain = read_u64_le(cd.data() + q);
                    q += 8;
                }
                if (packed == 0xFFFFFFFFu && q + 8 <= q_end) {
                    packed = read_u64_le(cd.data() + q);
                    q += 8;
                }
                if (local_off == 0xFFFFFFFFu && q + 8 <= q_end) {
                    local_off = read_u64_le(cd.data() + q);
                }
            }
            ex_pos += 4u + ex_sz;
        }
        pos = ex_end + comment_len;

        if (name == "update.bin" || name == "package_info" || name == "packageinfo.mbn") {
            if (local_off > file_size || file_size - local_off < 30) {
                err = "local header offset out of range for " + name;
                ::close(fd);
                return false;
            }
            uint8_t lh[30];
            if (!pread_exact_fd(fd, local_off, lh, sizeof(lh), err)) {
                ::close(fd);
                return false;
            }
            if (read_u32_le(lh) != 0x04034B50u) {
                err = "damaged local file header for " + name;
                ::close(fd);
                return false;
            }
            uint16_t lh_nl = read_u16_le(lh + 26);
            uint16_t lh_el = read_u16_le(lh + 28);
            uint64_t body_off = local_off + 30u + lh_nl + lh_el;
            if (body_off > file_size || packed > file_size - body_off) {
                err = "ZIP entry " + name + " extends past EOF";
                ::close(fd);
                return false;
            }
            if (name == "update.bin") {
                if (method != 8) {
                    err = "unsupported compression method " + std::to_string(method) + " for update.bin (expected DEFLATE=8)";
                    ::close(fd);
                    return false;
                }
                out.update_bin_offset = body_off;
                out.update_bin_packed = packed;
                out.update_bin_size = plain;
                have_update_bin = true;
            } else if (info_text.empty() && packed < 65536) {
                std::vector<uint8_t> raw(static_cast<size_t>(packed));
                if (!pread_exact_fd(fd, body_off, raw.data(), raw.size(), err)) {
                    ::close(fd);
                    return false;
                }
                if (method == 0) {
                    info_text.assign(reinterpret_cast<const char*>(raw.data()), raw.size());
                } else if (method == 8) {
                    std::vector<uint8_t> inflated;
                    if (!inflate_raw_deflate_buffer(raw.data(), raw.size(), 1u << 20, inflated, err)) {
                        ::close(fd);
                        return false;
                    }
                    info_text.assign(reinterpret_cast<const char*>(inflated.data()), inflated.size());
                }
            }
        }
    }
    ::close(fd);

    if (!have_update_bin) {
        err = "ZIP does not contain update.bin (not a full HOTA package)";
        return false;
    }

    auto kv = parse_para_text(info_text);
    if (auto it = kv.find("deviceModel"); it != kv.end()) out.model = it->second;
    if (auto it = kv.find("versionCode"); it != kv.end()) {
        out.version_code = it->second;
        out.version = format_version_code(it->second);
    }
    return true;
}

bool parse_update_bin_parts(const uint8_t* head, size_t head_len, uint64_t total_size,
                            std::vector<PartitionEntry>& out, std::string& err) {
    out.clear();
    size_t pos = 0;
    while (pos + 4 <= head_len) {
        uint16_t tag = read_u16_le(head + pos);
        uint16_t length = read_u16_le(head + pos + 2);
        if (tag == 5) {
            if (length % 87 != 0 || pos + 4u + length > head_len) break;
            size_t n_entries = length / 87;
            struct RawEntry {
                std::string name;
                uint64_t size;
                std::string sha256;
            };
            std::vector<RawEntry> raw_entries;
            raw_entries.reserve(n_entries);
            uint64_t sum_sizes = 0;
            bool bad = false;
            for (size_t k = 0; k < n_entries; ++k) {
                size_t off = pos + 4u + k * 87u;
                size_t name_len = 0;
                while (name_len < 32 && head[off + name_len] != 0) ++name_len;
                std::string name(reinterpret_cast<const char*>(head + off), name_len);
                while (!name.empty() && name.front() == '/') name.erase(name.begin());
                int64_t signed_sz = read_i64_le(head + off + 47);
                if (signed_sz < 0) {
                    bad = true;
                    break;
                }
                uint64_t sz = static_cast<uint64_t>(signed_sz);
                if (sz > total_size - sum_sizes) {
                    bad = true;
                    break;
                }
                sum_sizes += sz;
                std::string sha = bytes_to_hex(head + off + 55, 32);
                raw_entries.push_back({std::move(name), sz, std::move(sha)});
            }
            if (bad) break;
            uint64_t at = total_size - sum_sizes;
            if (at < pos + 4u + length || at > head_len + 65536u) break;
            out.reserve(raw_entries.size());
            for (auto& re : raw_entries) {
                out.push_back({std::move(re.name), at, re.size, std::move(re.sha256)});
                at += re.size;
            }
            return true;
        }
        pos += 4u + length;
    }
    err = "unrecognized update.bin TLV header (type-5 partition table not found)";
    return false;
}

bool stream_extract_partitions(
    const fs::path& zip_path,
    const PackInfo& pack,
    const fs::path& work_dir,
    const std::set<std::string>& wanted,
    const PartitionHandler& on_partition,
    const ProgressCallback& on_progress,
    std::vector<PartitionEntry>& all_parts_out,
    std::string& err) {
    all_parts_out.clear();
    if (!ensure_dirs(work_dir, err)) return false;

    int zfd = ::open(zip_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (zfd < 0) {
        err = "open(" + zip_path.string() + "): " + std::strerror(errno);
        return false;
    }
    if (::lseek(zfd, static_cast<off_t>(pack.update_bin_offset), SEEK_SET) < 0) {
        err = "lseek(" + zip_path.string() + "): " + std::strerror(errno);
        ::close(zfd);
        return false;
    }

    z_stream zs {};
    if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
        err = "inflateInit2 failed";
        ::close(zfd);
        return false;
    }

    std::vector<uint8_t> in_buf(1u << 18);   // 256 KiB
    std::vector<uint8_t> out_buf(1u << 20);  // 1 MiB
    std::vector<uint8_t> head_buf;
    head_buf.reserve(1u << 17);

    uint64_t remaining_packed = pack.update_bin_packed;
    uint64_t pos = 0;
    bool have_parts = false;
    std::vector<PartitionEntry> plan;
    size_t plan_idx = 0;
    uint64_t max_wanted_end = 1;

    int cur_fd = -1;
    fs::path cur_path;
    std::unique_ptr<Sha256> cur_hasher;
    int last_reported_pct = -1;
    std::string last_reported_phase;

    auto cleanup = [&]() {
        if (cur_fd >= 0) {
            ::close(cur_fd);
            cur_fd = -1;
        }
        if (!cur_path.empty()) {
            ::unlink(cur_path.c_str());
            cur_path.clear();
        }
        inflateEnd(&zs);
        ::close(zfd);
    };

    auto maybe_progress = [&](uint64_t current_pos, std::string_view phase, std::string_view detail, bool force) {
        if (!on_progress) return;
        double frac = std::min(1.0, static_cast<double>(current_pos) / static_cast<double>(std::max<uint64_t>(1, max_wanted_end)));
        int pct = std::clamp(10 + static_cast<int>(frac * 70.0), 10, 80);
        if (force || pct >= last_reported_pct + 2 || phase != last_reported_phase) {
            last_reported_pct = std::max(last_reported_pct, pct);
            last_reported_phase = std::string(phase);
            on_progress(phase, last_reported_pct, detail);
        }
    };

    auto feed_output = [&](const uint8_t* buf, size_t len, uint64_t start_pos) -> bool {
        uint64_t end_pos = start_pos + len;
        while (plan_idx < plan.size() && plan[plan_idx].offset < end_pos) {
            const auto& part = plan[plan_idx];
            if (cur_fd < 0) {
                cur_path = work_dir / (part.name + ".image");
                ::unlink(cur_path.c_str());
                cur_fd = ::open(cur_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
                if (cur_fd < 0) {
                    err = "open(" + cur_path.string() + "): " + std::strerror(errno);
                    return false;
                }
                if (::ftruncate(cur_fd, static_cast<off_t>(part.size)) != 0) {
                    err = "ftruncate(" + cur_path.string() + "): " + std::strerror(errno);
                    return false;
                }
                cur_hasher = std::make_unique<Sha256>();
                maybe_progress(start_pos, phase_for_partition(part.name),
                               "Extracting " + part.name, true);
            }

            uint64_t a = (part.offset > start_pos) ? (part.offset - start_pos) : 0;
            uint64_t part_end = part.offset + part.size;
            uint64_t e = (part_end < end_pos) ? (part_end - start_pos) : static_cast<uint64_t>(len);
            if (e > a) {
                cur_hasher->update(buf + a, static_cast<size_t>(e - a));

                uint64_t file_off = start_pos + a - part.offset;
                uint64_t q = a;
                while (q < e) {
                    uint64_t cur_file_off = file_off + (q - a);
                    uint64_t chunk_len = std::min<uint64_t>(65536u - (cur_file_off & 65535u), e - q);
                    if (!is_all_zero(buf + q, static_cast<size_t>(chunk_len))) {
                        if (!pwrite_all_fd(cur_fd, buf + q, static_cast<size_t>(chunk_len), cur_file_off, err)) {
                            return false;
                        }
                    }
                    q += chunk_len;
                }
            }

            if (part_end > end_pos) {
                maybe_progress(end_pos, phase_for_partition(part.name),
                               "Streaming " + part.name, false);
                return true;
            }

            if (::close(cur_fd) != 0) {
                err = "close(" + cur_path.string() + "): " + std::strerror(errno);
                cur_fd = -1;
                return false;
            }
            cur_fd = -1;
            std::string actual_sha = cur_hasher->final_hex();
            cur_hasher.reset();
            fs::path extracted = cur_path;
            cur_path.clear();

            if (actual_sha != part.sha256) {
                ::unlink(extracted.c_str());
                err = "SHA-256 mismatch for partition '" + part.name +
                      "': got " + actual_sha + ", expected " + part.sha256;
                return false;
            }

            maybe_progress(part_end, phase_for_partition(part.name),
                           "Unpacking " + part.name, true);

            bool handler_ok = on_partition(part, extracted, err);
            ::unlink(extracted.c_str());
            if (!handler_ok) return false;
            ++plan_idx;
        }
        if (plan_idx < plan.size()) {
            maybe_progress(end_pos, phase_for_partition(plan[plan_idx].name),
                           "Scanning firmware stream", false);
        }
        return true;
    };

    bool stream_eof = false;
    while (!have_parts || plan_idx < plan.size()) {
        if (zs.avail_in == 0) {
            if (remaining_packed == 0) {
                err = "unexpected EOF while inflating update.bin";
                cleanup();
                return false;
            }
            size_t to_read = static_cast<size_t>(std::min<uint64_t>(in_buf.size(), remaining_packed));
            ssize_t n = ::read(zfd, in_buf.data(), to_read);
            if (n < 0) {
                if (errno == EINTR) continue;
                err = "read(" + zip_path.string() + "): " + std::strerror(errno);
                cleanup();
                return false;
            }
            if (n == 0) {
                err = "truncated update.bin stream";
                cleanup();
                return false;
            }
            remaining_packed -= static_cast<uint64_t>(n);
            zs.next_in = in_buf.data();
            zs.avail_in = static_cast<uInt>(n);
        }

        zs.next_out = out_buf.data();
        zs.avail_out = static_cast<uInt>(out_buf.size());
        int ret = inflate(&zs, Z_NO_FLUSH);
        if (ret != Z_OK && ret != Z_STREAM_END) {
            err = "update.bin inflate failed (zlib code " + std::to_string(ret) + ")";
            cleanup();
            return false;
        }
        if (ret == Z_STREAM_END) stream_eof = true;

        size_t produced = out_buf.size() - zs.avail_out;
        if (produced == 0) {
            if (stream_eof && (!have_parts || plan_idx < plan.size())) {
                err = "update.bin deflate stream ended before all partitions were extracted";
                cleanup();
                return false;
            }
            continue;
        }

        if (!have_parts) {
            head_buf.insert(head_buf.end(), out_buf.data(), out_buf.data() + produced);
            pos += produced;
            if (head_buf.size() < 65536 && !stream_eof) continue;

            if (!parse_update_bin_parts(head_buf.data(), head_buf.size(), pack.update_bin_size, all_parts_out, err)) {
                cleanup();
                return false;
            }
            std::set<std::string> present;
            for (const auto& p : all_parts_out) present.insert(p.name);
            for (const auto& req : kRequiredPartitions) {
                if (present.find(req) == present.end()) {
                    err = "update.bin is missing required partition: " + req;
                    cleanup();
                    return false;
                }
            }
            for (const auto& p : all_parts_out) {
                if (wanted.find(p.name) != wanted.end()) {
                    plan.push_back(p);
                    max_wanted_end = std::max(max_wanted_end, p.offset + p.size);
                }
            }
            have_parts = true;
            if (!feed_output(head_buf.data(), head_buf.size(), 0)) {
                cleanup();
                return false;
            }
            head_buf.clear();
            head_buf.shrink_to_fit();
        } else {
            if (!feed_output(out_buf.data(), produced, pos)) {
                cleanup();
                return false;
            }
            pos += produced;
        }

        if (stream_eof && plan_idx < plan.size()) {
            err = "update.bin deflate stream ended before all partitions were extracted";
            cleanup();
            return false;
        }
    }

    cleanup();
    return true;
}

// ---- Recovery ramdisk (gzipped SVR4 newc CPIO) ----

namespace {

bool safe_below(const fs::path& root, std::string_view rel_name,
                std::optional<fs::path>& out, std::string& err) {
    out.reset();
    std::vector<std::string> parts;
    size_t i = 0;
    while (i < rel_name.size()) {
        size_t j = rel_name.find('/', i);
        if (j == std::string_view::npos) j = rel_name.size();
        std::string_view seg = rel_name.substr(i, j - i);
        if (seg == "..") {
            err = "Path traversal blocked: " + std::string(rel_name);
            return false;
        }
        if (!seg.empty() && seg != ".") {
            parts.emplace_back(seg);
        }
        i = j + 1;
    }
    if (parts.empty()) return true;

    fs::path cur = root;
    for (size_t k = 0; k + 1 < parts.size(); ++k) {
        cur /= parts[k];
        struct stat st {};
        if (::lstat(cur.c_str(), &st) == 0 && S_ISLNK(st.st_mode)) {
            err = "Symlink component blocked on path: " + std::string(rel_name);
            return false;
        }
        if (!ensure_dirs(cur, err)) return false;
    }
    out = cur / parts.back();
    return true;
}

bool parse_hex8(const char* s, uint32_t& out) {
    uint32_t v = 0;
    for (int i = 0; i < 8; ++i) {
        char c = s[i];
        v <<= 4;
        if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
        else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(c - 'A' + 10);
        else return false;
    }
    out = v;
    return true;
}

class GzipStreamReader {
public:
    GzipStreamReader(int fd, uint64_t start_off) : fd_(fd) {
        ::lseek(fd_, static_cast<off_t>(start_off), SEEK_SET);
        in_buf_.resize(65536);
        out_buf_.resize(65536);
        ok_ = (inflateInit2(&zs_, 16 + MAX_WBITS) == Z_OK);
    }

    ~GzipStreamReader() {
        if (ok_) inflateEnd(&zs_);
    }

    bool valid() const { return ok_; }
    uint64_t pos() const { return pos_; }

    bool read_exact(uint8_t* dst, size_t n, std::string& err) {
        size_t got = 0;
        while (got < n) {
            if (out_pos_ < out_len_) {
                size_t take = std::min(n - got, out_len_ - out_pos_);
                std::memcpy(dst + got, out_buf_.data() + out_pos_, take);
                out_pos_ += take;
                got += take;
                pos_ += take;
                continue;
            }
            if (eof_) {
                err = "truncated recovery CPIO archive";
                return false;
            }
            if (zs_.avail_in == 0) {
                ssize_t r = ::read(fd_, in_buf_.data(), in_buf_.size());
                if (r < 0) {
                    if (errno == EINTR) continue;
                    err = std::string("read ramdisk: ") + std::strerror(errno);
                    return false;
                }
                if (r == 0) {
                    err = "truncated gzip stream in recovery ramdisk";
                    return false;
                }
                zs_.next_in = in_buf_.data();
                zs_.avail_in = static_cast<uInt>(r);
            }
            zs_.next_out = out_buf_.data();
            zs_.avail_out = static_cast<uInt>(out_buf_.size());
            int ret = inflate(&zs_, Z_NO_FLUSH);
            if (ret != Z_OK && ret != Z_STREAM_END) {
                err = "gzip inflate error in recovery ramdisk (code " + std::to_string(ret) + ")";
                return false;
            }
            out_pos_ = 0;
            out_len_ = out_buf_.size() - zs_.avail_out;
            if (ret == Z_STREAM_END) eof_ = true;
        }
        return true;
    }

    bool align4(std::string& err) {
        uint64_t rem = pos_ % 4;
        if (rem == 0) return true;
        uint8_t pad[4];
        return read_exact(pad, static_cast<size_t>(4 - rem), err);
    }

private:
    int fd_;
    z_stream zs_ {};
    bool ok_ = false;
    bool eof_ = false;
    std::vector<uint8_t> in_buf_;
    std::vector<uint8_t> out_buf_;
    size_t out_pos_ = 0;
    size_t out_len_ = 0;
    uint64_t pos_ = 0;
};

}  // namespace

bool unpack_ramdisk(const fs::path& image_path,
                    const fs::path& recovery_dir,
                    size_t& files_extracted_out,
                    std::string& err) {
    files_extracted_out = 0;
    int fd = ::open(image_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        err = "open(" + image_path.string() + "): " + std::strerror(errno);
        return false;
    }
    struct stat st {};
    if (::fstat(fd, &st) != 0) {
        err = "fstat(" + image_path.string() + "): " + std::strerror(errno);
        ::close(fd);
        return false;
    }
    uint64_t total = static_cast<uint64_t>(st.st_size);
    // Scan for gzip magic 1f 8b 08.
    int64_t gz_off = -1;
    std::vector<uint8_t> scan_buf(65536);
    uint64_t off = 0;
    while (off < total && gz_off < 0) {
        size_t chunk = static_cast<size_t>(std::min<uint64_t>(scan_buf.size(), total - off));
        if (!pread_exact_fd(fd, off, scan_buf.data(), chunk, err)) {
            ::close(fd);
            return false;
        }
        for (size_t i = 0; i + 2 < chunk; ++i) {
            if (scan_buf[i] == 0x1Fu && scan_buf[i + 1] == 0x8Bu && scan_buf[i + 2] == 0x08u) {
                gz_off = static_cast<int64_t>(off + i);
                break;
            }
        }
        if (chunk <= 2) break;
        off += chunk - 2;
    }
    if (gz_off < 0) {
        err = "no gzip stream found in " + image_path.filename().string();
        ::close(fd);
        return false;
    }

    if (!ensure_dirs(recovery_dir, err)) {
        ::close(fd);
        return false;
    }

    GzipStreamReader gz(fd, static_cast<uint64_t>(gz_off));
    if (!gz.valid()) {
        err = "failed to initialize gzip reader for recovery ramdisk";
        ::close(fd);
        return false;
    }

    while (true) {
        char hdr[110];
        if (!gz.read_exact(reinterpret_cast<uint8_t*>(hdr), sizeof(hdr), err)) {
            ::close(fd);
            return false;
        }
        if (std::memcmp(hdr, "07070", 5) != 0) {
            err = "invalid CPIO header magic";
            ::close(fd);
            return false;
        }
        uint32_t mode = 0, filesize = 0, namesize = 0;
        if (!parse_hex8(hdr + 14, mode) ||
            !parse_hex8(hdr + 54, filesize) ||
            !parse_hex8(hdr + 94, namesize)) {
            err = "invalid CPIO hex field";
            ::close(fd);
            return false;
        }
        if (filesize > (1u << 28) || namesize == 0 || namesize > 4096) {
            err = "invalid CPIO entry sizes";
            ::close(fd);
            return false;
        }
        std::string raw_name(namesize, '\0');
        if (!gz.read_exact(reinterpret_cast<uint8_t*>(raw_name.data()), namesize, err) ||
            !gz.align4(err)) {
            ::close(fd);
            return false;
        }
        if (!raw_name.empty() && raw_name.back() == '\0') raw_name.pop_back();
        if (raw_name == "TRAILER!!!") {
            ::close(fd);
            return true;
        }

        std::vector<uint8_t> body(filesize);
        if (filesize > 0 && !gz.read_exact(body.data(), filesize, err)) {
            ::close(fd);
            return false;
        }
        if (!gz.align4(err)) {
            ::close(fd);
            return false;
        }

        std::optional<fs::path> dest_opt;
        if (!safe_below(recovery_dir, raw_name, dest_opt, err)) {
            ::close(fd);
            return false;
        }
        if (!dest_opt.has_value()) continue;
        const fs::path& dest = *dest_opt;

        uint32_t ftype = mode & 0170000u;
        if (ftype == 0040000u) {
            if (!ensure_dirs(dest, err)) {
                ::close(fd);
                return false;
            }
        } else if (ftype == 0120000u) {
            std::string target(reinterpret_cast<const char*>(body.data()), body.size());
            if (!target.empty() && target.front() == '/') {
                size_t depth = 0;
                size_t p = 0;
                size_t parts_cnt = 0;
                while (p < raw_name.size()) {
                    size_t q = raw_name.find('/', p);
                    if (q == std::string::npos) q = raw_name.size();
                    std::string_view seg(raw_name.data() + p, q - p);
                    if (!seg.empty() && seg != ".") ++parts_cnt;
                    p = q + 1;
                }
                depth = (parts_cnt > 0) ? (parts_cnt - 1) : 0;
                size_t lead = 0;
                while (lead < target.size() && target[lead] == '/') ++lead;
                std::string stripped = target.substr(lead);
                std::string rel;
                for (size_t d = 0; d < depth; ++d) rel += "../";
                rel += stripped.empty() ? "." : stripped;
                target = std::move(rel);
            }
            struct stat dst_st {};
            if (::lstat(dest.c_str(), &dst_st) == 0 && (S_ISLNK(dst_st.st_mode) || S_ISREG(dst_st.st_mode))) {
                ::unlink(dest.c_str());
            }
            if (::symlink(target.c_str(), dest.c_str()) != 0) {
                err = "symlink(" + dest.string() + "): " + std::strerror(errno);
                ::close(fd);
                return false;
            }
            ++files_extracted_out;
        } else if (ftype == 0100000u) {
            mode_t fmode = static_cast<mode_t>((mode & 0777u) | ((mode & 0111u) ? 0700u : 0600u));
            struct stat dst_st {};
            if (::lstat(dest.c_str(), &dst_st) == 0 && (S_ISLNK(dst_st.st_mode) || S_ISREG(dst_st.st_mode))) {
                ::unlink(dest.c_str());
            }
            if (!write_file_bytes(dest, body.data(), body.size(), fmode, err)) {
                ::close(fd);
                return false;
            }
            ++files_extracted_out;
        }
    }
}

// ---- Identity & cmdline ----

std::string generate_serial() {
    std::string out(kSerialPrefix);
    out.reserve(kSerialPrefix.size() + kSerialRandomLen);
    const size_t alpha_len = kSerialAlphabet.size();  // 34
    const uint8_t limit = static_cast<uint8_t>(256u - (256u % alpha_len));
    while (out.size() < kSerialPrefix.size() + kSerialRandomLen) {
        uint8_t b = 0;
        if (RAND_bytes(&b, 1) != 1) std::abort();
        if (b < limit) {
            out.push_back(kSerialAlphabet[b % alpha_len]);
        }
    }
    return out;
}

bool validate_serial(std::string_view serial) {
    if (serial.size() < 6 || serial.size() > 32) return false;
    for (unsigned char c : serial) {
        if (!((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))) return false;
    }
    return true;
}

bool validate_model(std::string_view model) {
    if (model.empty() || model.size() > 40) return false;
    for (unsigned char c : model) {
        if (!(std::isalnum(c) || c == '.' || c == '_' || c == '-')) return false;
    }
    return true;
}

bool is_supported_pc_model(std::string_view model) {
    return model.find(kMatebookVariant) != std::string_view::npos;
}

std::map<std::string, std::string> parse_para_text(std::string_view text) {
    std::map<std::string, std::string> result;
    size_t pos = 0;
    while (pos < text.size()) {
        size_t nl = text.find('\n', pos);
        if (nl == std::string_view::npos) nl = text.size();
        std::string line = trim_ascii(text.substr(pos, nl - pos));
        pos = nl + 1;
        if (line.empty() || line[0] == '#') continue;
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string k = trim_ascii(std::string_view(line).substr(0, eq));
        std::string v = strip_quotes(trim_ascii(std::string_view(line).substr(eq + 1)));
        result[std::move(k)] = std::move(v);
    }
    return result;
}

std::string detect_devicetype(const fs::path& root) {
    static const char* kSearchDirs[] = {
        "sys_prod/etc/param",
        "system/etc/param",
        "vendor/etc/param",
        "chip_prod/etc/param",
    };
    for (const char* rel : kSearchDirs) {
        fs::path dir = root / rel;
        std::error_code ec;
        if (!fs::is_directory(dir, ec)) continue;
        std::vector<fs::path> para_files;
        for (const auto& entry : fs::directory_iterator(dir, ec)) {
            if (entry.path().extension() == ".para") {
                para_files.push_back(entry.path());
            }
        }
        std::sort(para_files.begin(), para_files.end());
        for (const auto& pf : para_files) {
            std::string text, ignore_err;
            if (!read_all_text(pf, text, ignore_err)) continue;
            auto params = parse_para_text(text);
            auto it = params.find(std::string(kDeviceTypeParam));
            if (it != params.end() && !it->second.empty()) {
                return it->second;
            }
        }
    }
    return "";
}

std::map<std::string, std::string> discover_variants(const fs::path& root) {
    std::map<std::string, std::string> variants;
    fs::path oem_dir = root / "sys_prod" / "variant" / "hw_oem";
    std::error_code ec;
    if (!fs::is_directory(oem_dir, ec)) return variants;
    for (const auto& entry : fs::directory_iterator(oem_dir, ec)) {
        if (!entry.is_directory(ec)) continue;
        std::string name = entry.path().filename().string();
        if (name == "factory") continue;
        fs::path para = entry.path() / "etc" / "param" / "hw_defaults.para";
        if (fs::is_regular_file(para, ec)) {
            std::string text, ignore_err;
            if (read_all_text(para, text, ignore_err)) {
                variants[name] = std::move(text);
            }
        }
    }
    return variants;
}

std::string resolve_variant(const std::map<std::string, std::string>& variants,
                            std::string_view device_model,
                            std::string_view firmware_model) {
    if (!device_model.empty() && variants.count(std::string(device_model))) {
        return std::string(device_model);
    }
    if (!firmware_model.empty() && variants.count(std::string(firmware_model))) {
        return std::string(firmware_model);
    }
    if (!firmware_model.empty()) {
        std::string target(firmware_model);
        if (target.rfind("HUAWEI ", 0) == 0) target.erase(0, 7);
        for (const auto& [name, text] : variants) {
            auto params = parse_para_text(text);
            std::string pname = params["const.product.name"];
            if (pname.empty()) pname = params["const.product.marketname"];
            if (pname.rfind("HUAWEI ", 0) == 0) pname.erase(0, 7);
            if (pname == target) return name;
        }
    }
    if (!variants.empty()) return variants.begin()->first;
    return "";
}

std::string detect_vendorcountry(const fs::path& root) {
    fs::path cust = root / "cust";
    std::error_code ec;
    if (fs::is_directory(cust / "hw" / "cn", ec)) return "hw/cn";
    if (!fs::is_directory(cust, ec)) return "";
    std::vector<fs::path> vendors;
    for (const auto& e : fs::directory_iterator(cust, ec)) {
        if (e.is_directory(ec)) vendors.push_back(e.path());
    }
    std::sort(vendors.begin(), vendors.end());
    for (const auto& v : vendors) {
        std::vector<fs::path> countries;
        for (const auto& c : fs::directory_iterator(v, ec)) {
            if (c.is_directory(ec)) countries.push_back(c.path());
        }
        std::sort(countries.begin(), countries.end());
        if (!countries.empty()) {
            return v.filename().string() + "/" + countries.front().filename().string();
        }
    }
    return "";
}

bool build_cmdline(std::string_view original,
                   std::string_view serial,
                   std::string_view zone,
                   std::string_view variant,
                   std::string_view certified_model,
                   std::string_view country,
                   std::string& out,
                   std::string& err) {
    if (!serial.empty() && !validate_serial(serial)) {
        err = "invalid serial number: " + std::string(serial);
        return false;
    }
    if (!variant.empty() && !validate_model(variant)) {
        err = "invalid variant/devmodel: " + std::string(variant);
        return false;
    }
    std::string cert = certified_model.empty() ? std::string(variant) : std::string(certified_model);
    if (!cert.empty() && !validate_model(cert)) {
        err = "invalid certifiedModel: " + cert;
        return false;
    }
    if (!zone.empty() && !is_safe_zone(zone)) {
        err = "invalid zone: " + std::string(zone);
        return false;
    }

    static const std::set<std::string_view> kManaged = {
        "devmodel",
        "certifiedModel",
        "vendorcountry",
        "oemSn",
        "ohos.boot.sn",
        "ohos.boot.msh_zone",
        "quiet",
    };

    std::vector<std::string> tokens;
    std::istringstream iss{std::string(original)};
    std::string tok;
    while (iss >> tok) {
        std::string_view key = tok;
        size_t eq = key.find('=');
        if (eq != std::string_view::npos) key = key.substr(0, eq);
        if (kManaged.find(key) == kManaged.end()) {
            tokens.push_back(std::move(tok));
        }
    }
    if (!variant.empty()) {
        tokens.push_back("devmodel=" + std::string(variant));
        tokens.push_back("certifiedModel=" + cert);
    }
    if (!country.empty()) {
        tokens.push_back("vendorcountry=" + std::string(country));
    }
    if (!serial.empty()) {
        tokens.push_back("oemSn=" + std::string(serial));
    }
    if (!zone.empty()) {
        tokens.push_back("ohos.boot.msh_zone=" + std::string(zone));
    }
    tokens.push_back("ohos.boot.sn=" + (serial.empty() ? std::string("0") : std::string(serial)));
    tokens.push_back(std::string(kCmdlineSentinel));

    out.clear();
    for (size_t i = 0; i < tokens.size(); ++i) {
        if (i > 0) out.push_back(' ');
        out += tokens[i];
    }
    out.push_back('\n');
    return true;
}

std::vector<std::string> validate_cmdline(std::string_view cmdline, std::string_view require_variant) {
    std::vector<std::string> problems;
    if (cmdline.empty()) {
        problems.push_back("cmdline is empty");
        return problems;
    }
    if (cmdline.back() != '\n') {
        problems.push_back("cmdline must end with a newline ('\\n')");
    }
    std::string_view line = cmdline;
    while (!line.empty() && line.back() == '\n') line.remove_suffix(1);
    if (line.find('\n') != std::string_view::npos || line.find('\r') != std::string_view::npos) {
        problems.push_back("cmdline must be a single line");
    }

    std::vector<std::string> tokens;
    bool has_empty = false;
    size_t pos = 0;
    while (pos <= line.size()) {
        size_t sp = line.find(' ', pos);
        if (sp == std::string_view::npos) sp = line.size();
        std::string_view t = line.substr(pos, sp - pos);
        if (t.empty()) has_empty = true;
        tokens.emplace_back(t);
        if (sp == line.size()) break;
        pos = sp + 1;
    }
    if (tokens.empty() || has_empty) {
        problems.push_back("cmdline contains empty or consecutive space tokens");
    } else {
        const std::string& last = tokens.back();
        if (last.find('=') != std::string::npos || last != kCmdlineSentinel) {
            problems.push_back("trailing token must be non-HarmonyOS sentinel 'quiet'");
        }
    }

    std::map<std::string, std::string> kv;
    for (const auto& t : tokens) {
        size_t eq = t.find('=');
        if (eq != std::string::npos) {
            kv[t.substr(0, eq)] = t.substr(eq + 1);
        }
    }
    static const char* kReqKeys[] = {
        "devmodel", "certifiedModel", "vendorcountry", "oemSn", "ohos.boot.sn",
    };
    for (const char* rk : kReqKeys) {
        auto it = kv.find(rk);
        if (it == kv.end() || it->second.empty()) {
            problems.push_back(std::string("missing required cmdline parameter '") + rk + "'");
        } else {
            std::string needle = std::string(rk) + "=" + it->second + " ";
            if (line.find(needle) == std::string_view::npos) {
                problems.push_back(std::string("parameter '") + rk + "' is not terminated by a trailing ASCII space");
            }
        }
    }
    if (!kv["oemSn"].empty() && !kv["ohos.boot.sn"].empty() && kv["oemSn"] != kv["ohos.boot.sn"]) {
        problems.push_back("oemSn does not match ohos.boot.sn");
    }
    if (!require_variant.empty() && kv["devmodel"] != require_variant) {
        problems.push_back("devmodel mismatch: got '" + kv["devmodel"] + "', expected '" + std::string(require_variant) + "'");
    }
    return problems;
}

std::string build_dsl_params(std::string_view firmware_para_text,
                             std::string_view glass_level,
                             const std::vector<std::pair<std::string, std::string>>& extra_const_params) {
    std::vector<std::pair<std::string, std::string>> want;
    auto upsert = [&](const std::string& k, const std::string& v) {
        for (auto& [ek, ev] : want) {
            if (ek == k) {
                ev = v;
                return;
            }
        }
        want.emplace_back(k, v);
    };
    auto fw_params = parse_para_text(firmware_para_text);
    if (fw_params.count(std::string(kGlassParam)) &&
        (glass_level == "0" || glass_level == "1" || glass_level == "2")) {
        upsert(std::string(kGlassParam), std::string(glass_level));
    }
    for (const auto& [k, v] : extra_const_params) {
        if (k.rfind("const.", 0) == 0) {
            upsert(k, v);
        }
    }
    std::string out;
    for (const auto& [k, v] : want) {
        out += k + "=" + v + "\n";
    }
    return out;
}

bool resolve_container_identity(const fs::path& container_dir,
                                std::string_view serial,
                                std::string_view zone,
                                ContainerIdentity& out,
                                std::string& err) {
    out = ContainerIdentity{};
    fs::path root = container_dir / "root";
    auto variants = discover_variants(root);
    std::string devicetype = detect_devicetype(root);
    if (devicetype.empty()) devicetype = std::string(kMatebookDeviceType);
    std::string kind = (devicetype == "2in1") ? "pc" : "phone";

    std::string variant = resolve_variant(variants, "", kMatebookVariant);
    if (variant.empty()) variant = std::string(kMatebookVariant);
    std::string country = detect_vendorcountry(root);
    if (country.empty()) country = std::string(kMatebookCountry);
    std::string sn = serial.empty() ? generate_serial() : std::string(serial);
    std::string eff_zone = zone.empty() ? std::string("UTC") : std::string(zone);

    std::string fw_para_text;
    if (auto it = variants.find(variant); it != variants.end()) {
        fw_para_text += it->second;
    }
    fw_para_text.push_back('\n');
    std::string sys_hw_defaults, ignore_err;
    if (read_all_text(root / "sys_prod" / "etc" / "param" / "hw_defaults.para", sys_hw_defaults, ignore_err)) {
        fw_para_text += sys_hw_defaults;
    }
    auto fw_params = parse_para_text(fw_para_text);

    std::string cmdline;
    if (!build_cmdline(kDefaultBaseCmdline, sn, eff_zone, variant, variant, country, cmdline, err)) {
        return false;
    }
    auto problems = validate_cmdline(cmdline, variant);
    if (!problems.empty()) {
        err = "generated invalid cmdline: " + problems.front();
        return false;
    }
    std::string dsl = build_dsl_params(fw_para_text, "0", {{std::string(kDeviceTypeParam), devicetype}});

    out.kind = std::move(kind);
    out.devicetype = std::move(devicetype);
    out.devmodel = variant;
    out.certified_model = std::move(variant);
    out.vendorcountry = std::move(country);
    out.oem_sn = std::move(sn);
    out.msh_zone = std::move(eff_zone);
    for (const auto& [k, _] : variants) out.available_variants.push_back(k);
    out.product_name = fw_params["const.product.name"];
    out.product_marketname = fw_params["const.product.marketname"];
    out.product_brand = fw_params["const.product.brand"];
    out.product_manufacturer = fw_params["const.product.manufacturer"];
    out.cmdline = std::move(cmdline);
    out.dsl_params = std::move(dsl);
    return true;
}

bool write_container_identity(const fs::path& container_dir,
                              const ContainerIdentity& identity,
                              std::string& err) {
    fs::path root = container_dir / "root";
    fs::path fake_proc = root / ".fake" / "proc";
    fs::path fake_dsmm = fake_proc / "dsmm";
    if (!ensure_dirs(fake_dsmm, err)) return false;

    if (!write_file_text(container_dir / "cmdline", identity.cmdline, 0644, err)) return false;
    if (!write_file_text(fake_proc / "cmdline", identity.cmdline, 0644, err)) return false;
    if (!write_file_text(fake_dsmm / "dsl", identity.dsl_params, 0644, err)) return false;

    JsonValue doc = JsonValue::make_object();
    JsonValue vars = JsonValue::make_array();
    for (const auto& v : identity.available_variants) vars.as_array_mut().emplace_back(v);
    std::string single_line = identity.cmdline;
    while (!single_line.empty() && single_line.back() == '\n') single_line.pop_back();

    doc.set("available_variants", std::move(vars));
    doc.set("certifiedModel", identity.certified_model);
    doc.set("cmdline", identity.cmdline);
    doc.set("cmdline_single_line", single_line);
    doc.set("devicetype", identity.devicetype);
    doc.set("devmodel", identity.devmodel);
    doc.set("dsl_params", identity.dsl_params);
    doc.set("kind", identity.kind);
    doc.set("oemSn", identity.oem_sn);
    doc.set("ohos.boot.msh_zone", identity.msh_zone);
    doc.set("ohos.boot.sn", identity.oem_sn);
    doc.set("product_brand", identity.product_brand);
    doc.set("product_manufacturer", identity.product_manufacturer);
    doc.set("product_marketname", identity.product_marketname);
    doc.set("product_name", identity.product_name);
    doc.set("vendorcountry", identity.vendorcountry);

    return write_file_text(container_dir / "identity.json", doc.dump(2, true) + "\n", 0644, err);
}

bool prepare_rootfs_skeleton(const fs::path& root_dir,
                             const fs::path& container_dir,
                             std::string& err) {
    for (const auto& [name, target] : kRootfsSymlinks) {
        if (!ensure_symlink(root_dir / name, target, err)) return false;
    }
    for (const auto& d : kRootfsDirs) {
        if (!ensure_dirs(root_dir / d, err)) return false;
    }
    if (!container_dir.empty()) {
        if (!ensure_dirs(container_dir / "run", err)) return false;
        if (!ensure_dirs(container_dir / "original", err)) return false;
    }
    return true;
}

// ---- Software TEE (/dev/msh_tee) ----

bool provision_msh_tee(const fs::path& root_dir, std::string& err) {
    fs::path tee = root_dir / "dev" / "msh_tee";
    fs::path huks_root = tee / "huks" / "root";
    struct stat st {};
    if (::stat(huks_root.c_str(), &st) == 0 && S_ISREG(st.st_mode) && st.st_size >= 32) {
        // Preserve existing container secrets and attestation certificates.
        return true;
    }

    if (!ensure_dirs(tee / "huks", err) ||
        !ensure_dirs(tee / "user_auth", err) ||
        !ensure_dirs(tee / "pin_auth", err)) {
        return false;
    }

    uint8_t root_secret[32];
    uint8_t token_secret[64];
    if (RAND_bytes(root_secret, sizeof(root_secret)) != 1 ||
        RAND_bytes(token_secret, sizeof(token_secret)) != 1) {
        err = "RAND_bytes failed for msh_tee secrets: " + openssl_last_error();
        return false;
    }
    if (!write_file_bytes(tee / "huks" / "root", root_secret, sizeof(root_secret), 0644, err) ||
        !write_file_bytes(tee / "huks" / "token", token_secret, sizeof(token_secret), 0644, err) ||
        !write_file_bytes(tee / "user_auth" / "token", token_secret, sizeof(token_secret), 0644, err)) {
        return false;
    }

    static constexpr const char* kOrg = "msh software attestation (not a Huawei device)";

    // RSA-2048 attestation chain: root -> ca -> device (+ traditional PKCS#1 device.key)
    EVP_PKEY* rsa_root_k = EVP_RSA_gen(2048);
    EVP_PKEY* rsa_ca_k = EVP_RSA_gen(2048);
    EVP_PKEY* rsa_dev_k = EVP_RSA_gen(2048);
    X509* rsa_root_c = nullptr;
    X509* rsa_ca_c = nullptr;
    X509* rsa_dev_c = nullptr;

    // ECC attestation chain: secp384r1 root -> prime256v1 ca -> prime256v1 dev (+ SEC1 keys)
    EVP_PKEY* ec_root_k = EVP_EC_gen("secp384r1");
    EVP_PKEY* ec_ca_k = EVP_EC_gen("prime256v1");
    EVP_PKEY* ec_dev_k = EVP_EC_gen("prime256v1");
    X509* ec_root_c = nullptr;
    X509* ec_ca_c = nullptr;
    X509* ec_dev_c = nullptr;

    auto free_all = [&]() {
        X509_free(rsa_root_c);
        X509_free(rsa_ca_c);
        X509_free(rsa_dev_c);
        X509_free(ec_root_c);
        X509_free(ec_ca_c);
        X509_free(ec_dev_c);
        EVP_PKEY_free(rsa_root_k);
        EVP_PKEY_free(rsa_ca_k);
        EVP_PKEY_free(rsa_dev_k);
        EVP_PKEY_free(ec_root_k);
        EVP_PKEY_free(ec_ca_k);
        EVP_PKEY_free(ec_dev_k);
    };

    if (!rsa_root_k || !rsa_ca_k || !rsa_dev_k || !ec_root_k || !ec_ca_k || !ec_dev_k) {
        err = "keypair generation failed: " + openssl_last_error();
        free_all();
        return false;
    }

    rsa_root_c = create_signed_cert(rsa_root_k, rsa_root_k, nullptr, kOrg, "msh Attestation Root", 7300, EVP_sha256(), err);
    if (!rsa_root_c) { free_all(); return false; }
    rsa_ca_c = create_signed_cert(rsa_ca_k, rsa_root_k, rsa_root_c, kOrg, "msh Attestation CA", 7200, EVP_sha256(), err);
    if (!rsa_ca_c) { free_all(); return false; }
    rsa_dev_c = create_signed_cert(rsa_dev_k, rsa_ca_k, rsa_ca_c, kOrg, "msh Software Device", 7200, EVP_sha256(), err);
    if (!rsa_dev_c) { free_all(); return false; }

    ec_root_c = create_signed_cert(ec_root_k, ec_root_k, nullptr, kOrg, "msh ECC Attestation Root", 7300, EVP_sha384(), err);
    if (!ec_root_c) { free_all(); return false; }
    ec_ca_c = create_signed_cert(ec_ca_k, ec_root_k, ec_root_c, kOrg, "msh ECC Anonymous Attestation CA", 7200, EVP_sha384(), err);
    if (!ec_ca_c) { free_all(); return false; }
    ec_dev_c = create_signed_cert(ec_dev_k, ec_ca_k, ec_ca_c, kOrg, "msh Attestation Service", 7200, EVP_sha256(), err);
    if (!ec_dev_c) { free_all(); return false; }

    bool ok =
        write_cert_der(rsa_root_c, tee / "huks" / "root.der", err) &&
        write_cert_der(rsa_ca_c, tee / "huks" / "ca.der", err) &&
        write_cert_der(rsa_dev_c, tee / "huks" / "device.der", err) &&
        write_traditional_key_der(rsa_dev_k, tee / "huks" / "device.key", err) &&
        write_cert_der(ec_root_c, tee / "huks" / "anon_root.der", err) &&
        write_cert_der(ec_ca_c, tee / "huks" / "anon_ca.der", err) &&
        write_traditional_key_der(ec_ca_k, tee / "huks" / "anon_ca.key", err) &&
        write_cert_der(ec_dev_c, tee / "huks" / "anon_dev.der", err) &&
        write_traditional_key_der(ec_dev_k, tee / "huks" / "anon_dev.key", err);

    free_all();
    if (!ok) return false;

    ::chmod(tee.c_str(), 0755);
    ::chmod((tee / "huks").c_str(), 0755);
    ::chmod((tee / "user_auth").c_str(), 0755);
    ::chmod((tee / "pin_auth").c_str(), 0777);
    return true;
}

// ---- ELF64 AArch64 musl syscall patcher ----

std::set<int> parse_calls_header(std::string_view calls_text) {
    std::set<int> calls;
    size_t pos = 0;
    while (pos < calls_text.size()) {
        size_t x = calls_text.find("X(", pos);
        if (x == std::string_view::npos) break;
        size_t p = x + 2;
        if (p < calls_text.size() && std::isdigit(static_cast<unsigned char>(calls_text[p]))) {
            int val = 0;
            while (p < calls_text.size() && std::isdigit(static_cast<unsigned char>(calls_text[p]))) {
                val = val * 10 + (calls_text[p] - '0');
                ++p;
            }
            if (p < calls_text.size() && calls_text[p] == ')') {
                calls.insert(val);
            }
        }
        pos = x + 2;
    }
    return calls;
}

namespace {

struct ElfLoadSeg {
    uint32_t flags;
    uint64_t off;
    uint64_t va;
    uint64_t fsz;
    uint64_t msz;
};

bool parse_elf_loads(const std::vector<uint8_t>& buf,
                     std::vector<ElfLoadSeg>& loads,
                     uint64_t& end_out,
                     std::string& err) {
    loads.clear();
    if (buf.size() < 64 || read_u32_le(buf.data()) != kElfMagic) {
        err = "not an ELF binary";
        return false;
    }
    uint64_t phoff = read_u64_le(buf.data() + 32);
    uint16_t phnum = read_u16_le(buf.data() + 56);
    if (phoff > buf.size() || static_cast<uint64_t>(phnum) * 56u > buf.size() - phoff) {
        err = "ELF program headers out of bounds";
        return false;
    }
    uint64_t max_end = 0;
    for (uint16_t idx = 0; idx < phnum; ++idx) {
        size_t p = static_cast<size_t>(phoff + 56u * idx);
        uint32_t p_type = read_u32_le(buf.data() + p);
        uint32_t p_flags = read_u32_le(buf.data() + p + 4);
        uint64_t p_off = read_u64_le(buf.data() + p + 8);
        uint64_t p_va = read_u64_le(buf.data() + p + 16);
        uint64_t p_fsz = read_u64_le(buf.data() + p + 32);
        uint64_t p_msz = read_u64_le(buf.data() + p + 40);
        if (p_type == 1) {
            if (p_off > buf.size() || p_fsz > buf.size() - p_off) {
                err = "ELF PT_LOAD segment extends past EOF";
                return false;
            }
            loads.push_back({p_flags, p_off, p_va, p_fsz, p_msz});
            if (p_va + p_msz > max_end) max_end = p_va + p_msz;
        }
    }
    if (loads.empty()) {
        err = "ELF has no PT_LOAD segments";
        return false;
    }
    end_out = (max_end + 4095u) & ~4095ull;
    return true;
}

inline uint32_t encode_branch(uint32_t op, int64_t delta) {
    return op | (static_cast<uint32_t>(delta >> 2) & 0x03FFFFFFu);
}

}  // namespace

bool restore_pristine(const std::vector<uint8_t>& data, std::vector<uint8_t>& out, std::string& err) {
    out = data;
    std::vector<ElfLoadSeg> loads;
    uint64_t end = 0;
    if (!parse_elf_loads(out, loads, end, err)) return false;

    for (const auto& seg : loads) {
        if ((seg.flags & 1u) == 0) continue;
        uint64_t count = seg.fsz / 4;
        for (uint64_t i = 0; i < count; ++i) {
            size_t pos = static_cast<size_t>(seg.off + 4 * i);
            uint32_t x = read_u32_le(out.data() + pos);
            if ((x & 0xFC000000u) == 0x14000000u) {
                int64_t imm26 = static_cast<int64_t>(x & 0x03FFFFFFu);
                if (imm26 & 0x02000000) imm26 -= 0x04000000;
                int64_t target = static_cast<int64_t>(seg.va + 4 * i) + imm26 * 4;
                if (target >= 0 && static_cast<uint64_t>(target) >= end) {
                    write_u32_le(out.data() + pos, kSvc0Insn);
                }
            }
        }
    }
    return true;
}

bool patch_musl(const std::vector<uint8_t>& data, uint64_t entry, const std::set<int>& ours,
                PatchMuslResult& out, std::string& err) {
    out = PatchMuslResult{};
    out.patched = data;
    std::vector<ElfLoadSeg> loads;
    uint64_t end = 0;
    if (!parse_elf_loads(out.patched, loads, end, err)) return false;

    auto& stubs = out.stubs;
    append_u64_le(stubs, entry);
    // Shared trampoline at stub offset +8:
    //   stp x16, x17, [sp, #-16]!
    //   ldr x16, [pc, #-12]
    //   br  x16
    //   nop
    append_u32_le(stubs, 0xA9BF47F0u);
    append_u32_le(stubs, 0x58000010u | ((static_cast<uint32_t>(-3) & 0x7FFFFu) << 5));
    append_u32_le(stubs, 0xD61F0200u);
    append_u32_le(stubs, 0xD503201Fu);

    for (const auto& seg : loads) {
        if ((seg.flags & 1u) == 0) continue;
        uint64_t count = seg.fsz / 4;
        for (uint64_t i = 0; i < count; ++i) {
            size_t pos = static_cast<size_t>(seg.off + 4 * i);
            if (read_u32_le(out.patched.data() + pos) != kSvc0Insn) continue;

            int nr = -1;
            for (uint64_t k = 1; k < 24; ++k) {
                if (i < k) break;
                uint32_t y = read_u32_le(out.patched.data() + static_cast<size_t>(seg.off + 4 * (i - k)));
                uint32_t m = y & 0xFFE0001Fu;
                if (m == 0xD2800008u || m == 0x52800008u) {
                    nr = static_cast<int>((y >> 5) & 0xFFFFu);
                    break;
                }
                uint32_t op_hi = (y >> 24) & 0x7Fu;
                if ((y & 31u) == 8u && (op_hi == 0x2Au || op_hi == 0x11u || op_hi == 0x0Bu)) {
                    break;
                }
            }

            uint64_t a = stubs.size();
            uint64_t site = seg.va + 4 * i;
            uint64_t st = end + a;

            if (nr == 220 && i >= 5 &&
                read_u32_le(out.patched.data() + static_cast<size_t>(seg.off + 4 * (i - 5))) == 0xD3407C40u) {
                append_u32_le(stubs, 0x52800000u | 16u);
                append_u32_le(stubs, 0x72A00000u | (0x7E02u << 5) | 16u);
                append_u32_le(stubs, 0x8A300000u);
                append_u32_le(stubs, kSvc0Insn);
                append_u32_le(stubs, encode_branch(0x14000000u, static_cast<int64_t>(site + 4) - static_cast<int64_t>(st + 16)));
                append_u32_le(stubs, 0xD503201Fu);
                write_u32_le(out.patched.data() + pos,
                             encode_branch(0x14000000u, static_cast<int64_t>(st) - static_cast<int64_t>(site)));
                ++out.patched_sites;
                continue;
            }

            if (nr >= 0 && ours.find(nr) == ours.end()) continue;

            append_u32_le(stubs, 0xA9BF7BFDu);
            append_u32_le(stubs, encode_branch(0x94000000u, 8 - static_cast<int64_t>(a + 4)));
            append_u32_le(stubs, 0xA8C17BFDu);
            append_u32_le(stubs, encode_branch(0x14000000u, static_cast<int64_t>(site + 4) - static_cast<int64_t>(st + 12)));
            write_u32_le(out.patched.data() + pos,
                         encode_branch(0x14000000u, static_cast<int64_t>(st) - static_cast<int64_t>(site)));
            ++out.patched_sites;
        }
    }
    return true;
}

// ---- XML/JSON config amenders (O(N), zero std::regex backtracking) ----

std::string amend_audio_policy(std::string_view text) {
    size_t start = text.find("<adapter name=\"primary\"");
    if (start == std::string_view::npos) return std::string(text);
    size_t end_tag = text.find("</adapter>", start);
    if (end_tag == std::string_view::npos) return std::string(text);
    size_t block_end = end_tag + std::strlen("</adapter>");

    std::string block(text.substr(start, block_end - start));

    // Find all <pipe name="(\w+)" ... </pipe> containing FLAG_FAST, FLAG_LOWPOWER, or FLAG_VOIP.
    std::vector<std::string> gone;
    size_t p = 0;
    while (p < block.size()) {
        size_t pipe_start = block.find("<pipe name=\"", p);
        if (pipe_start == std::string::npos) break;
        size_t name_start = pipe_start + std::strlen("<pipe name=\"");
        size_t name_end = block.find('"', name_start);
        if (name_end == std::string::npos) break;
        size_t pipe_end_tag = block.find("</pipe>", name_end);
        if (pipe_end_tag == std::string::npos) break;
        size_t pipe_end = pipe_end_tag + std::strlen("</pipe>");

        std::string_view pname(block.data() + name_start, name_end - name_start);
        bool valid_word = !pname.empty() && std::all_of(pname.begin(), pname.end(), [](unsigned char c) {
            return std::isalnum(c) || c == '_';
        });
        std::string_view pipe_body(block.data() + pipe_start, pipe_end - pipe_start);
        if (valid_word &&
            (pipe_body.find("FLAG_FAST") != std::string_view::npos ||
             pipe_body.find("FLAG_LOWPOWER") != std::string_view::npos ||
             pipe_body.find("FLAG_VOIP") != std::string_view::npos)) {
            gone.emplace_back(pname);
        }
        p = pipe_end;
    }

    // Remove each matching \s*<pipe name="<name>" ... </pipe>
    for (const auto& name : gone) {
        std::string needle = "<pipe name=\"" + name + "\"";
        size_t search = 0;
        while (search < block.size()) {
            size_t hit = block.find(needle, search);
            if (hit == std::string::npos) break;
            size_t close = block.find("</pipe>", hit + needle.size());
            if (close == std::string::npos) break;
            size_t rm_start = hit;
            while (rm_start > 0 && std::isspace(static_cast<unsigned char>(block[rm_start - 1]))) {
                --rm_start;
            }
            size_t rm_end = close + std::strlen("</pipe>");
            block.erase(rm_start, rm_end - rm_start);
            search = rm_start;
        }
    }

    // Filter supportPipes="..." attributes inside the primary adapter block.
    std::set<std::string> gone_set(gone.begin(), gone.end());
    std::string filtered;
    filtered.reserve(block.size());
    size_t cur = 0;
    static constexpr std::string_view kAttr = "supportPipes=\"";
    while (cur < block.size()) {
        size_t hit = block.find(kAttr, cur);
        if (hit == std::string::npos) {
            filtered.append(block, cur, std::string::npos);
            break;
        }
        filtered.append(block, cur, hit - cur);
        size_t val_start = hit + kAttr.size();
        size_t val_end = block.find('"', val_start);
        if (val_end == std::string::npos) {
            filtered.append(block, hit, std::string::npos);
            break;
        }
        std::string_view list(block.data() + val_start, val_end - val_start);
        filtered += kAttr;
        bool first = true;
        size_t i = 0;
        while (i <= list.size()) {
            size_t comma = list.find(',', i);
            if (comma == std::string_view::npos) comma = list.size();
            std::string_view elem = list.substr(i, comma - i);
            if (gone_set.find(trim_ascii(elem)) == gone_set.end()) {
                if (!first) filtered.push_back(',');
                filtered.append(elem.data(), elem.size());
                first = false;
            }
            if (comma == list.size()) break;
            i = comma + 1;
        }
        filtered.push_back('"');
        cur = val_end + 1;
    }

    std::string out;
    out.reserve(text.size());
    out.append(text.data(), start);
    out += filtered;
    out.append(text.data() + block_end, text.size() - block_end);
    return out;
}

std::string amend_resource_schedule(std::string_view text) {
    JsonValue doc;
    std::string err;
    if (!parse_json(text, doc, err) || !doc.is_object()) return std::string(text);
    JsonValue* services = doc.find_mut("services");
    if (!services || !services->is_array()) return std::string(text);

    JsonValue::Array kept;
    kept.reserve(services->as_array().size());
    for (const auto& svc : services->as_array()) {
        bool drop = false;
        if (svc.is_object()) {
            const JsonValue* path = svc.find("path");
            if (path && path->is_array() && path->as_array().size() == 1 &&
                path->as_array()[0].is_string()) {
                const std::string& p0 = path->as_array()[0].as_string();
                static constexpr std::string_view kSuffix = "/hdf_devhost";
                if (p0.size() >= kSuffix.size() &&
                    p0.compare(p0.size() - kSuffix.size(), kSuffix.size(), kSuffix) == 0) {
                    drop = true;
                }
            }
        }
        if (!drop) kept.push_back(svc);
    }
    if (kept.size() == services->as_array().size()) return std::string(text);
    *services = JsonValue(std::move(kept));
    return doc.dump(1, false) + "\n";
}

std::string amend_hgm_policy(std::string_view text) {
    std::string out(text);
    static constexpr std::string_view kFrom = "<Setting id=\"-1\" strategy=\"14\">";
    static constexpr std::string_view kTo = "<Setting id=\"-1\" strategy=\"12\">";
    if (size_t pos = out.find(kFrom); pos != std::string::npos) {
        out.replace(pos, kFrom.size(), kTo);
    }

    static const char* kScenes[] = {
        "WINDOW_MOVE",
        "WINDOW_DRAG",
        "WINDOW_SPLIT",
        "WINDOW_SPLIT_PRE",
        "WINDOW_SPLIT_RECOVER",
        "APPCENTER_SWIPE_MOVING",
        "ENTER_APPCENTER",
        "ENTER_RECENTVIEW",
        "EXIT_RECENTVIEW",
        "SWITCH_DESKTOP",
    };
    for (const char* scene : kScenes) {
        std::string name_attr = std::string("name=\"") + scene + "\"";
        size_t pos = 0;
        while (pos < out.size()) {
            size_t tag = out.find("<Scene", pos);
            if (tag == std::string::npos) break;
            size_t tag_end = out.find('>', tag);
            if (tag_end == std::string::npos) break;
            // Verify whitespace immediately after "<Scene"
            if (tag + 6 < tag_end && std::isspace(static_cast<unsigned char>(out[tag + 6]))) {
                size_t p = tag + 6;
                while (p < tag_end && std::isspace(static_cast<unsigned char>(out[p]))) ++p;
                if (p + name_attr.size() <= tag_end &&
                    out.compare(p, name_attr.size(), name_attr) == 0) {
                    p += name_attr.size();
                    if (p < tag_end && std::isspace(static_cast<unsigned char>(out[p]))) {
                        while (p < tag_end && std::isspace(static_cast<unsigned char>(out[p]))) ++p;
                        static constexpr std::string_view kS4 = "strategy=\"4\"";
                        static constexpr std::string_view kS9 = "strategy=\"9\"";
                        static constexpr std::string_view kS12 = "strategy=\"12\"";
                        if (p + kS4.size() <= tag_end && out.compare(p, kS4.size(), kS4) == 0) {
                            out.replace(p, kS4.size(), kS12);
                            tag_end += kS12.size() - kS4.size();
                        } else if (p + kS9.size() <= tag_end && out.compare(p, kS9.size(), kS9) == 0) {
                            out.replace(p, kS9.size(), kS12);
                            tag_end += kS12.size() - kS9.size();
                        }
                    }
                }
            }
            pos = tag_end + 1;
        }
    }
    return out;
}

bool amend_init_msh_cfg(const std::optional<std::string>& theirs_text,
                        std::string_view ours_text,
                        const std::vector<std::pair<std::string, std::string>>& extra_pre_init_exports,
                        std::string& out,
                        std::string& err,
                        const std::optional<fs::path>& rootfs_dir) {
    JsonValue doc;
    if (!parse_json(ours_text, doc, err) || !doc.is_object()) {
        err = "failed to parse init.msh.cfg: " + err;
        return false;
    }

    auto has_service = [](const JsonValue::Array& svcs, std::string_view name) {
        for (const auto& s : svcs) {
            if (s.is_object()) {
                const auto* n = s.find("name");
                if (n && n->is_string() && n->as_string() == name) return true;
            }
        }
        return false;
    };

    auto is_devhost_path = [](const JsonValue& path) {
        if (!path.is_array() || path.as_array().empty()) return false;
        const auto& p0 = path.as_array()[0];
        static constexpr std::string_view kSuffix = "/hdf_devhost";
        return p0.is_string() &&
               p0.as_string().size() >= kSuffix.size() &&
               p0.as_string().compare(p0.as_string().size() - kSuffix.size(), kSuffix.size(), kSuffix) == 0;
    };

    if (theirs_text.has_value() && !trim_ascii(*theirs_text).empty()) {
        JsonValue fw_doc;
        std::string fw_err;
        if (parse_json(*theirs_text, fw_doc, fw_err) && fw_doc.is_object()) {
            std::map<std::string, JsonValue> fw_by_name;
            auto collect_services = [&](const JsonValue& obj) {
                if (const auto* fw_svcs = obj.find("services"); fw_svcs && fw_svcs->is_array()) {
                    for (const auto& s : fw_svcs->as_array()) {
                        if (s.is_object()) {
                            if (const auto* n = s.find("name"); n && n->is_string()) {
                                fw_by_name[n->as_string()] = s;
                            }
                        }
                    }
                }
            };
            collect_services(fw_doc);

            if (rootfs_dir.has_value()) {
                if (const auto* imports = fw_doc.find("import"); imports && imports->is_array()) {
                    std::error_code ec;
                    fs::path root_real = fs::canonical(*rootfs_dir, ec);
                    if (ec) {
                        ec.clear();
                        root_real = fs::weakly_canonical(*rootfs_dir, ec);
                    }
                    if (!ec) {
                        for (const auto& imp_val : imports->as_array()) {
                            if (!imp_val.is_string()) continue;
                            const std::string& imp = imp_val.as_string();
                            if (imp.empty() || imp.find("..") != std::string::npos) continue;
                            size_t pos = 0;
                            while (pos < imp.size() && imp[pos] == '/') ++pos;
                            if (pos >= imp.size()) continue;
                            fs::path cand = *rootfs_dir / imp.substr(pos);
                            std::error_code cec;
                            if (!fs::is_regular_file(cand, cec)) continue;
                            fs::path cand_real = fs::canonical(cand, cec);
                            if (cec) continue;
                            fs::path rel_check = cand_real.lexically_relative(root_real);
                            if (rel_check.empty() || !rel_check.is_relative() ||
                                rel_check == "." || *rel_check.begin() == "..") {
                                continue;
                            }
                            std::string imp_text, imp_err;
                            JsonValue imp_doc;
                            if (read_all_text(cand_real, imp_text, imp_err) &&
                                parse_json(imp_text, imp_doc, imp_err) &&
                                imp_doc.is_object()) {
                                collect_services(imp_doc);
                            }
                        }
                    }
                }
            }

            if (!fw_by_name.empty()) {
                JsonValue::Array updated;
                if (const auto* ours_svcs = doc.find("services"); ours_svcs && ours_svcs->is_array()) {
                    for (auto s : ours_svcs->as_array()) {
                        bool omit = false;
                        if (s.is_object()) {
                            const auto* name = s.find("name");
                            const auto* path = s.find("path");
                            if (path && is_devhost_path(*path)) {
                                auto it = (name && name->is_string()) ? fw_by_name.find(name->as_string()) : fw_by_name.end();
                                if (it == fw_by_name.end()) {
                                    // Omit hdf_devhost services absent from this firmware so stale
                                    // host IDs never collide with another firmware host.
                                    omit = true;
                                } else if (const auto* fw_path = it->second.find("path"); fw_path && fw_path->is_array()) {
                                    const auto& arr = fw_path->as_array();
                                    if (arr.size() > 5) {
                                        JsonValue::Array trimmed(arr.begin(), arr.begin() + 5);
                                        s.set("path", JsonValue(std::move(trimmed)));
                                    } else {
                                        s.set("path", *fw_path);
                                    }
                                }
                            }
                        }
                        if (!omit) {
                            updated.push_back(std::move(s));
                        }
                    }
                }
                for (const char* extra_host : {"usb_host", "codec_host"}) {
                    auto it = fw_by_name.find(extra_host);
                    if (it != fw_by_name.end() && !has_service(updated, extra_host)) {
                        JsonValue extra = it->second;
                        if (const auto* ep = extra.find("path");
                            ep && is_devhost_path(*ep) && ep->as_array().size() > 5) {
                            const auto& arr = ep->as_array();
                            JsonValue::Array trimmed(arr.begin(), arr.begin() + 5);
                            extra.set("path", JsonValue(std::move(trimmed)));
                        }
                        updated.push_back(std::move(extra));
                    }
                }
                doc.set("services", JsonValue(std::move(updated)));
            }
        }
    }

    if (!doc.find("services") || !doc.find("services")->is_array()) {
        doc.set("services", JsonValue::make_array());
    }
    auto& services = doc.find_mut("services")->as_array_mut();

    auto make_str_array = [](std::initializer_list<const char*> items) {
        JsonValue arr = JsonValue::make_array();
        for (const char* s : items) arr.as_array_mut().emplace_back(s);
        return arr;
    };

    if (!has_service(services, "codec_host")) {
        JsonValue svc = JsonValue::make_object();
        svc.set("name", "codec_host");
        svc.set("path", make_str_array({"/vendor/bin/hdf_devhost", "-i", "24", "-n", "codec_host"}));
        svc.set("uid", "codec_host");
        svc.set("gid", make_str_array({"codec_host", "vcodec", "dev_dma_heap", "graphics"}));
        svc.set("secon", "u:r:codec_host:s0");
        services.push_back(std::move(svc));
    }

    if (!has_service(services, "macmony_clipd")) {
        JsonValue svc = JsonValue::make_object();
        svc.set("name", "macmony_clipd");
        svc.set("path", make_str_array({"/vendor/bin/macmony_clipd"}));
        svc.set("uid", "root");
        svc.set("gid", make_str_array({"root", "system"}));
        svc.set("secon", "u:r:init:s0");
        svc.set("start-mode", "condition");
        svc.set("apl", "system_basic");
        auto perms = make_str_array({"ohos.permission.READ_PASTEBOARD", "ohos.permission.SECURE_PASTE"});
        svc.set("permission", perms);
        svc.set("permission_acls", std::move(perms));
        services.push_back(std::move(svc));
    }

    if (!has_service(services, "macmony_pointerd")) {
        JsonValue svc = JsonValue::make_object();
        svc.set("name", "macmony_pointerd");
        svc.set("path", make_str_array({"/vendor/bin/macmony_pointerd"}));
        svc.set("uid", "root");
        svc.set("gid", make_str_array({"root", "system"}));
        svc.set("secon", "u:r:init:s0");
        svc.set("apl", "system_basic");
        auto perms = make_str_array({
            "ohos.permission.INJECT_INPUT_EVENT",
            "ohos.permission.MANAGE_MOUSE_CURSOR",
            "ohos.permission.INPUT_DEVICE_CONFIGURATOR",
            "ohos.permission.INPUT_DEVICE_CONTROLLER",
            "ohos.permission.CONTROL_DEVICE",
        });
        svc.set("permission", perms);
        svc.set("permission_acls", std::move(perms));
        services.push_back(std::move(svc));
    }

    if (!has_service(services, "macmony_sysd")) {
        JsonValue svc = JsonValue::make_object();
        svc.set("name", "macmony_sysd");
        svc.set("path", make_str_array({"/vendor/bin/macmony_sysd"}));
        svc.set("uid", "root");
        svc.set("gid", make_str_array({"root", "system"}));
        svc.set("secon", "u:r:init:s0");
        svc.set("apl", "system_basic");
        auto perms = make_str_array({
            "ohos.permission.SET_TIME_ZONE",
            "ohos.permission.SET_TIME",
            "ohos.permission.UPDATE_CONFIGURATION",
            "ohos.permission.GET_WIFI_INFO",
            "ohos.permission.SET_WIFI_INFO",
            "ohos.permission.SET_WIFI_CONFIG",
            "ohos.permission.GET_WIFI_CONFIG",
            "ohos.permission.MANAGE_WIFI_CONNECTION",
        });
        svc.set("permission", perms);
        svc.set("permission_acls", std::move(perms));
        services.push_back(std::move(svc));
    }

    if (JsonValue* jobs = doc.find_mut("jobs"); jobs && jobs->is_array()) {
        for (auto& job : jobs->as_array_mut()) {
            if (!job.is_object()) continue;
            const auto* jname = job.find("name");
            if (jname && jname->is_string() && jname->as_string() == "param:bootevent.boot.completed=true") {
                if (!job.find("cmds") || !job.find("cmds")->is_array()) job.set("cmds", JsonValue::make_array());
                auto& cmds = job.find_mut("cmds")->as_array_mut();
                bool found = false;
                for (const auto& c : cmds) {
                    if (c.is_string() && c.as_string() == "start macmony_clipd") found = true;
                }
                if (!found) cmds.emplace_back("start macmony_clipd");
                break;
            }
        }
        if (!extra_pre_init_exports.empty()) {
            for (auto& job : jobs->as_array_mut()) {
                if (!job.is_object()) continue;
                const auto* jname = job.find("name");
                if (jname && jname->is_string() && jname->as_string() == "pre-init") {
                    if (!job.find("cmds") || !job.find("cmds")->is_array()) job.set("cmds", JsonValue::make_array());
                    auto& cmds = job.find_mut("cmds")->as_array_mut();
                    for (const auto& [k, v] : extra_pre_init_exports) {
                        std::string prefix = "export " + k + " ";
                        cmds.erase(std::remove_if(cmds.begin(), cmds.end(), [&](const JsonValue& c) {
                            return c.is_string() && c.as_string().rfind(prefix, 0) == 0;
                        }), cmds.end());
                        cmds.emplace_back(prefix + v);
                    }
                    break;
                }
            }
        }
    }

    out = doc.dump(1, false) + "\n";
    return true;
}

std::string amend_compose_package_content(std::string_view text) {
    std::string out(text);
    static constexpr std::string_view kFrom = ">yes<";
    static constexpr std::string_view kTo = ">no<";
    size_t pos = 0;
    while ((pos = out.find(kFrom, pos)) != std::string::npos) {
        out.replace(pos, kFrom.size(), kTo);
        pos += kTo.size();
    }
    return out;
}

std::string amend_display_manager_config(std::string_view text) {
    std::string out(text);
    static constexpr std::string_view kOpen = "<dpi>";
    static constexpr std::string_view kClose = "</dpi>";
    size_t pos = out.find(kOpen);
    while (pos != std::string::npos) {
        size_t num_start = pos + kOpen.size();
        size_t close = out.find(kClose, num_start);
        if (close == std::string::npos) break;
        bool all_digits = (close > num_start);
        for (size_t i = num_start; i < close; ++i) {
            if (!std::isdigit(static_cast<unsigned char>(out[i]))) {
                all_digits = false;
                break;
            }
        }
        if (all_digits) {
            out.replace(num_start, close - num_start, "0");
            break;
        }
        pos = out.find(kOpen, num_start);
    }
    return out;
}

std::string amend_disk_config(std::string_view orig_text) {
    std::string out(orig_text);
    if (!out.empty() && out.back() != '\n') out.push_back('\n');
    out += "sysPattern /devices/platform/40000000.pci/pci0000:00/*/usb* label disk flag 0\n";
    out += "sysPattern /devices/pci0000:00/*/usb* label disk flag 0\n";
    return out;
}

// ---- Zstd decompression & payload extraction ----

bool decompress_zstd_to_fd(const fs::path& src_path,
                           int out_fd,
                           std::string* out_sha256,
                           uint64_t* out_src_bytes,
                           std::string& err) {
    int in_fd = ::open(src_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (in_fd < 0) {
        err = "open(" + src_path.string() + "): " + std::strerror(errno);
        return false;
    }

    ZSTD_DStream* dstream = ZSTD_createDStream();
    if (!dstream) {
        ::close(in_fd);
        err = "ZSTD_createDStream failed";
        return false;
    }
    size_t init_ret = ZSTD_initDStream(dstream);
    if (ZSTD_isError(init_ret)) {
        err = std::string("ZSTD_initDStream: ") + ZSTD_getErrorName(init_ret);
        ZSTD_freeDStream(dstream);
        ::close(in_fd);
        return false;
    }

    std::vector<uint8_t> in_buf(ZSTD_DStreamInSize());
    std::vector<uint8_t> out_buf(ZSTD_DStreamOutSize());
    Sha256 hasher;
    uint64_t total_in = 0;
    size_t last_ret = 0;
    bool ok = true;

    while (ok) {
        ssize_t n = ::read(in_fd, in_buf.data(), in_buf.size());
        if (n < 0) {
            if (errno == EINTR) continue;
            err = "read(" + src_path.string() + "): " + std::strerror(errno);
            ok = false;
            break;
        }
        if (n == 0) break;
        total_in += static_cast<uint64_t>(n);
        if (out_sha256) hasher.update(in_buf.data(), static_cast<size_t>(n));

        ZSTD_inBuffer zin {in_buf.data(), static_cast<size_t>(n), 0};
        while (zin.pos < zin.size) {
            ZSTD_outBuffer zout {out_buf.data(), out_buf.size(), 0};
            last_ret = ZSTD_decompressStream(dstream, &zout, &zin);
            if (ZSTD_isError(last_ret)) {
                err = std::string("ZSTD_decompressStream: ") + ZSTD_getErrorName(last_ret);
                ok = false;
                break;
            }
            if (zout.pos > 0 && !write_all_fd(out_fd, out_buf.data(), zout.pos, err)) {
                ok = false;
                break;
            }
        }
    }

    ZSTD_freeDStream(dstream);
    ::close(in_fd);

    if (ok && last_ret != 0) {
        err = "truncated zstd frame in " + src_path.filename().string();
        return false;
    }
    if (ok && out_sha256) *out_sha256 = hasher.final_hex();
    if (ok && out_src_bytes) *out_src_bytes = total_in;
    return ok;
}

bool extract_payload_tar_zst(const fs::path& payload_zst,
                             const fs::path& dest_dir,
                             const fs::path& tar_bin,
                             const std::string& expected_sha256,
                             uint64_t expected_bytes,
                             std::string& err) {
    if (!ensure_dirs(dest_dir, err)) return false;

    ::signal(SIGPIPE, SIG_IGN);

    int pipefd[2];
    if (::pipe(pipefd) != 0) {
        err = std::string("pipe: ") + std::strerror(errno);
        return false;
    }

    pid_t pid = ::fork();
    if (pid < 0) {
        err = std::string("fork: ") + std::strerror(errno);
        ::close(pipefd[0]);
        ::close(pipefd[1]);
        return false;
    }
    if (pid == 0) {
        ::close(pipefd[1]);
        ::dup2(pipefd[0], STDIN_FILENO);
        ::close(pipefd[0]);
        std::string tb = tar_bin.string();
        std::string dd = dest_dir.string();
        char* const argv[] = {
            const_cast<char*>(tb.c_str()),
            const_cast<char*>("-xf"),
            const_cast<char*>("-"),
            const_cast<char*>("-C"),
            const_cast<char*>(dd.c_str()),
            nullptr,
        };
        ::execv(argv[0], argv);
        _exit(127);
    }

    ::close(pipefd[0]);
    std::string actual_sha;
    uint64_t actual_bytes = 0;
    bool dec_ok = decompress_zstd_to_fd(payload_zst, pipefd[1], &actual_sha, &actual_bytes, err);
    ::close(pipefd[1]);

    int status = 0;
    while (::waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            if (dec_ok) err = std::string("waitpid(tar): ") + std::strerror(errno);
            return false;
        }
    }
    if (!dec_ok) return false;
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        err = "tar extraction of payload.tar.zst failed (rc=" +
              std::to_string(WIFEXITED(status) ? WEXITSTATUS(status) : 128) + ")";
        return false;
    }
    if (expected_bytes > 0 && actual_bytes != expected_bytes) {
        err = "payload.tar.zst size mismatch: got " + std::to_string(actual_bytes) +
              ", expected " + std::to_string(expected_bytes);
        return false;
    }
    if (!expected_sha256.empty() && actual_sha != expected_sha256) {
        err = "payload.tar.zst SHA-256 mismatch: got " + actual_sha + ", expected " + expected_sha256;
        return false;
    }
    return true;
}

// ---- Full rootfs staging (100% parity with stage_rootfs_inner.sh) ----

bool stage_rootfs(const fs::path& mnt_dir,
                  const fs::path& payload_dir,
                  const StageOptions& opts,
                  std::string& err) {
    fs::path root = mnt_dir / "root";
    fs::path orig = mnt_dir / "original";
    fs::path run = mnt_dir / "run";

    std::error_code ec;
    if (!fs::is_directory(root / "system" / "lib", ec)) {
        err = "/root/system/lib missing in ext4 image";
        return false;
    }

    ino_t data_ino_before = 0;
    if (opts.upgrade_in_place) {
        struct stat st {};
        if (::stat((root / "data").c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) {
            err = "upgrade-runtime requires existing /root/data directory";
            return false;
        }
        data_ino_before = st.st_ino;
    }

    if (!ensure_dirs(orig, err) ||
        !ensure_dirs(run, err) ||
        !ensure_dirs(mnt_dir / "recovery" / "lib64", err)) {
        return false;
    }

    // 1. Preserve pristine firmware originals before any mutation.
    auto backup_orig = [&](std::string_view rel) -> bool {
        fs::path src = root / rel;
        fs::path dst = orig / rel;
        if (path_exists_no_follow(src) && !path_exists_no_follow(dst)) {
            if (!copy_file_with_mode(src, dst, std::nullopt, err)) return false;
        }
        return true;
    };

    for (const char* rel : {
             "system/lib/ld-musl-aarch64.so.1",
             "system/lib64/libluminance_ext.z.so",
             "chip_prod/etc/init/hdf_devhost.cfg",
             "chip_prod/etc/init/CameraDaemon.cfg",
             "vendor/etc/audio/audio_policy_config.xml",
             "system/etc/init/resource_schedule_service.cfg",
             "sys_prod/etc/graphic/hgm_policy_config.xml",
             "system/etc/storage_daemon/disk_config",
             "system/etc/disk_manager/disk_config",
             "system/etc/drm/drm_plugin_lazyloding.cfg",
             "system/profile/activation_lock.json",
             "vendor/lib64/hw/vendorGnssAdapter.so",
         }) {
        if (!backup_orig(rel)) return false;
    }

    // 2. Move hardware vendor/etc/init aside (kind=pc).
    fs::path vendor_init = root / "vendor" / "etc" / "init";
    fs::path vendor_init_hw = root / "vendor" / "etc" / "init.hw";
    if (fs::is_directory(vendor_init, ec) && !path_exists_no_follow(vendor_init_hw)) {
        if (::rename(vendor_init.c_str(), vendor_init_hw.c_str()) != 0) {
            err = std::string("rename(vendor/etc/init -> init.hw): ") + std::strerror(errno);
            return false;
        }
    }
    if (!ensure_dirs(vendor_init, err)) return false;

    // 3. Top-level symlinks and standard runtime directories.
    if (!prepare_rootfs_skeleton(root, mnt_dir, err)) return false;
    for (const char* d : {
             "mnt/sandbox", "mnt/data", "dev/block", "dev/msh", "dev/msh_shaders",
             "dev/unix/socket", "dev/memcg", "dev/cpuset", "dev/cpuctl",
             "dev/__parameters__", "data/log",
         }) {
        if (!ensure_dirs(root / d, err)) return false;
    }
    ::chmod((root / "tmp").c_str(), 01777);
    ::chmod((root / "dev" / "msh_shaders").c_str(), 01777);
    ::chmod((root / "dev" / "msh").c_str(), 0777);

    // 3b. Software security chip secrets (/dev/msh_tee), preserved if already present.
    if (!provision_msh_tee(root, err)) return false;

    // 3c. Runtime params, OOBE config, compose_package_content.xml, display_manager_config.xml, zone.
    if (fs::is_directory(root / "sys_prod" / "etc" / "param", ec)) {
        static constexpr std::string_view kMshPara =
            "const.bootanimation.bootsound=0\n"
            "persist.graphic.bootsound.enabled=0\n"
            "const.graphics.rgba_1010108_supported=false\n"
            "persist.sys.graphic.hdrimage.enabled=1\n"
            "persist.sys.graphic.hdrvideo.enabled=1\n"
            "rosen.hardCursor.enabled=1\n";
        if (!write_file_text(root / "sys_prod" / "etc" / "param" / "msh.para", kMshPara, 0644, err)) return false;
    }

    static constexpr std::string_view kOobePage =
        "[{\"key\":\"activation_lock\",\"action\":\"delete\"},"
        "{\"key\":\"activation_lock_fail\",\"action\":\"delete\"},"
        "{\"key\":\"recover_key\",\"action\":\"delete\"},"
        "{\"key\":\"recovery_key_cloud\",\"action\":\"delete\"}]\n";
    if (!write_file_text(root / "sys_prod" / "etc" / "oobe" / "oobe_page.json", kOobePage, 0644, err)) return false;

    // Disable DRM lazy-load service lookup so browser copy-protection checks do not stall waiting for absent DRM drivers.
    static constexpr std::string_view kDrmLazyLoadCfg =
        "{\"plugin_services\":{\"lazy_load_service\":[]}}\n";
    if (!write_file_text(root / "system" / "etc" / "drm" / "drm_plugin_lazyloding.cfg",
                         kDrmLazyLoadCfg, 0644, err)) {
        return false;
    }

    // Disable activation_lock SA (65920): from HarmonyOS 7.0.0.130 on, package install
    // queries it and blocks waiting for Huawei cloud servers that never respond here.
    static constexpr std::string_view kActivationLockProfile =
        "{\"process\":\"activation_lock\",\"systemability\":[]}\n";
    if (!write_file_text(root / "system" / "profile" / "activation_lock.json",
                         kActivationLockProfile, 0644, err)) {
        return false;
    }

    if (fs::is_regular_file(root / "sys_prod" / "etc" / "xml" / "compose_package_content.xml", ec)) {
        if (!backup_orig("sys_prod/etc/xml/compose_package_content.xml")) return false;
        std::string xml;
        if (!read_all_text(orig / "sys_prod" / "etc" / "xml" / "compose_package_content.xml", xml, err)) return false;
        if (!write_file_text(root / "sys_prod" / "etc" / "xml" / "compose_package_content.xml",
                             amend_compose_package_content(xml), 0644, err)) {
            return false;
        }
    }
    if (fs::is_regular_file(root / "sys_prod" / "etc" / "window" / "resources" / "display_manager_config.xml", ec)) {
        if (!backup_orig("sys_prod/etc/window/resources/display_manager_config.xml")) return false;
        std::string xml;
        if (!read_all_text(orig / "sys_prod" / "etc" / "window" / "resources" / "display_manager_config.xml", xml, err)) {
            return false;
        }
        if (!write_file_text(root / "sys_prod" / "etc" / "window" / "resources" / "display_manager_config.xml",
                             amend_display_manager_config(xml), 0644, err)) {
            return false;
        }
    }

    fs::path zone_file = root / "dev" / "msh" / "zone";
    if (!opts.upgrade_in_place || !path_exists_no_follow(zone_file)) {
        std::string eff_zone = opts.zone.empty() ? std::string("UTC") : opts.zone;
        if (!write_file_text(zone_file, eff_zone + "\n", 0644, err)) return false;
    }

    // Virtual battery + AC supply.
    fs::path bat_dir = root / "sys" / "class" / "power_supply" / "battery";
    fs::path usb_dir = root / "sys" / "class" / "power_supply" / "usb";
    if (!ensure_dirs(bat_dir, err) || !ensure_dirs(usb_dir, err)) return false;
    for (const auto& [k, v] : std::vector<std::pair<const char*, const char*>>{
             {"type", "Battery"}, {"present", "1"}, {"status", "Full"}, {"health", "Good"},
             {"technology", "Li-ion"}, {"temp", "250"}, {"voltage_now", "4200000"},
             {"current_now", "0"}, {"current_avg", "0"}, {"charge_counter", "4000000"},
             {"charge_now", "4000000"}, {"charge_full", "4000000"}, {"capacity", "100"},
         }) {
        if (!write_file_text(bat_dir / k, std::string(v) + "\n", 0644, err)) return false;
    }
    if (!write_file_text(usb_dir / "type", "Mains\n", 0644, err) ||
        !write_file_text(usb_dir / "online", "1\n", 0644, err)) {
        return false;
    }

    // Virtual net sysfs matching runtime/net.cc.
    struct NetSpec {
        const char* iface;
        const char* addr;
        const char* mtu;
        const char* operstate;
        const char* type;
        const char* ifindex;
        const char* flags;
    };
    for (const NetSpec& ns : {
             NetSpec{"lo", "00:00:00:00:00:00", "65536", "unknown", "772", "1", "0x9"},
             NetSpec{"eth0", "02:6d:73:68:00:01", "1500", "up", "1", "2", "0x1003"},
             NetSpec{"wlan0", "02:6d:73:68:00:02", "1500", "up", "1", "3", "0x1003"},
             NetSpec{"rmnet0", "02:6d:73:68:00:03", "1500", "up", "1", "4", "0x1003"},
         }) {
        fs::path d = root / "sys" / "class" / "net" / ns.iface;
        if (!ensure_dirs(d / "statistics", err)) return false;
        if (!write_file_text(d / "address", std::string(ns.addr) + "\n", 0644, err) ||
            !write_file_text(d / "mtu", std::string(ns.mtu) + "\n", 0644, err) ||
            !write_file_text(d / "carrier", "1\n", 0644, err) ||
            !write_file_text(d / "operstate", std::string(ns.operstate) + "\n", 0644, err) ||
            !write_file_text(d / "type", std::string(ns.type) + "\n", 0644, err) ||
            !write_file_text(d / "speed", "1000\n", 0644, err) ||
            !write_file_text(d / "duplex", "full\n", 0644, err) ||
            !write_file_text(d / "ifindex", std::string(ns.ifindex) + "\n", 0644, err) ||
            !write_file_text(d / "flags", std::string(ns.flags) + "\n", 0644, err)) {
            return false;
        }
        for (const char* stat_name : {
                 "rx_bytes", "tx_bytes", "rx_packets", "tx_packets",
                 "rx_errors", "tx_errors", "rx_dropped", "tx_dropped",
             }) {
            if (!write_file_text(d / "statistics" / stat_name, "0\n", 0644, err)) return false;
        }
    }

    // Virtual input devices event0..4 matching runtime/dev.cc sticky-bit kind encoding.
    if (!ensure_dirs(root / "dev" / "input", err) ||
        !ensure_dirs(root / "sys" / "class" / "input", err) ||
        !ensure_dirs(root / "sys" / "dev" / "char", err)) {
        return false;
    }
    struct InputSpec {
        int n;
        const char* name;
        const char* props;
    };
    for (const InputSpec& is : {
             InputSpec{0, "msh touch screen", "PROP=2\nEV=b\nKEY=400 0 0 0 0 0\nABS=260800000000003"},
             InputSpec{1, "msh keys", "PROP=0\nEV=3\nKEY=40000000 1e000000000000 0"},
             InputSpec{2, "msh keyboard", "PROP=0\nEV=100003\nKEY=1ffffffffffffff ffffffffffffffff ffffffffffffffff fffffffffffffffe"},
             InputSpec{3, "msh mouse", "PROP=0\nEV=7\nKEY=1f0000 0 0 0 0\nREL=1943"},
             InputSpec{4, "msh touchpad", "PROP=5\nEV=b\nKEY=e520 10000 0 0 0 0\nABS=260800000000003"},
         }) {
        int prod = (is.n < 2) ? 1 : is.n;
        std::string nstr = std::to_string(is.n);
        std::string minor_str = std::to_string(64 + is.n);
        fs::path idev = root / "sys" / "devices" / "virtual" / "input" / ("input" + nstr);
        fs::path iev = idev / ("event" + nstr);
        if (!ensure_dirs(iev, err)) return false;

        if (!write_file_text(idev / "name", std::string(is.name) + "\n", 0644, err)) return false;
        std::string idev_uev = "PRODUCT=6/1/" + std::to_string(prod) + "/1\n"
                               "NAME=\"" + std::string(is.name) + "\"\n"
                               "PHYS=\"msh/input" + nstr + "\"\n" +
                               std::string(is.props) + "\n";
        if (!write_file_text(idev / "uevent", idev_uev, 0644, err)) return false;
        std::string iev_uev = "MAJOR=13\nMINOR=" + minor_str + "\nDEVNAME=input/event" + nstr + "\n";
        if (!write_file_text(iev / "uevent", iev_uev, 0644, err)) return false;
        if (!write_file_text(iev / "dev", "13:" + minor_str + "\n", 0644, err)) return false;

        if (!ensure_symlink(idev / "subsystem", "../../../../../class/input", err) ||
            !ensure_symlink(iev / "subsystem", "../../../../../../class/input", err) ||
            !ensure_symlink(root / "sys" / "class" / "input" / ("input" + nstr),
                            "../../devices/virtual/input/input" + nstr, err) ||
            !ensure_symlink(root / "sys" / "class" / "input" / ("event" + nstr),
                            "../../devices/virtual/input/input" + nstr + "/event" + nstr, err) ||
            !ensure_symlink(root / "sys" / "dev" / "char" / ("13:" + minor_str),
                            "../../devices/virtual/input/input" + nstr + "/event" + nstr, err)) {
            return false;
        }

        fs::path fifo = root / "dev" / "input" / ("event" + nstr);
        ::unlink(fifo.c_str());
        if (::mkfifo(fifo.c_str(), 0666) != 0) {
            err = "mkfifo(" + fifo.string() + "): " + std::strerror(errno);
            return false;
        }
        mode_t fmode = static_cast<mode_t>(01660 | (is.n & 7));
        if (::chmod(fifo.c_str(), fmode) != 0) {
            err = "chmod(" + fifo.string() + "): " + std::strerror(errno);
            return false;
        }
    }
    fs::path input0_size = root / "sys" / "devices" / "virtual" / "input" / "input0" / "size";
    if (!opts.upgrade_in_place || !path_exists_no_follow(input0_size)) {
        if (!write_file_text(input0_size, "1280 800", 0666, err)) return false;
    }

    // 4. Overlay vendor/etc configs, mask unsupported hardware services, virtual USB sysfs.
    for (const char* d : {
             "vendor/etc", "vendor/bin", "vendor/lib64/passthrough/indirect",
             "vendor/lib64/chipsetsdk", "vendor/etc/vulkan/icd.d",
             "system/lib64/ndk", "system/etc/multimodalinput",
         }) {
        if (!ensure_dirs(root / d, err)) return false;
    }

    fs::path overlay = payload_dir / "overlay";
    if (!copy_file_with_mode(overlay / "vendor_etc" / "fstab.msh",
                             root / "vendor" / "etc" / "fstab.msh", 0644, err)) {
        return false;
    }

    std::string ours_init_cfg;
    if (!read_all_text(overlay / "vendor_etc" / "init.msh.cfg", ours_init_cfg, err)) return false;
    std::optional<std::string> theirs_init_cfg;
    if (fs::is_regular_file(orig / "chip_prod" / "etc" / "init" / "hdf_devhost.cfg", ec)) {
        std::string tmp;
        if (!read_all_text(orig / "chip_prod" / "etc" / "init" / "hdf_devhost.cfg", tmp, err)) return false;
        theirs_init_cfg = std::move(tmp);
    }
    std::string amended_init_cfg;
    if (!amend_init_msh_cfg(
            theirs_init_cfg,
            ours_init_cfg,
            {
                {"MACMONY_VK_ICD", opts.vk_icd},
                {"MACMONY_DISP_TRANSPORT", "vsock"},
                {"MACMONY_DISP_VSOCK_PORT", opts.disp_port},
                {"MACMONY_AUDIO_TRANSPORT", "alsa"},
                {"MACMONY_VIDEO_TRANSPORT", "vsock"},
                {"MACMONY_VIDEO_VSOCK_PORT", "5003"},
                {"MACMONY_FRAME_PROFILE", "0"},
            },
            amended_init_cfg,
            err,
            root)) {
        return false;
    }
    if (!write_file_text(root / "vendor" / "etc" / "init.msh.cfg", amended_init_cfg, 0644, err)) return false;

    std::string masked_text;
    if (!read_all_text(overlay / "masked", masked_text, err)) return false;
    std::vector<std::string> masked_cfgs;
    std::vector<std::string> masked_removals;
    {
        std::istringstream iss(masked_text);
        std::string line;
        while (std::getline(iss, line)) {
            line = trim_ascii(line);
            if (line.empty()) continue;
            while (!line.empty() && line.front() == '/') line.erase(line.begin());
            if (line.size() >= 4 && line.compare(line.size() - 4, 4, ".cfg") == 0) {
                masked_cfgs.push_back(line);
            } else {
                masked_removals.push_back(line);
            }
        }
    }
    masked_cfgs.emplace_back("chip_prod/etc/init/CameraDaemon.cfg");
    masked_cfgs.emplace_back("chip_prod/etc/init/hdf_devhost.cfg");

    fs::path empty_cfg = overlay / "empty.cfg";
    for (const auto& rel : masked_cfgs) {
        if (!backup_orig(rel)) return false;
        if (!copy_file_with_mode(empty_cfg, root / rel, 0644, err)) return false;
    }
    for (const auto& rel : masked_removals) {
        if (!backup_orig(rel)) return false;
        ::unlink((root / rel).c_str());
    }

    // Virtual USB sysfs (gadget0 + dual_role_pd/port0).
    fs::path g1 = root / "sys" / "devices" / "virtual" / "gadget_usb" / "gadget0";
    if (!ensure_dirs(root / "sys" / "bus" / "usb" / "devices", err) ||
        !ensure_dirs(root / "sys" / "class" / "gadget_usb", err) ||
        !ensure_dirs(g1, err)) {
        return false;
    }
    if (!write_file_text(g1 / "state", "DISCONNECTED\n", 0644, err) ||
        !ensure_symlink(root / "sys" / "class" / "gadget_usb" / "gadget0",
                        "../../devices/virtual/gadget_usb/gadget0", err)) {
        return false;
    }
    fs::path g2 = root / "sys" / "devices" / "virtual" / "dual_role_pd" / "port0";
    if (!ensure_dirs(root / "dev" / "bus" / "usb" / "001", err) ||
        !ensure_dirs(root / "sys" / "class" / "dual_role_pd", err) ||
        !ensure_dirs(g2, err)) {
        return false;
    }
    if (!write_file_text(g2 / "supported_modes", "ufp dfp", 0644, err) ||
        !write_file_text(g2 / "mode", "dfp", 0644, err) ||
        !write_file_text(g2 / "data_role", "host", 0644, err) ||
        !write_file_text(g2 / "power_role", "source", 0644, err) ||
        !ensure_symlink(root / "sys" / "class" / "dual_role_pd" / "port0",
                        "../../devices/virtual/dual_role_pd/port0", err)) {
        return false;
    }

    // Overlay multimodalinput JSONs.
    fs::path mmi_src = overlay / "multimodalinput";
    if (fs::is_directory(mmi_src, ec)) {
        for (const auto& entry : fs::directory_iterator(mmi_src, ec)) {
            if (entry.path().extension() == ".json" && entry.is_regular_file(ec)) {
                if (!copy_file_with_mode(entry.path(),
                                         root / "system" / "etc" / "multimodalinput" / entry.path().filename(),
                                         0644, err)) {
                    return false;
                }
            }
        }
    }

    // 5. Amend firmware configs from /original/.
    if (fs::is_regular_file(orig / "vendor" / "etc" / "audio" / "audio_policy_config.xml", ec)) {
        std::string txt;
        if (!read_all_text(orig / "vendor" / "etc" / "audio" / "audio_policy_config.xml", txt, err)) return false;
        if (!write_file_text(root / "vendor" / "etc" / "audio" / "audio_policy_config.xml",
                             amend_audio_policy(txt), 0644, err)) {
            return false;
        }
    }
    if (fs::is_regular_file(orig / "system" / "etc" / "init" / "resource_schedule_service.cfg", ec)) {
        std::string txt;
        if (!read_all_text(orig / "system" / "etc" / "init" / "resource_schedule_service.cfg", txt, err)) return false;
        if (!write_file_text(root / "system" / "etc" / "init" / "resource_schedule_service.cfg",
                             amend_resource_schedule(txt), 0644, err)) {
            return false;
        }
    }
    if (fs::is_regular_file(orig / "sys_prod" / "etc" / "graphic" / "hgm_policy_config.xml", ec)) {
        std::string txt;
        if (!read_all_text(orig / "sys_prod" / "etc" / "graphic" / "hgm_policy_config.xml", txt, err)) return false;
        if (!write_file_text(root / "sys_prod" / "etc" / "graphic" / "hgm_policy_config.xml",
                             amend_hgm_policy(txt), 0644, err)) {
            return false;
        }
    }

    // 5b. PCIe XHCI USB mass-storage sysPaths in storage_daemon & disk_manager.
    for (const char* dc : {"system/etc/storage_daemon/disk_config", "system/etc/disk_manager/disk_config"}) {
        if (fs::is_regular_file(orig / dc, ec)) {
            std::string txt;
            if (!read_all_text(orig / dc, txt, err)) return false;
            if (!write_file_text(root / dc, amend_disk_config(txt), 0644, err)) return false;
        }
    }

    // 6. Patch ld-musl-aarch64.so.1 -> patched binary + companion .stubs.
    std::string entry_text, calls_text;
    if (!read_all_text(payload_dir / "msh.entry", entry_text, err)) return false;
    if (!read_all_text(payload_dir / "runtime" / "calls.h", calls_text, err)) return false;

    uint64_t entry_addr = 0;
    {
        std::string trimmed = trim_ascii(entry_text);
        char* endp = nullptr;
        errno = 0;
        entry_addr = std::strtoull(trimmed.c_str(), &endp, 16);
        if (errno != 0 || !endp || *endp != '\0' || entry_addr == 0) {
            err = "invalid msh.entry address: " + trimmed;
            return false;
        }
    }
    auto ours_calls = parse_calls_header(calls_text);
    if (ours_calls.empty()) {
        err = "calls.h yielded empty syscall set";
        return false;
    }

    fs::path orig_musl = orig / "system" / "lib" / "ld-musl-aarch64.so.1";
    fs::path live_musl = root / "system" / "lib" / "ld-musl-aarch64.so.1";
    std::vector<uint8_t> raw_musl, pristine_musl;
    if (fs::is_regular_file(orig_musl, ec)) {
        if (!read_all_bytes(orig_musl, raw_musl, err)) return false;
        if (!restore_pristine(raw_musl, pristine_musl, err)) return false;
        if (pristine_musl != raw_musl) {
            if (!write_file_bytes(orig_musl, pristine_musl.data(), pristine_musl.size(), 0755, err)) return false;
        }
    } else {
        if (!read_all_bytes(live_musl, raw_musl, err)) return false;
        if (!restore_pristine(raw_musl, pristine_musl, err)) return false;
        if (!write_file_bytes(orig_musl, pristine_musl.data(), pristine_musl.size(), 0755, err)) return false;
    }

    PatchMuslResult patched;
    if (!patch_musl(pristine_musl, entry_addr, ours_calls, patched, err)) return false;
    if (!write_file_bytes(live_musl, patched.patched.data(), patched.patched.size(), 0755, err) ||
        !write_file_bytes(root / "system" / "lib" / "ld-musl-aarch64.so.1.stubs",
                          patched.stubs.data(), patched.stubs.size(), 0644, err)) {
        return false;
    }

    // 7. Install msh, drivers, chip, Mesa Venus + Zink/EGL (+ optional lvp), daemons, macmony-boot.sh.
    if (!copy_file_with_mode(payload_dir / "msh", mnt_dir / "msh", 0755, err)) return false;

    for (const char* req_bin : {"hdfload", "msh_zone", "msh_follow"}) {
        if (!copy_file_with_mode(payload_dir / "drivers" / "bin" / req_bin,
                                 root / "vendor" / "bin" / req_bin, 0755, err)) {
            return false;
        }
    }
    for (const char* opt_bin : {
             "venus_smoke", "zink_egl_smoke", "macmony_clipd", "macmony_pointerd",
             "macmony_sysd", "audio_alsa_smoke", "net_smoke",
         }) {
        fs::path src = payload_dir / "drivers" / "bin" / opt_bin;
        if (fs::is_regular_file(src, ec)) {
            if (!copy_file_with_mode(src, root / "vendor" / "bin" / opt_bin, 0755, err)) return false;
        }
    }

    for (const char* root_bin : {"macmony_inputd", "macmony_sideloadd"}) {
        fs::path src = payload_dir / root_bin;
        if (!fs::is_regular_file(src, ec)) src = payload_dir / "drivers" / "bin" / root_bin;
        if (fs::is_regular_file(src, ec)) {
            if (!copy_file_with_mode(src, mnt_dir / root_bin, 0755, err)) return false;
        }
    }

    if (!copy_tree_overwrite(payload_dir / "drivers" / "vendor" / "lib64",
                             root / "vendor" / "lib64", err)) {
        return false;
    }
    // Remove legacy top-level vendorGnssAdapter.so from older staged images (now installed under hw/).
    ::unlink((root / "vendor" / "lib64" / "vendorGnssAdapter.so").c_str());

    fs::path lum_src = payload_dir / "drivers" / "system" / "lib64" / "libluminance_ext.z.so";
    if (fs::is_regular_file(lum_src, ec)) {
        if (!copy_file_with_mode(lum_src, root / "system" / "lib64" / "libluminance_ext.z.so", 0644, err)) {
            return false;
        }
    }
    if (!copy_file_with_mode(payload_dir / "drivers" / "bin" / "libteec.so",
                             root / "system" / "lib64" / "ndk" / "libteec.so", 0644, err)) {
        return false;
    }
    if (!copy_file_with_mode(payload_dir / "chip" / "out" / "libuser_auth_tee.z.so",
                             root / "system" / "lib64" / "ndk" / "libuser_auth_tee.z.so", 0644, err)) {
        return false;
    }
    if (!copy_file_with_mode(payload_dir / "drivers" / "bin" / "libmsh_recovery.so",
                             mnt_dir / "recovery" / "lib64" / "libmsh_recovery.so", 0644, err)) {
        return false;
    }

    if (!copy_file_with_mode(payload_dir / "chip" / "out" / "libpin_auth_interface_service_3.0.z.so",
                             root / "vendor" / "lib64" / "libpin_auth_interface_service_3.0.z.so", 0644, err) ||
        !copy_file_with_mode(payload_dir / "chip" / "out" / "libuser_auth_interface_service_4.1.z.so",
                             root / "vendor" / "lib64" / "libuser_auth_interface_service_4.1.z.so", 0644, err) ||
        !copy_file_with_mode(payload_dir / "chip" / "out" / "libhuks_ca_hdi.z.so",
                             root / "vendor" / "lib64" / "passthrough" / "indirect" / "libhuks_ca_hdi.z.so", 0644, err)) {
        return false;
    }

    fs::path mesa_out = payload_dir / "mesa" / "out";
    if (fs::is_directory(mesa_out, ec)) {
        for (const auto& entry : fs::directory_iterator(mesa_out, ec)) {
            if (!entry.is_regular_file(ec)) continue;
            std::string name = entry.path().filename().string();
            if (name.rfind("lib", 0) == 0 && name.find(".so") != std::string::npos) {
                if (!copy_file_with_mode(entry.path(),
                                         root / "vendor" / "lib64" / "passthrough" / name, 0644, err)) {
                    return false;
                }
            }
        }
    }

    fs::path mesa_gles = mesa_out / "gles";
    if (fs::is_directory(mesa_gles, ec)) {
        for (const auto& entry : fs::directory_iterator(mesa_gles, ec)) {
            if (!entry.is_regular_file(ec)) continue;
            std::string base = entry.path().filename().string();
            bool is_impl = base.size() >= 8 && base.compare(base.size() - 8, 8, "_impl.so") == 0;
            bool is_gallium = base.rfind("libgallium", 0) == 0 &&
                              base.size() >= 3 && base.compare(base.size() - 3, 3, ".so") == 0;
            if (is_impl || is_gallium) {
                if (!copy_file_with_mode(entry.path(),
                                         root / "vendor" / "lib64" / "passthrough" / base, 0644, err)) {
                    return false;
                }
                if (!ensure_symlink(root / "vendor" / "lib64" / "chipsetsdk" / base,
                                    "../passthrough/" + base, err)) {
                    return false;
                }
            }
        }
    }

    // Back up firmware Vulkan ICD manifests and remove non-v210 entries (e.g. vulkan_driver_v350.json)
    // so the Vulkan loader only enumerates Macmony's vulkan.msh.so ICD.
    fs::path vk_icd_dir = root / "vendor" / "etc" / "vulkan" / "icd.d";
    if (fs::is_directory(vk_icd_dir, ec)) {
        std::vector<std::string> icd_names;
        for (const auto& entry : fs::directory_iterator(vk_icd_dir, ec)) {
            std::error_code eec;
            if (entry.is_directory(eec)) continue;
            std::string name = entry.path().filename().string();
            if (name.size() >= 5 && name.compare(name.size() - 5, 5, ".json") == 0) {
                icd_names.push_back(std::move(name));
            }
        }
        for (const auto& name : icd_names) {
            if (!backup_orig("vendor/etc/vulkan/icd.d/" + name)) return false;
            if (name != "vulkan_driver_v210.json") {
                ::unlink((vk_icd_dir / name).c_str());
            }
        }
    }

    static constexpr std::string_view kVkIcdJson =
        "{\"file_format_version\":\"1.0\",\"ICD\":{\"library_path\":\"/vendor/lib64/passthrough/vulkan.msh.so\",\"api_version\":\"1.3.231\"}}\n";
    if (!write_file_text(root / "vendor" / "etc" / "vulkan" / "icd.d" / "vulkan_driver_v210.json",
                         kVkIcdJson, 0644, err)) {
        return false;
    }

    // 8. Install VM boot entrypoint & runtime version stamp.
    if (!copy_file_with_mode(payload_dir / "macmony-boot.sh", mnt_dir / "macmony-boot.sh", 0755, err)) {
        return false;
    }
    if (!opts.runtime_version.empty()) {
        if (!write_file_text(mnt_dir / ".macmony-runtime-version", opts.runtime_version + "\n", 0644, err)) {
            return false;
        }
    }

    if (opts.upgrade_in_place) {
        struct stat st_after {};
        if (::stat((root / "data").c_str(), &st_after) != 0 || st_after.st_ino != data_ino_before) {
            err = "/root/data inode changed during upgrade-runtime";
            return false;
        }
    }

    return true;
}

bool verify_provisioned_rootfs(const fs::path& mnt_dir, bool include_llm, std::string& err) {
    fs::path root = mnt_dir / "root";
    std::error_code ec;

    for (const char* rel : {
             "system/bin/init",
             "system/lib/ld-musl-aarch64.so.1",
             "system/bin/render_service",
         }) {
        std::string detail;
        if (!check_elf64_aarch64(root / rel, detail)) {
            err = std::string("ELF check failed for ") + rel + ": " + detail;
            return false;
        }
    }
    for (const char* dir : {"system", "vendor", "chip_prod", "sys_prod", "cust"}) {
        if (!fs::is_directory(root / dir, ec)) {
            err = std::string("missing required directory: root/") + dir;
            return false;
        }
    }
    std::string dt = detect_devicetype(root);
    if (dt != "2in1") {
        err = "expected const.product.devicetype=2in1, found '" + dt + "'";
        return false;
    }
    if (!include_llm) {
        fs::path llm_dir = root / std::string(kDefaultLlmSkipPath.substr(1));
        if (path_exists_no_follow(llm_dir)) {
            err = "LLM weights directory was not skipped";
            return false;
        }
    }

    std::string cmdline;
    if (!read_all_text(root / ".fake" / "proc" / "cmdline", cmdline, err)) return false;
    std::string expected_variant;
    if (fs::is_regular_file(mnt_dir / "identity.json", ec)) {
        std::string id_txt, ignore_err;
        JsonValue id_doc;
        if (read_all_text(mnt_dir / "identity.json", id_txt, ignore_err) &&
            parse_json(id_txt, id_doc, ignore_err)) {
            if (const auto* dm = id_doc.find("devmodel"); dm && dm->is_string()) {
                expected_variant = dm->as_string();
            }
        }
    }
    auto problems = validate_cmdline(cmdline, expected_variant);
    if (!problems.empty()) {
        err = "cmdline validation failed: " + problems.front();
        return false;
    }

    for (const fs::path& req : {
             mnt_dir / "msh",
             mnt_dir / "macmony-boot.sh",
             root / "system" / "lib" / "ld-musl-aarch64.so.1.stubs",
             root / "dev" / "msh_tee" / "huks" / "root",
             root / "vendor" / "lib64" / "passthrough" / "vulkan.msh.so",
         }) {
        if (!fs::is_regular_file(req, ec)) {
            err = "missing staged runtime artifact: " + req.string();
            return false;
        }
    }
    return true;
}

namespace {

bool remove_tree_safe(const fs::path& target, std::string& err) {
    struct stat st {};
    if (::lstat(target.c_str(), &st) != 0) {
        if (errno == ENOENT) return true;
        err = "lstat(" + target.string() + "): " + std::strerror(errno);
        return false;
    }
    if (!S_ISDIR(st.st_mode)) {
        if (::unlink(target.c_str()) != 0 && errno != ENOENT) {
            err = "unlink(" + target.string() + "): " + std::strerror(errno);
            return false;
        }
        return true;
    }
    std::error_code ec;
    fs::remove_all(target, ec);
    if (ec) {
        // Retry after making directories owner-writable (guards read-only mode bits on non-root hosts).
        ::chmod(target.c_str(), 0700);
        std::error_code walk_ec;
        for (const auto& entry : fs::recursive_directory_iterator(
                 target, fs::directory_options::skip_permission_denied, walk_ec)) {
            struct stat est {};
            if (::lstat(entry.path().c_str(), &est) == 0 && S_ISDIR(est.st_mode)) {
                ::chmod(entry.path().c_str(), (est.st_mode & 07777) | 0700);
            }
        }
        ec.clear();
        fs::remove_all(target, ec);
        if (ec) {
            err = "remove_all(" + target.string() + "): " + ec.message();
            return false;
        }
    }
    if (path_exists_no_follow(target)) {
        err = "failed to completely remove " + target.string();
        return false;
    }
    return true;
}

bool preflight_update_bin_partitions(const fs::path& zip_path,
                                     const PackInfo& pack,
                                     std::vector<PartitionEntry>& all_parts_out,
                                     std::string& err) {
    all_parts_out.clear();
    int zfd = ::open(zip_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (zfd < 0) {
        err = "open(" + zip_path.string() + "): " + std::strerror(errno);
        return false;
    }
    if (::lseek(zfd, static_cast<off_t>(pack.update_bin_offset), SEEK_SET) < 0) {
        err = "lseek(" + zip_path.string() + "): " + std::strerror(errno);
        ::close(zfd);
        return false;
    }

    z_stream zs {};
    if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
        err = "inflateInit2 failed";
        ::close(zfd);
        return false;
    }

    std::vector<uint8_t> in_buf(65536);
    std::vector<uint8_t> out_buf(65536);
    std::vector<uint8_t> head_buf;
    head_buf.reserve(131072);
    uint64_t remaining_packed = pack.update_bin_packed;
    bool stream_eof = false;

    while (head_buf.size() < 65536 && !stream_eof) {
        if (zs.avail_in == 0) {
            if (remaining_packed == 0) break;
            size_t to_read = static_cast<size_t>(std::min<uint64_t>(in_buf.size(), remaining_packed));
            ssize_t n = ::read(zfd, in_buf.data(), to_read);
            if (n < 0) {
                if (errno == EINTR) continue;
                err = "read(" + zip_path.string() + "): " + std::strerror(errno);
                inflateEnd(&zs);
                ::close(zfd);
                return false;
            }
            if (n == 0) break;
            remaining_packed -= static_cast<uint64_t>(n);
            zs.next_in = in_buf.data();
            zs.avail_in = static_cast<uInt>(n);
        }

        zs.next_out = out_buf.data();
        zs.avail_out = static_cast<uInt>(out_buf.size());
        int ret = inflate(&zs, Z_NO_FLUSH);
        if (ret != Z_OK && ret != Z_STREAM_END) {
            err = "update.bin header inflate failed (zlib code " + std::to_string(ret) + ")";
            inflateEnd(&zs);
            ::close(zfd);
            return false;
        }
        size_t produced = out_buf.size() - zs.avail_out;
        if (produced > 0) {
            head_buf.insert(head_buf.end(), out_buf.data(), out_buf.data() + produced);
        }
        if (ret == Z_STREAM_END) {
            stream_eof = true;
        } else if (produced == 0 && zs.avail_in == 0 && remaining_packed == 0) {
            break;
        }
    }

    inflateEnd(&zs);
    ::close(zfd);

    if (!parse_update_bin_parts(head_buf.data(), head_buf.size(), pack.update_bin_size, all_parts_out, err)) {
        return false;
    }
    std::set<std::string> present;
    for (const auto& p : all_parts_out) present.insert(p.name);
    for (const auto& req : kRequiredPartitions) {
        if (present.find(req) == present.end()) {
            err = "update.bin is missing required partition: " + req;
            return false;
        }
    }
    return true;
}

PartitionHandler make_partition_unpack_handler(const fs::path& mnt_dir,
                                               const fs::path& root_dir,
                                               const fs::path& image_bin,
                                               bool include_llm,
                                               JsonValue& unpacked_parts) {
    return [mnt_dir, root_dir, image_bin, include_llm, &unpacked_parts](
               const PartitionEntry& part, const fs::path& img_path, std::string& perr) -> bool {
        if (part.name.rfind("updater_ramdisk", 0) == 0) {
            size_t count = 0;
            if (!unpack_ramdisk(img_path, mnt_dir / "recovery", count, perr)) return false;
            JsonValue item = JsonValue::make_object();
            item.set("entries", static_cast<int64_t>(count));
            item.set("name", part.name);
            item.set("sha256", part.sha256);
            item.set("size", static_cast<int64_t>(part.size));
            item.set("target", "recovery/");
            unpacked_parts.as_array_mut().push_back(std::move(item));
            return true;
        }

        std::string from_dir = (part.name == "system") ? "system" : "";
        std::string as_dir = (part.name == "system") ? "" : ("/" + part.name);
        std::vector<std::string> args = {
            image_bin.string(),
            img_path.string(),
            from_dir,
            as_dir,
            root_dir.string(),
        };
        if (!include_llm) {
            args.emplace_back(kDefaultLlmSkipPath);
        }
        int rc = 0;
        std::string out_txt;
        if (!run_subprocess_capture(args, rc, out_txt, perr)) return false;
        std::string trimmed = trim_ascii(out_txt);
        if (rc != 0) {
            perr = "image unpack failed for " + part.name + " (rc=" + std::to_string(rc) + "): " + trimmed;
            return false;
        }
        JsonValue item = JsonValue::make_object();
        item.set("name", part.name);
        item.set("sha256", part.sha256);
        item.set("size", static_cast<int64_t>(part.size));
        item.set("target", "root/" + part.name);
        item.set("unpack_output", trimmed);
        size_t sp = trimmed.find(' ');
        std::string first_tok = (sp == std::string::npos) ? trimmed : trimmed.substr(0, sp);
        if (!first_tok.empty() &&
            std::all_of(first_tok.begin(), first_tok.end(), [](unsigned char c) { return std::isdigit(c) != 0; })) {
            item.set("reported_bytes", static_cast<int64_t>(std::strtoull(first_tok.c_str(), nullptr, 10)));
        }
        unpacked_parts.as_array_mut().push_back(std::move(item));
        return true;
    };
}

}  // namespace

bool run_provision(const fs::path& mnt_dir,
                   const fs::path& firmware_dir,
                   const fs::path& payload_zst,
                   const fs::path& manifest_path,
                   const fs::path& config_path,
                   const fs::path& image_bin,
                   const fs::path& tar_bin,
                   std::string& runtime_version_out,
                   std::string& err,
                   OperationMetadata* meta_out) {
    auto t0 = std::chrono::steady_clock::now();

    MaintConfig cfg;
    if (!load_maint_config(config_path, cfg, err)) return false;

    RuntimeManifest manifest;
    if (path_exists_no_follow(manifest_path)) {
        if (!load_runtime_manifest(manifest_path, manifest, err)) return false;
        runtime_version_out = manifest.runtime_version;
    }

    fs::path zip_path = firmware_dir / cfg.zip_filename;
    emit_progress("inspect", 6, "Inspecting firmware package " + cfg.zip_filename);
    PackInfo pack;
    if (!look_zip_file(zip_path, pack, err)) return false;
    if (!pack.model.empty() && !is_supported_pc_model(pack.model)) {
        err = "unsupported firmware model '" + pack.model +
              "' (HarmonyOS PC provisioning requires model containing HAD-W24)";
        return false;
    }
    emit_progress("inspect", 8, "Verified HOTA archive (" + pack.model + " " + pack.version + ")");

    fs::path root_dir = mnt_dir / "root";
    fs::path tmp_dir = mnt_dir / ".maint-tmp";
    if (!ensure_dirs(root_dir, err) || !ensure_dirs(tmp_dir, err)) return false;

    auto cleanup_tmp = [&]() {
        std::error_code ec;
        fs::remove_all(tmp_dir, ec);
    };

    JsonValue unpacked_parts = JsonValue::make_array();
    std::set<std::string> wanted(kWantedPartitions.begin(), kWantedPartitions.end());
    auto on_part = make_partition_unpack_handler(mnt_dir, root_dir, image_bin, cfg.include_llm, unpacked_parts);

    std::vector<PartitionEntry> all_parts;
    if (!stream_extract_partitions(zip_path, pack, tmp_dir, wanted, on_part,
                                   [](std::string_view phase, int pct, std::string_view detail) {
                                       emit_progress(phase, pct, detail);
                                   },
                                   all_parts, err)) {
        cleanup_tmp();
        return false;
    }
    cleanup_tmp();

    // Identity & container metadata
    emit_progress("identity", 82, "Configuring HAD-W24 device identity");
    if (!prepare_rootfs_skeleton(root_dir, mnt_dir, err)) return false;

    ContainerIdentity identity;
    if (!resolve_container_identity(mnt_dir, cfg.serial, cfg.zone, identity, err)) return false;
    if (!write_container_identity(mnt_dir, identity, err)) return false;

    struct stat zst_stat {};
    uint64_t zip_size = (::stat(zip_path.c_str(), &zst_stat) == 0) ? static_cast<uint64_t>(zst_stat.st_size) : 0;
    double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();

    JsonValue meta = JsonValue::make_object();
    JsonValue all_parts_json = JsonValue::make_array();
    for (const auto& p : all_parts) {
        JsonValue po = JsonValue::make_object();
        po.set("name", p.name);
        po.set("sha256", p.sha256);
        po.set("size", static_cast<int64_t>(p.size));
        all_parts_json.as_array_mut().push_back(std::move(po));
    }
    JsonValue skipped = JsonValue::make_array();
    if (!cfg.include_llm) skipped.as_array_mut().emplace_back(std::string(kDefaultLlmSkipPath));

    meta.set("all_manifest_partitions", std::move(all_parts_json));
    meta.set("devicetype", identity.devicetype);
    meta.set("devmodel", identity.devmodel);
    meta.set("elapsed_seconds", elapsed);
    meta.set("host_case_sensitive_fs", true);
    meta.set("kind", identity.kind);
    meta.set("model", pack.model);
    meta.set("provisioned_at", utc_now_iso8601());
    meta.set("skipped_paths", std::move(skipped));
    meta.set("source_zip", cfg.zip_filename);
    meta.set("source_zip_size", static_cast<int64_t>(zip_size));
    meta.set("unpacked_partitions", std::move(unpacked_parts));
    meta.set("vendorcountry", identity.vendorcountry);
    meta.set("version", pack.version);
    meta.set("version_code", pack.version_code);
    if (!write_file_text(mnt_dir / "container.json", meta.dump(2, true) + "\n", 0644, err)) return false;

    emit_progress("identity", 84, "Device identity ready (" + identity.devmodel + ")");

    // Stage runtime from payload.tar.zst
    emit_progress("stage_runtime", 85, "Extracting guest runtime payload");
    fs::path payload_tmp = fs::path("/tmp") / ("macmony-payload." + std::to_string(::getpid()));
    std::error_code ec;
    fs::remove_all(payload_tmp, ec);
    if (!extract_payload_tar_zst(payload_zst, payload_tmp, tar_bin,
                                 manifest.payload_sha256, manifest.payload_bytes, err)) {
        fs::remove_all(payload_tmp, ec);
        return false;
    }

    emit_progress("stage_runtime", 89, "Staging HarmonyOS drivers, Mesa, and musl patches");
    StageOptions sopts;
    sopts.zone = cfg.zone;
    sopts.runtime_version = runtime_version_out;
    sopts.upgrade_in_place = false;
    bool staged = stage_rootfs(mnt_dir, payload_tmp, sopts, err);
    fs::remove_all(payload_tmp, ec);
    if (!staged) return false;

    emit_progress("stage_runtime", 94, "Verifying staged rootfs integrity");
    if (!verify_provisioned_rootfs(mnt_dir, cfg.include_llm, err)) return false;

    if (meta_out) {
        meta_out->runtime_version = runtime_version_out;
        meta_out->firmware_version = pack.version;
        meta_out->firmware_version_code = pack.version_code;
        meta_out->model = pack.model;
    }
    return true;
}

bool run_upgrade_firmware(const fs::path& mnt_dir,
                          const fs::path& firmware_dir,
                          const fs::path& payload_zst,
                          const fs::path& manifest_path,
                          const fs::path& config_path,
                          const fs::path& image_bin,
                          const fs::path& tar_bin,
                          OperationMetadata& meta_out,
                          std::string& err) {
    auto t0 = std::chrono::steady_clock::now();
    meta_out = OperationMetadata{};

    MaintConfig cfg;
    if (!load_maint_config(config_path, cfg, err)) return false;

    RuntimeManifest manifest;
    if (path_exists_no_follow(manifest_path)) {
        if (!load_runtime_manifest(manifest_path, manifest, err)) return false;
        meta_out.runtime_version = manifest.runtime_version;
    }

    // 1. Pre-flight verification of existing container preservation invariants BEFORE mutating anything.
    fs::path root_dir = mnt_dir / "root";
    fs::path data_dir = root_dir / "data";
    struct stat data_st_before {};
    if (::lstat(data_dir.c_str(), &data_st_before) != 0 || !S_ISDIR(data_st_before.st_mode)) {
        err = "upgrade-firmware requires existing /root/data directory";
        return false;
    }
    const ino_t data_ino_before = data_st_before.st_ino;

    {
        struct stat pay_st {};
        if (::stat(payload_zst.c_str(), &pay_st) != 0 || !S_ISREG(pay_st.st_mode) || pay_st.st_size == 0) {
            err = "payload.tar.zst is missing or unreadable: " + payload_zst.string();
            return false;
        }
        if (manifest.payload_bytes > 0 && static_cast<uint64_t>(pay_st.st_size) != manifest.payload_bytes) {
            err = "payload.tar.zst size mismatch before upgrade: got " +
                  std::to_string(static_cast<uint64_t>(pay_st.st_size)) +
                  ", expected " + std::to_string(manifest.payload_bytes);
            return false;
        }
        if (!manifest.payload_sha256.empty()) {
            std::string pre_sha;
            if (!sha256_file_hex(payload_zst, pre_sha, nullptr, err)) {
                err = "failed to verify payload.tar.zst before upgrade: " + err;
                return false;
            }
            if (pre_sha != manifest.payload_sha256) {
                err = "payload.tar.zst SHA-256 mismatch before upgrade: got " + pre_sha +
                      ", expected " + manifest.payload_sha256;
                return false;
            }
        }
    }

    fs::path tee_root_path = root_dir / "dev" / "msh_tee" / "huks" / "root";
    bool has_tee_root_before = false;
    std::string tee_root_sha_before;
    if (path_exists_no_follow(tee_root_path)) {
        if (!sha256_file_hex(tee_root_path, tee_root_sha_before, nullptr, err)) {
            err = "failed to hash existing /root/dev/msh_tee/huks/root: " + err;
            return false;
        }
        has_tee_root_before = true;
    }

    fs::path identity_path = mnt_dir / "identity.json";
    bool has_identity_before = false;
    std::string identity_sha_before;
    std::string preserved_devmodel;
    std::string preserved_vendorcountry;
    std::string preserved_zone;
    if (path_exists_no_follow(identity_path)) {
        if (!sha256_file_hex(identity_path, identity_sha_before, nullptr, err)) {
            err = "failed to hash existing identity.json: " + err;
            return false;
        }
        has_identity_before = true;
        std::string id_txt, ignore_err;
        JsonValue id_doc;
        if (read_all_text(identity_path, id_txt, ignore_err) && parse_json(id_txt, id_doc, ignore_err)) {
            if (const auto* v = id_doc.find("devmodel"); v && v->is_string()) preserved_devmodel = v->as_string();
            if (const auto* v = id_doc.find("vendorcountry"); v && v->is_string()) preserved_vendorcountry = v->as_string();
            if (const auto* v = id_doc.find("ohos.boot.msh_zone"); v && v->is_string()) preserved_zone = v->as_string();
        }
    }

    fs::path cmdline_path = mnt_dir / "cmdline";
    bool has_cmdline_before = false;
    std::string cmdline_sha_before;
    if (path_exists_no_follow(cmdline_path)) {
        if (!sha256_file_hex(cmdline_path, cmdline_sha_before, nullptr, err)) {
            err = "failed to hash existing cmdline: " + err;
            return false;
        }
        has_cmdline_before = true;
    }

    fs::path fake_cmdline_path = root_dir / ".fake" / "proc" / "cmdline";
    bool has_fake_cmdline_before = false;
    std::string fake_cmdline_sha_before;
    if (path_exists_no_follow(fake_cmdline_path)) {
        if (!sha256_file_hex(fake_cmdline_path, fake_cmdline_sha_before, nullptr, err)) {
            err = "failed to hash existing .fake/proc/cmdline: " + err;
            return false;
        }
        has_fake_cmdline_before = true;
    }

    fs::path zone_path = root_dir / "dev" / "msh" / "zone";
    bool has_zone_before = false;
    std::string zone_sha_before;
    if (path_exists_no_follow(zone_path)) {
        if (!sha256_file_hex(zone_path, zone_sha_before, nullptr, err)) {
            err = "failed to hash existing /root/dev/msh/zone: " + err;
            return false;
        }
        has_zone_before = true;
    }

    JsonValue existing_meta = JsonValue::make_object();
    if (path_exists_no_follow(mnt_dir / "container.json")) {
        std::string meta_txt, ignore_err;
        JsonValue parsed;
        if (read_all_text(mnt_dir / "container.json", meta_txt, ignore_err) &&
            parse_json(meta_txt, parsed, ignore_err) && parsed.is_object()) {
            existing_meta = std::move(parsed);
        }
    }

    // 2. Inspect firmware ZIP64 + update.bin TLV type-5 and enforce HAD-W24 PC model BEFORE any mutation!
    fs::path zip_path = firmware_dir / cfg.zip_filename;
    emit_progress("inspect", 6, "Inspecting firmware package " + cfg.zip_filename);
    PackInfo pack;
    if (!look_zip_file(zip_path, pack, err)) return false;
    if (!is_supported_pc_model(pack.model)) {
        err = "unsupported firmware model '" + pack.model +
              "' (HarmonyOS PC upgrade requires model containing HAD-W24)";
        return false;
    }

    std::vector<PartitionEntry> preflight_parts;
    if (!preflight_update_bin_partitions(zip_path, pack, preflight_parts, err)) {
        return false;
    }
    emit_progress("inspect", 8, "Verified HOTA archive (" + pack.model + " " + pack.version + ")");

    // 3. Remove ONLY old read-only firmware subtrees and stale original backups.
    //    NEVER touch root/data, root/dev/msh_tee, identity.json, cmdline, root/.fake, or run.
    emit_progress("inspect", 9, "Replacing previous read-only firmware partitions");
    const std::array<fs::path, 7> removable_subtrees = {
        root_dir / "system",
        root_dir / "vendor",
        root_dir / "chip_prod",
        root_dir / "sys_prod",
        root_dir / "cust",
        mnt_dir / "recovery",
        mnt_dir / "original",
    };
    for (const auto& sub : removable_subtrees) {
        if (!remove_tree_safe(sub, err)) return false;
    }

    // 4. Stream-inflate, SHA-256 verify, and unpack all wanted partitions from the new firmware.
    fs::path tmp_dir = mnt_dir / ".maint-tmp";
    if (!ensure_dirs(tmp_dir, err)) return false;
    auto cleanup_tmp = [&]() {
        std::error_code ec;
        fs::remove_all(tmp_dir, ec);
    };

    JsonValue unpacked_parts = JsonValue::make_array();
    std::set<std::string> wanted(kWantedPartitions.begin(), kWantedPartitions.end());
    auto on_part = make_partition_unpack_handler(mnt_dir, root_dir, image_bin, cfg.include_llm, unpacked_parts);

    std::vector<PartitionEntry> all_parts;
    if (!stream_extract_partitions(zip_path, pack, tmp_dir, wanted, on_part,
                                   [](std::string_view phase, int pct, std::string_view detail) {
                                       emit_progress(phase, pct, detail);
                                   },
                                   all_parts, err)) {
        cleanup_tmp();
        return false;
    }
    cleanup_tmp();

    // 5. Verify newly unpacked firmware is HarmonyOS PC (2in1).
    std::string dt = detect_devicetype(root_dir);
    if (dt != kMatebookDeviceType) {
        err = "upgraded firmware is not a HarmonyOS PC (2in1) build: expected const.product.devicetype=2in1, found '" + dt + "'";
        return false;
    }

    // 6. Re-ensure top-level symlinks & standard runtime dirs without disturbing root/data.
    if (!prepare_rootfs_skeleton(root_dir, mnt_dir, err)) return false;

    // Preserve existing identity.json / cmdline / oemSn / zone; only refresh .fake/proc/dsmm/dsl if missing.
    if (!path_exists_no_follow(fake_cmdline_path) && path_exists_no_follow(cmdline_path)) {
        if (!copy_file_with_mode(cmdline_path, fake_cmdline_path, 0644, err)) return false;
    }
    fs::path fake_dsl = root_dir / ".fake" / "proc" / "dsmm" / "dsl";
    if (!path_exists_no_follow(fake_dsl)) {
        std::string fw_para_text;
        auto variants = discover_variants(root_dir);
        std::string variant = resolve_variant(variants, preserved_devmodel, kMatebookVariant);
        if (auto it = variants.find(variant); it != variants.end()) {
            fw_para_text += it->second;
            fw_para_text.push_back('\n');
        }
        std::string sys_hw_defaults, ignore_err;
        if (read_all_text(root_dir / "sys_prod" / "etc" / "param" / "hw_defaults.para", sys_hw_defaults, ignore_err)) {
            fw_para_text += sys_hw_defaults;
        }
        std::string dsl = build_dsl_params(fw_para_text, "0", {{std::string(kDeviceTypeParam), dt}});
        if (!write_file_text(fake_dsl, dsl, 0644, err)) return false;
    }

    // 7. Stage payload.tar.zst (fresh original/ backups from new firmware, vendor/etc/init -> init.hw,
    //    msh.para, oobe_page.json, config amendments, fresh patch_musl, msh, drivers, chip, Mesa, daemons).
    emit_progress("stage_runtime", 85, "Extracting guest runtime payload");
    fs::path payload_tmp = fs::path("/tmp") / ("macmony-payload." + std::to_string(::getpid()));
    std::error_code ec;
    fs::remove_all(payload_tmp, ec);
    if (!extract_payload_tar_zst(payload_zst, payload_tmp, tar_bin,
                                 manifest.payload_sha256, manifest.payload_bytes, err)) {
        fs::remove_all(payload_tmp, ec);
        return false;
    }

    emit_progress("stage_runtime", 89, "Staging HarmonyOS drivers, Mesa, and musl patches");
    StageOptions sopts;
    sopts.zone = !preserved_zone.empty() ? preserved_zone : cfg.zone;
    sopts.runtime_version = meta_out.runtime_version;
    sopts.upgrade_in_place = true;
    bool staged = stage_rootfs(mnt_dir, payload_tmp, sopts, err);
    fs::remove_all(payload_tmp, ec);
    if (!staged) return false;

    // 8. Verify staged rootfs integrity AND 100% preservation of user data, TEE secrets, and identity.
    emit_progress("stage_runtime", 93, "Verifying preserved data and staged rootfs integrity");
    if (!verify_provisioned_rootfs(mnt_dir, cfg.include_llm, err)) return false;

    struct stat data_st_after {};
    if (::lstat(data_dir.c_str(), &data_st_after) != 0 || !S_ISDIR(data_st_after.st_mode) ||
        data_st_after.st_ino != data_ino_before) {
        err = "/root/data inode changed during upgrade-firmware";
        return false;
    }
    if (has_tee_root_before) {
        std::string tee_root_sha_after;
        if (!sha256_file_hex(tee_root_path, tee_root_sha_after, nullptr, err) ||
            tee_root_sha_after != tee_root_sha_before) {
            err = "/root/dev/msh_tee/huks/root changed during upgrade-firmware";
            return false;
        }
    }
    if (has_identity_before) {
        std::string identity_sha_after;
        if (!sha256_file_hex(identity_path, identity_sha_after, nullptr, err) ||
            identity_sha_after != identity_sha_before) {
            err = "identity.json changed during upgrade-firmware";
            return false;
        }
    }
    if (has_cmdline_before) {
        std::string cmdline_sha_after;
        if (!sha256_file_hex(cmdline_path, cmdline_sha_after, nullptr, err) ||
            cmdline_sha_after != cmdline_sha_before) {
            err = "cmdline changed during upgrade-firmware";
            return false;
        }
    }
    if (has_fake_cmdline_before) {
        std::string fake_cmdline_sha_after;
        if (!sha256_file_hex(fake_cmdline_path, fake_cmdline_sha_after, nullptr, err) ||
            fake_cmdline_sha_after != fake_cmdline_sha_before) {
            err = ".fake/proc/cmdline changed during upgrade-firmware";
            return false;
        }
    }
    if (has_zone_before) {
        std::string zone_sha_after;
        if (!sha256_file_hex(zone_path, zone_sha_after, nullptr, err) ||
            zone_sha_after != zone_sha_before) {
            err = "/root/dev/msh/zone changed during upgrade-firmware";
            return false;
        }
    }

    // 9. Update container.json while retaining prior provisioning metadata (e.g. provisioned_at).
    struct stat zst_stat {};
    uint64_t zip_size = (::stat(zip_path.c_str(), &zst_stat) == 0) ? static_cast<uint64_t>(zst_stat.st_size) : 0;
    double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();

    JsonValue all_parts_json = JsonValue::make_array();
    for (const auto& p : all_parts) {
        JsonValue po = JsonValue::make_object();
        po.set("name", p.name);
        po.set("sha256", p.sha256);
        po.set("size", static_cast<int64_t>(p.size));
        all_parts_json.as_array_mut().push_back(std::move(po));
    }
    JsonValue skipped = JsonValue::make_array();
    if (!cfg.include_llm) skipped.as_array_mut().emplace_back(std::string(kDefaultLlmSkipPath));

    existing_meta.set("all_manifest_partitions", std::move(all_parts_json));
    existing_meta.set("devicetype", dt);
    if (!existing_meta.find("devmodel")) {
        existing_meta.set("devmodel", preserved_devmodel.empty() ? std::string(kMatebookVariant) : preserved_devmodel);
    }
    existing_meta.set("elapsed_seconds", elapsed);
    existing_meta.set("host_case_sensitive_fs", true);
    existing_meta.set("kind", "pc");
    existing_meta.set("model", pack.model);
    existing_meta.set("skipped_paths", std::move(skipped));
    existing_meta.set("source_zip", cfg.zip_filename);
    existing_meta.set("source_zip_size", static_cast<int64_t>(zip_size));
    existing_meta.set("unpacked_partitions", std::move(unpacked_parts));
    existing_meta.set("upgraded_at", utc_now_iso8601());
    if (!existing_meta.find("vendorcountry")) {
        std::string vc = !preserved_vendorcountry.empty() ? preserved_vendorcountry : detect_vendorcountry(root_dir);
        existing_meta.set("vendorcountry", vc.empty() ? std::string(kMatebookCountry) : vc);
    }
    existing_meta.set("version", pack.version);
    existing_meta.set("version_code", pack.version_code);
    if (!write_file_text(mnt_dir / "container.json", existing_meta.dump(2, true) + "\n", 0644, err)) return false;

    meta_out.firmware_version = pack.version;
    meta_out.firmware_version_code = pack.version_code;
    meta_out.model = pack.model;
    return true;
}

bool run_upgrade_runtime(const fs::path& mnt_dir,
                         const fs::path& payload_zst,
                         const fs::path& manifest_path,
                         const fs::path& tar_bin,
                         std::string& runtime_version_out,
                         std::string& err) {
    RuntimeManifest manifest;
    if (path_exists_no_follow(manifest_path)) {
        if (!load_runtime_manifest(manifest_path, manifest, err)) return false;
        runtime_version_out = manifest.runtime_version;
    }

    emit_progress("stage_runtime", 25, "Extracting guest runtime payload");
    fs::path payload_tmp = fs::path("/tmp") / ("macmony-payload." + std::to_string(::getpid()));
    std::error_code ec;
    fs::remove_all(payload_tmp, ec);
    if (!extract_payload_tar_zst(payload_zst, payload_tmp, tar_bin,
                                 manifest.payload_sha256, manifest.payload_bytes, err)) {
        fs::remove_all(payload_tmp, ec);
        return false;
    }

    emit_progress("stage_runtime", 55, "Updating drivers, Mesa, and patched musl (preserving user data)");
    StageOptions sopts;
    sopts.runtime_version = runtime_version_out;
    sopts.upgrade_in_place = true;
    bool staged = stage_rootfs(mnt_dir, payload_tmp, sopts, err);
    fs::remove_all(payload_tmp, ec);
    if (!staged) return false;

    emit_progress("stage_runtime", 85, "Runtime upgrade staged cleanly");
    return true;
}

namespace {

bool clear_directory_contents(const fs::path& dir, std::string& err) {
    struct stat st {};
    if (::lstat(dir.c_str(), &st) != 0) {
        if (errno == ENOENT) {
            return ensure_dirs(dir, err);
        }
        err = "lstat(" + dir.string() + "): " + std::strerror(errno);
        return false;
    }
    if (!S_ISDIR(st.st_mode)) {
        if (::unlink(dir.c_str()) != 0 && errno != ENOENT) {
            err = "unlink(" + dir.string() + "): " + std::strerror(errno);
            return false;
        }
        return ensure_dirs(dir, err);
    }

    std::error_code ec;
    std::vector<fs::path> children;
    for (const auto& entry : fs::directory_iterator(dir, ec)) {
        children.push_back(entry.path());
    }
    if (ec) {
        ::chmod(dir.c_str(), 0700);
        ec.clear();
        children.clear();
        for (const auto& entry : fs::directory_iterator(dir, ec)) {
            children.push_back(entry.path());
        }
        if (ec) {
            err = "directory_iterator(" + dir.string() + "): " + ec.message();
            return false;
        }
    }
    for (const auto& child : children) {
        if (!remove_tree_safe(child, err)) return false;
    }
    return true;
}

}  // namespace

bool run_rebuild_base(const fs::path& mnt_dir, std::string& err) {
    fs::path root = mnt_dir / "root";
    std::error_code ec;
    if (!fs::is_directory(root / "system", ec) ||
        !fs::is_directory(root / "vendor", ec) ||
        !fs::is_regular_file(mnt_dir / "msh", ec)) {
        err = "rebuild-base requires an existing provisioned HarmonyOS rootfs at " + mnt_dir.string();
        return false;
    }

    emit_progress("rebuild_base", 25, "Resetting mutable user and runtime state on factory snapshot");
    const std::array<fs::path, 8> clean_dirs = {
        root / "data",
        root / "tmp",
        root / "log",
        root / "storage",
        root / "mnt" / "sandbox",
        root / "mnt" / "data",
        root / "dev" / "msh_shaders",
        mnt_dir / "run",
    };
    for (const auto& dir : clean_dirs) {
        if (!clear_directory_contents(dir, err)) return false;
    }
    if (!remove_tree_safe(mnt_dir / ".maint-tmp", err)) return false;

    if (!prepare_rootfs_skeleton(root, mnt_dir, err)) return false;
    if (!ensure_dirs(root / "data" / "log", err)) return false;
    ::chmod((root / "tmp").c_str(), 01777);
    ::chmod((root / "dev" / "msh_shaders").c_str(), 01777);
    if (!provision_msh_tee(root, err)) return false;

    emit_progress("rebuild_base", 50, "Verifying rebuilt factory snapshot");
    bool has_llm = path_exists_no_follow(root / std::string(kDefaultLlmSkipPath.substr(1)));
    if (!verify_provisioned_rootfs(mnt_dir, has_llm, err)) return false;

    return true;
}

}  // namespace macmony::maint
