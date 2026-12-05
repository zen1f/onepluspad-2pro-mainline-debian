#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build Debian 13 (trixie) mutter 48.7 arm64 with both SM8750 patches:
#   - native-release-power-save-onscreens-in-dispose.patch
#   - ignore-cancelled-touch-grabs (ported to mutter 48.7 touch_surface field)
set -euo pipefail

WORK=/build/gnome48-build/mutter
OUT=/out/gnome48
REPO=/repo
PATCH_DIR="$REPO/packaging/shared-gnome/shared/ubuntu/mutter"

mkdir -p "$WORK" "$OUT"

if ls "$OUT"/libmutter-16-0_48.7*+erhai1~deb13_arm64.deb >/dev/null 2>&1; then
    echo "[cached] mutter 48.7+erhai1~deb13 already built"
    exit 0
fi

apt-get update -qq
apt-get build-dep -y --no-install-recommends mutter

SRC="$WORK/mutter-48.7"
RESUME=0
if [[ -d "$SRC/obj-aarch64-linux-gnu" ]] && [[ -f /build/gnome48-src/mutter-48.7/src/wayland/meta-wayland-touch.c ]]; then
    RESUME=1
    # Restore clean meta-wayland-touch.c before applying exact port
    cp /build/gnome48-src/mutter-48.7/src/wayland/meta-wayland-touch.c \
       "$SRC/src/wayland/meta-wayland-touch.c"
else
    rm -rf "$WORK"/*
    if [[ -d /build/gnome48-src/mutter-48.7 ]]; then
        cp -a /build/gnome48-src/mutter-48.7 "$SRC"
    else
        (cd "$WORK" && apt-get source mutter)
        SRC=$(find "$WORK" -maxdepth 1 -mindepth 1 -type d -name 'mutter-*' | head -n 1)
    fi
    cd "$SRC"
    patch --batch --fuzz=0 -p1 -i "$PATCH_DIR/native-release-power-save-onscreens-in-dispose.patch"
fi

cd "$SRC"

# Apply exact port of ignore-cancelled-touch-grabs to mutter 48.7
python3 - <<'PYEOF'
from pathlib import Path

p = Path("src/wayland/meta-wayland-touch.c")
src = p.read_text()
old = """touch_can_grab_surface (MetaWaylandTouchInfo *touch_info,
                        MetaWaylandSurface   *surface)
{
  MetaWaylandSurface *subsurface;

  if (touch_info->touch_surface->surface == surface)"""

new = """touch_can_grab_surface (MetaWaylandTouchInfo *touch_info,
                        MetaWaylandSurface   *surface)
{
  MetaWaylandSurface *subsurface;

  if (!touch_info->touch_surface)
    return FALSE;

  if (touch_info->touch_surface->surface == surface)"""

if "if (!touch_info->touch_surface)\n    return FALSE;" not in src:
    assert old in src, "touch_can_grab_surface block not found"
    p.write_text(src.replace(old, new, 1))

cl = Path("debian/changelog")
if "+erhai1~deb13" not in cl.read_text().splitlines()[0]:
    entry = (
        "mutter (48.7-0+deb13u1+erhai1~deb13) trixie; urgency=medium\n\n"
        "  * Apply SM8750 touch-grab and power-save onscreen dispose patches for Debian 13.\n\n"
        " -- erhai-deb13-builder <builder@localhost>  Wed, 02 Dec 2026 00:00:00 +0000\n\n"
    )
    cl.write_text(entry + cl.read_text())
PYEOF

export DEB_BUILD_OPTIONS="nocheck noautodbgsym parallel=$(nproc)"
export DPKG_DEB_THREADS_MAX="$(nproc)"
if [[ "$RESUME" = 1 ]]; then
    dpkg-buildpackage -nc -b -us -uc -j"$(nproc)"
else
    dpkg-buildpackage -b -us -uc -j"$(nproc)"
fi

cp -v "$WORK"/*.deb "$OUT/"
echo "Built mutter 48.7+erhai1~deb13 packages in $OUT"
