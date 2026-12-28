#!/bin/bash
# AirBox preloaded QEMU + iDroid ikernel engine builder.
#
# Produces:
#   build-deps/ios-arm64/lib/libqemu-system-aarch64.dylib (+ iOS dependency libs)
#   build-deps/ios-arm64/AirBoxEngine.xcconfig
#   Resources/Image.gz
#   Resources/initramfs.cpio.gz
#
# Run before `xcodegen generate` on macOS with Xcode, cmake, ninja, meson,
# pkg-config, wget, and an aarch64 Linux cross-compiler.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/vendor"
DEPS="$ROOT/build-deps/ios-arm64"
RES="$ROOT/Resources"
STAGE="$ROOT/build/initramfs-stage"
CONFIG="$DEPS/AirBoxEngine.xcconfig"
HUSK="$VENDOR/Husk"
IDROID="$VENDOR/idroid"
QEMU_VERSION="qemu-10.0.12-utm/include"
ALPINE_VERSION="3.19.1"

mkdir -p "$VENDOR" "$DEPS/lib" "$DEPS/include" "$RES" "$ROOT/build"
printf 'AIRBOX_ENABLE_LIBQEMU = 0\n' > "$CONFIG"

step() { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }
warn() { printf '\033[0;33m[WARN] %s\033[0m\n' "$*" >&2; }
ok()   { printf '\033[0;32m[OK  ] %s\033[0m\n' "$*"; }

clone_repo() {
    local url="$1" dest="$2"
    if [ -d "$dest/.git" ]; then
        git -C "$dest" fetch --depth 1 origin HEAD
        git -C "$dest" reset --hard FETCH_HEAD
        ok "updated $dest"
    else
        git clone --depth 1 "$url" "$dest"
        ok "cloned $url -> $dest"
    fi
}

step "Fetch Husk (QEMU for iOS) and iDroid (ikernel)"
clone_repo "https://github.com/Leviidev/Husk.git" "$HUSK"
clone_repo "https://github.com/tiann/idroid.git" "$IDROID"

step "Resolve aarch64 Linux cross-compiler"
AARCH64_CC="${AARCH64_CC:-}"
if [ -z "$AARCH64_CC" ]; then
    for candidate in aarch64-linux-gnu-gcc aarch64-linux-musl-gcc; do
        if command -v "$candidate" >/dev/null 2>&1; then
            AARCH64_CC="$candidate"
            break
        fi
    done
fi
if [ -z "$AARCH64_CC" ] && [ -n "${ANDROID_NDK:-}" ] && \
   [ -x "$ANDROID_NDK/toolchains/llvm/prebuilt/darwin-arm64/bin/aarch64-linux-android33-clang" ]; then
    AARCH64_CC="$ANDROID_NDK/toolchains/llvm/prebuilt/darwin-arm64/bin/aarch64-linux-android33-clang"
fi
if [ -z "$AARCH64_CC" ]; then
    MUSL_TOOLCHAIN="$ROOT/build/aarch64-linux-musl-cross"
    if [ ! -x "$MUSL_TOOLCHAIN/bin/aarch64-linux-musl-gcc" ]; then
        warn "downloading aarch64-linux-musl-cross toolchain"
        wget -q -O "$ROOT/build/musl-cross.tgz" https://musl.cc/aarch64-linux-musl-cross.tgz
        mkdir -p "$MUSL_TOOLCHAIN"
        tar -xzf "$ROOT/build/musl-cross.tgz" -C "$ROOT/build"
    fi
    AARCH64_CC="$MUSL_TOOLCHAIN/bin/aarch64-linux-musl-gcc"
fi
ok "using $AARCH64_CC"

step "Cross-compile QEMU aarch64-softmmu for iOS arm64-apple-ios16.0"
(
    cd "$HUSK"
    export SDKMINVER=16.0
    # Husk's configure uses --target-list=aarch64-softmmu --enable-slirp
    # --disable-docs --disable-tools (softmmu-only, so no *-user targets).
    ./scripts/fetch_sources.sh
    ./scripts/build_ios.sh libffi glib pixman libucontext libslirp
    ./scripts/build_ios.sh qemu
    ./scripts/integrate_husk.sh
    ./scripts/build_ios.sh qemurebuild
) || warn "Husk QEMU stage failed; IPA will build without in-process QEMU"

HUSK_LIB="$HUSK/build/ios-arm64/lib"
HUSK_SYSROOT="$HUSK/build/ios-arm64/sysroot"
QEMU_SRC="$HUSK/third_party/build/$QEMU_VERSION"
if [ -f "$HUSK_LIB/libqemu-aarch64-softmmu.dylib" ]; then
    cp -f "$HUSK_LIB/libqemu-aarch64-softmmu.dylib" "$DEPS/lib/libqemu-system-aarch64.dylib"
    ok "staged libqemu-system-aarch64.dylib"
fi
if [ -d "$HUSK_SYSROOT/lib" ]; then
    cp -f "$HUSK_SYSROOT"/lib/*.a "$DEPS/lib/" 2>/dev/null || true
    mkdir -p "$DEPS/include/sysroot"
    cp -R "$HUSK_SYSROOT/include/." "$DEPS/include/sysroot/" 2>/dev/null || true
fi
if [ -d "$QEMU_SRC" ]; then
    mkdir -p "$DEPS/include/qemu"
    cp -R "$QEMU_SRC/include/." "$DEPS/include/qemu/" 2>/dev/null || true
fi
# osdep.h includes the configure-generated config-host.h.
CONFIG_HOST="$(find "$HUSK" -name config-host.h -type f 2>/dev/null | head -1 || true)"
if [ -n "$CONFIG_HOST" ]; then
    cp -f "$CONFIG_HOST" "$DEPS/include/config-host.h"
fi

step "Cross-compile iDroid ikernel for aarch64 Linux"
IKERNEL_SRC=""
TOOLCHAIN="$ROOT/build/aarch64-linux-toolchain.cmake"
CC_DIR="$(dirname "$AARCH64_CC")"
CXX_CANDIDATE="$CC_DIR/$(basename "$AARCH64_CC" | sed 's/-gcc$/-g++/; s/-clang$/-clang++/')"
if [ ! -x "$CXX_CANDIDATE" ]; then
    CXX_CANDIDATE="$AARCH64_CC"
fi
cat > "$TOOLCHAIN" <<EOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_C_COMPILER $AARCH64_CC)
set(CMAKE_CXX_COMPILER $CXX_CANDIDATE)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
EOF
if cmake -S "$IDROID" -B "$ROOT/build/idroid-aarch64" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
        -DCMAKE_EXE_LINKER_FLAGS="-static"; then
    if cmake --build "$ROOT/build/idroid-aarch64" --target ikernel -j "$(sysctl -n hw.ncpu)"; then
        IKERNEL_SRC="$(find "$ROOT/build/idroid-aarch64" -name ikernel -type f -perm -111 | head -1)"
    fi
fi
if [ -n "$IKERNEL_SRC" ] && [ -f "$IKERNEL_SRC" ]; then
    cp -f "$IKERNEL_SRC" "$RES/ikernel"
    ok "staged ikernel"
else
    warn "ikernel binary unavailable; initramfs will use host-provided /usr/local/bin/ikernel"
fi

step "Cross-compile airbox-hid-daemon for aarch64 Linux"
if "$AARCH64_CC" -O2 -std=c11 -static \
        -o "$RES/airbox-hid-daemon" "$ROOT/scripts/guest/airbox-hid-daemon.c"; then
    ok "staged airbox-hid-daemon"
else
    warn "airbox-hid-daemon cross-compile failed"
fi

step "Prepare arm64 Linux kernel (Resources/Image.gz)"
if [ -n "${AIRBOX_KERNEL_URL:-}" ]; then
    wget -q -O "$RES/Image.gz" "$AIRBOX_KERNEL_URL"
    ok "downloaded kernel from AIRBOX_KERNEL_URL"
elif [ ! -s "$RES/Image.gz" ]; then
    KERNEL_VERSION="${AIRBOX_KERNEL_VERSION:-6.12.62}"
    KERNEL_SRC="$ROOT/build/linux-$KERNEL_VERSION"
    KERNEL_OUT="$ROOT/build/kernel-out"
    if [ ! -d "$KERNEL_SRC" ]; then
        wget -q -O "$ROOT/build/linux.tar.xz" \
            "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$KERNEL_VERSION.tar.xz"
        tar -xf "$ROOT/build/linux.tar.xz" -C "$ROOT/build"
    fi
    (
        cd "$KERNEL_SRC"
        make O="$KERNEL_OUT" ARCH=arm64 CROSS_COMPILE="${AARCH64_CC%-gcc}-" defconfig
        for opt in CONFIG_VIRTIO_GPU CONFIG_VIRTIO_GPU_UI CONFIG_DRM \
                   CONFIG_VIRTIO_BLK CONFIG_VIRTIO_CONSOLE CONFIG_VIRTIO_NET \
                   CONFIG_VIRTIO_PCI CONFIG_VIRTIO_MMIO CONFIG_BINDER_IPC \
                   CONFIG_ASHMEM CONFIG_BLK_DEV_LOOP CONFIG_EXT4_FS \
                   CONFIG_SQUASHFS CONFIG_CGROUPS CONFIG_NAMESPACES; do
            scripts/config --file "$KERNEL_OUT/.config" --enable "$opt"
        done
        for opt in CONFIG_BINDER_IPC_SELFTEST CONFIG_SECCOMP CONFIG_SECCOMP_FILTER; do
            scripts/config --file "$KERNEL_OUT/.config" --disable "$opt"
        done
        make O="$KERNEL_OUT" ARCH=arm64 CROSS_COMPILE="${AARCH64_CC%-gcc}-" \
            -j "$(sysctl -n hw.ncpu)" Image.gz
        cp -f "$KERNEL_OUT/arch/arm64/boot/Image.gz" "$RES/Image.gz"
    ) || warn "kernel build failed; set AIRBOX_KERNEL_URL to supply Image.gz"
else
    ok "using existing Resources/Image.gz"
fi

step "Prepare Alpine minirootfs and busybox"
if [ ! -x "$RES/busybox" ]; then
    ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/v3.19/releases/aarch64/alpine-minirootfs-$ALPINE_VERSION-aarch64.tar.gz"
    wget -q -O "$RES/alpine-rootfs.tar.gz" "$ALPINE_URL"
    ALPINE_STAGE="$ROOT/build/alpine-stage"
    rm -rf "$ALPINE_STAGE"
    mkdir -p "$ALPINE_STAGE"
    tar -xzf "$RES/alpine-rootfs.tar.gz" -C "$ALPINE_STAGE"
    cp -f "$ALPINE_STAGE/bin/busybox" "$RES/busybox"
    chmod 755 "$RES/busybox"
fi
ok "staged Alpine busybox"

step "Assemble initramfs (Resources/initramfs.cpio.gz)"
rm -rf "$STAGE"
mkdir -p "$STAGE/bin" "$STAGE/sbin" "$STAGE/usr/local/bin" "$STAGE/dev" \
         "$STAGE/proc" "$STAGE/sys" "$STAGE/tmp" "$STAGE/run" "$STAGE/tvos" "$STAGE/fw"
cp -f "$ROOT/scripts/guest/init" "$STAGE/init"
chmod 755 "$STAGE/init"
for binary in busybox ikernel airbox-hid-daemon; do
    if [ -x "$RES/$binary" ]; then
        cp -f "$RES/$binary" "$STAGE/usr/local/bin/$binary"
        chmod 755 "$STAGE/usr/local/bin/$binary"
    fi
done
if [ -x "$STAGE/usr/local/bin/busybox" ]; then
    for applet in sh mount umount sleep mkdir mknod cat cp mv ls rm echo true false dd truncate grep head; do
        ln -sf /usr/local/bin/busybox "$STAGE/bin/$applet"
    done
fi
mknod -m 600 "$STAGE/dev/console" c 5 1 2>/dev/null || true
mknod -m 666 "$STAGE/dev/null" c 1 3 2>/dev/null || true
mknod -m 666 "$STAGE/dev/zero" c 1 5 2>/dev/null || true
( cd "$STAGE" && find . -print | cpio -o -H newc ) | gzip -9 > "$RES/initramfs.cpio.gz"
ok "wrote Resources/initramfs.cpio.gz"

QEMU_DYLIB="$DEPS/lib/libqemu-system-aarch64.dylib"
QEMU_ARCHIVE_COUNT=0
for archive in "$DEPS"/lib/*.a; do
    [ -f "$archive" ] && QEMU_ARCHIVE_COUNT=$((QEMU_ARCHIVE_COUNT + 1))
done

if [ ! -f "$QEMU_DYLIB" ] && [ "$QEMU_ARCHIVE_COUNT" -eq 0 ]; then
    printf 'AIRBOX_ENABLE_LIBQEMU = 0\n' > "$CONFIG"
    warn "in-process QEMU engine unavailable; Xcode will build the native shell without embedded QEMU"
else
    # xcconfig/OTHER_LDFLAGS does not expand shell globs: ld receives "*.a"
    # literally and fails with "file not found". Expand static archives here.
    ENGINE_LDFLAGS=""
    if [ -f "$QEMU_DYLIB" ]; then
        ENGINE_LDFLAGS="\$(SRCROOT)/build-deps/ios-arm64/lib/libqemu-system-aarch64.dylib"
    fi
    for archive in "$DEPS"/lib/*.a; do
        [ -f "$archive" ] || continue
        if [ -n "$ENGINE_LDFLAGS" ]; then
            ENGINE_LDFLAGS="$ENGINE_LDFLAGS "
        fi
        ENGINE_LDFLAGS="$ENGINE_LDFLAGS \$(SRCROOT)/build-deps/ios-arm64/lib/$(basename "$archive")"
    done
    if [ -n "$ENGINE_LDFLAGS" ]; then
        cat > "$CONFIG" <<EOF
AIRBOX_ENABLE_LIBQEMU = 1
HEADER_SEARCH_PATHS = \$(inherited) \$(SRCROOT)/vendor/Husk/third_party/build/$QEMU_VERSION \$(SRCROOT)/vendor/Husk/third_party/build/$QEMU_VERSION/include \$(SRCROOT)/vendor/Husk/build/ios-arm64/sysroot/include
LIBRARY_SEARCH_PATHS = \$(inherited) \$(SRCROOT)/build-deps/ios-arm64/lib
LD_RUNPATH_SEARCH_PATHS = \$(inherited) @executable_path/Frameworks
AIRBOX_ENGINE_LDFLAGS = $ENGINE_LDFLAGS
EOF
        ok "in-process QEMU engine enabled"
    else
        printf 'AIRBOX_ENABLE_LIBQEMU = 0\n' > "$CONFIG"
        warn "in-process QEMU engine unavailable; Xcode will build the native shell without embedded QEMU"
    fi
fi

step "Engine build summary"
ls -lh "$RES" "$DEPS/lib" 2>/dev/null || true
cat "$CONFIG"
