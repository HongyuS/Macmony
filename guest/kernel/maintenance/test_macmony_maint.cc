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

    // 4. init.msh.cfg merge
    std::string theirs = R"({"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","42","-n","composer_host"]},{"name":"usb_host","path":["/vendor/bin/hdf_devhost","-i","99","-n","usb_host"]}]})";
    std::string ours = R"({"jobs":[{"name":"pre-init","cmds":["export PATH /bin"]},{"name":"param:bootevent.boot.completed=true","cmds":["start msh_awake"]}],"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","8","-n","composer_host"]}]})";
    std::string init_out;
    CHECK(amend_init_msh_cfg(theirs, ours, {{"MACMONY_VK_ICD", "auto"}, {"MACMONY_DISP_TRANSPORT", "vsock"}}, init_out, err));
    CHECK(parse_json(init_out, doc, err));
    const auto& svcs = doc.find("services")->as_array();
    std::map<std::string, const JsonValue*> by_name;
    for (const auto& s : svcs) by_name[s.find("name")->as_string()] = &s;
    CHECK(by_name["composer_host"]->find("path")->as_array()[2].as_string() == "42");
    CHECK(by_name.count("usb_host") == 1);
    CHECK(by_name.count("codec_host") == 1);
    CHECK(by_name.count("macmony_clipd") == 1);
    CHECK(by_name.count("macmony_pointerd") == 1);
    CHECK(by_name.count("macmony_sysd") == 1);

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
               R"({"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","99","-n","composer_host"]}]})");
    write_text(root / "system/etc/storage_daemon/disk_config", "sysPattern /a label disk flag 0\n");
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
               R"({"jobs":[{"name":"pre-init","cmds":["export PATH /bin"]},{"name":"param:bootevent.boot.completed=true","cmds":["start msh_awake"]}],"services":[{"name":"composer_host","path":["/vendor/bin/hdf_devhost","-i","8","-n","composer_host"]}]})");
    write_text(payload / "overlay/masked", "/system/etc/init/teecd.cfg\n/system/lib64/remove_me.so\n");
    write_text(payload / "overlay/empty.cfg", "{\"jobs\":[],\"services\":[]}\n");
    write_text(payload / "overlay/multimodalinput/ptr.json", "{}\n");
    for (const char* b : {"hdfload", "msh_zone", "msh_follow", "libteec.so", "libmsh_recovery.so"}) {
        write_text(payload / "drivers/bin" / b, "BIN");
    }
    write_text(payload / "drivers/vendor/lib64/passthrough/vulkan.msh.so", "VK");
    write_text(payload / "chip/out/libpin_auth_interface_service_3.0.z.so", "PIN");
    write_text(payload / "chip/out/libuser_auth_interface_service_4.1.z.so", "UA");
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
    struct stat ev4 {};
    CHECK(::stat((root / "dev/input/event4").c_str(), &ev4) == 0);
    CHECK(S_ISFIFO(ev4.st_mode));
    CHECK((ev4.st_mode & 07777) == 01664);

    // Plant user data, identity, and record /root/data inode + msh_tee key before upgrade!
    write_text(root / "data/user_file.txt", "precious user data");
    auto tee_root_before = read_bytes(root / "dev/msh_tee/huks/root");
    struct stat data_before {};
    CHECK(::stat((root / "data").c_str(), &data_before) == 0);

    // 2. Upgrade in place with updated payload
    write_text(payload / "msh", "MSH_V2");
    write_text(payload / "macmony-boot.sh", "#!/bin/sh\necho v2\n");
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
    std::printf("Results: %d/%d passed (%d failed)\n",
                g_tests_run - g_tests_failed, g_tests_run, g_tests_failed);
    return g_tests_failed == 0 ? 0 : 1;
}
