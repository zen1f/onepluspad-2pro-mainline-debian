#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build Debian 13 (trixie) gnome-shell 48.7 arm64 with all applicable tablet patches:
#   - external-touch-output.patch
#   - lock-reply-when-shown.patch
#   - osk-null-event-actor.patch
#   - screenshield-lock-before-sleep (ported to GNOME Shell 48.7)
# (Note: brightnessManager.js patches are GNOME 49/50-specific; GNOME 48 handles backlight in GSD.)
set -euo pipefail

WORK=/build/gnome48-build/gnome-shell
OUT=/out/gnome48
REPO=/repo
PATCH_DIR="$REPO/packaging/shared-gnome/shared/ubuntu/gnome-shell"

mkdir -p "$WORK" "$OUT"

if ls "$OUT"/gnome-shell_48.7*+erhai1~deb13_arm64.deb >/dev/null 2>&1; then
    echo "[cached] gnome-shell 48.7+erhai1~deb13 already built"
    exit 0
fi

apt-get update -qq
apt-get build-dep -y --no-install-recommends gnome-shell

# Install our patched mutter debs if already built so shlibdeps match
if ls "$OUT"/libmutter-16-0_48.7*+erhai1~deb13_arm64.deb >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends --allow-downgrades \
        "$OUT"/mutter_48.7*+erhai1~deb13_arm64.deb \
        "$OUT"/mutter-common_48.7*+erhai1~deb13_all.deb \
        "$OUT"/mutter-common-bin_48.7*+erhai1~deb13_arm64.deb \
        "$OUT"/libmutter-16-0_48.7*+erhai1~deb13_arm64.deb \
        "$OUT"/libmutter-16-dev_48.7*+erhai1~deb13_arm64.deb \
        "$OUT"/gir1.2-mutter-16_48.7*+erhai1~deb13_arm64.deb \
        "$OUT"/libmutter-test-16_48.7*+erhai1~deb13_arm64.deb \
        "$OUT"/mutter-16-tests_48.7*+erhai1~deb13_arm64.deb
fi

rm -rf "$WORK"/*
if [[ -d /build/gnome48-src/gnome-shell-48.7 ]]; then
    SRC="$WORK/gnome-shell-48.7"
    cp -a /build/gnome48-src/gnome-shell-48.7 "$SRC"
else
    (cd "$WORK" && apt-get source gnome-shell)
    SRC=$(find "$WORK" -maxdepth 1 -mindepth 1 -type d -name 'gnome-shell-*' | head -n 1)
fi
cd "$SRC"

for p in external-touch-output.patch lock-reply-when-shown.patch osk-null-event-actor.patch; do
    patch --batch -F3 -p1 -i "$PATCH_DIR/$p"
done

# Port screenshield-lock-before-sleep to GNOME Shell 48.7 js/ui/screenShield.js
python3 - <<'PYEOF'
from pathlib import Path

p = Path("js/ui/screenShield.js")
src = p.read_text()

# 1. Add _fadeTimeoutId field
old_field = "        this._lockTimeoutId = 0;\n"
assert old_field in src
src = src.replace(old_field, old_field + "        this._fadeTimeoutId = 0;\n", 1)

# 2. Replace _prepareForSleep body with _lockForSleep()
old_pfs = """    _prepareForSleep(loginManager, aboutToSuspend) {
        if (aboutToSuspend) {
            if (this._settings.get_boolean(LOCK_ENABLED_KEY))
                this.lock(true);
        } else {
            this._wakeUpScreen();
        }
    }"""

new_pfs = """    _prepareForSleep(loginManager, aboutToSuspend) {
        if (aboutToSuspend) {
            this._dialog?.cancel();
            if (this._settings.get_boolean(LOCK_ENABLED_KEY))
                this._lockForSleep();
        } else {
            this._wakeUpScreen();
        }
    }

    _lockForSleep() {
        this.lock(false);
        if (this._lockScreenState === MessageTray.State.HIDDEN || this._isActive)
            return;

        if (this._fadeTimeoutId) {
            GLib.source_remove(this._fadeTimeoutId);
            this._fadeTimeoutId = 0;
        }

        if (this.lockScreenShown) {
            this._activateFade(this._shortLightbox, 0);
            this._setActive(true);
        } else {
            this._lockDialogGroup.remove_all_transitions();
            this._lockDialogGroup.translation_y = 0;
            this._lockScreenShown({fadeToBlack: true, animateFade: false});
        }
    }"""

assert old_pfs in src, "old _prepareForSleep not found"
src = src.replace(old_pfs, new_pfs, 1)

# 3. Track _fadeTimeoutId in _lockScreenShown
old_fade = """            let id = GLib.timeout_add(GLib.PRIORITY_DEFAULT, MANUAL_FADE_TIME, () => {
                this._activateFade(this._shortLightbox, MANUAL_FADE_TIME);
                return GLib.SOURCE_REMOVE;
            });
            GLib.Source.set_name_by_id(id, '[gnome-shell] this._activateFade');"""

new_fade = """            this._fadeTimeoutId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, MANUAL_FADE_TIME, () => {
                this._fadeTimeoutId = 0;
                this._activateFade(this._shortLightbox, MANUAL_FADE_TIME);
                return GLib.SOURCE_REMOVE;
            });
            GLib.Source.set_name_by_id(this._fadeTimeoutId, '[gnome-shell] this._activateFade');"""

assert old_fade in src, "old fade timeout block not found"
src = src.replace(old_fade, new_fade, 1)

# 4. Clear _fadeTimeoutId on deactivate / unlock
old_clear = """        if (this._lockTimeoutId !== 0) {
            GLib.source_remove(this._lockTimeoutId);
            this._lockTimeoutId = 0;
        }"""

new_clear = """        if (this._lockTimeoutId !== 0) {
            GLib.source_remove(this._lockTimeoutId);
            this._lockTimeoutId = 0;
        }

        if (this._fadeTimeoutId !== 0) {
            GLib.source_remove(this._fadeTimeoutId);
            this._fadeTimeoutId = 0;
        }"""

assert old_clear in src, "old _lockTimeoutId clear block not found"
src = src.replace(old_clear, new_clear, 1)

p.write_text(src)

cl = Path("debian/changelog")
entry = (
    "gnome-shell (48.7-0+deb13u2+erhai1~deb13) trixie; urgency=medium\n\n"
    "  * Apply external-touch-output, lock-reply-when-shown, osk-null-event-actor, and screenshield-lock-before-sleep patches for Debian 13.\n\n"
    " -- erhai-deb13-builder <builder@localhost>  Wed, 02 Dec 2026 00:00:00 +0000\n\n"
)
cl.write_text(entry + cl.read_text())
PYEOF

export DEB_BUILD_OPTIONS="nocheck noautodbgsym parallel=$(nproc)"
export DPKG_DEB_THREADS_MAX="$(nproc)"
dpkg-buildpackage -nc -b -us -uc -j"$(nproc)"

cp -v "$WORK"/*.deb "$OUT/"
echo "Built gnome-shell 48.7+erhai1~deb13 packages in $OUT"
