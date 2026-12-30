// Standalone C++ unit tests for the SPIR-V ArrayStride 0 sanitizer and
// InputAttachment capability detector in drivers/vulkan/spirv_sanitize.h.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include "spirv_sanitize.h"

namespace {

int g_failures = 0;

#define EXPECT(cond, msg)                                                      \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg); \
            g_failures++;                                                      \
            return;                                                            \
        }                                                                      \
    } while (0)

constexpr uint32_t spv_op(uint16_t word_count, uint16_t opcode) {
    return (static_cast<uint32_t>(word_count) << 16) | static_cast<uint32_t>(opcode);
}

// SPIR-V opcodes & enums used in test fixtures
constexpr uint16_t kOpCapability = 17;
constexpr uint16_t kOpMemoryModel = 14;
constexpr uint16_t kOpTypeVoid = 19;
constexpr uint16_t kOpTypeFunction = 33;
constexpr uint16_t kOpTypeInt = 21;
constexpr uint16_t kOpConstant = 43;
constexpr uint16_t kOpFunction = 54;
constexpr uint16_t kOpLabel = 248;
constexpr uint16_t kOpReturn = 253;
constexpr uint16_t kOpFunctionEnd = 56;
constexpr uint16_t kOpDecorate = 71;
constexpr uint16_t kOpMemberDecorate = 72;
constexpr uint16_t kOpString = 7;

constexpr uint32_t kCapShader = 1;
constexpr uint32_t kDecBlock = 2;
constexpr uint32_t kDecArrayStride = 6;
constexpr uint32_t kDecLocation = 30;
constexpr uint32_t kDecBinding = 33;
constexpr uint32_t kDecOffset = 35;

void append_header(std::vector<uint32_t>& out, uint32_t bound = 32) {
    out.push_back(kSpirvMagic);
    out.push_back(0x00010300u); // SPIR-V 1.3
    out.push_back(0x00080001u); // generator
    out.push_back(bound);
    out.push_back(0u);          // schema
}

// Verify instruction boundaries of a sanitized module are structurally valid.
bool validate_spirv_structure(const uint32_t* words, size_t count) {
    if (!words || count < kSpirvHeaderWords || words[0] != kSpirvMagic) {
        return false;
    }
    size_t i = kSpirvHeaderWords;
    while (i < count) {
        uint32_t len = words[i] >> 16;
        if (len == 0 || len > count - i) {
            return false;
        }
        i += len;
    }
    return i == count;
}

void test_strip_single_array_stride_zero() {
    std::vector<uint32_t> input;
    append_header(input, 20);
    // Capabilities
    input.insert(input.end(), {spv_op(2, kOpCapability), kCapShader});
    input.insert(input.end(), {spv_op(3, kOpMemoryModel), 0, 1});
    // Decorations: keep Location 0, strip ArrayStride 0, keep ArrayStride 16, keep Binding 0
    input.insert(input.end(), {spv_op(4, kOpDecorate), 5, kDecLocation, 0});
    input.insert(input.end(), {spv_op(4, kOpDecorate), 6, kDecArrayStride, 0});
    input.insert(input.end(), {spv_op(4, kOpDecorate), 7, kDecArrayStride, 16});
    input.insert(input.end(), {spv_op(4, kOpDecorate), 8, kDecBinding, 0});
    input.insert(input.end(), {spv_op(3, kOpDecorate), 9, kDecBlock});
    // Minimal function body
    input.insert(input.end(), {spv_op(2, kOpTypeVoid), 1});
    input.insert(input.end(), {spv_op(3, kOpTypeFunction), 2, 1});
    input.insert(input.end(), {spv_op(5, kOpFunction), 1, 3, 0, 2});
    input.insert(input.end(), {spv_op(2, kOpLabel), 4});
    input.insert(input.end(), {spv_op(1, kOpReturn)});
    input.insert(input.end(), {spv_op(1, kOpFunctionEnd)});

    std::vector<uint32_t> expected;
    append_header(expected, 20);
    expected.insert(expected.end(), {spv_op(2, kOpCapability), kCapShader});
    expected.insert(expected.end(), {spv_op(3, kOpMemoryModel), 0, 1});
    expected.insert(expected.end(), {spv_op(4, kOpDecorate), 5, kDecLocation, 0});
    expected.insert(expected.end(), {spv_op(4, kOpDecorate), 7, kDecArrayStride, 16});
    expected.insert(expected.end(), {spv_op(4, kOpDecorate), 8, kDecBinding, 0});
    expected.insert(expected.end(), {spv_op(3, kOpDecorate), 9, kDecBlock});
    expected.insert(expected.end(), {spv_op(2, kOpTypeVoid), 1});
    expected.insert(expected.end(), {spv_op(3, kOpTypeFunction), 2, 1});
    expected.insert(expected.end(), {spv_op(5, kOpFunction), 1, 3, 0, 2});
    expected.insert(expected.end(), {spv_op(2, kOpLabel), 4});
    expected.insert(expected.end(), {spv_op(1, kOpReturn)});
    expected.insert(expected.end(), {spv_op(1, kOpFunctionEnd)});

    SpirvSanitizeResult res = spirv_sanitize_array_stride_zero(input.data(), input.size() * 4);
    EXPECT(res.status == SPIRV_SANITIZE_MODIFIED, "expected MODIFIED status");
    EXPECT(res.words != nullptr, "expected non-null output buffer");
    EXPECT(res.stripped_count == 1, "expected exactly 1 stripped instruction");
    EXPECT(res.word_count == expected.size(), "unexpected output word count");
    EXPECT(validate_spirv_structure(res.words, res.word_count), "sanitized SPIR-V structure invalid");
    EXPECT(std::memcmp(res.words, expected.data(), expected.size() * 4) == 0,
           "sanitized SPIR-V words differ from expected");

    // Re-running sanitizer on already-sanitized output must be a no-op.
    SpirvSanitizeResult res2 = spirv_sanitize_array_stride_zero(res.words, res.word_count * 4);
    EXPECT(res2.status == SPIRV_SANITIZE_UNCHANGED, "expected idempotent UNCHANGED on second pass");
    EXPECT(res2.words == nullptr, "expected null buffer on UNCHANGED");
    EXPECT(res2.stripped_count == 0, "expected 0 stripped on second pass");

    std::free(res.words);
}

void test_strip_multiple_array_stride_zero() {
    std::vector<uint32_t> input;
    append_header(input, 30);
    input.insert(input.end(), {spv_op(4, kOpDecorate), 10, kDecArrayStride, 0});
    input.insert(input.end(), {spv_op(5, kOpMemberDecorate), 11, 0, kDecOffset, 0});
    input.insert(input.end(), {spv_op(4, kOpDecorate), 12, kDecArrayStride, 0});
    input.insert(input.end(), {spv_op(4, kOpDecorate), 13, kDecArrayStride, 4});
    input.insert(input.end(), {spv_op(4, kOpDecorate), 14, kDecArrayStride, 0});

    SpirvSanitizeResult res = spirv_sanitize_array_stride_zero(input.data(), input.size() * 4);
    EXPECT(res.status == SPIRV_SANITIZE_MODIFIED, "expected MODIFIED for multiple occurrences");
    EXPECT(res.stripped_count == 3, "expected 3 stripped decorations");
    EXPECT(res.word_count == input.size() - 12, "expected 12 fewer words");
    EXPECT(validate_spirv_structure(res.words, res.word_count), "structure invalid after multi-strip");
    // Verify the MemberDecorate and ArrayStride 4 remain in exact order
    EXPECT(res.words[5] == spv_op(5, kOpMemberDecorate), "OpMemberDecorate should be first");
    EXPECT(res.words[10] == spv_op(4, kOpDecorate), "ArrayStride 4 should remain");
    EXPECT(res.words[11] == 13 && res.words[12] == kDecArrayStride && res.words[13] == 4,
           "ArrayStride 4 operands corrupted");
    std::free(res.words);
}

void test_untouched_valid_shader() {
    std::vector<uint32_t> input;
    append_header(input, 16);
    input.insert(input.end(), {spv_op(2, kOpCapability), kCapShader});
    input.insert(input.end(), {spv_op(3, kOpMemoryModel), 0, 1});
    input.insert(input.end(), {spv_op(4, kOpDecorate), 5, kDecArrayStride, 16});
    input.insert(input.end(), {spv_op(4, kOpDecorate), 6, kDecBinding, 0});
    input.insert(input.end(), {spv_op(2, kOpTypeVoid), 1});

    SpirvSanitizeResult res = spirv_sanitize_array_stride_zero(input.data(), input.size() * 4);
    EXPECT(res.status == SPIRV_SANITIZE_UNCHANGED, "shader without ArrayStride 0 must be UNCHANGED");
    EXPECT(res.words == nullptr, "UNCHANGED must not allocate");
    EXPECT(res.word_count == 0, "UNCHANGED word_count must be 0");
    EXPECT(res.stripped_count == 0, "UNCHANGED stripped_count must be 0");
}

void test_header_only_module() {
    std::vector<uint32_t> input;
    append_header(input, 1);
    SpirvSanitizeResult res = spirv_sanitize_array_stride_zero(input.data(), input.size() * 4);
    EXPECT(res.status == SPIRV_SANITIZE_UNCHANGED, "header-only SPIR-V should be UNCHANGED");
    EXPECT(res.words == nullptr, "header-only must not allocate");
}

void test_false_positive_inside_literal_payload() {
    // Embed the exact 4-word encoding of `OpDecorate %7 ArrayStride 0` inside an OpString
    // literal payload. A spec-compliant instruction walker must NOT touch it.
    std::vector<uint32_t> input;
    append_header(input, 16);
    input.insert(input.end(), {
        spv_op(7, kOpString),
        3u,                        // result id
        spv_op(4, kOpDecorate),    // looks like OpDecorate header
        7u,                        // looks like target id
        kDecArrayStride,           // looks like ArrayStride
        0u,                        // looks like literal 0 (also NUL terminator)
        0u,
    });
    input.insert(input.end(), {spv_op(4, kOpTypeInt), 4, 32, 0});
    input.insert(input.end(), {
        spv_op(7, kOpConstant),
        4u,
        5u,
        spv_op(4, kOpDecorate),
        7u,
        kDecArrayStride,
        0u,
    });

    SpirvSanitizeResult res = spirv_sanitize_array_stride_zero(input.data(), input.size() * 4);
    EXPECT(res.status == SPIRV_SANITIZE_UNCHANGED, "payload bit patterns must not be misidentified");
    EXPECT(res.words == nullptr, "must not allocate on false-positive payload");
}

void test_malformed_and_short_inputs() {
    // Null pointer
    {
        auto r = spirv_sanitize_array_stride_zero(nullptr, 20);
        EXPECT(r.status == SPIRV_SANITIZE_INVALID && r.words == nullptr, "null input must be INVALID");
    }
    // Zero size / short sizes
    {
        uint32_t dummy[5] = {kSpirvMagic, 0x00010000u, 0, 1, 0};
        for (size_t sz : {size_t(0), size_t(4), size_t(16), size_t(19)}) {
            auto r = spirv_sanitize_array_stride_zero(dummy, sz);
            EXPECT(r.status == SPIRV_SANITIZE_INVALID && r.words == nullptr, "short input must be INVALID");
        }
    }
    // Unaligned byte length (not multiple of 4)
    {
        uint32_t dummy[6] = {kSpirvMagic, 0x00010000u, 0, 1, 0, spv_op(1, kOpReturn)};
        auto r = spirv_sanitize_array_stride_zero(dummy, 21);
        EXPECT(r.status == SPIRV_SANITIZE_INVALID && r.words == nullptr, "unaligned size must be INVALID");
    }
    // Bad magic and byte-swapped magic
    {
        uint32_t bad[5] = {0x12345678u, 0x00010000u, 0, 1, 0};
        auto r = spirv_sanitize_array_stride_zero(bad, sizeof(bad));
        EXPECT(r.status == SPIRV_SANITIZE_INVALID && r.words == nullptr, "bad magic must be INVALID");

        uint32_t swapped[5] = {0x03022307u, 0x00010000u, 0, 1, 0};
        auto r2 = spirv_sanitize_array_stride_zero(swapped, sizeof(swapped));
        EXPECT(r2.status == SPIRV_SANITIZE_INVALID && r2.words == nullptr, "swapped magic must be INVALID");
    }
    // Zero-length instruction (infinite loop guard)
    {
        std::vector<uint32_t> bad;
        append_header(bad);
        bad.push_back(0x00000047u); // word_count == 0
        auto r = spirv_sanitize_array_stride_zero(bad.data(), bad.size() * 4);
        EXPECT(r.status == SPIRV_SANITIZE_INVALID && r.words == nullptr, "zero-length instr must be INVALID");
    }
    // Truncated instruction
    {
        std::vector<uint32_t> bad;
        append_header(bad);
        bad.insert(bad.end(), {spv_op(4, kOpDecorate), 5, kDecArrayStride}); // missing 4th word
        auto r = spirv_sanitize_array_stride_zero(bad.data(), bad.size() * 4);
        EXPECT(r.status == SPIRV_SANITIZE_INVALID && r.words == nullptr, "truncated instr must be INVALID");
    }
    // Truncated instruction AFTER a valid ArrayStride 0 must still fail atomically without modifying
    {
        std::vector<uint32_t> bad;
        append_header(bad);
        bad.insert(bad.end(), {spv_op(4, kOpDecorate), 5, kDecArrayStride, 0});
        bad.insert(bad.end(), {spv_op(10, kOpTypeFunction), 1}); // claims 10 words, only 2 present
        auto r = spirv_sanitize_array_stride_zero(bad.data(), bad.size() * 4);
        EXPECT(r.status == SPIRV_SANITIZE_INVALID && r.words == nullptr,
               "later malformed instruction must reject whole module cleanly");
    }
}

void test_input_attachment_capability_detection() {
    // Module with InputAttachment capability
    {
        std::vector<uint32_t> m;
        append_header(m);
        m.insert(m.end(), {spv_op(2, kOpCapability), kCapShader});
        m.insert(m.end(), {spv_op(2, kOpCapability), kSpvCapabilityInputAttachment});
        m.insert(m.end(), {spv_op(3, kOpMemoryModel), 0, 1});
        EXPECT(spirv_has_input_attachment_capability(m.data(), m.size() * 4),
               "expected InputAttachment capability to be detected");
    }
    // Module without InputAttachment capability
    {
        std::vector<uint32_t> m;
        append_header(m);
        m.insert(m.end(), {spv_op(2, kOpCapability), kCapShader});
        m.insert(m.end(), {spv_op(3, kOpMemoryModel), 0, 1});
        EXPECT(!spirv_has_input_attachment_capability(m.data(), m.size() * 4),
               "expected no InputAttachment capability");
    }
    // Malformed / short / null inputs
    {
        uint32_t bad[5] = {0u, 0, 0, 0, 0};
        EXPECT(!spirv_has_input_attachment_capability(nullptr, 20), "null must return false");
        EXPECT(!spirv_has_input_attachment_capability(bad, sizeof(bad)), "bad magic must return false");
        EXPECT(!spirv_has_input_attachment_capability(bad, 12), "short must return false");
    }
}

} // namespace

int main(int argc, char** argv) {
    if (argc == 4 && std::strcmp(argv[1], "--sanitize") == 0) {
        std::FILE* fin = std::fopen(argv[2], "rb");
        if (!fin) { std::perror("fopen input"); return 2; }
        std::fseek(fin, 0, SEEK_END);
        long sz = std::ftell(fin);
        std::fseek(fin, 0, SEEK_SET);
        if (sz <= 0 || (sz & 3L) != 0) { std::fclose(fin); return 2; }
        std::vector<uint32_t> buf(static_cast<size_t>(sz) / 4);
        if (std::fread(buf.data(), 1, static_cast<size_t>(sz), fin) != static_cast<size_t>(sz)) {
            std::fclose(fin);
            return 2;
        }
        std::fclose(fin);
        auto res = spirv_sanitize_array_stride_zero(buf.data(), buf.size() * 4);
        if (res.status == SPIRV_SANITIZE_INVALID || res.status == SPIRV_SANITIZE_OOM) {
            return 3;
        }
        const uint32_t* out_ptr = res.status == SPIRV_SANITIZE_MODIFIED ? res.words : buf.data();
        const size_t out_bytes = res.status == SPIRV_SANITIZE_MODIFIED ? res.word_count * 4 : buf.size() * 4;
        std::FILE* fout = std::fopen(argv[3], "wb");
        if (!fout) { std::perror("fopen output"); std::free(res.words); return 2; }
        std::fwrite(out_ptr, 1, out_bytes, fout);
        std::fclose(fout);
        std::printf("SANITIZED status=%d stripped=%zu in_bytes=%zu out_bytes=%zu\n",
                    static_cast<int>(res.status), res.stripped_count, buf.size() * 4, out_bytes);
        std::free(res.words);
        return 0;
    }

    test_strip_single_array_stride_zero();
    test_strip_multiple_array_stride_zero();
    test_untouched_valid_shader();
    test_header_only_module();
    test_false_positive_inside_literal_payload();
    test_malformed_and_short_inputs();
    test_input_attachment_capability_detection();

    if (g_failures == 0) {
        std::printf("PASS: all 7 SPIR-V sanitizer test suites passed\n");
        return 0;
    }
    std::fprintf(stderr, "FAIL: %d assertion(s) failed\n", g_failures);
    return 1;
}
