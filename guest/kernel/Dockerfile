# Native ARM64 Linux kernel and initramfs build environment for Macmony.
FROM ubuntu:24.04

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
