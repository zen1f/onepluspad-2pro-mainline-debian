#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build Debian 13 (trixie) gnome-settings-daemon 48.1 arm64 with all 4 tablet patches:
#   - power-button-lock.patch (upstream/ubuntu patch applies cleanly)
#   - test-inhibition-order.patch (applies cleanly)
#   - ambient-zero + ambient-absolute-curve (ported to GSD 48.1)
set -euo pipefail

WORK=/build/gnome48-build/gsd
OUT=/out/gnome48
REPO=/repo
PATCH_DIR="$REPO/packaging/shared-gnome/shared/ubuntu/gnome-settings-daemon"

mkdir -p "$WORK" "$OUT"

if ls "$OUT"/gnome-settings-daemon_48.1*+erhai1~deb13_arm64.deb >/dev/null 2>&1; then
    echo "[cached] gnome-settings-daemon 48.1+erhai1~deb13 already built"
    exit 0
fi

apt-get update -qq
apt-get build-dep -y --no-install-recommends gnome-settings-daemon

rm -rf "$WORK"/*
if [[ -d /build/gnome48-src/gnome-settings-daemon-48.1 ]]; then
    SRC="$WORK/gnome-settings-daemon-48.1"
    cp -a /build/gnome48-src/gnome-settings-daemon-48.1 "$SRC"
else
    (cd "$WORK" && apt-get source gnome-settings-daemon)
    SRC=$(find "$WORK" -maxdepth 1 -mindepth 1 -type d -name 'gnome-settings-daemon-*' | head -n 1)
fi
cd "$SRC"

patch --batch -p1 -i "$PATCH_DIR/power-button-lock.patch"
patch --batch -p1 -i "$PATCH_DIR/test-inhibition-order.patch"

# Port ambient-zero + ambient-absolute-curve to GSD 48.1 gsd-power-manager.c
python3 - <<'PYEOF'
from pathlib import Path

p = Path("plugins/power/gsd-power-manager.c")
src = p.read_text()

# 1. Include <math.h>
assert '#include "config.h"\n' in src
if '#include <math.h>' not in src:
    src = src.replace('#include "config.h"\n', '#include "config.h"\n#include <math.h>\n', 1)

# 2. Curve defines + struct fields
target_struct = "        gint64                   ambient_last_time;\n"
assert target_struct in src
src = src.replace(
    target_struct,
    target_struct
    + "        gdouble                 *ambient_curve_levels;\n"
    + "        gdouble                 *ambient_curve_targets;\n"
    + "        gsize                    ambient_curve_n_points;\n",
    1,
)

# 3. Insert ambient_curve_target + ambient_curve_load before iio_proxy_changed
curve_helpers = r'''
#define AMBIENT_CURVE_FILENAME \
        "/usr/share/gnome-settings-daemon/ambient-brightness-curve"
#define AMBIENT_CURVE_MIN_POINTS 2

static gdouble
ambient_curve_target (GsdPowerManager *manager,
                      gdouble          lux)
{
        gsize i;

        if (lux <= manager->ambient_curve_levels[0])
                return manager->ambient_curve_targets[0];

        for (i = 1; i < manager->ambient_curve_n_points; i++) {
                gdouble span;

                if (lux >= manager->ambient_curve_levels[i])
                        continue;

                span = manager->ambient_curve_levels[i] -
                       manager->ambient_curve_levels[i - 1];
                if (span <= 0.f)
                        return manager->ambient_curve_targets[i];

                return manager->ambient_curve_targets[i - 1] +
                        ((lux - manager->ambient_curve_levels[i - 1]) / span) *
                        (manager->ambient_curve_targets[i] -
                         manager->ambient_curve_targets[i - 1]);
        }

        return manager->ambient_curve_targets[manager->ambient_curve_n_points - 1];
}

static void
ambient_curve_load (GsdPowerManager *manager)
{
        g_autofree gchar *contents = NULL;
        g_auto (GStrv) lines = NULL;
        GArray *levels, *targets;
        gsize i, n;

        if (!g_file_get_contents (AMBIENT_CURVE_FILENAME, &contents, NULL, NULL))
                return;

        levels = g_array_sized_new (FALSE, FALSE, sizeof (gdouble), 16);
        targets = g_array_sized_new (FALSE, FALSE, sizeof (gdouble), 16);
        lines = g_strsplit (contents, "\n", 0);

        for (i = 0; lines[i] != NULL; i++) {
                const gchar *line = lines[i];
                gchar *comment, *end = NULL, *end2 = NULL;
                gdouble lux, percent;

                comment = strchr (line, '#');
                if (comment != NULL)
                        *comment = '\0';
                if (line[strspn (line, " \t\r")] == '\0')
                        continue;

                lux = g_ascii_strtod (line, &end);
                if (end == NULL || end == line)
                        goto invalid;
                while (g_ascii_isspace (*end))
                        end++;
                percent = g_ascii_strtod (end, &end2);
                if (end2 == NULL || end2 == end)
                        goto invalid;
                while (g_ascii_isspace (*end2))
                        end2++;
                if (*end2 != '\0' ||
                    !isfinite (lux) || !isfinite (percent) ||
                    lux < 0.f || percent < 0.f || percent > 100.f ||
                    (levels->len > 0 &&
                     lux <= g_array_index (levels, gdouble, levels->len - 1)))
                        goto invalid;

                g_array_append_val (levels, lux);
                g_array_append_val (targets, percent);
                continue;

invalid:
                g_warning ("Invalid line in %s, using stock ambient brightness",
                           AMBIENT_CURVE_FILENAME);
                g_array_free (levels, TRUE);
                g_array_free (targets, TRUE);
                return;
        }

        n = levels->len;
        if (n < AMBIENT_CURVE_MIN_POINTS) {
                g_warning ("Too few points in %s, using stock ambient brightness",
                           AMBIENT_CURVE_FILENAME);
                g_array_free (levels, TRUE);
                g_array_free (targets, TRUE);
                return;
        }

        manager->ambient_curve_levels =
                (gdouble *) g_array_free (levels, FALSE);
        manager->ambient_curve_targets =
                (gdouble *) g_array_free (targets, FALSE);
        manager->ambient_curve_n_points = n;
}

'''

iio_marker = "static void\niio_proxy_changed (GsdPowerManager *manager)\n"
assert iio_marker in src
src = src.replace(iio_marker, curve_helpers + iio_marker, 1)

# 4. Update iio_proxy_changed body (ambient-zero + curve mode)
old_als = """        val_als = g_dbus_proxy_get_cached_property (manager->iio_proxy, "LightLevel");
        if (val_als == NULL || g_variant_get_double (val_als) == 0.0)
                goto out;
        manager->ambient_last_absolute = g_variant_get_double (val_als);
        g_debug ("Read last absolute light level: %f", manager->ambient_last_absolute);

        /* the user has asked to renormalize */
        if (manager->ambient_norm_required) {"""

new_als = """        val_als = g_dbus_proxy_get_cached_property (manager->iio_proxy, "LightLevel");
        if (val_als == NULL)
                goto out;
        manager->ambient_last_absolute = g_variant_get_double (val_als);
        if (!isfinite (manager->ambient_last_absolute) || manager->ambient_last_absolute < 0.f)
                goto out;
        if (manager->ambient_curve_n_points == 0 &&
            manager->ambient_norm_required && manager->ambient_last_absolute == 0.f)
                goto out;
        g_debug ("Read last absolute light level: %f", manager->ambient_last_absolute);

        /* the user has asked to renormalize */
        if (manager->ambient_curve_n_points == 0 &&
            manager->ambient_norm_required) {"""

assert old_als in src, "old_als block not found"
src = src.replace(old_als, new_als, 1)

old_ewma = """        /* calculate exponential weighted moving average */
        brightness = manager->ambient_last_absolute * 100.f / manager->ambient_norm_value;
        brightness = MIN (brightness, 100.f);
        brightness = MAX (brightness, 0.f);"""

new_ewma = """        /* calculate exponential weighted moving average */
        if (manager->ambient_curve_n_points > 0) {
                brightness = ambient_curve_target (manager, manager->ambient_last_absolute);
                if (manager->ambient_accumulator < 0.f)
                        manager->ambient_accumulator = brightness;
        } else {
                brightness = manager->ambient_last_absolute * 100.f / manager->ambient_norm_value;
                brightness = MIN (brightness, 100.f);
                brightness = MAX (brightness, 0.f);
        }"""

assert old_ewma in src, "old_ewma block not found"
src = src.replace(old_ewma, new_ewma, 1)

# 5. Load curve at startup and free at shutdown
old_start = "        manager->ambient_last_time = 0;\n"
assert old_start in src
src = src.replace(old_start, old_start + "        ambient_curve_load (manager);\n", 1)

old_stop = '        g_debug ("Stopping power manager");\n'
assert old_stop in src
src = src.replace(
    old_stop,
    old_stop
    + "\n        g_clear_pointer (&manager->ambient_curve_levels, g_free);\n"
    + "        g_clear_pointer (&manager->ambient_curve_targets, g_free);\n"
    + "        manager->ambient_curve_n_points = 0;\n",
    1,
)

p.write_text(src)

# Prepend changelog
cl = Path("debian/changelog")
entry = (
    "gnome-settings-daemon (48.1-1+erhai1~deb13) trixie; urgency=medium\n\n"
    "  * Apply power-button-lock, test-inhibition-order, ambient-zero, and ambient-absolute-curve patches for Debian 13.\n\n"
    " -- erhai-deb13-builder <builder@localhost>  Wed, 02 Dec 2026 00:00:00 +0000\n\n"
)
cl.write_text(entry + cl.read_text())
PYEOF

export DEB_BUILD_OPTIONS="nocheck parallel=$(nproc)"
export DPKG_DEB_THREADS_MAX="$(nproc)"
dpkg-buildpackage -b -us -uc -j"$(nproc)"

cp -v "$WORK"/*.deb "$OUT/"
echo "Built gnome-settings-daemon 48.1+erhai1~deb13 packages in $OUT"
