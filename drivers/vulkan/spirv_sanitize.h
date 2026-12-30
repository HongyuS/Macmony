// Spec-compliant SPIR-V utilities for the HarmonyOS Vulkan ICD front-end.
// Strips invalid `OpDecorate <id> ArrayStride 0` annotations emitted by some
// HarmonyOS shader compilers while preserving all valid instructions and
// decorations. Zero C++ standard library dependencies so this header compiles
// under -nostdinc++ -fno-exceptions -fno-rtti.
#pragma once

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static constexpr uint32_t kSpirvMagic = 0x07230203u;
static constexpr size_t kSpirvHeaderWords = 5u;
static constexpr uint16_t kSpvOpCapability = 17u;
static constexpr uint16_t kSpvOpDecorate = 71u;
static constexpr uint32_t kSpvCapabilityInputAttachment = 40u;
static constexpr uint32_t kSpvDecorationArrayStride = 6u;

enum SpirvSanitizeStatus {
    SPIRV_SANITIZE_UNCHANGED = 0,
    SPIRV_SANITIZE_MODIFIED = 1,
    SPIRV_SANITIZE_INVALID = 2,
    SPIRV_SANITIZE_OOM = 3,
};

struct SpirvSanitizeResult {
    SpirvSanitizeStatus status;
    uint32_t* words;       // Allocated with malloc() iff status == SPIRV_SANITIZE_MODIFIED
    size_t word_count;     // Number of 32-bit words in `words` iff MODIFIED, else 0
    size_t stripped_count; // Number of OpDecorate <id> ArrayStride 0 instructions removed
};

static inline bool spirv_is_array_stride_zero(const uint32_t* instr, uint32_t len, uint16_t op) {
    return op == kSpvOpDecorate &&
           len == 4u &&
           instr[2] == kSpvDecorationArrayStride &&
           instr[3] == 0u;
}

static inline SpirvSanitizeResult spirv_sanitize_array_stride_zero(
    const uint32_t* code,
    size_t code_size_bytes) {
    if (!code || code_size_bytes < kSpirvHeaderWords * sizeof(uint32_t) || (code_size_bytes & 3u) != 0) {
        return {SPIRV_SANITIZE_INVALID, nullptr, 0, 0};
    }

    const size_t total_words = code_size_bytes / sizeof(uint32_t);
    if (code[0] != kSpirvMagic) {
        return {SPIRV_SANITIZE_INVALID, nullptr, 0, 0};
    }

    // Pass 1: validate the entire instruction stream and count invalid ArrayStride 0 decorations.
    size_t stripped = 0;
    size_t i = kSpirvHeaderWords;
    while (i < total_words) {
        const uint32_t head = code[i];
        const uint32_t len = head >> 16;
        const uint16_t op = static_cast<uint16_t>(head & 0xFFFFu);
        if (len == 0u || len > total_words - i) {
            return {SPIRV_SANITIZE_INVALID, nullptr, 0, 0};
        }
        if (spirv_is_array_stride_zero(code + i, len, op)) {
            stripped++;
        }
        i += len;
    }

    if (stripped == 0u) {
        return {SPIRV_SANITIZE_UNCHANGED, nullptr, 0, 0};
    }

    // Pass 2: copy header and all remaining instructions verbatim.
    // OpDecorate produces no result <id> and SPIR-V contains no instruction-stream byte offsets,
    // so omitting these 4-word instructions leaves all <id>s, bounds, and instruction boundaries valid.
    const size_t out_words = total_words - stripped * 4u;
    uint32_t* out = static_cast<uint32_t*>(malloc(out_words * sizeof(uint32_t)));
    if (!out) {
        return {SPIRV_SANITIZE_OOM, nullptr, 0, 0};
    }

    memcpy(out, code, kSpirvHeaderWords * sizeof(uint32_t));
    size_t dst = kSpirvHeaderWords;
    i = kSpirvHeaderWords;
    while (i < total_words) {
        const uint32_t head = code[i];
        const uint32_t len = head >> 16;
        const uint16_t op = static_cast<uint16_t>(head & 0xFFFFu);
        if (!spirv_is_array_stride_zero(code + i, len, op)) {
            memcpy(out + dst, code + i, len * sizeof(uint32_t));
            dst += len;
        }
        i += len;
    }

    return {SPIRV_SANITIZE_MODIFIED, out, dst, stripped};
}

// Per SPIR-V logical layout, all OpCapability instructions appear immediately
// after the 5-word header.
static inline bool spirv_has_input_attachment_capability(
    const uint32_t* code,
    size_t code_size_bytes) {
    if (!code || code_size_bytes < kSpirvHeaderWords * sizeof(uint32_t) || (code_size_bytes & 3u) != 0) {
        return false;
    }
    if (code[0] != kSpirvMagic) {
        return false;
    }

    const size_t total_words = code_size_bytes / sizeof(uint32_t);
    size_t i = kSpirvHeaderWords;
    while (i < total_words) {
        const uint32_t head = code[i];
        const uint32_t len = head >> 16;
        const uint16_t op = static_cast<uint16_t>(head & 0xFFFFu);
        if (len == 0u || len > total_words - i) {
            return false;
        }
        if (op == kSpvOpCapability && len >= 2u && code[i + 1] == kSpvCapabilityInputAttachment) {
            return true;
        }
        if (op != kSpvOpCapability && op != 10u && op != 11u && op != 14u) {
            break;
        }
        i += len;
    }
    return false;
}
