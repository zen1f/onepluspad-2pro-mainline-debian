#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build Debian 13 (trixie) ibus 1.5.32-2 arm64 with the engineproxy cancel UAF fix.
set -euo pipefail

WORK=/build/ibus-build
OUT=/out/gnome48
REPO=/repo
PATCH="$REPO/packaging/shared-gnome/shared/ubuntu/ibus/engineproxy-cancel-use-after-free.patch"

mkdir -p "$WORK" "$OUT"

if ls "$OUT"/ibus_1.5.32-2+erhai1~deb13_arm64.deb >/dev/null 2>&1; then
    echo "[cached] ibus 1.5.32-2+erhai1~deb13 already built"
    exit 0
fi

apt-get update -qq
apt-get build-dep -y --no-install-recommends ibus

rm -rf "$WORK"/*
cd "$WORK"
apt-get source ibus
SRC_DIR=$(find "$WORK" -maxdepth 1 -mindepth 1 -type d -name 'ibus-*' | head -n 1)
cd "$SRC_DIR"

patch --batch -p1 -i "$PATCH"

python3 - <<'PYEOF'
from pathlib import Path

cl = Path("debian/changelog")
entry = (
    "ibus (1.5.32-2+erhai1~deb13) trixie; urgency=medium\n\n"
    "  * Apply engineproxy-cancel-use-after-free.patch for Debian 13.\n\n"
    " -- erhai-deb13-builder <builder@localhost>  Fri, 04 Dec 2026 00:00:00 +0000\n\n"
)
cl.write_text(entry + cl.read_text())
PYEOF

export DEB_BUILD_OPTIONS="nocheck noautodbgsym parallel=$(nproc)"
export DPKG_DEB_THREADS_MAX="$(nproc)"
dpkg-buildpackage -nc -b -us -uc -j"$(nproc)"

for pkg in \
    gir1.2-ibus-1.0 \
    ibus \
    ibus-data \
    ibus-gtk \
    ibus-gtk3 \
    ibus-gtk4 \
    libibus-1.0-5 \
    python3-ibus-1.0; do
    cp -v "$WORK/${pkg}_1.5.32-2+erhai1~deb13_"*.deb "$OUT/"
done
echo "Built ibus 1.5.32-2+erhai1~deb13 packages in $OUT"
