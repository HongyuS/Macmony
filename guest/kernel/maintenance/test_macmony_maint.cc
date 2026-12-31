#include "maint_core.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include <zlib.h>
#include <zstd.h>

namespace fs = std::filesystem;
using namespace macmony::maint;

namespace {

int g_tests_run = 0;
int g_tests_failed = 0;

#define CHECK(cond)                                                                      \
    do {                                                                                 \
        if (!(cond)) {                                                                   \
            std::fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, #cond);       \
            ++g_tests_failed;                                                            \
            return;                                                                      \
        }                                                                                \
    } while (0)

#define RUN_TEST(fn)                                           \
    do {                                                       \
        int before = g_tests_failed;                           \
        ++g_tests_run;                                         \
        fn();                                                  \
        if (g_tests_failed == before) {                        \
            std::printf("  [PASS] %s\n", #fn);                 \
        } else {                                               \
            std::printf("  [FAIL] %s\n", #fn);                 \
        }                                                      \
    } while (0)

fs::path make_temp_dir(const char* prefix) {
    std::string tmpl = "/tmp/" + std::string(prefix) + ".XXXXXX";
    std::vector<char> buf(tmpl.begin(), tmpl.end());
    buf.push_back('\0');
    char* res = ::mkdtemp(buf.data());
    assert(res != nullptr);
    return fs::path(res);
}

struct TempDirGuard {
    fs::path path;
    explicit TempDirGuard(const char* prefix) : path(make_temp_dir(prefix)) {}
    ~TempDirGuard() {
        std::error_code ec;
        fs::remove_all(path, ec);
    }
};

void append_u16(std::vector<uint8_t>& b, uint16_t v) {
    b.push_back(static_cast<uint8_t>(v & 0xFF));
    b.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
}

void append_u32(std::vector<uint8_t>& b, uint32_t v) {
    b.push_back(static_cast<uint8_t>(v & 0xFF));
    b.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
    b.push_back(static_cast<uint8_t>((v >> 16) & 0xFF));
    b.push_back(static_cast<uint8_t>((v >> 24) & 0xFF));
}

void append_u64(std::vector<uint8_t>& b, uint64_t v) {
    append_u32(b, static_cast<uint32_t>(v & 0xFFFFFFFFu));
    append_u32(b, static_cast<uint32_t>(v >> 32));
}

std::vector<uint8_t> raw_deflate(const std::vector<uint8_t>& in) {
    z_stream zs {};
    assert(deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) == Z_OK);
    std::vector<uint8_t> out(deflateBound(&zs, static_cast<uLong>(in.size())) + 64);
    zs.next_in = const_cast<Bytef*>(in.data());
    zs.avail_in = static_cast<uInt>(in.size());
    zs.next_out = out.data();
    zs.avail_out = static_cast<uInt>(out.size());
    int rc = deflate(&zs, Z_FINISH);
    assert(rc == Z_STREAM_END);
    out.resize(zs.total_out);
    deflateEnd(&zs);
    return out;
}

std::vector<uint8_t> gzip_compress(const std::vector<uint8_t>& in) {
    z_stream zs {};
    assert(deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY) == Z_OK);
    std::vector<uint8_t> out(deflateBound(&zs, static_cast<uLong>(in.size())) + 64);
    zs.next_in = const_cast<Bytef*>(in.data());
    zs.avail_in = static_cast<uInt>(in.size());
    zs.next_out = out.data();
    zs.avail_out = static_cast<uInt>(out.size());
    int rc = deflate(&zs, Z_FINISH);
    assert(rc == Z_STREAM_END);
    out.resize(zs.total_out);
    deflateEnd(&zs);
    return out;
}

void write_bytes(const fs::path& p, const std::vector<uint8_t>& data) {
    fs::create_directories(p.parent_path());
    std::ofstream f(p, std::ios::binary);
    f.write(reinterpret_cast<const char*>(data.data()), static_cast<std::streamsize>(data.size()));
    assert(f.good());
}

void write_text(const fs::path& p, std::string_view s) {
    fs::create_directories(p.parent_path());
    std::ofstream f(p, std::ios::binary);
    f.write(s.data(), static_cast<std::streamsize>(s.size()));
    assert(f.good());
}

std::vector<uint8_t> read_bytes(const fs::path& p) {
    std::ifstream f(p, std::ios::binary);
    return std::vector<uint8_t>(std::istreambuf_iterator<char>(f), std::istreambuf_iterator<char>());
}

std::string read_text(const fs::path& p) {
    std::ifstream f(p, std::ios::binary);
    std::ostringstream ss;
    ss << f.rdbuf();
    return ss.str();
}

struct FakePart {
    std::string name;
    std::vector<uint8_t> data;
    std::string sha_override;  // optional hex override
};

std::vector<uint8_t> hex_to_bytes(std::string_view hex) {
    std::vector<uint8_t> out(hex.size() / 2);
    for (size_t i = 0; i < out.size(); ++i) {
        auto nibble = [](char c) -> uint8_t {
            if (c >= '0' && c <= '9') return static_cast<uint8_t>(c - '0');
            if (c >= 'a' && c <= 'f') return static_cast<uint8_t>(c - 'a' + 10);
            return static_cast<uint8_t>(c - 'A' + 10);
        };
        out[i] = static_cast<uint8_t>((nibble(hex[2 * i]) << 4) | nibble(hex[2 * i + 1]));
    }
    return out;
}

void make_fake_hota_zip(const fs::path& zip_path,
                        const std::vector<FakePart>& parts,
                        bool use_zip64,
                        const std::string& model = "HAD-W24",
                        const std::string& version_code = "20700105") {
    // Build update.bin with TLV type-5 header padded to 65536 bytes.
    std::vector<uint8_t> tlv_body;
    for (const auto& p : parts) {
        std::vector<uint8_t> entry(87, 0);
        size_t nl = std::min<size_t>(p.name.size(), 32);
        std::memcpy(entry.data(), p.name.data(), nl);
        int64_t sz = static_cast<int64_t>(p.data.size());
        std::memcpy(entry.data() + 47, &sz, 8);
        std::string sha = p.sha_override.empty() ? sha256_bytes_hex(p.data.data(), p.data.size()) : p.sha_override;
        auto sha_bytes = hex_to_bytes(sha);
        assert(sha_bytes.size() == 32);
        std::memcpy(entry.data() + 55, sha_bytes.data(), 32);
        tlv_body.insert(tlv_body.end(), entry.begin(), entry.end());
    }
    std::vector<uint8_t> update_bin;
    append_u16(update_bin, 5);
    append_u16(update_bin, static_cast<uint16_t>(tlv_body.size()));
    update_bin.insert(update_bin.end(), tlv_body.begin(), tlv_body.end());
    if (update_bin.size() < 65536) update_bin.resize(65536, 0);
    for (const auto& p : parts) {
        update_bin.insert(update_bin.end(), p.data.begin(), p.data.end());
    }

    std::string pkg_info_str = "deviceModel=" + model + "\nversionCode=" + version_code + "\n";
    std::vector<uint8_t> pkg_info(pkg_info_str.begin(), pkg_info_str.end());
    auto pkg_info_packed = raw_deflate(pkg_info);
    auto update_bin_packed = raw_deflate(update_bin);

    struct EntrySpec {
        std::string name;
        uint16_t method;
        uint64_t plain;
        std::vector<uint8_t> packed;
        uint64_t local_off = 0;
    };
    std::vector<EntrySpec> entries = {
        {"packageinfo.mbn", 8, pkg_info.size(), pkg_info_packed, 0},
        {"update.bin", 8, update_bin.size(), update_bin_packed, 0},
    };

    std::vector<uint8_t> zip;
    for (auto& e : entries) {
        e.local_off = zip.size();
        append_u32(zip, 0x04034B50u);
        append_u16(zip, 45);
        append_u16(zip, 0);
        append_u16(zip, e.method);
        append_u16(zip, 0);
        append_u16(zip, 0);
        append_u32(zip, 0);
        append_u32(zip, static_cast<uint32_t>(e.packed.size()));
        append_u32(zip, static_cast<uint32_t>(e.plain));
        append_u16(zip, static_cast<uint16_t>(e.name.size()));
        append_u16(zip, 0);
        zip.insert(zip.end(), e.name.begin(), e.name.end());
        zip.insert(zip.end(), e.packed.begin(), e.packed.end());
    }

    uint64_t cd_off = zip.size();
    for (const auto& e : entries) {
        append_u32(zip, 0x02014B50u);
        append_u16(zip, 45);
        append_u16(zip, 45);
        append_u16(zip, 0);
        append_u16(zip, e.method);
        append_u16(zip, 0);
        append_u16(zip, 0);
        append_u32(zip, 0);
        if (use_zip64) {
            append_u32(zip, 0xFFFFFFFFu);
            append_u32(zip, 0xFFFFFFFFu);
        } else {
            append_u32(zip, static_cast<uint32_t>(e.packed.size()));
            append_u32(zip, static_cast<uint32_t>(e.plain));
        }
        append_u16(zip, static_cast<uint16_t>(e.name.size()));
        append_u16(zip, use_zip64 ? 28 : 0);
        append_u16(zip, 0);
        append_u16(zip, 0);
        append_u16(zip, 0);
        append_u32(zip, 0);
        append_u32(zip, use_zip64 ? 0xFFFFFFFFu : static_cast<uint32_t>(e.local_off));
        zip.insert(zip.end(), e.name.begin(), e.name.end());
        if (use_zip64) {
            append_u16(zip, 1);   // ZIP64 extra field ID
            append_u16(zip, 24);  // 3 * 8 bytes (plain, packed, local_off)
            append_u64(zip, e.plain);
            append_u64(zip, e.packed.size());
            append_u64(zip, e.local_off);
        }
    }
    uint64_t cd_size = zip.size() - cd_off;

    if (use_zip64) {
        uint64_t z64_off = zip.size();
        append_u32(zip, 0x06064B50u);  // ZIP64 EOCD
        append_u64(zip, 44);
        append_u16(zip, 45);
        append_u16(zip, 45);
        append_u32(zip, 0);
        append_u32(zip, 0);
        append_u64(zip, entries.size());
        append_u64(zip, entries.size());
        append_u64(zip, cd_size);
        append_u64(zip, cd_off);

        append_u32(zip, 0x07064B50u);  // ZIP64 EOCD locator
        append_u32(zip, 0);
        append_u64(zip, z64_off);
        append_u32(zip, 1);
    }

    append_u32(zip, 0x06054B50u);  // EOCD
    append_u16(zip, 0);
    append_u16(zip, 0);
    append_u16(zip, use_zip64 ? 0xFFFFu : static_cast<uint16_t>(entries.size()));
    append_u16(zip, use_zip64 ? 0xFFFFu : static_cast<uint16_t>(entries.size()));
    append_u32(zip, use_zip64 ? 0xFFFFFFFFu : static_cast<uint32_t>(cd_size));
    append_u32(zip, use_zip64 ? 0xFFFFFFFFu : static_cast<uint32_t>(cd_off));
    append_u16(zip, 0);

    write_bytes(zip_path, zip);
}

std::vector<uint8_t> make_cpio_newc(const std::vector<std::tuple<std::string, uint32_t, std::vector<uint8_t>>>& entries) {
    std::vector<uint8_t> out;
    auto push_entry = [&](uint32_t ino, const std::string& name, uint32_t mode, const std::vector<uint8_t>& body) {
        char hdr[111];
        std::snprintf(hdr, sizeof(hdr),
                      "070701%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x",
                      ino, mode, 0u, 0u, 1u, 0u, static_cast<unsigned>(body.size()),
                      0u, 0u, 0u, 0u, static_cast<unsigned>(name.size() + 1), 0u);
        out.insert(out.end(), hdr, hdr + 110);
        out.insert(out.end(), name.begin(), name.end());
        out.push_back(0);
        while (out.size() % 4) out.push_back(0);
        out.insert(out.end(), body.begin(), body.end());
        while (out.size() % 4) out.push_back(0);
    };
    uint32_t ino = 1;
    for (const auto& [name, mode, body] : entries) {
        push_entry(ino++, name, mode, body);
    }
    push_entry(0, "TRAILER!!!", 0, {});
    return out;
}

std::vector<uint8_t> build_minimal_elf64_aarch64(const std::vector<uint32_t>& insns, uint64_t base_va = 0x1000) {
    std::vector<uint8_t> elf(0x1000 + insns.size() * 4, 0);
    uint32_t magic = 0x464C457Fu;
    std::memcpy(elf.data(), &magic, 4);
    elf[4] = 2;  // ELFCLASS64
    elf[5] = 1;  // ELFDATA2LSB
    uint16_t machine = 183;  // AArch64
    std::memcpy(elf.data() + 18, &machine, 2);
    uint64_t phoff = 64;
    uint16_t phentsize = 56;
    uint16_t phnum = 1;
    std::memcpy(elf.data() + 32, &phoff, 8);
    std::memcpy(elf.data() + 54, &phentsize, 2);
    std::memcpy(elf.data() + 56, &phnum, 2);

    uint32_t p_type = 1;  // PT_LOAD
    uint32_t p_flags = 5;  // PF_R | PF_X
    uint64_t p_off = 0x1000;
    uint64_t p_va = base_va;
    uint64_t p_pa = base_va;
    uint64_t p_fsz = insns.size() * 4;
    uint64_t p_msz = p_fsz;
    uint64_t p_align = 0x1000;
    std::memcpy(elf.data() + 64 + 0, &p_type, 4);
    std::memcpy(elf.data() + 64 + 4, &p_flags, 4);
    std::memcpy(elf.data() + 64 + 8, &p_off, 8);
    std::memcpy(elf.data() + 64 + 16, &p_va, 8);
    std::memcpy(elf.data() + 64 + 24, &p_pa, 8);
    std::memcpy(elf.data() + 64 + 32, &p_fsz, 8);
    std::memcpy(elf.data() + 64 + 40, &p_msz, 8);
    std::memcpy(elf.data() + 64 + 48, &p_align, 8);

    for (size_t i = 0; i < insns.size(); ++i) {
        uint32_t w = insns[i];
        std::memcpy(elf.data() + 0x1000 + i * 4, &w, 4);
    }
    return elf;
}

// ---- Unit Tests ----

void test_json_and_protocol() {
    std::string p = format_progress_line("unpack_system", 42, "Streaming \"system\"\nline2");
    CHECK(p.find('\n') == std::string::npos);
    CHECK(p.rfind("MACMONY_MAINT_PROGRESS ", 0) == 0);
    JsonValue doc;
    std::string err;
    CHECK(parse_json(p.substr(std::strlen("MACMONY_MAINT_PROGRESS ")), doc, err));
    CHECK(doc.find("phase")->as_string() == "unpack_system");
    CHECK(doc.find("percent")->as_int() == 42);
    CHECK(doc.find("detail")->as_string() == "Streaming \"system\"\nline2");

    std::string r = format_result_line(false, "provision", "0123456789abcdef", "bad \"quote\" \\ error");
    CHECK(r.find('\n') == std::string::npos);
    CHECK(parse_json(r.substr(std::strlen("MACMONY_MAINT_RESULT ")), doc, err));
    CHECK(doc.find("ok")->as_bool() == false);
    CHECK(doc.find("op")->as_string() == "provision");
    CHECK(doc.find("runtime_version")->as_string() == "0123456789abcdef");
    CHECK(doc.find("error")->as_string() == "bad \"quote\" \\ error");

    TempDirGuard tmp("maint-cfg");
    fs::path cfg_path = tmp.path / "maint_config.json";
    write_text(cfg_path, R"({"zip_filename":"update_full_base.zip","serial":"DRMY23456789ABCD","zone":"Asia/Shanghai","include_llm":true,"label":"my-rootfs"})");
    MaintConfig cfg;
    CHECK(load_maint_config(cfg_path, cfg, err));
    CHECK(cfg.zip_filename == "update_full_base.zip");
    CHECK(cfg.serial == "DRMY23456789ABCD");
    CHECK(cfg.zone == "Asia/Shanghai");
    CHECK(cfg.include_llm == true);
    CHECK(cfg.label == "my-rootfs");

    // Path traversal in zip_filename must be rejected.
    write_text(cfg_path, R"({"zip_filename":"../escape.zip"})");
    CHECK(!load_maint_config(cfg_path, cfg, err));
}

void test_sha256_vectors() {
    CHECK(sha256_bytes_hex(nullptr, 0) ==
          "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    const uint8_t abc[] = {'a', 'b', 'c'};
    CHECK(sha256_bytes_hex(abc, 3) ==
          "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");

    TempDirGuard tmp("maint-sha");
    fs::path p = tmp.path / "blob.bin";
    std::vector<uint8_t> big(300000, 0x5Au);
    write_bytes(p, big);
    std::string hex, err;
    uint64_t sz = 0;
    CHECK(sha256_file_hex(p, hex, &sz, err));
    CHECK(sz == big.size());
    CHECK(hex == sha256_bytes_hex(big.data(), big.size()));
}

void test_zip64_tlv_and_sha256_enforcement() {
    TempDirGuard tmp("maint-zip");

    std::vector<uint8_t> sys_data(131072, 0);
    const char* tail = "SYS_PAYLOAD_END";
    sys_data.insert(sys_data.end(), tail, tail + std::strlen(tail));

    std::vector<FakePart> parts = {
        {"system", sys_data, ""},
        {"vendor", {'V', 'E', 'N', 'D', 'O', 'R'}, ""},
        {"sys_prod", {'S', 'Y', 'S', 'P', 'R', 'O', 'D'}, ""},
        {"chip_prod", {'C', 'H', 'I', 'P'}, ""},
    };

    for (bool zip64 : {false, true}) {
        fs::path zpath = tmp.path / (zip64 ? "good64.zip" : "good32.zip");
        make_fake_hota_zip(zpath, parts, zip64);

        PackInfo pack;
        std::string err;
        CHECK(look_zip_file(zpath, pack, err));
        CHECK(pack.model == "HAD-W24");
        CHECK(pack.version_code == "20700105");
        CHECK(pack.version == "7.0.0.105");

        std::map<std::string, std::vector<uint8_t>> extracted;
        std::vector<PartitionEntry> all_parts;
        CHECK(stream_extract_partitions(
            zpath, pack, tmp.path / (zip64 ? "w64" : "w32"),
            {"system", "vendor", "sys_prod", "chip_prod"},
            [&](const PartitionEntry& pe, const fs::path& img, std::string&) {
                extracted[pe.name] = read_bytes(img);
                return true;
            },
            nullptr,
            all_parts,
            err));
        CHECK(all_parts.size() == 4);
        CHECK(extracted["system"] == sys_data);
        CHECK(extracted["vendor"] == parts[1].data);
        CHECK(!fs::exists(tmp.path / (zip64 ? "w64" : "w32") / "system.image"));
    }

    // Corrupt SHA-256 must fail loudly and clean up temporary file.
    fs::path bad_zip = tmp.path / "bad.zip";
    std::vector<FakePart> bad_parts = {
        {"system", {'B', 'A', 'D'}, std::string(64, '0')},
        {"vendor", {'V'}, ""},
        {"sys_prod", {'S'}, ""},
        {"chip_prod", {'C'}, ""},
    };
    make_fake_hota_zip(bad_zip, bad_parts, true);
    PackInfo bad_pack;
    std::string err;
    CHECK(look_zip_file(bad_zip, bad_pack, err));
    std::vector<PartitionEntry> dummy;
    CHECK(!stream_extract_partitions(
        bad_zip, bad_pack, tmp.path / "wbad", {"system"},
        [](const PartitionEntry&, const fs::path&, std::string&) { return true; },
        nullptr, dummy, err));
    CHECK(err.find("SHA-256 mismatch") != std::string::npos);
    CHECK(!fs::exists(tmp.path / "wbad" / "system.image"));
}

void test_ramdisk_cpio_and_traversal_guard() {
    TempDirGuard tmp("maint-cpio");
    std::string script = "#!/bin/sh\necho ok\n";
    std::string link_target = "/bin/updater";
    auto cpio_raw = make_cpio_newc({
        {"bin", 0040755u, {}},
        {"bin/updater", 0100755u, std::vector<uint8_t>(script.begin(), script.end())},
        {"bin/sh", 0120777u, std::vector<uint8_t>(link_target.begin(), link_target.end())},
    });
    auto gz = gzip_compress(cpio_raw);
    std::vector<uint8_t> img(2048, 0);
    img.insert(img.end(), gz.begin(), gz.end());
    fs::path rd = tmp.path / "updater_ramdisk.image";
    write_bytes(rd, img);

    size_t count = 0;
    std::string err;
    fs::path out_dir = tmp.path / "recovery";
    CHECK(unpack_ramdisk(rd, out_dir, count, err));
    CHECK(count == 2);
    CHECK(read_text(out_dir / "bin" / "updater") == script);
    CHECK(fs::read_symlink(out_dir / "bin" / "sh").string() == "../bin/updater");

    // Path traversal must be blocked.
    auto bad_cpio = make_cpio_newc({{"../escape", 0100644u, {'x'}}});
    auto bad_gz = gzip_compress(bad_cpio);
    std::vector<uint8_t> bad_img(2048, 0);
    bad_img.insert(bad_img.end(), bad_gz.begin(), bad_gz.end());
    fs::path bad_rd = tmp.path / "bad.image";
    write_bytes(bad_rd, bad_img);
    CHECK(!unpack_ramdisk(bad_rd, tmp.path / "rec_bad", count, err));
    CHECK(err.find("Path traversal blocked") != std::string::npos);
}

void test_identity_and_cmdline() {
    std::string s1 = generate_serial();
    std::string s2 = generate_serial();
    CHECK(s1.size() == 16);
    CHECK(s1.rfind("DRMY", 0) == 0);
    CHECK(validate_serial(s1));
    CHECK(s1.substr(4).find('I') == std::string::npos);
    CHECK(s1.substr(4).find('O') == std::string::npos);
    CHECK(s1 != s2);
    CHECK(!validate_serial("SHORT"));
    CHECK(!validate_serial("bad serial"));

    std::string cmd, err;
    std::string sn = "DRMY23456789ABCD";
    CHECK(build_cmdline(kDefaultBaseCmdline, sn, "Asia/Shanghai", "HAD-W24", "HAD-W24", "hw/cn", cmd, err));
    CHECK(cmd.size() > 7 && cmd.compare(cmd.size() - 7, 7, " quiet\n") == 0);
    CHECK(cmd.find("devmodel=HAD-W24 ") != std::string::npos);
    CHECK(cmd.find("ohos.boot.msh_zone=Asia/Shanghai ") != std::string::npos);
    CHECK(cmd.find("ohos.boot.sn=" + sn + " ") != std::string::npos);
    CHECK(validate_cmdline(cmd, "HAD-W24").empty());

    // Idempotent rebuild.
    std::string cmd2;
    CHECK(build_cmdline(cmd, sn, "Asia/Shanghai", "HAD-W24", "HAD-W24", "hw/cn", cmd2, err));
    CHECK(cmd == cmd2);

    // Missing sentinel rejected.
    auto probs = validate_cmdline(
        "ohos.boot.hardware=msh devmodel=HAD-W24 certifiedModel=HAD-W24 vendorcountry=hw/cn oemSn=DRMY123456 ohos.boot.sn=DRMY123456\n",
        "HAD-W24");
    CHECK(!probs.empty());

    TempDirGuard tmp("maint-ident");
    fs::path cdir = tmp.path / "container";
    fs::path root = cdir / "root";
    write_text(root / "sys_prod" / "etc" / "param" / "hw_defaults.para",
               "const.product.devicetype=\"2in1\"\nconst.hds.immersive_material_level=1\n");
    write_text(root / "sys_prod" / "variant" / "hw_oem" / "HAD-W24" / "etc" / "param" / "hw_defaults.para",
               "const.product.name=\"HUAWEI MateBook Pro\"\nconst.product.model=\"HAD-W24\"\n");
    fs::create_directories(root / "cust" / "hw" / "cn");

    ContainerIdentity ident;
    CHECK(resolve_container_identity(cdir, "DRMYABCDEF123456", "Asia/Shanghai", ident, err));
    CHECK(ident.kind == "pc");
    CHECK(ident.devicetype == "2in1");
    CHECK(ident.devmodel == "HAD-W24");
    CHECK(ident.vendorcountry == "hw/cn");
    CHECK(ident.msh_zone == "Asia/Shanghai");
    CHECK(ident.dsl_params.find("const.product.devicetype=2in1\n") != std::string::npos);
    CHECK(ident.dsl_params.find("const.hds.immersive_material_level=0\n") != std::string::npos);
    CHECK(write_container_identity(cdir, ident, err));
    CHECK(read_text(root / ".fake" / "proc" / "cmdline") == ident.cmdline);
    CHECK(read_text(cdir / "cmdline") == ident.cmdline);
}

void test_msh_tee_generation_and_idempotency() {
    TempDirGuard tmp("maint-tee");
    std::string err;
    CHECK(provision_msh_tee(tmp.path, err));

    fs::path tee = tmp.path / "dev" / "msh_tee";
    auto root_key = read_bytes(tee / "huks" / "root");
    auto huks_tok = read_bytes(tee / "huks" / "token");
    auto ua_tok = read_bytes(tee / "user_auth" / "token");
    CHECK(root_key.size() == 32);
    CHECK(huks_tok.size() == 64);
    CHECK(huks_tok == ua_tok);

    for (const char* f : {
             "root.der", "ca.der", "device.der", "device.key",
             "anon_root.der", "anon_ca.der", "anon_ca.key", "anon_dev.der", "anon_dev.key",
         }) {
        CHECK(fs::is_regular_file(tee / "huks" / f));
        CHECK(fs::file_size(tee / "huks" / f) > 64);
    }

    // Re-running must preserve existing keys identically (upgrade-runtime invariant).
    auto dev_der_before = read_bytes(tee / "huks" / "device.der");
    CHECK(provision_msh_tee(tmp.path, err));
    CHECK(read_bytes(tee / "huks" / "root") == root_key);
    CHECK(read_bytes(tee / "huks" / "device.der") == dev_der_before);

    // Verify generated certs & traditional DER keys via host openssl CLI.
    std::string cmd =
        "set -e; "
        "T='" + (tee / "huks").string() + "'; "
        "O='" + (tmp.path / "v").string() + "'; mkdir -p \"$O\"; "
        "openssl x509 -inform DER -in \"$T/root.der\" -out \"$O/root.pem\"; "
        "openssl x509 -inform DER -in \"$T/ca.der\" -out \"$O/ca.pem\"; "
        "openssl x509 -inform DER -in \"$T/device.der\" -out \"$O/dev.pem\"; "
        "openssl verify -CAfile \"$O/root.pem\" -untrusted \"$O/ca.pem\" \"$O/dev.pem\" >/dev/null; "
        "openssl rsa -inform DER -in \"$T/device.key\" -check -noout >/dev/null 2>&1; "
        "openssl x509 -inform DER -in \"$T/anon_root.der\" -out \"$O/aroot.pem\"; "
        "openssl x509 -inform DER -in \"$T/anon_ca.der\" -out \"$O/aca.pem\"; "
        "openssl x509 -inform DER -in \"$T/anon_dev.der\" -out \"$O/adev.pem\"; "
        "openssl verify -CAfile \"$O/aroot.pem\" -untrusted \"$O/aca.pem\" \"$O/adev.pem\" >/dev/null; "
        "openssl ec -inform DER -in \"$T/anon_ca.key\" -check -noout >/dev/null 2>&1; "
        "openssl ec -inform DER -in \"$T/anon_dev.key\" -check -noout >/dev/null 2>&1;";
    CHECK(std::system(cmd.c_str()) == 0);
}

void test_patch_musl_bit_for_bit_parity() {
    // Include intercepted x8, non-intercepted x8, w8 immediate, dynamic x8, and clone(220) special case.
    std::vector<uint32_t> insns = {
        0xD2800008u | (56u << 5),   // mov x8, #56 (openat, intercepted)
        0xD4000001u,                // svc #0
        0xD2800008u | (63u << 5),   // mov x8, #63 (read, NOT intercepted)
        0xD4000001u,                // svc #0
        0x52800008u | (172u << 5),  // mov w8, #172 (getpid, intercepted)
        0xD4000001u,                // svc #0
        0x91000508u,                // add x8, x8, #1 (dynamic nr -> -1, intercepted)
        0xD4000001u,                // svc #0
        0xD3407C40u,                // clone(220) marker at i-5
        0xD503201Fu,                // nop
        0xD503201Fu,                // nop
        0xD503201Fu,                // nop
        0xD2800008u | (220u << 5),  // mov x8, #220
        0xD4000001u,                // svc #0 (clone special case)
    };
    auto elf = build_minimal_elf64_aarch64(insns);
    uint64_t entry = 0x2000010000ull;
    std::set<int> ours = {56, 172};

    PatchMuslResult res;
    std::string err;
    CHECK(patch_musl(elf, entry, ours, res, err));
    CHECK(res.patched_sites == 4);

    // restore_pristine must recover exact original bytes.
    std::vector<uint8_t> restored;
    CHECK(restore_pristine(res.patched, restored, err));
    CHECK(restored == elf);

    // Cross-check bit-for-bit against guest/runtime/patch_musl.py!
    const char* py_script = std::getenv("TEST_PATCH_MUSL_PY");
    if (py_script && *py_script) {
        TempDirGuard tmp("maint-musl-parity");
        write_bytes(tmp.path / "in.so", elf);
        write_text(tmp.path / "entry", "0x2000010000\n");
        write_text(tmp.path / "calls.h", "#define CALLS(X) X(56)X(172)\n");
        std::string cmd = "python3 '" + std::string(py_script) + "' patch-musl"
                          " --input '" + (tmp.path / "in.so").string() + "'"
                          " --output '" + (tmp.path / "py_out.so").string() + "'"
                          " --stubs '" + (tmp.path / "py_out.stubs").string() + "'"
                          " --entry-file '" + (tmp.path / "entry").string() + "'"
                          " --calls-file '" + (tmp.path / "calls.h").string() + "' >/dev/null";
        CHECK(std::system(cmd.c_str()) == 0);
        CHECK(read_bytes(tmp.path / "py_out.so") == res.patched);
        CHECK(read_bytes(tmp.path / "py_out.stubs") == res.stubs);

        // If real MateBook Pro ld-musl-aarch64.so.1 + calls.h are provided, verify 100% bit-for-bit parity!
        const char* real_musl = std::getenv("TEST_REAL_MUSL");
        const char* real_calls = std::getenv("TEST_REAL_CALLS");
        if (real_musl && *real_musl && real_calls && *real_calls &&
            fs::is_regular_file(real_musl) && fs::is_regular_file(real_calls)) {
            auto real_raw = read_bytes(real_musl);
            std::vector<uint8_t> real_pristine;
            CHECK(restore_pristine(real_raw, real_pristine, err));
            auto real_set = parse_calls_header(read_text(real_calls));
            PatchMuslResult real_res;
            CHECK(patch_musl(real_pristine, entry, real_set, real_res, err));
            CHECK(real_res.patched_sites > 50);

            std::string cmd2 = "python3 '" + std::string(py_script) + "' patch-musl"
                               " --input '" + std::string(real_musl) + "'"
                               " --output '" + (tmp.path / "real_py.so").string() + "'"
                               " --stubs '" + (tmp.path / "real_py.stubs").string() + "'"
                               " --entry-file '" + (tmp.path / "entry").string() + "'"
                               " --calls-file '" + std::string(real_calls) + "' >/dev/null";
            CHECK(std::system(cmd2.c_str()) == 0);
            CHECK(read_bytes(tmp.path / "real_py.so") == real_res.patched);
            CHECK(read_bytes(tmp.path / "real_py.stubs") == real_res.stubs);
            std::printf("    (verified bit-for-bit parity on real MateBook Pro ld-musl: %zu sites, %zu stub bytes)\n",
                        real_res.patched_sites, real_res.stubs.size());
        }
    }
}

void test_xml_and_json_amenders() {
    // 1. Audio policy
    std::string audio_xml =
        "<adapter name=\"primary\" supportPipes=\"primary_out,fast_out,voip_out,lowpower_out\">\n"
        "  <pipe name=\"primary_out\"><flag>FLAG_NORMAL</flag></pipe>\n"
        "  <pipe name=\"fast_out\"><flag>FLAG_FAST</flag></pipe>\n"
        "  <pipe name=\"lowpower_out\"><flag>FLAG_LOWPOWER</flag></pipe>\n"
        "  <pipe name=\"voip_out\"><flag>FLAG_VOIP</flag></pipe>\n"
        "</adapter>\n"
        "<adapter name=\"other\" supportPipes=\"fast_out\"><pipe name=\"fast_out\"><flag>FLAG_FAST</flag></pipe></adapter>";
    std::string audio_out = amend_audio_policy(audio_xml);
    CHECK(audio_out.find("supportPipes=\"primary_out\"") != std::string::npos);
    CHECK(audio_out.find("<pipe name=\"primary_out\">") != std::string::npos);
    // Other adapter must be untouched
    CHECK(audio_out.find("<adapter name=\"other\" supportPipes=\"fast_out\">") != std::string::npos);

    // 2. Resource schedule
    std::string rss = R"({"services":[{"name":"pin_auth_host","path":["/vendor/bin/hdf_devhost"]},{"name":"rss","path":["/system/bin/sa_main","/system/profile/rss.json"]}]})";
    std::string rss_out = amend_resource_schedule(rss);
    JsonValue doc;
    std::string err;
    CHECK(parse_json(rss_out, doc, err));
    CHECK(doc.find("services")->as_array().size() == 1);
    CHECK(doc.find("services")->as_array()[0].find("name")->as_string() == "rss");

    // 3. HGM policy
    std::string hgm =
        "<Setting id=\"-1\" strategy=\"14\">\n"
        "  <Scene name=\"WINDOW_MOVE\" strategy=\"9\" priority=\"1\"/>\n"
        "  <Scene name=\"WINDOW_DRAG\" strategy=\"4\" priority=\"1\"/>\n"
        "  <Scene name=\"HWVIDEOPLAYER_VIDEO_FULL_SCREEN\" strategy=\"13\" priority=\"1\"/>\n"
        "</Setting>\n";
    std::string hgm_out = amend_hgm_policy(hgm);
    CHECK(hgm_out.find("<Setting id=\"-1\" strategy=\"12\">") != std::string::npos);
    CHECK(hgm_out.find("<Scene name=\"WINDOW_MOVE\" strategy=\"12\" priority=\"1\"/>") != std::string::npos);
    CHECK(hgm_out.find("<Scene name=\"WINDOW_DRAG\" strategy=\"12\" priority=\"1\"/>") != std::string::npos);
    CHECK(hgm_out.find("<Scene name=\"HWVIDEOPLAYER_VIDEO_FULL_SCREEN\" strategy=\"13\" priority=\"1\"/>") != std::string::npos);

    // 4. init.msh.cfg merge (including location_host sync and omission when absent)
    std::string theirs = R"({"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","42","-n","composer_host"]},{"name":"location_host","path":["/vendor/bin/hdf_devhost","-i","19","-n","location_host"]},{"name":"usb_host","path":["/vendor/bin/hdf_devhost","-i","99","-n","usb_host"]}]})";
    std::string ours = R"({"jobs":[{"name":"pre-init","cmds":["export PATH /bin"]},{"name":"param:bootevent.boot.completed=true","cmds":["start msh_awake"]}],"services":[{"name":"msh_zone","path":["/vendor/bin/msh_zone","/dev/msh/zone"]},{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","8","-n","composer_host"]},{"name":"location_host","path":["/vendor/bin/hdf_devhost","-i","18","-n","location_host"],"uid":"location_host","gid":["location_host","system","gps"],"secon":"u:r:location_host:s0"}]})";
    std::string init_out;
    CHECK(amend_init_msh_cfg(theirs, ours, {{"MACMONY_VK_ICD", "auto"}, {"MACMONY_DISP_TRANSPORT", "vsock"}}, init_out, err));
    CHECK(parse_json(init_out, doc, err));
    const auto& svcs = doc.find("services")->as_array();
    std::map<std::string, const JsonValue*> by_name;
    for (const auto& s : svcs) by_name[s.find("name")->as_string()] = &s;
    CHECK(by_name.count("msh_zone") == 1);
    CHECK(by_name["composer_host"]->find("path")->as_array()[2].as_string() == "42");
    CHECK(by_name.count("location_host") == 1);
    CHECK(by_name["location_host"]->find("path")->as_array()[2].as_string() == "19");
    CHECK(by_name.count("usb_host") == 1);
    CHECK(by_name.count("codec_host") == 1);
    CHECK(by_name.count("macmony_clipd") == 1);
    CHECK(by_name.count("macmony_pointerd") == 1);
    CHECK(by_name.count("macmony_sysd") == 1);

    // 4b. When firmware hdf_devhost.cfg omits location_host, it must be omitted cleanly.
    std::string theirs_no_loc = R"({"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","42","-n","composer_host"]}]})";
    std::string init_no_loc;
    CHECK(amend_init_msh_cfg(theirs_no_loc, ours, {}, init_no_loc, err));
    JsonValue doc_no_loc;
    CHECK(parse_json(init_no_loc, doc_no_loc, err));
    std::map<std::string, const JsonValue*> by_name_no_loc;
    for (const auto& s : doc_no_loc.find("services")->as_array()) by_name_no_loc[s.find("name")->as_string()] = &s;
    CHECK(by_name_no_loc.count("msh_zone") == 1);
    CHECK(by_name_no_loc["composer_host"]->find("path")->as_array()[2].as_string() == "42");
    CHECK(by_name_no_loc.count("location_host") == 0);

    // Cross-check C++ vs patch_musl.py byte-for-byte on real overlay/vendor_etc/init.msh.cfg
    // both with and without location_host in firmware hdf_devhost.cfg.
    const char* py_script_init = std::getenv("TEST_PATCH_MUSL_PY");
    const char* real_init_cfg_path = std::getenv("TEST_REAL_INIT_CFG");
    if (py_script_init && *py_script_init && real_init_cfg_path && *real_init_cfg_path &&
        fs::is_regular_file(real_init_cfg_path)) {
        TempDirGuard init_tmp("maint-init-parity");
        std::string real_ours = read_text(real_init_cfg_path);
        for (const auto& [tag, fw_json] : std::vector<std::pair<std::string, std::string>>{
                 {"with_loc", theirs},
                 {"without_loc", theirs_no_loc},
             }) {
            fs::path fw_file = init_tmp.path / (tag + "_fw.cfg");
            fs::path py_out = init_tmp.path / (tag + "_py.cfg");
            write_text(fw_file, fw_json);
            std::string cpp_out;
            CHECK(amend_init_msh_cfg(fw_json, real_ours, {{"MACMONY_VK_ICD", "auto"}}, cpp_out, err));
            std::string cmd = "python3 '" + std::string(py_script_init) + "' amend-init-cfg"
                              " --theirs '" + fw_file.string() + "'"
                              " --ours '" + std::string(real_init_cfg_path) + "'"
                              " --output '" + py_out.string() + "'"
                              " --export MACMONY_VK_ICD=auto";
            CHECK(std::system(cmd.c_str()) == 0);
            CHECK(read_text(py_out) == cpp_out);
        }
    }

    // 4c. Split hdf_devhost.cfg "import" resolution, 5-arg path trimming, traversal/symlink blocking,
    //     and graceful preservation on empty/masked/malformed firmware configs.
    {
        TempDirGuard split_tmp("maint-split-init");
        fs::path sroot = split_tmp.path / "root";
        write_text(sroot / "chip_prod/etc/init/hosts/audio.cfg",
                   R"({"services":[{"name":"audio_host","path":["/vendor/bin/hdf_devhost","-i","1","-n","audio_host","-p","-8","-s","2"]}]})");
        write_text(sroot / "chip_prod/etc/init/hosts/composer.cfg",
                   R"({"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","11","-n","composer_host","-p","-8","-s","2"]},{"name":"usb_host","path":["/vendor/bin/hdf_devhost","-i","7","-n","usb_host","-p","-5"],"uid":"usb_host"}]})");
        write_text(sroot / "chip_prod/etc/init/hosts/broken.cfg", "{ // malformed");

        fs::path outside = split_tmp.path / "outside.cfg";
        write_text(outside,
                   R"({"services":[{"name":"user_auth_host","path":["/vendor/bin/hdf_devhost","-i","99","-n","user_auth_host"]}]})");
        CHECK(::symlink(outside.c_str(), (sroot / "chip_prod/etc/init/hosts/escape.cfg").c_str()) == 0);

        std::string split_theirs =
            R"({"import":["/chip_prod/etc/init/hosts/audio.cfg","/chip_prod/etc/init/hosts/composer.cfg","/chip_prod/etc/init/hosts/gone.cfg","/chip_prod/etc/init/hosts/broken.cfg","/../outside.cfg","/chip_prod/etc/init/hosts/escape.cfg"]})";
        std::string split_ours =
            R"({"jobs":[{"name":"pre-init","cmds":["export PATH /bin"]}],"services":[{"name":"msh_zone","path":["/vendor/bin/msh_zone","/dev/msh/zone"]},{"name":"audio_host","path":["/vendor/bin/hdf_devhost","-i","2","-n","audio_host"]},{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","8","-n","composer_host"]},{"name":"user_auth_host","path":["/vendor/bin/hdf_devhost","-i","27","-n","user_auth_host"]}]})";

        std::string split_out;
        CHECK(amend_init_msh_cfg(split_theirs, split_ours, {{"MACMONY_VK_ICD", "auto"}}, split_out, err, sroot));
        JsonValue split_doc;
        CHECK(parse_json(split_out, split_doc, err));
        std::map<std::string, const JsonValue*> sby;
        for (const auto& s : split_doc.find("services")->as_array()) sby[s.find("name")->as_string()] = &s;
        CHECK(sby.count("msh_zone") == 1);
        CHECK(sby.count("audio_host") == 1);
        CHECK(sby["audio_host"]->find("path")->as_array().size() == 5);
        CHECK(sby["audio_host"]->find("path")->as_array()[2].as_string() == "1");
        CHECK(sby.count("composer_host") == 1);
        CHECK(sby["composer_host"]->find("path")->as_array().size() == 5);
        CHECK(sby["composer_host"]->find("path")->as_array()[2].as_string() == "11");
        CHECK(sby.count("usb_host") == 1);
        CHECK(sby["usb_host"]->find("path")->as_array().size() == 5);
        CHECK(sby["usb_host"]->find("path")->as_array()[2].as_string() == "7");
        CHECK(sby.count("user_auth_host") == 0);

        // Empty, masked, and malformed firmware configs preserve base devhosts intact.
        for (const std::optional<std::string>& raw : std::vector<std::optional<std::string>>{
                 std::nullopt, "", "  \n", "{}", R"({"jobs":[],"services":[]})", "{ // invalid",
             }) {
            std::string keep_out;
            CHECK(amend_init_msh_cfg(raw, split_ours, {}, keep_out, err, sroot));
            JsonValue keep_doc;
            CHECK(parse_json(keep_out, keep_doc, err));
            std::map<std::string, const JsonValue*> kby;
            for (const auto& s : keep_doc.find("services")->as_array()) kby[s.find("name")->as_string()] = &s;
            CHECK(kby.count("audio_host") == 1 && kby["audio_host"]->find("path")->as_array()[2].as_string() == "2");
            CHECK(kby.count("user_auth_host") == 1 && kby["user_auth_host"]->find("path")->as_array()[2].as_string() == "27");
        }

        // Cross-check C++ vs patch_musl.py --root byte-for-byte on split + trimmed fixture.
        const char* py_script_split = std::getenv("TEST_PATCH_MUSL_PY");
        const char* real_init_cfg_split = std::getenv("TEST_REAL_INIT_CFG");
        if (py_script_split && *py_script_split && real_init_cfg_split && *real_init_cfg_split &&
            fs::is_regular_file(real_init_cfg_split)) {
            std::string real_ours = read_text(real_init_cfg_split);
            std::string cpp_split_real;
            CHECK(amend_init_msh_cfg(split_theirs, real_ours, {{"MACMONY_VK_ICD", "auto"}}, cpp_split_real, err, sroot));
            fs::path fw_file = split_tmp.path / "split_fw.cfg";
            fs::path py_out = split_tmp.path / "split_py.cfg";
            write_text(fw_file, split_theirs);
            std::string cmd = "python3 '" + std::string(py_script_split) + "' amend-init-cfg"
                              " --theirs '" + fw_file.string() + "'"
                              " --ours '" + std::string(real_init_cfg_split) + "'"
                              " --root '" + sroot.string() + "'"
                              " --output '" + py_out.string() + "'"
                              " --export MACMONY_VK_ICD=auto";
            CHECK(std::system(cmd.c_str()) == 0);
            CHECK(read_text(py_out) == cpp_split_real);
        }
    }

    // 5. compose_package_content / display_manager_config / disk_config
    CHECK(amend_compose_package_content("<a>yes</a><b>yes</b>") == "<a>no</a><b>no</b>");
    CHECK(amend_display_manager_config("<Configs><dpi>304</dpi></Configs>") == "<Configs><dpi>0</dpi></Configs>");
    std::string dc = amend_disk_config("sysPattern /devices/foo label disk flag 0");
    CHECK(dc.find("sysPattern /devices/pci0000:00/*/usb* label disk flag 0\n") != std::string::npos);

    // Cross-check against patch_musl.py on real firmware files if provided!
    const char* py_script = std::getenv("TEST_PATCH_MUSL_PY");
    const char* real_root = std::getenv("TEST_REAL_ROOT");
    if (py_script && *py_script && real_root && *real_root && fs::is_directory(real_root)) {
        TempDirGuard tmp("maint-xml-parity");
        fs::path rr(real_root);
        auto strip_cr = [](const std::string& s) {
            std::string out;
            out.reserve(s.size());
            for (char c : s) {
                if (c != '\r') out.push_back(c);
            }
            return out;
        };
        auto check_parity = [&](const char* subcmd, const fs::path& in_file, const std::string& cpp_out, bool norm_cr) {
            if (!fs::is_regular_file(in_file)) return;
            fs::path py_out_file = tmp.path / (std::string(subcmd) + ".out");
            std::string cmd = "python3 '" + std::string(py_script) + "' " + subcmd +
                              " --input '" + in_file.string() + "' --output '" + py_out_file.string() + "'";
            CHECK(std::system(cmd.c_str()) == 0);
            std::string py_txt = read_text(py_out_file);
            std::string cmp_cpp = norm_cr ? strip_cr(cpp_out) : cpp_out;
            if (py_txt != cmp_cpp) {
                std::fprintf(stderr, "Parity diff for %s: py=%zu cpp=%zu\n", subcmd, py_txt.size(), cmp_cpp.size());
            }
            CHECK(py_txt == cmp_cpp);
        };
        if (fs::is_regular_file(rr / "vendor/etc/audio/audio_policy_config.xml")) {
            check_parity("amend-audio", rr / "vendor/etc/audio/audio_policy_config.xml",
                         amend_audio_policy(read_text(rr / "vendor/etc/audio/audio_policy_config.xml")), false);
        }
        if (fs::is_regular_file(rr / "sys_prod/etc/graphic/hgm_policy_config.xml")) {
            check_parity("amend-hgm", rr / "sys_prod/etc/graphic/hgm_policy_config.xml",
                         amend_hgm_policy(read_text(rr / "sys_prod/etc/graphic/hgm_policy_config.xml")), true);
        }
        if (fs::is_regular_file(rr / "system/etc/init/resource_schedule_service.cfg")) {
            check_parity("amend-rss", rr / "system/etc/init/resource_schedule_service.cfg",
                         amend_resource_schedule(read_text(rr / "system/etc/init/resource_schedule_service.cfg")), false);
        }
        const char* real_init_cfg = std::getenv("TEST_REAL_INIT_CFG");
        if (real_init_cfg && *real_init_cfg && fs::is_regular_file(real_init_cfg) &&
            fs::is_regular_file(rr / "chip_prod/etc/init/hdf_devhost.cfg")) {
            std::string cpp_init_out;
            CHECK(amend_init_msh_cfg(
                read_text(rr / "chip_prod/etc/init/hdf_devhost.cfg"),
                read_text(real_init_cfg),
                {
                    {"MACMONY_VK_ICD", "auto"},
                    {"MACMONY_DISP_TRANSPORT", "vsock"},
                    {"MACMONY_DISP_VSOCK_PORT", "5000"},
                    {"MACMONY_AUDIO_TRANSPORT", "alsa"},
                    {"MACMONY_VIDEO_TRANSPORT", "vsock"},
                    {"MACMONY_VIDEO_VSOCK_PORT", "5003"},
                    {"MACMONY_FRAME_PROFILE", "0"},
                },
                cpp_init_out, err));
            fs::path py_init_out = tmp.path / "init.msh.cfg";
            std::string cmd = "python3 '" + std::string(py_script) + "' amend-init-cfg"
                              " --theirs '" + (rr / "chip_prod/etc/init/hdf_devhost.cfg").string() + "'"
                              " --ours '" + std::string(real_init_cfg) + "'"
                              " --output '" + py_init_out.string() + "'"
                              " --export MACMONY_VK_ICD=auto"
                              " --export MACMONY_DISP_TRANSPORT=vsock"
                              " --export MACMONY_DISP_VSOCK_PORT=5000"
                              " --export MACMONY_AUDIO_TRANSPORT=alsa"
                              " --export MACMONY_VIDEO_TRANSPORT=vsock"
                              " --export MACMONY_VIDEO_VSOCK_PORT=5003"
                              " --export MACMONY_FRAME_PROFILE=0";
            CHECK(std::system(cmd.c_str()) == 0);
            CHECK(read_text(py_init_out) == cpp_init_out);
            std::printf("    (verified 100%% parity on real MateBook Pro audio/hgm/rss/init.msh.cfg)\n");
        }
    }
}

void test_stage_rootfs_fresh_and_upgrade_preserves_data() {
    TempDirGuard tmp("maint-stage");
    fs::path mnt = tmp.path / "mnt";
    fs::path root = mnt / "root";
    fs::path payload = tmp.path / "payload";

    // Minimal firmware rootfs skeleton
    auto elf = build_minimal_elf64_aarch64({0xD2800008u | (56u << 5), 0xD4000001u});
    write_bytes(root / "system/lib/ld-musl-aarch64.so.1", elf);
    write_bytes(root / "system/bin/init", elf);
    write_bytes(root / "system/bin/render_service", elf);
    write_text(root / "sys_prod/etc/param/hw_defaults.para", "const.product.devicetype=\"2in1\"\n");
    write_text(root / "sys_prod/etc/xml/compose_package_content.xml", "<tag><x>yes</x></tag>");
    write_text(root / "sys_prod/etc/window/resources/display_manager_config.xml", "<Configs><dpi>304</dpi></Configs>");
    write_text(root / "vendor/etc/init/hw.cfg", "{}\n");
    write_text(root / "vendor/etc/audio/audio_policy_config.xml",
               "<adapter name=\"primary\" supportPipes=\"p,f\"><pipe name=\"p\"></pipe><pipe name=\"f\">FLAG_FAST</pipe></adapter>");
    write_text(root / "chip_prod/etc/init/hdf_devhost.cfg",
               R"({"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","99","-n","composer_host"]},{"name":"location_host","path":["/vendor/bin/hdf_devhost","-i","19","-n","location_host"]}]})");
    write_text(root / "system/etc/storage_daemon/disk_config", "sysPattern /a label disk flag 0\n");
    write_text(root / "system/etc/drm/drm_plugin_lazyloding.cfg",
               R"({"plugin_services":{"lazy_load_service":["com.wiseplay.drm:wiseplay_service"]}})" "\n");
    write_text(root / "system/profile/activation_lock.json",
               R"({"process":"activation_lock","systemability":[{"name":65920,"libpath":"libactivation_lock_service.z.so","run-on-create":false}]})" "\n");
    write_text(root / "vendor/etc/vulkan/icd.d/vulkan_driver_v210.json", "PRISTINE_V210");
    write_text(root / "vendor/etc/vulkan/icd.d/vulkan_driver_v350.json", "PRISTINE_V350");
    write_text(root / "vendor/lib64/hw/vendorGnssAdapter.so", "PRISTINE_GNSS");
    // Simulate stale legacy top-level GNSS adapter from an older staged image.
    write_text(root / "vendor/lib64/vendorGnssAdapter.so", "STALE_LEGACY_GNSS");
    fs::create_directories(root / "cust/hw/cn");

    // Minimal payload directory
    write_text(payload / "msh", "MSH_V1");
    write_text(payload / "msh.entry", "0x2000010000\n");
    write_text(payload / "macmony-boot.sh", "#!/bin/sh\necho v1\n");
    write_text(payload / "macmony_inputd", "IN1");
    write_text(payload / "macmony_sideloadd", "SL1");
    write_text(payload / "runtime/calls.h", "#define CALLS(X) X(56)\n");
    write_text(payload / "overlay/vendor_etc/fstab.msh", "/dev/msh/misc /misc none none nofail\n");
    write_text(payload / "overlay/vendor_etc/init.msh.cfg",
               R"({"jobs":[{"name":"pre-init","cmds":["export PATH /bin"]},{"name":"param:bootevent.boot.completed=true","cmds":["start msh_awake"]}],"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","8","-n","composer_host"]},{"name":"location_host","path":["/vendor/bin/hdf_devhost","-i","18","-n","location_host"],"uid":"location_host","gid":["location_host","system","gps"],"secon":"u:r:location_host:s0"}]})");
    write_text(payload / "overlay/masked", "/system/etc/init/teecd.cfg\n/system/lib64/remove_me.so\n");
    write_text(payload / "overlay/empty.cfg", "{\"jobs\":[],\"services\":[]}\n");
    write_text(payload / "overlay/multimodalinput/ptr.json", "{}\n");
    for (const char* b : {"hdfload", "msh_zone", "msh_follow", "libteec.so", "libmsh_recovery.so"}) {
        write_text(payload / "drivers/bin" / b, "BIN");
    }
    write_text(payload / "drivers/vendor/lib64/passthrough/vulkan.msh.so", "VK");
    write_text(payload / "drivers/vendor/lib64/hw/vendorGnssAdapter.so", "STAGED_GNSS_V1");
    write_text(payload / "chip/out/libpin_auth_interface_service_3.0.z.so", "PIN");
    write_text(payload / "chip/out/libuser_auth_interface_service_4.1.z.so", "UA");
    write_text(payload / "chip/out/libuser_auth_tee.z.so", "UA_TEE_V1");
    write_text(payload / "chip/out/libhuks_ca_hdi.z.so", "HUKS");
    write_text(payload / "mesa/out/libvulkan_virtio.so", "VENUS");
    write_text(payload / "mesa/out/gles/libEGL_impl.so", "EGL");
    write_text(payload / "mesa/out/gles/libgallium-27.0.0-devel.so", "GAL");

    // 1. Fresh stage
    StageOptions opts;
    opts.zone = "Asia/Shanghai";
    opts.runtime_version = "1111222233334444";
    opts.upgrade_in_place = false;
    std::string err;
    CHECK(stage_rootfs(mnt, payload, opts, err));
    CHECK(read_text(root / "dev/msh/zone") == "Asia/Shanghai\n");
    CHECK(read_text(mnt / ".macmony-runtime-version") == "1111222233334444\n");
    CHECK(fs::is_directory(root / "vendor/etc/init.hw"));
    CHECK(fs::is_symlink(root / "vendor/lib64/chipsetsdk/libEGL_impl.so"));
    CHECK(read_text(root / "sys_prod/etc/window/resources/display_manager_config.xml") == "<Configs><dpi>0</dpi></Configs>");
    // Verify DRM lazy-load config backup & empty override (0644)
    CHECK(read_text(mnt / "original/system/etc/drm/drm_plugin_lazyloding.cfg").find("wiseplay_service") != std::string::npos);
    CHECK(read_text(root / "system/etc/drm/drm_plugin_lazyloding.cfg") ==
          "{\"plugin_services\":{\"lazy_load_service\":[]}}\n");
    struct stat drm_st {};
    CHECK(::stat((root / "system/etc/drm/drm_plugin_lazyloding.cfg").c_str(), &drm_st) == 0);
    CHECK((drm_st.st_mode & 0777) == 0644);
    // Verify activation_lock.json backup & empty profile override (0644)
    CHECK(read_text(mnt / "original/system/profile/activation_lock.json").find("65920") != std::string::npos);
    CHECK(read_text(root / "system/profile/activation_lock.json") ==
          "{\"process\":\"activation_lock\",\"systemability\":[]}\n");
    struct stat act_st {};
    CHECK(::stat((root / "system/profile/activation_lock.json").c_str(), &act_st) == 0);
    CHECK((act_st.st_mode & 0777) == 0644);
    // Verify libuser_auth_tee.z.so staged into /system/lib64/ndk/ (0644)
    CHECK(read_text(root / "system/lib64/ndk/libuser_auth_tee.z.so") == "UA_TEE_V1");
    struct stat uatee_st {};
    CHECK(::stat((root / "system/lib64/ndk/libuser_auth_tee.z.so").c_str(), &uatee_st) == 0);
    CHECK((uatee_st.st_mode & 0777) == 0644);
    // Verify Vulkan ICD sweep: v210 & v350 backed up, v350 removed, only Macmony v210 remains (0644)
    CHECK(read_text(mnt / "original/vendor/etc/vulkan/icd.d/vulkan_driver_v210.json") == "PRISTINE_V210");
    CHECK(read_text(mnt / "original/vendor/etc/vulkan/icd.d/vulkan_driver_v350.json") == "PRISTINE_V350");
    CHECK(!fs::exists(root / "vendor/etc/vulkan/icd.d/vulkan_driver_v350.json"));
    CHECK(read_text(root / "vendor/etc/vulkan/icd.d/vulkan_driver_v210.json").find("vulkan.msh.so") != std::string::npos);
    struct stat vk_st {};
    CHECK(::stat((root / "vendor/etc/vulkan/icd.d/vulkan_driver_v210.json").c_str(), &vk_st) == 0);
    CHECK((vk_st.st_mode & 0777) == 0644);
    // Verify vendorGnssAdapter.so backup, hw/ install, and stale top-level cleanup
    CHECK(read_text(mnt / "original/vendor/lib64/hw/vendorGnssAdapter.so") == "PRISTINE_GNSS");
    CHECK(read_text(root / "vendor/lib64/hw/vendorGnssAdapter.so") == "STAGED_GNSS_V1");
    CHECK(!fs::exists(root / "vendor/lib64/vendorGnssAdapter.so"));
    // Verify location_host synced to firmware ID 19
    JsonValue staged_init;
    CHECK(parse_json(read_text(root / "vendor/etc/init.msh.cfg"), staged_init, err));
    bool saw_loc_19 = false;
    for (const auto& s : staged_init.find("services")->as_array()) {
        if (s.find("name")->as_string() == "location_host" &&
            s.find("path")->as_array()[2].as_string() == "19") {
            saw_loc_19 = true;
        }
    }
    CHECK(saw_loc_19);
    struct stat ev4 {};
    CHECK(::stat((root / "dev/input/event4").c_str(), &ev4) == 0);
    CHECK(S_ISFIFO(ev4.st_mode));
    CHECK((ev4.st_mode & 07777) == 01664);

    // Plant user data, identity, and record /root/data inode + msh_tee key before upgrade!
    write_text(root / "data/user_file.txt", "precious user data");
    auto tee_root_before = read_bytes(root / "dev/msh_tee/huks/root");
    struct stat data_before {};
    CHECK(::stat((root / "data").c_str(), &data_before) == 0);

    // 2. Upgrade in place with updated payload (also verify stale legacy GNSS & Vulkan ICD cleanup during upgrade)
    write_text(root / "vendor/lib64/vendorGnssAdapter.so", "STALE_AGAIN");
    write_text(root / "vendor/etc/vulkan/icd.d/vulkan_driver_v400.json", "STRAY_V400");
    write_text(payload / "msh", "MSH_V2");
    write_text(payload / "macmony-boot.sh", "#!/bin/sh\necho v2\n");
    write_text(payload / "drivers/vendor/lib64/hw/vendorGnssAdapter.so", "STAGED_GNSS_V2");
    write_text(payload / "chip/out/libuser_auth_tee.z.so", "UA_TEE_V2");
    StageOptions up_opts;
    up_opts.runtime_version = "aaaabbbbccccdddd";
    up_opts.upgrade_in_place = true;
    CHECK(stage_rootfs(mnt, payload, up_opts, err));

    struct stat data_after {};
    CHECK(::stat((root / "data").c_str(), &data_after) == 0);
    CHECK(data_before.st_ino == data_after.st_ino);
    CHECK(read_text(root / "data/user_file.txt") == "precious user data");
    CHECK(read_bytes(root / "dev/msh_tee/huks/root") == tee_root_before);
    CHECK(read_text(root / "dev/msh/zone") == "Asia/Shanghai\n");
    CHECK(read_text(mnt / "msh") == "MSH_V2");
    CHECK(read_text(mnt / ".macmony-runtime-version") == "aaaabbbbccccdddd\n");
    CHECK(read_text(mnt / "original/vendor/lib64/hw/vendorGnssAdapter.so") == "PRISTINE_GNSS");
    CHECK(read_text(root / "vendor/lib64/hw/vendorGnssAdapter.so") == "STAGED_GNSS_V2");
    CHECK(!fs::exists(root / "vendor/lib64/vendorGnssAdapter.so"));
    CHECK(read_text(mnt / "original/system/profile/activation_lock.json").find("65920") != std::string::npos);
    CHECK(read_text(root / "system/profile/activation_lock.json") ==
          "{\"process\":\"activation_lock\",\"systemability\":[]}\n");
    CHECK(read_text(root / "system/lib64/ndk/libuser_auth_tee.z.so") == "UA_TEE_V2");
    CHECK(read_text(mnt / "original/vendor/etc/vulkan/icd.d/vulkan_driver_v400.json") == "STRAY_V400");
    CHECK(!fs::exists(root / "vendor/etc/vulkan/icd.d/vulkan_driver_v400.json"));
}

void test_zstd_payload_extract_and_sha_check() {
    TempDirGuard tmp("maint-zstd");
    fs::path src_dir = tmp.path / "src";
    write_text(src_dir / "hello.txt", "hello-macmony-payload\n");
    write_text(src_dir / "sub/nested.txt", "nested-content\n");

    fs::path tar_path = tmp.path / "payload.tar";
    std::string tar_cmd = "COPYFILE_DISABLE=1 tar --format ustar -cf '" + tar_path.string() +
                          "' -C '" + src_dir.string() + "' hello.txt sub";
    CHECK(std::system(tar_cmd.c_str()) == 0);

    auto tar_bytes = read_bytes(tar_path);
    size_t bound = ZSTD_compressBound(tar_bytes.size());
    std::vector<uint8_t> zst_bytes(bound);
    size_t csz = ZSTD_compress(zst_bytes.data(), zst_bytes.size(), tar_bytes.data(), tar_bytes.size(), 3);
    CHECK(!ZSTD_isError(csz));
    zst_bytes.resize(csz);

    fs::path zst_path = tmp.path / "payload.tar.zst";
    write_bytes(zst_path, zst_bytes);
    std::string good_sha = sha256_bytes_hex(zst_bytes.data(), zst_bytes.size());

    fs::path out_dir = tmp.path / "out";
    std::string err;
    CHECK(extract_payload_tar_zst(zst_path, out_dir, "/usr/bin/tar", good_sha, zst_bytes.size(), err));
    CHECK(read_text(out_dir / "hello.txt") == "hello-macmony-payload\n");
    CHECK(read_text(out_dir / "sub/nested.txt") == "nested-content\n");

    // Wrong SHA-256 must fail.
    fs::path bad_dir = tmp.path / "out_bad";
    CHECK(!extract_payload_tar_zst(zst_path, bad_dir, "/usr/bin/tar", std::string(64, 'f'), zst_bytes.size(), err));
    CHECK(err.find("SHA-256 mismatch") != std::string::npos);
}

void test_fstrim_output_parsing_and_result_protocol() {
    uint64_t trimmed = 0;
    std::string err;

    // BusyBox fstrim -v format
    CHECK(parse_fstrim_output("/mnt/rootfs: 1234567890 bytes trimmed\n", trimmed, err));
    CHECK(trimmed == 1234567890ull);

    CHECK(parse_fstrim_output("/mnt/rootfs: 0 bytes trimmed\n", trimmed, err));
    CHECK(trimmed == 0ull);

    // util-linux fstrim -v format
    CHECK(parse_fstrim_output("/mnt/rootfs: 12.3 GiB (13207024435 bytes) trimmed\n", trimmed, err));
    CHECK(trimmed == 13207024435ull);

    CHECK(parse_fstrim_output("/mnt/rootfs: 0 B (0 bytes) trimmed\r\n", trimmed, err));
    CHECK(trimmed == 0ull);

    // Standalone "<n> bytes" and multiline output with preceding warning
    CHECK(parse_fstrim_output("9876543210 bytes", trimmed, err));
    CHECK(trimmed == 9876543210ull);

    CHECK(parse_fstrim_output("fstrim: note 4096 bytes minlen\n/mnt/rootfs: 524288000 bytes trimmed\n", trimmed, err));
    CHECK(trimmed == 524288000ull);

    // Large uint64 values including > 32-bit and UINT64_MAX
    CHECK(parse_fstrim_output("/mnt/rootfs: 549755813888 bytes trimmed", trimmed, err));
    CHECK(trimmed == 549755813888ull);

    CHECK(parse_fstrim_output("/mnt/rootfs: 18446744073709551615 bytes trimmed", trimmed, err));
    CHECK(trimmed == UINT64_MAX);

    // Invalid inputs must be rejected
    CHECK(!parse_fstrim_output("", trimmed, err));
    CHECK(!parse_fstrim_output("fstrim: /mnt/rootfs: FITRIM ioctl failed: Operation not supported\n", trimmed, err));
    CHECK(!parse_fstrim_output("/mnt/rootfs: -4096 bytes trimmed\n", trimmed, err));
    CHECK(!parse_fstrim_output("/mnt/rootfs: 1.5 bytes trimmed\n", trimmed, err));
    CHECK(!parse_fstrim_output("/mnt/rootfs: 18446744073709551616 bytes trimmed\n", trimmed, err));
    CHECK(!parse_fstrim_output("/mnt/rootfs: abc123 bytes trimmed\n", trimmed, err));

    // Model support helper
    CHECK(is_supported_pc_model("HAD-W24"));
    CHECK(is_supported_pc_model("HUAWEI HAD-W24"));
    CHECK(is_supported_pc_model("HAD-W24-W09"));
    CHECK(!is_supported_pc_model("ALN-AL00"));
    CHECK(!is_supported_pc_model("MNA-AL00"));
    CHECK(!is_supported_pc_model(""));

    // Structured result formatting for trim & upgrade-firmware & provision
    JsonValue doc;
    ResultFields trim_ok;
    trim_ok.ok = true;
    trim_ok.op = "trim";
    trim_ok.trimmed_bytes = 549755813888ull;
    std::string trim_line = format_result_line(trim_ok);
    CHECK(trim_line == "MACMONY_MAINT_RESULT {\"ok\":true,\"op\":\"trim\",\"trimmed_bytes\":549755813888,\"error\":\"\"}");
    CHECK(parse_json(trim_line.substr(std::strlen("MACMONY_MAINT_RESULT ")), doc, err));
    CHECK(doc.find("ok")->as_bool() == true);
    CHECK(doc.find("op")->as_string() == "trim");
    CHECK(doc.find("trimmed_bytes")->as_int() == 549755813888ll);
    CHECK(doc.find("runtime_version") == nullptr);

    ResultFields trim_fail;
    trim_fail.ok = false;
    trim_fail.op = "trim";
    trim_fail.error = "fstrim failed";
    std::string trim_fail_line = format_result_line(trim_fail);
    CHECK(trim_fail_line == "MACMONY_MAINT_RESULT {\"ok\":false,\"op\":\"trim\",\"error\":\"fstrim failed\"}");

    ResultFields up_ok;
    up_ok.ok = true;
    up_ok.op = "upgrade-firmware";
    up_ok.runtime_version = "8fbf0407ee835491";
    up_ok.firmware_version = "7.0.0.105";
    up_ok.firmware_version_code = "20700105";
    up_ok.model = "HAD-W24";
    std::string up_line = format_result_line(up_ok);
    CHECK(up_line ==
          "MACMONY_MAINT_RESULT {\"ok\":true,\"op\":\"upgrade-firmware\",\"runtime_version\":\"8fbf0407ee835491\","
          "\"firmware_version\":\"7.0.0.105\",\"firmware_version_code\":\"20700105\",\"model\":\"HAD-W24\",\"error\":\"\"}");
    CHECK(parse_json(up_line.substr(std::strlen("MACMONY_MAINT_RESULT ")), doc, err));
    CHECK(doc.find("firmware_version")->as_string() == "7.0.0.105");
    CHECK(doc.find("firmware_version_code")->as_string() == "20700105");
    CHECK(doc.find("model")->as_string() == "HAD-W24");

    // OperationMetadata write/read round-trip
    TempDirGuard tmp("maint-meta");
    OperationMetadata meta_in{"abcd1234abcd1234", "7.0.0.130", "20700130", "HAD-W24"};
    fs::path meta_path = tmp.path / "meta.json";
    CHECK(write_operation_metadata(meta_path, meta_in, err));
    OperationMetadata meta_out;
    CHECK(read_operation_metadata(meta_path, meta_out, err));
    CHECK(meta_out.runtime_version == meta_in.runtime_version);
    CHECK(meta_out.firmware_version == meta_in.firmware_version);
    CHECK(meta_out.firmware_version_code == meta_in.firmware_version_code);
    CHECK(meta_out.model == meta_in.model);
}

void build_test_payload_zst(const fs::path& work_dir,
                            const std::string& runtime_version,
                            const std::string& msh_tag,
                            fs::path& zst_out,
                            fs::path& manifest_out) {
    fs::path payload = work_dir / ("pay_src_" + runtime_version);
    write_text(payload / "msh", "MSH_" + msh_tag);
    write_text(payload / "msh.entry", "0x2000010000\n");
    write_text(payload / "macmony-boot.sh", "#!/bin/sh\necho " + msh_tag + "\n");
    write_text(payload / "macmony_inputd", "INPUTD_" + msh_tag);
    write_text(payload / "macmony_sideloadd", "SIDELOADD_" + msh_tag);
    write_text(payload / "runtime/calls.h", "#define CALLS(X) X(56)X(172)\n");
    write_text(payload / "overlay/vendor_etc/fstab.msh", "/dev/msh/misc /misc none none nofail\n");
    write_text(payload / "overlay/vendor_etc/init.msh.cfg",
               R"({"jobs":[{"name":"pre-init","cmds":["export PATH /bin"]},{"name":"param:bootevent.boot.completed=true","cmds":["start msh_awake"]}],"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","8","-n","composer_host"]}]})");
    write_text(payload / "overlay/masked", "/system/etc/init/teecd.cfg\n/system/lib64/remove_me.so\n");
    write_text(payload / "overlay/empty.cfg", "{\"jobs\":[],\"services\":[]}\n");
    write_text(payload / "overlay/multimodalinput/ptr.json", "{}\n");
    for (const char* b : {"hdfload", "msh_zone", "msh_follow", "libteec.so", "libmsh_recovery.so"}) {
        write_text(payload / "drivers/bin" / b, "BIN_" + msh_tag);
    }
    write_text(payload / "drivers/vendor/lib64/passthrough/vulkan.msh.so", "VK_" + msh_tag);
    write_text(payload / "chip/out/libpin_auth_interface_service_3.0.z.so", "PIN");
    write_text(payload / "chip/out/libuser_auth_interface_service_4.1.z.so", "UA");
    write_text(payload / "chip/out/libuser_auth_tee.z.so", "UA_TEE_" + msh_tag);
    write_text(payload / "chip/out/libhuks_ca_hdi.z.so", "HUKS");
    write_text(payload / "mesa/out/libvulkan_virtio.so", "VENUS_" + msh_tag);
    write_text(payload / "mesa/out/gles/libEGL_impl.so", "EGL");
    write_text(payload / "mesa/out/gles/libgallium-27.0.0-devel.so", "GAL");

    fs::path tar_path = work_dir / ("payload_" + runtime_version + ".tar");
    std::string tar_cmd = "COPYFILE_DISABLE=1 tar --format ustar -cf '" + tar_path.string() +
                          "' -C '" + payload.string() + "' .";
    assert(std::system(tar_cmd.c_str()) == 0);

    auto tar_bytes = read_bytes(tar_path);
    std::vector<uint8_t> zst_bytes(ZSTD_compressBound(tar_bytes.size()));
    size_t csz = ZSTD_compress(zst_bytes.data(), zst_bytes.size(), tar_bytes.data(), tar_bytes.size(), 3);
    assert(!ZSTD_isError(csz));
    zst_bytes.resize(csz);

    zst_out = work_dir / ("payload_" + runtime_version + ".tar.zst");
    write_bytes(zst_out, zst_bytes);
    std::string sha = sha256_bytes_hex(zst_bytes.data(), zst_bytes.size());

    manifest_out = work_dir / ("runtime-manifest_" + runtime_version + ".json");
    JsonValue mf = JsonValue::make_object();
    mf.set("schemaVersion", 1);
    mf.set("runtimeVersion", runtime_version);
    mf.set("payloadSha256", sha);
    mf.set("payloadBytes", static_cast<int64_t>(zst_bytes.size()));
    write_text(manifest_out, mf.dump(2, false) + "\n");
}

fs::path create_mock_image_script(const fs::path& script_path,
                                  const fs::path& musl_elf_path,
                                  const fs::path& init_elf_path,
                                  const std::string& devicetype,
                                  const std::string& composer_host_id,
                                  const std::string& fw_tag) {
    std::ostringstream sh;
    sh << "#!/bin/sh\n"
       << "set -eu\n"
       << "IMG=\"$1\"; FROM=\"$2\"; AS=\"$3\"; OUT=\"$4\"\n"
       << "BASE=\"$(basename \"$IMG\" .image)\"\n"
       << "case \"$BASE\" in\n"
       << "  system)\n"
       << "    mkdir -p \"$OUT/system/lib\" \"$OUT/system/bin\" \"$OUT/system/etc/init\" \"$OUT/system/etc/storage_daemon\"\n"
       << "    cp '" << musl_elf_path.string() << "' \"$OUT/system/lib/ld-musl-aarch64.so.1\"\n"
       << "    cp '" << init_elf_path.string() << "' \"$OUT/system/bin/init\"\n"
       << "    cp '" << init_elf_path.string() << "' \"$OUT/system/bin/render_service\"\n"
       << "    printf '%s\\n' '" << fw_tag << "' > \"$OUT/system/fw_marker.txt\"\n"
       << "    printf 'sysPattern /a label disk flag 0\\n' > \"$OUT/system/etc/storage_daemon/disk_config\"\n"
       << "    printf '{}' > \"$OUT/system/etc/init/teecd.cfg\"\n"
       << "    echo '123456 bytes'\n"
       << "    ;;\n"
       << "  vendor)\n"
       << "    mkdir -p \"$OUT/vendor/etc/init\" \"$OUT/vendor/etc/audio\"\n"
       << "    printf '{}\\n' > \"$OUT/vendor/etc/init/hw_" << fw_tag << ".cfg\"\n"
       << "    printf '<adapter name=\"primary\" supportPipes=\"p,f\"><pipe name=\"p\"></pipe><pipe name=\"f\">FLAG_FAST</pipe></adapter>' > \"$OUT/vendor/etc/audio/audio_policy_config.xml\"\n"
       << "    echo '65432 bytes'\n"
       << "    ;;\n"
       << "  sys_prod)\n"
       << "    mkdir -p \"$OUT/sys_prod/etc/param\" \"$OUT/sys_prod/variant/hw_oem/HAD-W24/etc/param\" \"$OUT/sys_prod/etc/xml\" \"$OUT/sys_prod/etc/window/resources\"\n"
       << "    printf 'const.product.devicetype=\"" << devicetype << "\"\\nconst.hds.immersive_material_level=1\\n' > \"$OUT/sys_prod/etc/param/hw_defaults.para\"\n"
       << "    printf 'const.product.name=\"HUAWEI MateBook Pro\"\\nconst.product.model=\"HAD-W24\"\\n' > \"$OUT/sys_prod/variant/hw_oem/HAD-W24/etc/param/hw_defaults.para\"\n"
       << "    printf '<tag><x>yes</x></tag>' > \"$OUT/sys_prod/etc/xml/compose_package_content.xml\"\n"
       << "    printf '<Configs><dpi>304</dpi></Configs>' > \"$OUT/sys_prod/etc/window/resources/display_manager_config.xml\"\n"
       << "    echo '54321 bytes'\n"
       << "    ;;\n"
       << "  chip_prod)\n"
       << "    mkdir -p \"$OUT/chip_prod/etc/init\"\n"
       << "    if [ '" << fw_tag << "' = 'FW_V2' ]; then\n"
       << "      mkdir -p \"$OUT/chip_prod/etc/init/hosts\"\n"
       << "      printf '{\"import\":[\"/chip_prod/etc/init/hosts/composer.cfg\"]}\\n' > \"$OUT/chip_prod/etc/init/hdf_devhost.cfg\"\n"
       << "      printf '{\"services\":[{\"name\":\"composer_host\",\"path\":[\"/vendor/bin/hdf_devhost\",\"-i\",\"" << composer_host_id << "\",\"-n\",\"composer_host\",\"-p\",\"-8\",\"-s\",\"2\"]}]}\\n' > \"$OUT/chip_prod/etc/init/hosts/composer.cfg\"\n"
       << "    else\n"
       << "      printf '{\"services\":[{\"name\":\"composer_host\",\"path\":[\"/vendor/bin/hdf_devhost\",\"-i\",\"" << composer_host_id << "\",\"-n\",\"composer_host\"]}]}\\n' > \"$OUT/chip_prod/etc/init/hdf_devhost.cfg\"\n"
       << "    fi\n"
       << "    echo '11111 bytes'\n"
       << "    ;;\n"
       << "  cust)\n"
       << "    mkdir -p \"$OUT/cust/hw/cn\"\n"
       << "    printf '%s\\n' '" << fw_tag << "' > \"$OUT/cust/hw/cn/cust_marker.txt\"\n"
       << "    echo '4096 bytes'\n"
       << "    ;;\n"
       << "  *)\n"
       << "    echo \"unexpected partition $BASE\" >&2\n"
       << "    exit 1\n"
       << "    ;;\n"
       << "esac\n";
    write_text(script_path, sh.str());
    ::chmod(script_path.c_str(), 0755);
    return script_path;
}

void test_upgrade_firmware_model_mismatch_and_preflight_rejection() {
    TempDirGuard tmp("maint-upfw-reject");
    fs::path mnt = tmp.path / "mnt";
    fs::path root = mnt / "root";
    fs::path fw_dir = tmp.path / "firmware";
    fs::path cfg_path = tmp.path / "maint_config.json";

    // Seed existing container
    write_text(root / "data/user_note.txt", "do not lose me");
    write_text(root / "system/old_marker.txt", "v1_system_intact");
    write_text(mnt / "identity.json", "{\"devmodel\":\"HAD-W24\",\"oemSn\":\"DRMY23456789ABCD\"}\n");
    write_text(mnt / "container.json", "{\"version\":\"7.0.0.105\",\"version_code\":\"20700105\",\"model\":\"HAD-W24\"}\n");
    std::string err;
    CHECK(provision_msh_tee(root, err));

    std::string tee_sha_before, id_sha_before;
    CHECK(sha256_file_hex(root / "dev/msh_tee/huks/root", tee_sha_before, nullptr, err));
    CHECK(sha256_file_hex(mnt / "identity.json", id_sha_before, nullptr, err));
    struct stat data_before {};
    CHECK(::lstat((root / "data").c_str(), &data_before) == 0);

    fs::path payload_zst, manifest_path;
    build_test_payload_zst(tmp.path, "aaaabbbbccccdddd", "V2", payload_zst, manifest_path);

    std::vector<FakePart> full_parts = {
        {"system", {'S', 'Y', 'S'}, ""},
        {"vendor", {'V', 'E', 'N'}, ""},
        {"sys_prod", {'S', 'P'}, ""},
        {"chip_prod", {'C', 'P'}, ""},
        {"cust", {'C', 'U'}, ""},
    };

    // 1. Phone firmware model (ALN-AL00) must be rejected BEFORE mutating anything.
    make_fake_hota_zip(fw_dir / "phone.zip", full_parts, true, "ALN-AL00", "20700199");
    write_text(cfg_path, R"({"zip_filename":"phone.zip","include_llm":false})");
    OperationMetadata meta;
    CHECK(!run_upgrade_firmware(mnt, fw_dir, payload_zst, manifest_path, cfg_path, "/bin/false", "/usr/bin/tar", meta, err));
    CHECK(err.find("HAD-W24") != std::string::npos);
    CHECK(read_text(root / "system/old_marker.txt") == "v1_system_intact");
    CHECK(read_text(root / "data/user_note.txt") == "do not lose me");

    // 2. Empty model must be rejected BEFORE mutating anything.
    make_fake_hota_zip(fw_dir / "empty_model.zip", full_parts, true, "", "20700199");
    write_text(cfg_path, R"({"zip_filename":"empty_model.zip","include_llm":false})");
    CHECK(!run_upgrade_firmware(mnt, fw_dir, payload_zst, manifest_path, cfg_path, "/bin/false", "/usr/bin/tar", meta, err));
    CHECK(err.find("HAD-W24") != std::string::npos);
    CHECK(read_text(root / "system/old_marker.txt") == "v1_system_intact");

    // 3. Missing required partition (vendor) in TLV must be rejected BEFORE mutating anything.
    std::vector<FakePart> missing_vendor = {
        {"system", {'S', 'Y', 'S'}, ""},
        {"sys_prod", {'S', 'P'}, ""},
        {"chip_prod", {'C', 'P'}, ""},
    };
    make_fake_hota_zip(fw_dir / "incomplete.zip", missing_vendor, true, "HAD-W24", "20700130");
    write_text(cfg_path, R"({"zip_filename":"incomplete.zip","include_llm":false})");
    CHECK(!run_upgrade_firmware(mnt, fw_dir, payload_zst, manifest_path, cfg_path, "/bin/false", "/usr/bin/tar", meta, err));
    CHECK(err.find("missing required partition: vendor") != std::string::npos);
    CHECK(read_text(root / "system/old_marker.txt") == "v1_system_intact");

    // 4. Corrupted payload manifest SHA-256 must be rejected BEFORE mutating anything.
    make_fake_hota_zip(fw_dir / "good_model.zip", full_parts, true, "HAD-W24", "20700130");
    write_text(cfg_path, R"({"zip_filename":"good_model.zip","include_llm":false})");
    fs::path bad_manifest = tmp.path / "bad-manifest.json";
    write_text(bad_manifest, R"({"schemaVersion":1,"runtimeVersion":"deadbeef12345678","payloadSha256":"0000000000000000000000000000000000000000000000000000000000000000","payloadBytes":0})");
    CHECK(!run_upgrade_firmware(mnt, fw_dir, payload_zst, bad_manifest, cfg_path, "/bin/false", "/usr/bin/tar", meta, err));
    CHECK(err.find("SHA-256 mismatch") != std::string::npos);
    CHECK(read_text(root / "system/old_marker.txt") == "v1_system_intact");

    // Confirm invariants remained untouched across all rejections.
    std::string tee_sha_after, id_sha_after;
    CHECK(sha256_file_hex(root / "dev/msh_tee/huks/root", tee_sha_after, nullptr, err));
    CHECK(sha256_file_hex(mnt / "identity.json", id_sha_after, nullptr, err));
    struct stat data_after {};
    CHECK(::lstat((root / "data").c_str(), &data_after) == 0);
    CHECK(data_after.st_ino == data_before.st_ino);
    CHECK(tee_sha_after == tee_sha_before);
    CHECK(id_sha_after == id_sha_before);

    // 5. Missing /root/data must be rejected.
    fs::path mnt_nodata = tmp.path / "mnt_nodata";
    fs::create_directories(mnt_nodata / "root");
    CHECK(!run_upgrade_firmware(mnt_nodata, fw_dir, payload_zst, manifest_path, cfg_path, "/bin/false", "/usr/bin/tar", meta, err));
    CHECK(err.find("/root/data") != std::string::npos);
}

void test_upgrade_firmware_and_provision_end_to_end() {
    TempDirGuard tmp("maint-upfw-e2e");
    fs::path mnt = tmp.path / "mnt";
    fs::path root = mnt / "root";
    fs::path fw_dir = tmp.path / "firmware";
    fs::path cfg_path = tmp.path / "maint_config.json";

    // Build v1 and v2 ELF binaries (v2 has an additional intercepted syscall site to prove fresh musl re-patch!)
    auto init_elf = build_minimal_elf64_aarch64({0xD503201Fu, 0xD65F03C0u});
    auto musl_v1 = build_minimal_elf64_aarch64({
        0xD2800008u | (56u << 5), 0xD4000001u,  // 1 intercepted site
    });
    auto musl_v2 = build_minimal_elf64_aarch64({
        0xD2800008u | (56u << 5), 0xD4000001u,
        0xD2800008u | (172u << 5), 0xD4000001u, // 2 intercepted sites
    });
    write_bytes(tmp.path / "init.elf", init_elf);
    write_bytes(tmp.path / "musl_v1.so", musl_v1);
    write_bytes(tmp.path / "musl_v2.so", musl_v2);

    fs::path img_v1 = create_mock_image_script(
        tmp.path / "image_v1.sh", tmp.path / "musl_v1.so", tmp.path / "init.elf", "2in1", "42", "FW_V1");
    fs::path img_v2 = create_mock_image_script(
        tmp.path / "image_v2.sh", tmp.path / "musl_v2.so", tmp.path / "init.elf", "2in1", "77", "FW_V2");

    // Build recovery ramdisks for v1 and v2
    auto make_ramdisk = [](const std::string& marker) {
        std::string body = "#!/bin/sh\necho " + marker + "\n";
        auto cpio_raw = make_cpio_newc({
            {"bin", 0040755u, {}},
            {"bin/updater", 0100755u, std::vector<uint8_t>(body.begin(), body.end())},
        });
        auto gz = gzip_compress(cpio_raw);
        std::vector<uint8_t> img(1024, 0);
        img.insert(img.end(), gz.begin(), gz.end());
        return img;
    };

    make_fake_hota_zip(fw_dir / "v1.zip",
                       {
                           {"system", {'S', '1'}, ""},
                           {"vendor", {'V', '1'}, ""},
                           {"sys_prod", {'P', '1'}, ""},
                           {"chip_prod", {'C', '1'}, ""},
                           {"cust", {'U', '1'}, ""},
                           {"updater_ramdisk_a", make_ramdisk("REC_V1"), ""},
                       },
                       true, "HAD-W24", "20700105");

    make_fake_hota_zip(fw_dir / "v2.zip",
                       {
                           {"system", {'S', '2'}, ""},
                           {"vendor", {'V', '2'}, ""},
                           {"sys_prod", {'P', '2'}, ""},
                           {"chip_prod", {'C', '2'}, ""},
                           {"cust", {'U', '2'}, ""},
                           {"updater_ramdisk_a", make_ramdisk("REC_V2"), ""},
                       },
                       true, "HAD-W24", "20700130");

    fs::path pay_v1, mf_v1, pay_v2, mf_v2;
    build_test_payload_zst(tmp.path, "1111222233334444", "V1", pay_v1, mf_v1);
    build_test_payload_zst(tmp.path, "fedcba9876543210", "V2", pay_v2, mf_v2);

    // 1. Provision v1 container and verify enriched provision metadata!
    write_text(cfg_path, R"({"zip_filename":"v1.zip","serial":"DRMY23456789ABCD","zone":"Asia/Shanghai","include_llm":false})");
    std::string rver, err;
    OperationMetadata prov_meta;
    CHECK(run_provision(mnt, fw_dir, pay_v1, mf_v1, cfg_path, img_v1, "/usr/bin/tar", rver, err, &prov_meta));
    CHECK(prov_meta.runtime_version == "1111222233334444");
    CHECK(prov_meta.firmware_version == "7.0.0.105");
    CHECK(prov_meta.firmware_version_code == "20700105");
    CHECK(prov_meta.model == "HAD-W24");
    CHECK(read_text(root / "system/fw_marker.txt") == "FW_V1\n");
    CHECK(read_text(mnt / "recovery/bin/updater").find("REC_V1") != std::string::npos);

    // Plant precious user data, custom display input size, and stale v1 markers in all 7 replaceable subtrees.
    write_text(root / "data/user_app/db.sqlite", "user-database-payload-v1");
    write_text(root / "sys/devices/virtual/input/input0/size", "2560 1600");
    write_text(root / "system/stale_v1.txt", "stale");
    write_text(root / "vendor/stale_v1.txt", "stale");
    write_text(root / "chip_prod/stale_v1.txt", "stale");
    write_text(root / "sys_prod/stale_v1.txt", "stale");
    write_text(root / "cust/stale_v1.txt", "stale");
    write_text(mnt / "recovery/stale_v1.txt", "stale");
    write_text(mnt / "original/stale_v1.txt", "stale");
    // Delete .fake/proc/dsmm/dsl to verify upgrade-firmware restores it when missing.
    fs::remove(root / ".fake/proc/dsmm/dsl");

    // Capture pre-upgrade invariants & v1 patched musl stubs.
    struct stat data_before {};
    CHECK(::lstat((root / "data").c_str(), &data_before) == 0);
    std::string tee_sha_before, id_sha_before, cmdline_sha_before, fake_cmd_sha_before, zone_sha_before;
    CHECK(sha256_file_hex(root / "dev/msh_tee/huks/root", tee_sha_before, nullptr, err));
    CHECK(sha256_file_hex(mnt / "identity.json", id_sha_before, nullptr, err));
    CHECK(sha256_file_hex(mnt / "cmdline", cmdline_sha_before, nullptr, err));
    CHECK(sha256_file_hex(root / ".fake/proc/cmdline", fake_cmd_sha_before, nullptr, err));
    CHECK(sha256_file_hex(root / "dev/msh/zone", zone_sha_before, nullptr, err));
    auto stubs_v1 = read_bytes(root / "system/lib/ld-musl-aarch64.so.1.stubs");

    JsonValue cjson_v1;
    CHECK(parse_json(read_text(mnt / "container.json"), cjson_v1, err));
    std::string provisioned_at_v1 = cjson_v1.find("provisioned_at")->as_string();
    CHECK(!provisioned_at_v1.empty());

    // 2. Run upgrade-firmware to v2 (7.0.0.130 / 20700130 + runtime V2)
    write_text(cfg_path, R"({"zip_filename":"v2.zip","include_llm":false})");
    OperationMetadata up_meta;
    CHECK(run_upgrade_firmware(mnt, fw_dir, pay_v2, mf_v2, cfg_path, img_v2, "/usr/bin/tar", up_meta, err));
    CHECK(up_meta.runtime_version == "fedcba9876543210");
    CHECK(up_meta.firmware_version == "7.0.0.130");
    CHECK(up_meta.firmware_version_code == "20700130");
    CHECK(up_meta.model == "HAD-W24");

    // Verify all 7 stale subtrees were cleanly replaced.
    CHECK(!fs::exists(root / "system/stale_v1.txt"));
    CHECK(!fs::exists(root / "vendor/stale_v1.txt"));
    CHECK(!fs::exists(root / "chip_prod/stale_v1.txt"));
    CHECK(!fs::exists(root / "sys_prod/stale_v1.txt"));
    CHECK(!fs::exists(root / "cust/stale_v1.txt"));
    CHECK(!fs::exists(mnt / "recovery/stale_v1.txt"));
    CHECK(!fs::exists(mnt / "original/stale_v1.txt"));

    // Verify new firmware & runtime contents.
    CHECK(read_text(root / "system/fw_marker.txt") == "FW_V2\n");
    CHECK(read_text(root / "cust/hw/cn/cust_marker.txt") == "FW_V2\n");
    CHECK(fs::is_regular_file(root / "vendor/etc/init.hw/hw_FW_V2.cfg"));
    CHECK(read_text(mnt / "recovery/bin/updater").find("REC_V2") != std::string::npos);
    CHECK(read_text(mnt / "msh") == "MSH_V2");
    CHECK(read_text(mnt / ".macmony-runtime-version") == "fedcba9876543210\n");

    // Verify fresh original/ backup & fresh musl re-patch on NEW v2 ld-musl (2 sites vs v1's 1 site).
    CHECK(read_bytes(mnt / "original/system/lib/ld-musl-aarch64.so.1") == musl_v2);
    auto stubs_v2 = read_bytes(root / "system/lib/ld-musl-aarch64.so.1.stubs");
    CHECK(stubs_v2.size() > stubs_v1.size());
    PatchMuslResult expected_v2_patch;
    CHECK(patch_musl(musl_v2, 0x2000010000ull, {56, 172}, expected_v2_patch, err));
    CHECK(read_bytes(root / "system/lib/ld-musl-aarch64.so.1") == expected_v2_patch.patched);
    CHECK(stubs_v2 == expected_v2_patch.stubs);

    // Verify init.msh.cfg amended from NEW v2 split hdf_devhost.cfg (composer_host -i 77, trimmed to 5 args).
    JsonValue init_cfg_v2;
    CHECK(parse_json(read_text(root / "vendor/etc/init.msh.cfg"), init_cfg_v2, err));
    bool found_composer_77 = false;
    for (const auto& s : init_cfg_v2.find("services")->as_array()) {
        if (s.find("name")->as_string() == "composer_host" &&
            s.find("path")->as_array().size() == 5 &&
            s.find("path")->as_array()[2].as_string() == "77") {
            found_composer_77 = true;
        }
    }
    CHECK(found_composer_77);

    // Verify 100% preservation of /root/data inode, user files, TEE secrets, identity, cmdline, zone, input0/size!
    struct stat data_after {};
    CHECK(::lstat((root / "data").c_str(), &data_after) == 0);
    CHECK(data_after.st_ino == data_before.st_ino);
    CHECK(read_text(root / "data/user_app/db.sqlite") == "user-database-payload-v1");

    std::string tee_sha_after, id_sha_after, cmdline_sha_after, fake_cmd_sha_after, zone_sha_after;
    CHECK(sha256_file_hex(root / "dev/msh_tee/huks/root", tee_sha_after, nullptr, err));
    CHECK(sha256_file_hex(mnt / "identity.json", id_sha_after, nullptr, err));
    CHECK(sha256_file_hex(mnt / "cmdline", cmdline_sha_after, nullptr, err));
    CHECK(sha256_file_hex(root / ".fake/proc/cmdline", fake_cmd_sha_after, nullptr, err));
    CHECK(sha256_file_hex(root / "dev/msh/zone", zone_sha_after, nullptr, err));
    CHECK(tee_sha_after == tee_sha_before);
    CHECK(id_sha_after == id_sha_before);
    CHECK(cmdline_sha_after == cmdline_sha_before);
    CHECK(fake_cmd_sha_after == fake_cmd_sha_before);
    CHECK(zone_sha_after == zone_sha_before);
    CHECK(read_text(root / "sys/devices/virtual/input/input0/size") == "2560 1600");

    // Verify missing .fake/proc/dsmm/dsl was regenerated.
    std::string dsl_text = read_text(root / ".fake/proc/dsmm/dsl");
    CHECK(dsl_text.find("const.product.devicetype=2in1\n") != std::string::npos);
    CHECK(dsl_text.find("const.hds.immersive_material_level=0\n") != std::string::npos);

    // Verify updated container.json metadata.
    JsonValue cjson_v2;
    CHECK(parse_json(read_text(mnt / "container.json"), cjson_v2, err));
    CHECK(cjson_v2.find("model")->as_string() == "HAD-W24");
    CHECK(cjson_v2.find("version")->as_string() == "7.0.0.130");
    CHECK(cjson_v2.find("version_code")->as_string() == "20700130");
    CHECK(cjson_v2.find("provisioned_at")->as_string() == provisioned_at_v1);
    CHECK(cjson_v2.find("upgraded_at") != nullptr && !cjson_v2.find("upgraded_at")->as_string().empty());
    CHECK(cjson_v2.find("unpacked_partitions")->as_array().size() == 6);

    // 3. Reject firmware whose unpacked devicetype is NOT "2in1" even if zip model claimed HAD-W24.
    fs::path img_phone = create_mock_image_script(
        tmp.path / "image_phone.sh", tmp.path / "musl_v2.so", tmp.path / "init.elf", "phone", "77", "FW_PHONE");
    OperationMetadata bad_meta;
    CHECK(!run_upgrade_firmware(mnt, fw_dir, pay_v2, mf_v2, cfg_path, img_phone, "/usr/bin/tar", bad_meta, err));
    CHECK(err.find("2in1") != std::string::npos);
}

void test_rebuild_base_cleans_user_data_and_preserves_system_invariants() {
    TempDirGuard tmp("maint-rebuild-base");
    std::string err;

    // 1. Must reject empty/unprovisioned mount directory before mutating anything.
    fs::path empty_mnt = tmp.path / "empty_mnt";
    fs::create_directories(empty_mnt);
    CHECK(!run_rebuild_base(empty_mnt, err));
    CHECK(err.find("rebuild-base requires") != std::string::npos);

    // 2. Provision a full valid rootfs first, then populate user/runtime state.
    fs::path mnt = tmp.path / "mnt";
    fs::path fw_dir = tmp.path / "fw";
    fs::create_directories(mnt);
    fs::create_directories(fw_dir);

    auto init_elf = build_minimal_elf64_aarch64({0xD503201Fu, 0xD65F03C0u});
    auto musl_bytes = build_minimal_elf64_aarch64({
        0xD2800008u | (56u << 5), 0xD4000001u,
        0xD2800008u | (172u << 5), 0xD4000001u,
    });
    write_bytes(tmp.path / "musl.so", musl_bytes);
    write_bytes(tmp.path / "init.elf", init_elf);
    fs::path img = create_mock_image_script(
        tmp.path / "image.sh", tmp.path / "musl.so", tmp.path / "init.elf", "2in1", "77", "FW_BASE");

    std::string rec_body = "#!/bin/sh\necho REC_BASE\n";
    auto cpio_raw = make_cpio_newc({
        {"bin", 0040755u, {}},
        {"bin/updater", 0100755u, std::vector<uint8_t>(rec_body.begin(), rec_body.end())},
    });
    auto gz = gzip_compress(cpio_raw);
    std::vector<uint8_t> ramdisk(1024, 0);
    ramdisk.insert(ramdisk.end(), gz.begin(), gz.end());

    make_fake_hota_zip(fw_dir / "fw.zip",
                       {
                           {"system", {'S', '1'}, ""},
                           {"vendor", {'V', '1'}, ""},
                           {"sys_prod", {'P', '1'}, ""},
                           {"chip_prod", {'C', '1'}, ""},
                           {"cust", {'U', '1'}, ""},
                           {"updater_ramdisk_a", ramdisk, ""},
                       },
                       true, "HAD-W24", "20700130");

    fs::path pay, mf;
    build_test_payload_zst(tmp.path, "aabbccdd11223344", "V1", pay, mf);

    fs::path cfg_path = tmp.path / "maint_config.json";
    write_text(cfg_path, R"({"zip_filename":"fw.zip","serial":"DRMYREBUILD001","zone":"Asia/Shanghai","include_llm":false})");

    std::string rver;
    OperationMetadata meta;
    CHECK(run_provision(mnt, fw_dir, pay, mf, cfg_path, img, "/usr/bin/tar", rver, err, &meta));

    fs::path root = mnt / "root";
    // Simulate user data, read-only nested app files, shader caches, temp files, runtime sockets.
    write_text(root / "data/user_app/account.db", "secret-user-account");
    write_text(root / "data/log/hilog.txt", "stale-hilog");
    ::chmod((root / "data/user_app").c_str(), 0555);
    write_text(root / "tmp/scratch.tmp", "tmp-data");
    write_text(root / "log/boot.log", "old-log");
    write_text(root / "storage/doc.pdf", "user-doc");
    write_text(root / "mnt/sandbox/app1/cache", "sandbox-cache");
    write_text(root / "mnt/data/extra", "mnt-data");
    write_text(root / "dev/msh_shaders/pipeline.bin", "shader-cache");
    write_text(mnt / "run/net", "10.0.2.15");
    write_text(mnt / ".maint-tmp/leftover", "stale-tmp");

    // Capture inodes/hashes of read-only system partitions and container identity/TEE.
    struct stat sys_before {}, tee_before {};
    CHECK(::lstat((root / "system/bin/init").c_str(), &sys_before) == 0);
    CHECK(::lstat((root / "dev/msh_tee/huks/root").c_str(), &tee_before) == 0);
    std::string tee_sha_before, id_sha_before, cmd_sha_before, cjson_sha_before;
    CHECK(sha256_file_hex(root / "dev/msh_tee/huks/root", tee_sha_before, nullptr, err));
    CHECK(sha256_file_hex(mnt / "identity.json", id_sha_before, nullptr, err));
    CHECK(sha256_file_hex(mnt / "cmdline", cmd_sha_before, nullptr, err));
    CHECK(sha256_file_hex(mnt / "container.json", cjson_sha_before, nullptr, err));

    // 3. Execute rebuild-base!
    CHECK(run_rebuild_base(mnt, err));

    // Verify all user & transient state was completely removed.
    CHECK(!fs::exists(root / "data/user_app"));
    CHECK(!fs::exists(root / "data/log/hilog.txt"));
    CHECK(fs::is_directory(root / "data/log"));
    CHECK(fs::is_empty(root / "tmp"));
    CHECK(fs::is_empty(root / "log"));
    CHECK(fs::is_empty(root / "storage"));
    CHECK(fs::is_empty(root / "mnt/sandbox"));
    CHECK(fs::is_empty(root / "mnt/data"));
    CHECK(fs::is_empty(root / "dev/msh_shaders"));
    CHECK(fs::is_empty(mnt / "run"));
    CHECK(!fs::exists(mnt / ".maint-tmp"));

    // Verify permissions on tmp and msh_shaders.
    struct stat tmp_st {}, shader_st {};
    CHECK(::stat((root / "tmp").c_str(), &tmp_st) == 0 && (tmp_st.st_mode & 07777) == 01777);
    CHECK(::stat((root / "dev/msh_shaders").c_str(), &shader_st) == 0 && (shader_st.st_mode & 07777) == 01777);

    // Verify system partition inodes & TEE/identity/metadata are 100% untouched (APFS CoW intact).
    struct stat sys_after {}, tee_after {};
    CHECK(::lstat((root / "system/bin/init").c_str(), &sys_after) == 0 && sys_after.st_ino == sys_before.st_ino);
    CHECK(::lstat((root / "dev/msh_tee/huks/root").c_str(), &tee_after) == 0 && tee_after.st_ino == tee_before.st_ino);
    std::string tee_sha_after, id_sha_after, cmd_sha_after, cjson_sha_after;
    CHECK(sha256_file_hex(root / "dev/msh_tee/huks/root", tee_sha_after, nullptr, err));
    CHECK(sha256_file_hex(mnt / "identity.json", id_sha_after, nullptr, err));
    CHECK(sha256_file_hex(mnt / "cmdline", cmd_sha_after, nullptr, err));
    CHECK(sha256_file_hex(mnt / "container.json", cjson_sha_after, nullptr, err));
    CHECK(tee_sha_after == tee_sha_before);
    CHECK(id_sha_after == id_sha_before);
    CHECK(cmd_sha_after == cmd_sha_before);
    CHECK(cjson_sha_after == cjson_sha_before);
}

}  // namespace

int main() {
    std::printf("Running macmony_maint unit tests...\n");
    RUN_TEST(test_json_and_protocol);
    RUN_TEST(test_sha256_vectors);
    RUN_TEST(test_zip64_tlv_and_sha256_enforcement);
    RUN_TEST(test_ramdisk_cpio_and_traversal_guard);
    RUN_TEST(test_identity_and_cmdline);
    RUN_TEST(test_msh_tee_generation_and_idempotency);
    RUN_TEST(test_patch_musl_bit_for_bit_parity);
    RUN_TEST(test_xml_and_json_amenders);
    RUN_TEST(test_stage_rootfs_fresh_and_upgrade_preserves_data);
    RUN_TEST(test_zstd_payload_extract_and_sha_check);
    RUN_TEST(test_fstrim_output_parsing_and_result_protocol);
    RUN_TEST(test_upgrade_firmware_model_mismatch_and_preflight_rejection);
    RUN_TEST(test_upgrade_firmware_and_provision_end_to_end);
    RUN_TEST(test_rebuild_base_cleans_user_data_and_preserves_system_invariants);
    std::printf("Results: %d/%d passed (%d failed)\n",
                g_tests_run - g_tests_failed, g_tests_run, g_tests_failed);
    return g_tests_failed == 0 ? 0 : 1;
}
