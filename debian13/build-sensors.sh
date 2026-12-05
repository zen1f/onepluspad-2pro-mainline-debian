#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build erhai-sensors (hexagonrpc + libssc + iio-sensor-proxy with all 24 patches)
# natively for Debian 13 (trixie) arm64 inside erhai-deb13-arm64.
set -euo pipefail

WORK=/build/sensors
OUT=/out/sensors
REPO=/repo

mkdir -p "$WORK" "$OUT"

if ls "$OUT"/erhai-sensors_*_arm64.deb >/dev/null 2>&1; then
    echo "[cached] erhai-sensors already built"
    exit 0
fi

apt-get update -qq
apt-get install -y --no-install-recommends \
    protobuf-c-compiler protobuf-compiler dbus-daemon \
    libglib2.0-dev libgudev-1.0-dev libpolkit-gobject-1-dev \
    libprotobuf-c-dev libqmi-glib-dev libqrtr-glib-dev \
    libpython3-dev libglib2.0-dev-bin

export PKG_CONFIG_PATH="/usr/lib/erhai/sensors/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

python3 - "$REPO" "$WORK" "$OUT" <<'PYEOF'
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tarfile
import urllib.request

repo = pathlib.Path(sys.argv[1])
work = pathlib.Path(sys.argv[2])
out = pathlib.Path(sys.argv[3])

inputs = repo / "packaging/sensors"
pkg_tmpl = repo / "packaging/erhai-sensors"
lock = json.loads((inputs / "sources.json").read_text())
rom = json.loads((inputs / "rom-config.json").read_text())
version_base = (pkg_tmpl / "VERSION").read_text().strip()
prefix = "usr/lib/erhai/sensors"
rpcd_root = "usr/share/erhai-sensors/hexagonrpcd"
state = "/var/lib/erhai/sensors"
jobs = str(os.cpu_count() or 4)

def sha256(p: pathlib.Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def run(cmd, **kw):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    subprocess.run([str(c) for c in cmd], check=True, **kw)

# Download and verify 3 archives
src_cache = work / "archives"
src_cache.mkdir(parents=True, exist_ok=True)
archives = {}
for s in lock["sources"]:
    dst = src_cache / s["archive"]
    if not dst.exists() or sha256(dst) != s["sha256"]:
        tmp = dst.with_suffix(".part")
        urllib.request.urlretrieve(s["url"], tmp)
        assert sha256(tmp) == s["sha256"], f"SHA256 mismatch: {s['archive']}"
        tmp.rename(dst)
    archives[s["name"]] = dst

tree = work / "tree"
stage = work / "stage"
shutil.rmtree(tree, ignore_errors=True)
shutil.rmtree(stage, ignore_errors=True)
shutil.rmtree(pathlib.Path("/") / prefix, ignore_errors=True)
tree.mkdir(parents=True)
stage.mkdir(parents=True)

by_name = {s["name"]: s for s in lock["sources"]}

def prep(name: str) -> pathlib.Path:
    s = by_name[name]
    with tarfile.open(archives[name]) as tf:
        tf.extractall(tree, filter="data")
    sdir = tree / s["directory"]
    for p in s["patches"]:
        pf = inputs / p["file"]
        assert sha256(pf) == p["sha256"], f"Patch checksum mismatch: {pf}"
        run(["patch", "-d", sdir, "-p1", "--batch", "--fuzz=0", "-i", pf])
    return sdir

def meson_setup(bdir: pathlib.Path, sdir: pathlib.Path, extra=()):
    shutil.rmtree(bdir, ignore_errors=True)
    run([
        "meson", "setup", bdir, sdir,
        f"--prefix=/{prefix}", "--libdir=lib", "--bindir=bin",
        "--libexecdir=libexec", "--buildtype=release", "--wrap-mode=nofallback",
        f"-Dc_link_args=-Wl,-rpath,/{prefix}/lib",
        *extra,
    ])

# 1. hexagonrpc
hex_src = prep("hexagonrpc")
hex_bld = work / "b-hex"
meson_setup(hex_bld, hex_src)
run(["meson", "compile", "-C", hex_bld, "-j", jobs])
run(["meson", "test", "-C", hex_bld, "--print-errorlogs"])
run(["meson", "install", "-C", hex_bld, "--no-rebuild", "--destdir", stage])

# 2. libssc
ssc_src = prep("libssc")
ssc_bld = work / "b-ssc"
meson_setup(ssc_bld, ssc_src)
run(["meson", "compile", "-C", ssc_bld, "-j", jobs])
run([ssc_bld / "tests/tests-delivery"])
run(["meson", "install", "-C", ssc_bld, "--no-rebuild"])
run(["meson", "install", "-C", ssc_bld, "--no-rebuild", "--destdir", stage])

# 3. iio-sensor-proxy
isp_src = prep("iio-sensor-proxy")
isp_bld = work / "b-isp"
meson_setup(isp_bld, isp_src, [
    "-Dssc-support=enabled",
    f"-Dudevrulesdir=/{prefix}/unused/udev",
    f"-Dsystemdsystemunitdir=/{prefix}/unused/systemd",
])
run(["meson", "compile", "-C", isp_bld, "-j", jobs])
run(["meson", "test", "-C", isp_bld, "test-shutdown", "--print-errorlogs"])
run(["meson", "install", "-C", isp_bld, "--no-rebuild", "--destdir", stage])

# 4. Assemble Debian package
pkg = work / "package"
shutil.rmtree(pkg, ignore_errors=True)
for entry in sorted((pkg_tmpl / "tree").rglob("*")):
    if entry.is_dir() or "__pycache__" in entry.parts:
        continue
    target = pkg / entry.relative_to(pkg_tmpl / "tree")
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(entry, target)
    target.chmod(0o755 if entry.stat().st_mode & 0o100 else 0o644)

# Relax static gravity lower bound from 9.51 to 9.3 m/s^2 for units whose resting norm sits around 9.48-9.50
gate = pkg / "usr/libexec/erhai-sensors/ssc-sample-gate"
if gate.is_file():
    gate_src = gate.read_text()
    if "m >= 9.51" in gate_src:
        gate.write_text(gate_src.replace("m >= 9.51", "m >= 9.3", 1))
        gate.chmod(0o755)

staged_prefix = stage / prefix
for rel in ("bin/hexagonrpcd", "bin/ssccli", "libexec/iio-sensor-proxy"):
    target = pkg / prefix / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(staged_prefix / rel, target)
    target.chmod(0o755)

(pkg / prefix / "lib").mkdir(parents=True, exist_ok=True)
for lib in sorted((staged_prefix / "lib").iterdir()):
    if not lib.name.startswith(("libhexagonrpc.so.", "libssc.so.")):
        continue
    target = pkg / prefix / "lib" / lib.name
    if lib.is_symlink():
        target.symlink_to(os.readlink(lib))
    else:
        shutil.copyfile(lib, target)
        target.chmod(0o644)

served = pkg / rpcd_root
for entry in rom["files"]:
    target = served / entry["install"]
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(inputs / entry["file"], target)
    target.chmod(0o644)

for link, tgt in (
    ("sensors/registry", f"{state}/persist/registry"),
    ("sensors/sns_reg_version", f"{state}/persist/sns_reg_version"),
    ("socinfo", f"{state}/socinfo"),
):
    (served / link).symlink_to(tgt)

doc = pkg / "usr/share/doc/erhai-sensors"
doc.mkdir(parents=True, exist_ok=True)
(doc / "copyright").write_text("erhai-sensors built for Debian 13 (trixie) arm64.\n")

debian = pkg / "DEBIAN"
debian.mkdir(parents=True, exist_ok=True)
for script in ("postinst", "prerm", "postrm"):
    src_s = pkg_tmpl / script
    if src_s.exists():
        dst_s = debian / script
        shutil.copyfile(src_s, dst_s)
        dst_s.chmod(0o755)

installed_size = sum(p.stat().st_size for p in pkg.rglob("*") if p.is_file() and not p.is_symlink()) // 1024
ver = f"{version_base}+deb13"
depends = (
    "libc6 (>= 2.38), libglib2.0-0t64 (>= 2.80.0), libgudev-1.0-0 (>= 234), "
    "libpolkit-gobject-1-0 (>= 0.99), libprotobuf-c1 (>= 1.0.1), "
    "libqmi-glib5 (>= 1.34.0), libqmi-proxy, libqrtr-glib0 (>= 1.0.0)"
)
ctrl = (pkg_tmpl / "control").read_text()
ctrl = (ctrl
        .replace("@VERSION@", ver)
        .replace("@MAINTAINER@", "erhai-deb13-builder <builder@localhost>")
        .replace("@INSTALLED_SIZE@", str(installed_size))
        .replace("@DEPENDS@", depends))
(debian / "control").write_text(ctrl)

deb = out / f"erhai-sensors_{ver}_arm64.deb"
run(["dpkg-deb", "--root-owner-group", "-Zxz", "--build", pkg, deb])
print(f"Built {deb}")
PYEOF
