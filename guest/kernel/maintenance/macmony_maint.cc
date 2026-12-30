#include "maint_core.h"

#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <iostream>
#include <string>
#include <string_view>

namespace fs = std::filesystem;
using namespace macmony::maint;

namespace {

void print_usage() {
    std::fputs(
        "Usage: macmony_maint <command> [args]\n"
        "Commands:\n"
        "  progress <phase> <percent> <detail>\n"
        "  result <0|1> <op> <runtime_version> <error>\n"
        "  read-label <config.json>\n"
        "  read-runtime-version <runtime-manifest.json>\n"
        "  unzstd <src.zst> [--sha256 <hex>] [--bytes <n>]\n"
        "  provision --mnt <dir> --firmware-dir <dir> --payload-file <file> \\\n"
        "            [--manifest <file>] [--config <file>] [--image-bin <path>] [--tar-bin <path>]\n"
        "  upgrade-runtime --mnt <dir> --payload-file <file> [--manifest <file>] [--tar-bin <path>]\n",
        stderr);
}

std::string require_arg(int argc, char** argv, int& i, const char* flag) {
    if (i + 1 >= argc) {
        std::fprintf(stderr, "Missing value for %s\n", flag);
        std::exit(2);
    }
    return argv[++i];
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        print_usage();
        return 2;
    }

    std::string_view cmd = argv[1];
    if (cmd == "-h" || cmd == "--help") {
        print_usage();
        return 0;
    }

    if (cmd == "progress") {
        if (argc < 5) {
            print_usage();
            return 2;
        }
        int pct = std::atoi(argv[3]);
        emit_progress(argv[2], pct, argv[4]);
        return 0;
    }

    if (cmd == "result") {
        if (argc < 6) {
            print_usage();
            return 2;
        }
        bool ok = (std::string_view(argv[2]) == "1" || std::string_view(argv[2]) == "true");
        emit_result(ok, argv[3], argv[4], argv[5]);
        return 0;
    }

    if (cmd == "read-label") {
        if (argc < 3) return 2;
        MaintConfig cfg;
        std::string err;
        if (!load_maint_config(argv[2], cfg, err)) {
            std::fprintf(stderr, "%s\n", err.c_str());
            return 1;
        }
        std::printf("%s\n", cfg.label.c_str());
        return 0;
    }

    if (cmd == "read-runtime-version") {
        if (argc < 3) return 2;
        RuntimeManifest manifest;
        std::string err;
        if (!load_runtime_manifest(argv[2], manifest, err)) {
            std::fprintf(stderr, "%s\n", err.c_str());
            return 1;
        }
        std::printf("%s\n", manifest.runtime_version.c_str());
        return 0;
    }

    if (cmd == "unzstd") {
        if (argc < 3) {
            print_usage();
            return 2;
        }
        fs::path src = argv[2];
        std::string expected_sha;
        uint64_t expected_bytes = 0;
        for (int i = 3; i < argc; ++i) {
            std::string_view a = argv[i];
            if (a == "--sha256") expected_sha = require_arg(argc, argv, i, "--sha256");
            else if (a == "--bytes") expected_bytes = std::strtoull(require_arg(argc, argv, i, "--bytes").c_str(), nullptr, 10);
            else {
                std::fprintf(stderr, "Unknown option: %s\n", argv[i]);
                return 2;
            }
        }
        std::string actual_sha, err;
        uint64_t actual_bytes = 0;
        if (!decompress_zstd_to_fd(src, STDOUT_FILENO,
                                   expected_sha.empty() ? nullptr : &actual_sha,
                                   &actual_bytes, err)) {
            std::fprintf(stderr, "%s\n", err.c_str());
            return 1;
        }
        if (expected_bytes > 0 && actual_bytes != expected_bytes) {
            std::fprintf(stderr, "zstd input size mismatch: got %llu, expected %llu\n",
                         static_cast<unsigned long long>(actual_bytes),
                         static_cast<unsigned long long>(expected_bytes));
            return 1;
        }
        if (!expected_sha.empty() && actual_sha != expected_sha) {
            std::fprintf(stderr, "zstd input SHA-256 mismatch: got %s, expected %s\n",
                         actual_sha.c_str(), expected_sha.c_str());
            return 1;
        }
        return 0;
    }

    if (cmd == "provision") {
        fs::path mnt_dir = "/mnt/rootfs";
        fs::path firmware_dir = "/mnt/firmware";
        fs::path payload_file = "/mnt/payload/payload.tar.zst";
        fs::path manifest_file = "/mnt/payload/runtime-manifest.json";
        fs::path config_file = "/mnt/config/maint_config.json";
        fs::path image_bin = "/bin/image";
        fs::path tar_bin = "/bin/tar";

        for (int i = 2; i < argc; ++i) {
            std::string_view a = argv[i];
            if (a == "--mnt") mnt_dir = require_arg(argc, argv, i, "--mnt");
            else if (a == "--firmware-dir") firmware_dir = require_arg(argc, argv, i, "--firmware-dir");
            else if (a == "--payload-file") payload_file = require_arg(argc, argv, i, "--payload-file");
            else if (a == "--manifest") manifest_file = require_arg(argc, argv, i, "--manifest");
            else if (a == "--config") config_file = require_arg(argc, argv, i, "--config");
            else if (a == "--image-bin") image_bin = require_arg(argc, argv, i, "--image-bin");
            else if (a == "--tar-bin") tar_bin = require_arg(argc, argv, i, "--tar-bin");
            else {
                std::fprintf(stderr, "Unknown option: %s\n", argv[i]);
                return 2;
            }
        }
        std::string rver, err;
        if (!run_provision(mnt_dir, firmware_dir, payload_file, manifest_file, config_file,
                           image_bin, tar_bin, rver, err)) {
            std::fprintf(stderr, "%s\n", err.c_str());
            return 1;
        }
        return 0;
    }

    if (cmd == "upgrade-runtime") {
        fs::path mnt_dir = "/mnt/rootfs";
        fs::path payload_file = "/mnt/payload/payload.tar.zst";
        fs::path manifest_file = "/mnt/payload/runtime-manifest.json";
        fs::path tar_bin = "/bin/tar";

        for (int i = 2; i < argc; ++i) {
            std::string_view a = argv[i];
            if (a == "--mnt") mnt_dir = require_arg(argc, argv, i, "--mnt");
            else if (a == "--payload-file") payload_file = require_arg(argc, argv, i, "--payload-file");
            else if (a == "--manifest") manifest_file = require_arg(argc, argv, i, "--manifest");
            else if (a == "--tar-bin") tar_bin = require_arg(argc, argv, i, "--tar-bin");
            else {
                std::fprintf(stderr, "Unknown option: %s\n", argv[i]);
                return 2;
            }
        }
        std::string rver, err;
        if (!run_upgrade_runtime(mnt_dir, payload_file, manifest_file, tar_bin, rver, err)) {
            std::fprintf(stderr, "%s\n", err.c_str());
            return 1;
        }
        return 0;
    }

    std::fprintf(stderr, "Unknown command: %s\n", argv[1]);
    print_usage();
    return 2;
}
