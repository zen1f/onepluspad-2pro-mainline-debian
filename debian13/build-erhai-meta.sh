#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build Debian 13 adapted erhai-audio, erhai-device-support, and erhai-settings packages.
set -euo pipefail

WORK=/build/erhai-meta
OUT=/out/erhai-meta
REPO=/repo
REUSABLE=/out/reusable-debs

mkdir -p "$WORK" "$OUT"

# 1. Repack erhai-audio to allow Debian 13 wireplumber (>= 0.5.8)
AUDIO_SRC=$(ls "$REUSABLE"/erhai-audio_*_all.deb)
rm -rf "$WORK/audio"
dpkg-deb -R "$AUDIO_SRC" "$WORK/audio"
sed -i 's/wireplumber (>= 0\.5\.13-1ubuntu1\.1)/wireplumber (>= 0.5.8)/' "$WORK/audio/DEBIAN/control"
sed -i 's/^Version: \(.*\)/Version: \1+deb13/' "$WORK/audio/DEBIAN/control"
AUDIO_VER=$(awk '/^Version:/ {print $2}' "$WORK/audio/DEBIAN/control")
dpkg-deb --root-owner-group -Zxz --build "$WORK/audio" "$OUT/erhai-audio_${AUDIO_VER}_all.deb"

# 2. Build Debian 13 erhai-device-support
python3 - "$REPO" "$WORK" "$OUT" <<'PYEOF'
import json
import pathlib
import shutil
import subprocess
import sys

repo = pathlib.Path(sys.argv[1])
work = pathlib.Path(sys.argv[2])
out = pathlib.Path(sys.argv[3])
pkg = work / "erhai-device-support"
shutil.rmtree(pkg, ignore_errors=True)
pkg.mkdir(parents=True)

def copy_tree(src_root: pathlib.Path, dst_root: pathlib.Path):
    for entry in sorted(src_root.rglob("*")):
        if entry.is_dir() or "__pycache__" in entry.parts:
            continue
        rel = entry.relative_to(src_root)
        # Skip Ubuntu snap prompting-client drop-in and gunyahvm favorite autostart
        if "snap.prompting-client" in rel.as_posix() or "gunyahvm-favorite" in rel.as_posix():
            continue
        dst = dst_root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(entry, dst)
        dst.chmod(0o755 if entry.stat().st_mode & 0o100 else 0o644)

# Copy erhai-device-support tree
copy_tree(repo / "packaging/erhai-device-support/tree", pkg)

# Copy shared-charge extension/assets
if (repo / "packaging/shared-charge/usr").is_dir():
    copy_tree(repo / "packaging/shared-charge/usr", pkg / "usr")

# Copy shared-text-input (Fcitx 5 session integration, kimpanel, osk-tablet)
if (repo / "packaging/shared-text-input/usr").is_dir():
    copy_tree(repo / "packaging/shared-text-input/usr", pkg / "usr")

# Patch erhai-bt-address for Python 3.13 AF_BLUETOOTH 2-tuple bind compatibility
bt_script = pkg / "usr/sbin/erhai-bt-address"
if bt_script.is_file():
    bt_src = bt_script.read_text()
    old_bind = "        self.socket.bind((HCI_DEV_NONE, HCI_CHANNEL_CONTROL))"
    new_bind = (
        "        try:\n"
        "            self.socket.bind((HCI_DEV_NONE, HCI_CHANNEL_CONTROL))\n"
        "        except OSError:\n"
        "            import ctypes\n"
        "            libc = ctypes.CDLL(None, use_errno=True)\n"
        "            addr = struct.pack('<HHH', AF_BLUETOOTH, HCI_DEV_NONE, HCI_CHANNEL_CONTROL)\n"
        "            if libc.bind(self.socket.fileno(), addr, len(addr)) != 0:\n"
        "                err = ctypes.get_errno()\n"
        "                raise OSError(err, os.strerror(err))"
    )
    if old_bind in bt_src:
        bt_script.write_text(bt_src.replace(old_bind, new_bind, 1))

# Adapt GNOME Shell extensions for Debian 13 (GNOME Shell 48.7)
ext_root = pkg / "usr/share/gnome-shell/extensions"

def add_shell_version(meta_path: pathlib.Path, ver: str = "48"):
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    versions = meta.get("shell-version", [])
    if ver not in versions:
        meta["shell-version"] = [ver, *versions]
    meta_path.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")

def replace_once(path: pathlib.Path, old: str, new: str):
    src = path.read_text(encoding="utf-8")
    assert old in src, f"Expected snippet not found in {path}: {old!r}"
    path.write_text(src.replace(old, new, 1), encoding="utf-8")

# 2a. osk-tablet@tablet-linux: GNOME 48 metadata, _bottomDragAction, no affectsStruts, URL -> us-extended
osk_dir = ext_root / "osk-tablet@tablet-linux"
add_shell_version(osk_dir / "metadata.json", "48")
osk_js = osk_dir / "extension.js"
replace_once(
    osk_js,
    "    if ([Purpose.DIGITS, Purpose.NUMBER, Purpose.PHONE, Purpose.EMAIL, Purpose.URL].includes(purpose))",
    "    if ([Purpose.DIGITS, Purpose.NUMBER, Purpose.PHONE, Purpose.EMAIL].includes(purpose))",
)
replace_once(
    osk_js,
    "    manager._bottomDragGesture.enabled = true;",
    "    const drag = manager._bottomDragGesture ?? manager._bottomDragAction;\n"
    "    if (drag)\n"
    "        drag.enabled = true;",
)
replace_once(
    osk_js,
    "        Keyboard.prototype._animateShowComplete = function (...args) {\n"
    "            self._original.animateShowComplete.apply(this, args);\n"
    "            if (!this._tabletStrut) {\n"
    "                retrack(this, {affectsStruts: true});\n"
    "                this._tabletStrut = true;\n"
    "            }\n"
    "        };",
    "        Keyboard.prototype._animateShowComplete = function (...args) {\n"
    "            return self._original.animateShowComplete.apply(this, args);\n"
    "        };",
)

# 2b. charge-indicator@tablet-linux: GNOME 48 metadata
add_shell_version(ext_root / "charge-indicator@tablet-linux/metadata.json", "48")

# 2c. erhai-torch@erhai.local: GNOME 48 QuickSlider lacks menuButtonAccessibleName
replace_once(
    ext_root / "erhai-torch@erhai.local/extension.js",
    "        super._init({\n"
    "            iconName: this._icons.off,\n"
    "            menuButtonAccessibleName: 'Open torch menu',\n"
    "        });",
    "        const sliderParams = {iconName: this._icons.off};\n"
    "        if ('menuButtonAccessibleName' in QuickSlider.prototype)\n"
    "            sliderParams.menuButtonAccessibleName = 'Open torch menu';\n"
    "        super._init(sliderParams);\n"
    "        if (this._menuButton && !this._menuButton.accessible_name)\n"
    "            this._menuButton.accessible_name = 'Open torch menu';",
)

# Enable GNOME 48 compatible extensions and Mutter defaults on Debian 13 (no Ubuntu session mode)
schemas_dir = pkg / "usr/share/glib-2.0/schemas"
schemas_dir.mkdir(parents=True, exist_ok=True)
override = schemas_dir / "96_erhai-deb13-extensions.gschema.override"
override.write_text(
    "[org.gnome.shell]\n"
    "enabled-extensions = ['kimpanel@kde.org', 'charge-indicator@tablet-linux', 'erhai-torch@erhai.local']\n\n"
    "[org.gnome.mutter]\n"
    "experimental-features = ['scale-monitor-framebuffer', 'xwayland-native-scaling', 'variable-refresh-rate']\n"
)
override.chmod(0o644)

# Install switcher programs from switch/
sbin = pkg / "usr/sbin"
sbin.mkdir(parents=True, exist_ok=True)
for name in ("switch-common.sh", "erhai-switch", "erhai-switch-install-ubuntu-images"):
    dst = sbin / name
    shutil.copyfile(repo / "switch" / name, dst)
    dst.chmod(0o755)

# Copy DEBIAN scripts
debian = pkg / "DEBIAN"
debian.mkdir(parents=True, exist_ok=True)
for s in ("preinst", "postinst", "prerm", "postrm"):
    sp = repo / "packaging/erhai-device-support" / s
    if sp.exists():
        dp = debian / s
        content = sp.read_text()
        # Avoid failing if tuned-ppd service is absent on Debian 13
        content = content.replace("tuned-ppd.service", "power-profiles-daemon.service")
        dp.write_text(content)
        dp.chmod(0o755)

version = (repo / "packaging/VERSION").read_text().strip() + "+deb13"
installed_size = sum(p.stat().st_size for p in pkg.rglob("*") if p.is_file() and not p.is_symlink()) // 1024
ctrl = (repo / "packaging/erhai-device-support/control").read_text()
ctrl = (ctrl
        .replace("@VERSION@", version)
        .replace("@MAINTAINER@", "erhai-deb13-builder <builder@localhost>")
        .replace("@INSTALLED_SIZE@", str(installed_size))
        .replace("gnome-settings-daemon (= 50.0-1ubuntu1+piano3)", "gnome-settings-daemon (= 48.1-1+erhai1~deb13)")
        .replace("gnome-settings-daemon-common (= 50.0-1ubuntu1+piano3)", "gnome-settings-daemon-common (= 48.1-1+erhai1~deb13)")
        .replace("tuned-ppd (>= 2.25.1)", "power-profiles-daemon")
        .replace("@SELECTED_IMAGE@", "erhai-kernel-image-7.4.0-rc2-erhai-dev-ge87020348141-af979cf31"))
(debian / "control").write_text(ctrl)
for old_deb in out.glob("erhai-device-support_*_all.deb"):
    old_deb.unlink()
deb = out / f"erhai-device-support_{version}_all.deb"
for path in (pkg, *pkg.rglob("*")):
    if not path.is_symlink():
        path.chmod(0o755 if path.is_dir() or path.stat().st_mode & 0o111 else 0o644)
subprocess.run(["dpkg-deb", "--root-owner-group", "-Zxz", "--build", str(pkg), str(deb)], check=True)
print(f"Built {deb}")

# 3. Build Debian 13 erhai-settings
spkg = work / "erhai-settings"
shutil.rmtree(spkg, ignore_errors=True)
spkg.mkdir(parents=True)
copy_tree(repo / "packaging/erhai-settings/tree", spkg)
sdeb = spkg / "DEBIAN"
sdeb.mkdir(parents=True, exist_ok=True)
installed_size = sum(p.stat().st_size for p in spkg.rglob("*") if p.is_file() and not p.is_symlink()) // 1024
sctrl = f"""Package: erhai-settings
Version: {version}
Architecture: arm64
Maintainer: erhai-deb13-builder <builder@localhost>
Installed-Size: {installed_size}
Section: gnome
Priority: optional
Depends: gir1.2-mutter-16 (= 48.7-0+deb13u1+erhai1~deb13), libmutter-16-0 (= 48.7-0+deb13u1+erhai1~deb13), mutter-common (= 48.7-0+deb13u1+erhai1~deb13), mutter-common-bin (= 48.7-0+deb13u1+erhai1~deb13), gnome-shell (= 48.7-0+deb13u2+erhai1~deb13), gnome-shell-common (= 48.7-0+deb13u2+erhai1~deb13), gnome-control-center (= 1:48.4-1~deb13u1+erhai1~deb13), gnome-control-center-data (= 1:48.4-1~deb13u1+erhai1~deb13), gnome-settings-daemon (= 48.1-1+erhai1~deb13), gnome-settings-daemon-common (= 48.1-1+erhai1~deb13)
Description: Shared GNOME 48 Settings integration for the OnePlus Pad 2 Pro (Debian 13)
 Supplies the port author configuration and pins the patched Debian 13 GNOME 48 stack.
"""
(sdeb / "control").write_text(sctrl)
for old_deb in out.glob("erhai-settings_*_arm64.deb"):
    old_deb.unlink()
deb_settings = out / f"erhai-settings_{version}_arm64.deb"
for path in (spkg, *spkg.rglob("*")):
    if not path.is_symlink():
        path.chmod(0o755 if path.is_dir() or path.stat().st_mode & 0o111 else 0o644)
subprocess.run(["dpkg-deb", "--root-owner-group", "-Zxz", "--build", str(spkg), str(deb_settings)], check=True)
print(f"Built {deb_settings}")
PYEOF
