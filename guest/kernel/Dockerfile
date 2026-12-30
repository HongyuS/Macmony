# Native ARM64 Linux kernel and initramfs build environments for Macmony.
#
# Stage 1 (`maint-builder`): native aarch64-linux-musl Alpine 3.25 environment
# for statically compiling `macmony_maint` & `image` and assembling the compact
# zero-Docker `maintenance-initramfs.cpio.gz`.
FROM alpine:3.25 AS maint-builder

RUN apk add --no-cache \
    bash \
    binutils \
    busybox-static \
    cpio \
    e2fsprogs \
    e2fsprogs-extra \
    file \
    g++ \
    gzip \
    linux-headers \
    musl-dev \
    openssl-dev \
    openssl-libs-static \
    zlib-dev \
    zlib-static \
    zstd-dev \
    zstd-static

WORKDIR /work

# Stage 2 (`kernel-builder`, default target): native ARM64 Ubuntu 24.04
# environment for building the 4 KB-page Linux kernel and boot initramfs.
FROM ubuntu:24.04 AS kernel-builder

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    bc \
    bison \
    build-essential \
    busybox-static \
    ca-certificates \
    cpio \
    curl \
    file \
    flex \
    gzip \
    kmod \
    libelf-dev \
    libssl-dev \
    patch \
    python3 \
    xz-utils \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /work
