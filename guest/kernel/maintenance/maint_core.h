#pragma once

#include <cstdint>
#include <filesystem>
#include <functional>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "maint_json.h"

namespace macmony::maint {

inline constexpr std::string_view kDefaultBaseCmdline =
    "ohos.boot.hardware=msh "
    "ohos.boot.sn=0 "
    "ohos.boot.mode=normal "
    "ohos.boot.reboot_reason=AP_S_COLDBOOT "
    "ohos.boot.root_package=true "
    "ohos.boot.msh_zone=UTC";

inline constexpr std::string_view kDefaultLlmSkipPath =
    "/sys_prod/variant/region_comm/china/ai_model/llm";

inline constexpr std::string_view kCmdlineSentinel = "quiet";
inline constexpr std::string_view kGlassParam = "const.hds.immersive_material_level";
inline constexpr std::string_view kDeviceTypeParam = "const.product.devicetype";
inline constexpr std::string_view kMatebookVariant = "HAD-W24";
inline constexpr std::string_view kMatebookCountry = "hw/cn";
inline constexpr std::string_view kMatebookDeviceType = "2in1";

struct MaintConfig {
    std::string zip_filename = "update_full_base.zip";
    std::string serial;
    std::string zone = "UTC";
    bool include_llm = false;
    std::string label = "macmony-rootfs";
};

struct RuntimeManifest {
    int schema_version = 0;
    std::string runtime_version;
    std::string payload_sha256;
    uint64_t payload_bytes = 0;
    std::string kernel_sha256;
    std::string initramfs_sha256;
    std::string maintenance_initramfs_sha256;
    std::string built_at;
};

struct PackInfo {
    std::string model;
    std::string version_code;
    std::string version;
    uint64_t update_bin_offset = 0;
    uint64_t update_bin_packed = 0;
    uint64_t update_bin_size = 0;
};

struct PartitionEntry {
    std::string name;
    uint64_t offset = 0;
    uint64_t size = 0;
    std::string sha256;
};

struct ContainerIdentity {
    std::string kind;
    std::string devicetype;
    std::string devmodel;
    std::string certified_model;
    std::string vendorcountry;
    std::string oem_sn;
    std::string msh_zone;
    std::vector<std::string> available_variants;
    std::string product_name;
    std::string product_marketname;
    std::string product_brand;
    std::string product_manufacturer;
    std::string cmdline;
    std::string dsl_params;
};

struct PatchMuslResult {
    std::vector<uint8_t> patched;
    std::vector<uint8_t> stubs;
    size_t patched_sites = 0;
};

struct StageOptions {
    std::string vk_icd = "auto";
    std::string disp_port = "5000";
    std::string zone = "UTC";
    std::string runtime_version;
    bool upgrade_in_place = false;
};

struct ResultFields {
    bool ok = false;
    std::string op;
    std::optional<std::string> runtime_version;
    std::optional<uint64_t> trimmed_bytes;
    std::optional<std::string> firmware_version;
    std::optional<std::string> firmware_version_code;
    std::optional<std::string> model;
    std::string error;
};

struct OperationMetadata {
    std::string runtime_version;
    std::string firmware_version;
    std::string firmware_version_code;
    std::string model;
};

using ProgressCallback = std::function<void(std::string_view phase, int percent, std::string_view detail)>;

// ---- Structured serial protocol formatting ----
std::string format_progress_line(std::string_view phase, int percent, std::string_view detail);
std::string format_result_line(bool ok, std::string_view op, std::string_view runtime_version, std::string_view error);
std::string format_result_line(const ResultFields& fields);
void emit_progress(std::string_view phase, int percent, std::string_view detail);
void emit_result(bool ok, std::string_view op, std::string_view runtime_version, std::string_view error);
void emit_result(const ResultFields& fields);

bool write_operation_metadata(const std::filesystem::path& path, const OperationMetadata& meta, std::string& err);
bool read_operation_metadata(const std::filesystem::path& path, OperationMetadata& out, std::string& err);

// ---- fstrim output parsing ----
bool parse_fstrim_output(std::string_view output, uint64_t& trimmed_bytes_out, std::string& err);

// ---- SHA-256 ----
class Sha256 {
public:
    Sha256();
    ~Sha256();
    Sha256(const Sha256&) = delete;
    Sha256& operator=(const Sha256&) = delete;

    void update(const uint8_t* data, size_t len);
    std::string final_hex();

private:
    void* ctx_ = nullptr;
};

std::string sha256_bytes_hex(const uint8_t* data, size_t len);
bool sha256_file_hex(const std::filesystem::path& path, std::string& out_hex, uint64_t* out_size, std::string& err);

// ---- Config & manifest parsing ----
bool load_maint_config(const std::filesystem::path& path, MaintConfig& out, std::string& err);
bool load_runtime_manifest(const std::filesystem::path& path, RuntimeManifest& out, std::string& err);
bool is_safe_filename(std::string_view name);
bool is_safe_ext4_label(std::string_view label);
bool is_safe_zone(std::string_view zone);

// ---- ZIP64 + update.bin TLV + single-pass DEFLATE ----
std::string format_version_code(std::string_view code);
bool look_zip_file(const std::filesystem::path& zip_path, PackInfo& out, std::string& err);
bool parse_update_bin_parts(const uint8_t* head, size_t head_len, uint64_t total_size,
                            std::vector<PartitionEntry>& out, std::string& err);

using PartitionHandler = std::function<bool(const PartitionEntry&, const std::filesystem::path&, std::string& err)>;
bool stream_extract_partitions(
    const std::filesystem::path& zip_path,
    const PackInfo& pack,
    const std::filesystem::path& work_dir,
    const std::set<std::string>& wanted,
    const PartitionHandler& on_partition,
    const ProgressCallback& on_progress,
    std::vector<PartitionEntry>& all_parts_out,
    std::string& err);

// ---- Recovery ramdisk (gzipped SVR4 newc CPIO) ----
bool unpack_ramdisk(const std::filesystem::path& image_path,
                    const std::filesystem::path& recovery_dir,
                    size_t& files_extracted_out,
                    std::string& err);

// ---- HAD-W24 Identity & cmdline ----
std::string generate_serial();
bool validate_serial(std::string_view serial);
bool validate_model(std::string_view model);
bool is_supported_pc_model(std::string_view model);
std::map<std::string, std::string> parse_para_text(std::string_view text);
std::string detect_devicetype(const std::filesystem::path& root);
std::map<std::string, std::string> discover_variants(const std::filesystem::path& root);
std::string resolve_variant(const std::map<std::string, std::string>& variants,
                            std::string_view device_model = "",
                            std::string_view firmware_model = "");
std::string detect_vendorcountry(const std::filesystem::path& root);
bool build_cmdline(std::string_view original,
                   std::string_view serial,
                   std::string_view zone,
                   std::string_view variant,
                   std::string_view certified_model,
                   std::string_view country,
                   std::string& out,
                   std::string& err);
std::vector<std::string> validate_cmdline(std::string_view cmdline, std::string_view require_variant = "");
std::string build_dsl_params(std::string_view firmware_para_text,
                             std::string_view glass_level = "0",
                             const std::vector<std::pair<std::string, std::string>>& extra_const_params = {});
bool resolve_container_identity(const std::filesystem::path& container_dir,
                                std::string_view serial,
                                std::string_view zone,
                                ContainerIdentity& out,
                                std::string& err);
bool write_container_identity(const std::filesystem::path& container_dir,
                              const ContainerIdentity& identity,
                              std::string& err);
bool prepare_rootfs_skeleton(const std::filesystem::path& root_dir,
                             const std::filesystem::path& container_dir,
                             std::string& err);

// ---- Software TEE (/dev/msh_tee) ----
bool provision_msh_tee(const std::filesystem::path& root_dir, std::string& err);

// ---- ELF64 AArch64 musl syscall patcher & config amenders ----
std::set<int> parse_calls_header(std::string_view calls_text);
bool restore_pristine(const std::vector<uint8_t>& data, std::vector<uint8_t>& out, std::string& err);
bool patch_musl(const std::vector<uint8_t>& data, uint64_t entry, const std::set<int>& ours,
                PatchMuslResult& out, std::string& err);

std::string amend_audio_policy(std::string_view text);
std::string amend_resource_schedule(std::string_view text);
std::string amend_hgm_policy(std::string_view text);
bool amend_init_msh_cfg(const std::optional<std::string>& theirs_text,
                        std::string_view ours_text,
                        const std::vector<std::pair<std::string, std::string>>& extra_pre_init_exports,
                        std::string& out,
                        std::string& err,
                        const std::optional<std::filesystem::path>& rootfs_dir = std::nullopt);
std::string amend_compose_package_content(std::string_view text);
std::string amend_display_manager_config(std::string_view text);
std::string amend_disk_config(std::string_view orig_text);

// ---- Zstd payload extraction ----
bool decompress_zstd_to_fd(const std::filesystem::path& src_path,
                           int out_fd,
                           std::string* out_sha256,
                           uint64_t* out_src_bytes,
                           std::string& err);
bool extract_payload_tar_zst(const std::filesystem::path& payload_zst,
                             const std::filesystem::path& dest_dir,
                             const std::filesystem::path& tar_bin,
                             const std::string& expected_sha256,
                             uint64_t expected_bytes,
                             std::string& err);

// ---- Full staging & verification ----
bool stage_rootfs(const std::filesystem::path& mnt_dir,
                  const std::filesystem::path& payload_dir,
                  const StageOptions& opts,
                  std::string& err);

bool verify_provisioned_rootfs(const std::filesystem::path& mnt_dir,
                               bool include_llm,
                               std::string& err);

bool run_provision(const std::filesystem::path& mnt_dir,
                   const std::filesystem::path& firmware_dir,
                   const std::filesystem::path& payload_zst,
                   const std::filesystem::path& manifest_path,
                   const std::filesystem::path& config_path,
                   const std::filesystem::path& image_bin,
                   const std::filesystem::path& tar_bin,
                   std::string& runtime_version_out,
                   std::string& err,
                   OperationMetadata* meta_out = nullptr);

bool run_upgrade_firmware(const std::filesystem::path& mnt_dir,
                          const std::filesystem::path& firmware_dir,
                          const std::filesystem::path& payload_zst,
                          const std::filesystem::path& manifest_path,
                          const std::filesystem::path& config_path,
                          const std::filesystem::path& image_bin,
                          const std::filesystem::path& tar_bin,
                          OperationMetadata& meta_out,
                          std::string& err);

bool run_upgrade_runtime(const std::filesystem::path& mnt_dir,
                         const std::filesystem::path& payload_zst,
                         const std::filesystem::path& manifest_path,
                         const std::filesystem::path& tar_bin,
                         std::string& runtime_version_out,
                         std::string& err);

bool run_rebuild_base(const std::filesystem::path& mnt_dir,
                      std::string& err);

}  // namespace macmony::maint
