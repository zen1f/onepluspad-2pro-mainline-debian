#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Assemble Debian 13 (trixie) arm64 desktop rootfs with all patched erhai/Mesa/GNOME 48 packages
# and pack into /out/rootfs.squashfs.
set -euo pipefail

export LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive
WORK=/build/rootfs-work
ROOT="$WORK/root"
REPO_DIR=/out/apt-repo
OUT=/out
JOBS=$(nproc)

mkdir -p "$ROOT" "$REPO_DIR"
rm -rf "$REPO_DIR"/*

apt-get update -qq
apt-get install -y --no-install-recommends arch-test

# 1. Collect all final .deb packages into /out/apt-repo
cp "$OUT"/mesa/*_arm64.deb "$REPO_DIR/"
cp "$OUT"/iris-vaapi/erhai-iris-vaapi_*_arm64.deb "$REPO_DIR/"
cp "$OUT"/sensors/erhai-sensors_*_arm64.deb "$REPO_DIR/"
cp "$OUT"/gnome48/*.deb "$REPO_DIR/"
cp "$OUT"/erhai-meta/*.deb "$REPO_DIR/"

# Copy reusable official debs (skip official erhai-audio since erhai-meta provides the Debian 13 one)
for deb in "$OUT"/reusable-debs/*.deb; do
    base=$(basename "$deb")
    case "$base" in
        erhai-audio_*|erhai-debug_*) continue ;;
    esac
    cp "$deb" "$REPO_DIR/"
done

(cd "$REPO_DIR" && dpkg-scanpackages --multiversion . > Packages)

# 2. Bootstrap Debian 13 (trixie) arm64 base rootfs with mmdebstrap (reuse if already bootstrapped)
if [[ ! -x "$ROOT/usr/bin/apt-get" ]]; then
    rm -rf "$ROOT"
    mkdir -p "$ROOT"
    mmdebstrap \
        --arch=arm64 \
        --variant=standard \
        --components="main,contrib,non-free,non-free-firmware" \
        --include="apt,ca-certificates,systemd,systemd-sysv,udev,dbus,kmod,locales,sudo,init-system-helpers" \
        trixie "$ROOT" \
        "deb http://deb.debian.org/debian trixie main contrib non-free non-free-firmware" \
        "deb http://deb.debian.org/debian trixie-updates main contrib non-free non-free-firmware" \
        "deb http://deb.debian.org/debian-security trixie-security main contrib non-free non-free-firmware" \
        "deb http://deb.debian.org/debian trixie-backports main contrib non-free non-free-firmware"
fi

# Configure deb822 sources for the installed system
rm -f "$ROOT/etc/apt/sources.list"
cat > "$ROOT/etc/apt/sources.list.d/debian.sources" <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie trixie-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: http://deb.debian.org/debian-security
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie-backports
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

# Inhibit starting daemons in chroot
cat > "$ROOT/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 755 "$ROOT/usr/sbin/policy-rc.d"

# Ensure /etc/resolv.conf works inside chroot
cp /etc/resolv.conf "$ROOT/etc/resolv.conf"

# Mount /proc for package scripts
mount -t proc proc "$ROOT/proc"
cleanup() {
    umount -lf "$ROOT/proc" 2>/dev/null || true
    rm -f "$ROOT/usr/sbin/policy-rc.d"
}
trap cleanup EXIT

# Stage local APT repo inside chroot
mkdir -p "$ROOT/.erhai-local-repo"
cp -a "$REPO_DIR"/* "$ROOT/.erhai-local-repo/"
cat > "$ROOT/etc/apt/sources.list.d/00-erhai-local.list" <<'EOF'
deb [trusted=yes] file:/.erhai-local-repo ./
EOF

# Pin our local patched packages highest during installation
cat > "$ROOT/etc/apt/preferences.d/00-erhai-local" <<'EOF'
Package: *
Pin: origin ""
Pin-Priority: 1001
EOF

chroot "$ROOT" apt-get update

# Install coherent PipeWire 1.6 + WirePlumber 0.5.12 audio and libcamera 0.7 camera stack from trixie-backports
chroot "$ROOT" apt-get install -y --no-install-recommends \
    -t trixie-backports \
    wireplumber libwireplumber-0.5-0 \
    pipewire pipewire-audio pipewire-alsa pipewire-pulse \
    gstreamer1.0-pipewire libspa-0.2-bluetooth \
    libspa-0.2-libcamera libcamera0.7 libcamera-ipa gstreamer1.0-libcamera

chroot "$ROOT" apt-get install -y --allow-downgrades \
    gnome-core gdm3 gnome-initial-setup network-manager network-manager-gnome \
    bluez firefox-esr chrony \
    wpasupplicant rfkill dbus-user-session xdg-desktop-portal-gnome \
    fonts-noto-cjk openssh-client curl vim-tiny \
    gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-libav \
    power-profiles-daemon rtkit

# Install all patched Mesa, GNOME 48, and erhai device packages
chroot "$ROOT" apt-get install -y --allow-downgrades \
    mesa-libgallium libegl-mesa0 libgbm1 libgl1-mesa-dri libglx-mesa0 mesa-vulkan-drivers \
    libmutter-16-0 gir1.2-mutter-16 mutter-common mutter-common-bin \
    gnome-shell gnome-shell-common \
    gnome-settings-daemon gnome-settings-daemon-common \
    gnome-control-center gnome-control-center-data \
    ibus ibus-data ibus-gtk ibus-gtk3 ibus-gtk4 libibus-1.0-5 gir1.2-ibus-1.0 python3-ibus-1.0 \
    erhai-firmware erhai-kernel erhai-device-support erhai-settings \
    erhai-audio erhai-sensors erhai-iris-vaapi erhai-video-defaults \
    erhai-npu-firmware qcom-npu-runtime qcom-npu-demo-model

# Pin patched Mesa & GNOME 48 packages so routine apt upgrade won't downgrade/overwrite them
rm -f "$ROOT/etc/apt/sources.list.d/00-erhai-local.list" "$ROOT/etc/apt/preferences.d/00-erhai-local"
rm -rf "$ROOT/.erhai-local-repo"

cat > "$ROOT/etc/apt/preferences.d/erhai-deb13-hold" <<'EOF'
Package: mesa-libgallium libegl-mesa0 libgbm1 libgl1-mesa-dri libglx-mesa0 mesa-vulkan-drivers libmutter-16-0 gir1.2-mutter-16 mutter-common mutter-common-bin gnome-shell gnome-shell-common gnome-settings-daemon gnome-settings-daemon-common gnome-control-center gnome-control-center-data ibus ibus-data ibus-gtk ibus-gtk3 ibus-gtk4 libibus-1.0-5 gir1.2-ibus-1.0 python3-ibus-1.0
Pin: version *+erhai1~deb13*
Pin-Priority: 1001
EOF

# Remove any generic distro kernels if pulled in
chroot "$ROOT" sh -c 'dpkg-query -W -f="${Package}\n" "linux-image-*" 2>/dev/null | xargs -r apt-get purge -y || true'
chroot "$ROOT" apt-get autoremove -y --purge
chroot "$ROOT" apt-get clean

# Default locale & hostname
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/; s/^# *zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' "$ROOT/etc/locale.gen" || true
chroot "$ROOT" locale-gen || true
echo "erhai-debian13" > "$ROOT/etc/hostname"

# Clean per-machine state
rm -f "$ROOT/etc/apt/apt.conf.d/90-erhai-kernel-retention"
echo "uninitialized" > "$ROOT/etc/machine-id"
rm -f "$ROOT/var/lib/dbus/machine-id"

# Verification inside chroot
echo "=== Verifying dpkg audit ==="
chroot "$ROOT" dpkg --audit > "$OUT/audit.txt"
test ! -s "$OUT/audit.txt"

echo "=== Verifying ELF linkages for sensors, iris-vaapi, npu ==="
chroot "$ROOT" sh -c '
set -e
for bin in \
  /usr/lib/erhai/sensors/bin/hexagonrpcd \
  /usr/lib/erhai/sensors/bin/ssccli \
  /usr/lib/erhai/sensors/libexec/iio-sensor-proxy \
  /usr/lib/aarch64-linux-gnu/dri/v4l2_drv_video.so \
  /usr/lib/aarch64-linux-gnu/libvulkan_freedreno.so \
  /usr/bin/npu-demo; do
  if [ -e "$bin" ]; then
    echo "--- ldd $bin ---"
    if ldd "$bin" | grep -q "not found"; then
      ldd "$bin"
      exit 1
    fi
  fi
done
'

echo "=== Verifying boot triplet store ==="
ls -la "$ROOT/var/lib/erhai/switch/ubuntu/"
(cd "$ROOT/var/lib/erhai/switch/ubuntu" && sha256sum -c SHA256SUMS)

chroot "$ROOT" dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\t${Status}\n' > "$OUT/rootfs-packages.txt"

# Unmount proc and remove policy-rc.d before packing
umount -lf "$ROOT/proc"
rm -f "$ROOT/usr/sbin/policy-rc.d"
trap - EXIT

echo "=== Packing rootfs.squashfs ==="
mksquashfs "$ROOT" "$OUT/rootfs.squashfs.new" -noappend -comp zstd -processors "$JOBS" -no-progress
mv "$OUT/rootfs.squashfs.new" "$OUT/rootfs.squashfs"
(cd "$OUT" && sha256sum rootfs.squashfs > rootfs.sha256)
ROOTFS_SHA=$(awk '{print $1}' "$OUT/rootfs.sha256")
cat > "$OUT/manifest.json" <<EOF
{
  "status": "OFFLINE_ASSEMBLED_NOT_DEVICE_TESTED",
  "distribution": "Debian 13 (trixie)",
  "architecture": "arm64",
  "rootfs_sha256": "${ROOTFS_SHA}",
  "scope": "Debian 13 (trixie) arm64 GNOME 48 with patched Mesa 26.2.6, GNOME 48 tablet stack, sensors, Iris VA-API, kernel, firmware and NPU; no machine data injection or hardware validation."
}
EOF
ls -lh "$OUT/rootfs.squashfs"
echo "DEBIAN13_ROOTFS_ASSEMBLED_SUCCESSFULLY"
