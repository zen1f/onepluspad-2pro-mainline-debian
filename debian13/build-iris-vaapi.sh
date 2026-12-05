#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build erhai-iris-vaapi natively for Debian 13 (trixie) arm64 inside erhai-deb13-arm64.
set -euo pipefail

WORK=/build/iris-vaapi
OUT=/out/iris-vaapi
REPO=/repo

mkdir -p "$WORK" "$OUT"

if ls "$OUT"/erhai-iris-vaapi_*_arm64.deb >/dev/null 2>&1; then
    echo "[cached] erhai-iris-vaapi already built"
    exit 0
fi

apt-get update -qq
apt-get install -y --no-install-recommends \
    ffmpeg \
    libva-dev libdrm-dev libegl-dev libgles-dev libgbm-dev

ARCHIVE="$WORK/source.tar.gz"
EXPECTED_SHA="71b127e72f17a3056749de13fa68158a9f1d506f986d571f214312b5ee41b104"
if [[ ! -f "$ARCHIVE" ]] || [[ "$(sha256sum "$ARCHIVE" | awk '{print $1}')" != "$EXPECTED_SHA" ]]; then
    curl -fsSL "https://raw.githubusercontent.com/yzddmr6/qualcomm-iris-vaapi/e2c4d8545280dfc812fc14cd34a33c73c7631a06/source.tar.gz" -o "$ARCHIVE.part"
    [[ "$(sha256sum "$ARCHIVE.part" | awk '{print $1}')" == "$EXPECTED_SHA" ]]
    mv "$ARCHIVE.part" "$ARCHIVE"
fi

# tools/build-iris-vaapi-deb.py requires --cross-file; provide native arm64 definitions.
NATIVE_FILE="$WORK/arm64-native.ini"
cat > "$NATIVE_FILE" <<'EOF'
[binaries]
c = 'gcc'
cpp = 'g++'
ar = 'ar'
strip = 'strip'
pkg-config = 'pkgconf'

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

rm -rf "$WORK/out"
python3 "$REPO/tools/build-iris-vaapi-deb.py" \
    --source-archive "$ARCHIVE" \
    --cross-file "$NATIVE_FILE" \
    --output "$WORK/out" \
    --jobs "$(nproc)"

# Adjust libva2 dependency to match Debian 13 (trixie) libva2 (2.22.0-3) if built against 2.22
LIBVA_VER=$(dpkg-query -W -f='${Version}' libva2 | cut -d- -f1 | awk -F. '{print $1"."$2}')
ORIG_DEB=$(ls "$WORK"/out/erhai-iris-vaapi_*_arm64.deb)
REPACK="$WORK/repack"
rm -rf "$REPACK"
dpkg-deb -R "$ORIG_DEB" "$REPACK"
sed -i "s/libva2 (>= 2.23)/libva2 (>= ${LIBVA_VER})/" "$REPACK/DEBIAN/control"
sed -i "s/^Version: \(.*\)/Version: \1+deb13/" "$REPACK/DEBIAN/control"
NEW_VER=$(awk '/^Version:/ {print $2}' "$REPACK/DEBIAN/control")
dpkg-deb --root-owner-group -Zxz --build "$REPACK" "$OUT/erhai-iris-vaapi_${NEW_VER}_arm64.deb"
echo "Built $OUT/erhai-iris-vaapi_${NEW_VER}_arm64.deb"
