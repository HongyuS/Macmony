# Native aarch64-linux-musl build environment for guest runtime, drivers,
# software security chip, and Mesa (lavapipe + zink/EGL).
FROM alpine:3.25

RUN apk add --no-cache \
    bash \
    bison \
    build-base \
    clang \
    curl \
    elfutils-dev \
    findutils \
    flex \
    git \
    glslang \
    libdrm-dev \
    libstdc++-dev \
    linux-headers \
    lld \
    llvm-dev \
    llvm-static \
    meson \
    musl-dev \
    openssl-dev \
    patch \
    py3-mako \
    py3-packaging \
    py3-yaml \
    python3 \
    samurai \
    spirv-tools-dev \
    vulkan-headers \
    xz \
    zlib-dev \
    zlib-static \
    zstd-dev \
    zstd-static

RUN apk add --no-cache libxml2-dev libxml2-static patchelf openssl e2fsprogs

WORKDIR /work
