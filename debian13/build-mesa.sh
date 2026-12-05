#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build Mesa 26.2.6 with all 11 SM8750 / Adreno 830 patches natively for Debian 13 (trixie) arm64.
set -euo pipefail

WORK=/build/mesa-deb13
OUT=/out/mesa
REPO=/repo
MESA_SHARED="$REPO/packaging/mesa/shared"

mkdir -p "$WORK" "$OUT"

if ls "$OUT"/mesa-vulkan-drivers_26.2.6*_arm64.deb >/dev/null 2>&1; then
    echo "[cached] Debian 13 Mesa 26.2.6 already built"
    exit 0
fi

apt-get update -qq
apt-get install -y --no-install-recommends \
    -t trixie-backports \
    wayland-protocols spirv-tools glslang-tools

apt-get install -y --no-install-recommends \
    bison flex cmake libwayland-bin wayland-scanner++ \
    python3-mako python3-yaml python3-packaging python3-pycparser python3-ply \
    libdrm-dev libelf-dev libexpat1-dev \
    libglvnd-core-dev libpng-dev libsensors-dev \
    libva-dev libvulkan-dev libwayland-dev \
    libwayland-egl-backend-dev libx11-dev libx11-xcb-dev \
    libxcb-dri2-0-dev libxcb-dri3-dev libxcb-glx0-dev \
    libxcb-present-dev libxcb-randr0-dev libxcb-shm0-dev \
    libxcb-sync-dev libxext-dev libxrandr-dev \
    libxshmfence-dev libxxf86vm-dev libzstd-dev \
    libdisplay-info-dev libudev-dev \
    llvm-19-dev libclang-19-dev libclang-cpp19-dev \
    libllvmspirvlib-19-dev

# Fetch upstream mesa-26.2.6 archive (verified against packaging/mesa/shared/mesa/source.json)
ARCHIVE="$WORK/mesa-26.2.6.tar.xz"
EXPECTED_SHA="b9436b3e1a8be76fbd4823dc884f90596ab7c6ac5e1867a305e66ffccfb31a92"
if [[ ! -f "$ARCHIVE" ]] || [[ "$(sha256sum "$ARCHIVE" | awk '{print $1}')" != "$EXPECTED_SHA" ]]; then
    curl -fsSL "https://archive.mesa3d.org/mesa-26.2.6.tar.xz" -o "$ARCHIVE.part"
    [[ "$(sha256sum "$ARCHIVE.part" | awk '{print $1}')" == "$EXPECTED_SHA" ]]
    mv "$ARCHIVE.part" "$ARCHIVE"
fi

# Fetch trixie-backports debian/ packaging directory
PROBE="$WORK/mesa-probe"
rm -rf "$PROBE"
mkdir -p "$PROBE"
(cd "$PROBE" && apt-get source -t trixie-backports mesa)
DEBIAN_DIR=$(find "$PROBE" -maxdepth 2 -mindepth 2 -type d -name debian | head -n 1)
test -d "$DEBIAN_DIR"

# Prepare source tree: upstream mesa-26.2.6 + trixie-backports debian/ + 11 Adreno 830 patches
SRC="$WORK/mesa-26.2.6"
rm -rf "$SRC" "$WORK"/*.deb "$WORK"/*.changes "$WORK"/*.buildinfo
tar -xf "$ARCHIVE" -C "$WORK"
cp -a "$DEBIAN_DIR" "$SRC/debian"

python3 - "$SRC" "$MESA_SHARED" <<'PYEOF'
import hashlib
import json
import pathlib
import re
import shutil
import subprocess
import sys

src = pathlib.Path(sys.argv[1])
shared = pathlib.Path(sys.argv[2])
lock = json.loads((shared / "mesa/source.json").read_text())

def sha256(p: pathlib.Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()

# 1. Filter Debian patches already in 26.2.6, then append all 11 SM8750 patches
series = src / "debian/patches/series"
keep = []
for line in series.read_text().splitlines():
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    pf = src / "debian/patches" / s.split()[0]
    rev = subprocess.run(["patch", "--dry-run", "--force", "-R", "-p1", "-i", str(pf)],
                         cwd=src, capture_output=True)
    if rev.returncode != 0:
        fwd = subprocess.run(["patch", "--dry-run", "--force", "-p1", "-i", str(pf)],
                             cwd=src, capture_output=True)
        if fwd.returncode == 0:
            keep.append(s)

patches = [dict(path=lock["patch"], sha256=lock["patch_sha256"]), *lock["additional_patches"]]
for item in patches:
    p = shared / item["path"]
    assert sha256(p) == item["sha256"], f"Checksum mismatch: {p}"
    dst = src / "debian/patches" / ("sm8750-" + p.name)
    shutil.copyfile(p, dst)
    keep.append(dst.name)

series.write_text("\n".join(keep) + "\n")
print(f"Configured {len(keep)} patches in series ({len(patches)} SM8750 patches).")

# 2. Trim debian/control and debian/control.in: drop mesa-opencl-icd, mesa-teflon-delegate, mesa-drm-shim
#    and drop rust/libclc/flatbuffers/xtensor/directx build-deps not needed for Adreno 830
drop_pkgs = {"mesa-opencl-icd", "mesa-teflon-delegate", "mesa-drm-shim"}
for ctrl_path in (src / "debian/control", src / "debian/control.in"):
    if not ctrl_path.is_file():
        continue
    stanzas = ctrl_path.read_text().split("\n\n")
    kept_stanzas = []
    for i, st in enumerate(stanzas):
        if i == 0:
            # Remove unused build-deps so dpkg-checkbuilddeps passes cleanly
            lines = []
            for l in st.splitlines():
                if any(k in l for k in (
                    "bindgen", "cbindgen", "rustc", "rustfmt", "librust-",
                    "libclc-", "llvm-spirv-", "directx-headers", "flatbuffers",
                    "libxtensor", "valgrind", "libomxil", "libvdpau"
                )):
                    continue
                lines.append(l)
            kept_stanzas.append("\n".join(lines))
        else:
            m = re.search(r"^Package:\s+(\S+)", st, re.M)
            if m and m.group(1) in drop_pkgs:
                continue
            kept_stanzas.append(st)
    ctrl_path.write_text("\n\n".join(kept_stanzas) + "\n")

for pkg_name in drop_pkgs:
    for f in (src / "debian").glob(f"{pkg_name}.*"):
        f.unlink()

# 3. Sync drirc.d entries for Mesa 26.2.6 (split per-driver defaults; radv disabled)
dri_inst = src / "debian/libgl1-mesa-dri.install"
dri_lines = [l for l in dri_inst.read_text().splitlines() if l.strip()]
for conf in (
    "usr/share/drirc.d/00-msm-defaults.conf",
    "usr/share/drirc.d/00-virtio_gpu-defaults.conf",
    "usr/share/drirc.d/00-zink-defaults.conf",
):
    if conf not in dri_lines:
        dri_lines.append(conf)
dri_inst.write_text("\n".join(dri_lines) + "\n")

vk_inst = src / "debian/mesa-vulkan-drivers.install"
vk_lines = [l for l in vk_inst.read_text().splitlines() if "00-radv-defaults.conf" not in l and l.strip()]
for conf in (
    "usr/share/drirc.d/00-lavapipe-defaults.conf",
    "usr/share/drirc.d/00-turnip-defaults.conf",
    "usr/share/drirc.d/00-venus-defaults.conf",
):
    if conf not in vk_lines:
        vk_lines.append(conf)
vk_inst.write_text("\n".join(vk_lines) + "\n")

# 4. Patch debian/rules: build freedreno + virgl + zink + llvmpipe + softpipe,
#    vulkan freedreno + swrast + virtio, disable rusticl/teflon/tests/tools/cargo wraps
rules_path = src / "debian/rules"
rules = rules_path.read_text()
rules = rules.replace("override_dh_auto_configure: rewrite_wrap_files", "override_dh_auto_configure:")
rules = rules.replace("-Dbuild-tests=true", "-Dbuild-tests=false")
rules = rules.replace("-Dtools=drm-shim", "-Dtools=")
rules = re.sub(r"RUSTICL_ARCHS\s*=.*", "RUSTICL_ARCHS =", rules)
rules = re.sub(r"NVK_ARCHS\s*=.*", "NVK_ARCHS =", rules)
rules = re.sub(r"VALGRIND_ARCHS\s*=.*", "VALGRIND_ARCHS =", rules)
# Override GALLIUM_DRIVERS and VULKAN_DRIVERS right before formatting
marker = "GALLIUM_DRIVERS := $(patsubst %,'%',$(GALLIUM_DRIVERS))"
assert marker in rules, "Could not find GALLIUM_DRIVERS marker in debian/rules"
override_block = (
    "GALLIUM_DRIVERS = softpipe freedreno virgl zink llvmpipe\n"
    "VULKAN_DRIVERS = freedreno swrast virtio\n"
    "confflags_TEFLON =\n"
    + marker
)
rules = rules.replace(marker, override_block, 1)
rules_path.write_text(rules)

# 5. Prepend Debian 13 changelog entry
cl_path = src / "debian/changelog"
entry = (
    "mesa (26.2.6-1+erhai1~deb13) trixie; urgency=medium\n\n"
    "  * Mesa 26.2.6 with SM8750 / Adreno 830 patches built for Debian 13 (trixie) arm64.\n\n"
    " -- erhai-deb13-builder <builder@localhost>  Wed, 02 Dec 2026 00:00:00 +0000\n\n"
)
cl_path.write_text(entry + cl_path.read_text())
PYEOF

cd "$SRC"
dpkg-source --before-build .

export DEB_BUILD_OPTIONS="nocheck noautodbgsym parallel=$(nproc)"
export DPKG_DEB_THREADS_MAX="$(nproc)"
export LLVM_CONFIG=/usr/bin/llvm-config-19

dpkg-buildpackage -b -us -uc -d -j"$(nproc)"

cp -v "$WORK"/*_arm64.deb "$OUT/"
echo "Built Debian 13 Mesa 26.2.6 arm64 packages in $OUT"
