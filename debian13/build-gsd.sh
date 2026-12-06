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
    + "        gsize                    ambient_curve_n_points;\n"
    + "        gdouble                  ambient_curve_gamma;\n"
    + "        gboolean                 ambient_curve_gamma_pending;\n"
    + "        guint                    ambient_settle_id;\n",
    1,
)

# 3. Insert ambient_curve_target + ambient_curve_load before iio_proxy_changed
curve_helpers = r'''
#define AMBIENT_CURVE_FILENAME \
        "/usr/share/gnome-settings-daemon/ambient-brightness-curve"
#define AMBIENT_CURVE_MIN_POINTS 2
#define AMBIENT_CURVE_GAMMA_MIN 0.25
#define AMBIENT_CURVE_GAMMA_MAX 4.0
#define AMBIENT_SETTLE_INTERVAL_MS 200
#define AMBIENT_SETTLE_EPSILON 0.5

static gchar *
ambient_curve_gamma_path (void)
{
        return g_build_filename (g_get_user_state_dir (),
                                 "gsd-power",
                                 "ambient-curve-gamma",
                                 NULL);
}

static void
ambient_curve_gamma_load (GsdPowerManager *manager)
{
        g_autofree gchar *path = ambient_curve_gamma_path ();
        g_autofree gchar *contents = NULL;
        gchar *end = NULL;
        gdouble val;

        if (!g_file_get_contents (path, &contents, NULL, NULL))
                return;

        val = g_ascii_strtod (contents, &end);
        if (end == NULL || end == contents)
                goto invalid;
        while (g_ascii_isspace (*end))
                end++;
        if (*end != '\0' || !isfinite (val) ||
            val < AMBIENT_CURVE_GAMMA_MIN || val > AMBIENT_CURVE_GAMMA_MAX)
                goto invalid;

        manager->ambient_curve_gamma = val;
        return;

invalid:
        g_warning ("Invalid ambient brightness gamma in %s, resetting to 1.0", path);
}

static void
ambient_curve_gamma_save (GsdPowerManager *manager)
{
        g_autofree gchar *path = ambient_curve_gamma_path ();
        g_autofree gchar *dir = g_path_get_dirname (path);
        gchar buf[G_ASCII_DTOSTR_BUF_SIZE];
        g_autofree gchar *text = NULL;
        g_autoptr (GError) error = NULL;

        if (g_mkdir_with_parents (dir, 0700) != 0)
                return;

        g_ascii_dtostr (buf, sizeof (buf), manager->ambient_curve_gamma);
        text = g_strconcat (buf, "\n", NULL);
        if (!g_file_set_contents (path, text, -1, &error))
                g_warning ("Failed to save ambient brightness gamma to %s: %s",
                           path, error->message);
}

static gdouble
ambient_curve_compute_gamma (gdouble base_percent,
                             gdouble user_percent)
{
        gdouble b = CLAMP (base_percent / 100.0, 0.01, 0.99);
        gdouble u = CLAMP (user_percent / 100.0, 0.01, 0.99);

        return CLAMP (log (u) / log (b),
                      AMBIENT_CURVE_GAMMA_MIN,
                      AMBIENT_CURVE_GAMMA_MAX);
}

static gdouble
ambient_curve_apply_gamma (gdouble base_percent,
                           gdouble gamma)
{
        gdouble b = CLAMP (base_percent / 100.0, 0.0, 1.0);

        if (b <= 0.0)
                return 0.0;
        if (b >= 1.0)
                return 100.0;

        return CLAMP (pow (b, gamma) * 100.0, 0.0, 100.0);
}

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

static void
ambient_curve_record_gamma (GsdPowerManager *manager,
                            gint             brightness)
{
        gdouble base;

        if (manager->ambient_curve_n_points == 0 || brightness < 0)
                return;

        if (!manager->session_is_active)
                return;

        if (!g_settings_get_boolean (manager->settings, "ambient-enabled"))
                return;

        if (manager->ambient_last_absolute < 0.f) {
                manager->ambient_curve_gamma_pending = TRUE;
                return;
        }

        base = ambient_curve_target (manager, manager->ambient_last_absolute);
        manager->ambient_curve_gamma =
                ambient_curve_compute_gamma (base, (gdouble) brightness);
        manager->ambient_curve_gamma_pending = FALSE;
        manager->ambient_accumulator = brightness;
        manager->ambient_last_time = g_get_monotonic_time ();
        g_clear_handle_id (&manager->ambient_settle_id, g_source_remove);
        ambient_curve_gamma_save (manager);
}

static gboolean
ambient_settle_cb (gpointer user_data)
{
        GsdPowerManager *manager = GSD_POWER_MANAGER (user_data);

        manager->ambient_settle_id = 0;
        iio_proxy_changed (manager);
        return G_SOURCE_REMOVE;
}

'''

iio_marker = "static void\niio_proxy_changed (GsdPowerManager *manager)\n"
assert iio_marker in src
src = src.replace(iio_marker, curve_helpers + iio_marker, 1)

# 4. Update iio_proxy_changed body (guards, ambient-zero, curve mode, settle timer)
old_iio_head = """        /* no display hardware */
        if (!manager->backlight)
                return;

        /* disabled */
        if (!g_settings_get_boolean (manager->settings, "ambient-enabled"))
                return;"""

new_iio_head = """        /* no display hardware, proxy vanished, or idle-dimmed */
        if (!manager->backlight || manager->iio_proxy == NULL ||
            manager->pre_dim_brightness >= 0) {
                g_clear_handle_id (&manager->ambient_settle_id, g_source_remove);
                return;
        }

        /* disabled */
        if (!g_settings_get_boolean (manager->settings, "ambient-enabled")) {
                g_clear_handle_id (&manager->ambient_settle_id, g_source_remove);
                return;
        }"""

assert old_iio_head in src, "old_iio_head block not found"
src = src.replace(old_iio_head, new_iio_head, 1)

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
                gdouble base = ambient_curve_target (manager, manager->ambient_last_absolute);

                if (manager->ambient_curve_gamma_pending) {
                        manager->ambient_curve_gamma =
                                ambient_curve_compute_gamma (base, manager->ambient_percentage_old);
                        manager->ambient_curve_gamma_pending = FALSE;
                        manager->ambient_accumulator = manager->ambient_percentage_old;
                        ambient_curve_gamma_save (manager);
                }

                brightness = ambient_curve_apply_gamma (base, manager->ambient_curve_gamma);
                if (manager->ambient_accumulator < 0.f)
                        manager->ambient_accumulator = brightness;
        } else {
                brightness = manager->ambient_last_absolute * 100.f / manager->ambient_norm_value;
                brightness = MIN (brightness, 100.f);
                brightness = MAX (brightness, 0.f);
        }"""

assert old_ewma in src, "old_ewma block not found"
src = src.replace(old_ewma, new_ewma, 1)

old_apply = """        manager->ambient_accumulator = (alpha * brightness) +
                (1.0 - alpha) * manager->ambient_accumulator;

        /* no valid readings yet */
        if (manager->ambient_accumulator < 0.f)
                goto out;

        /* set new value */
        g_debug ("Setting brightness from ambient %.1f%%",
                 manager->ambient_accumulator);
        pc = manager->ambient_accumulator;

        if (manager->backlight)
                gsd_backlight_set_brightness_async (manager->backlight, pc, NULL, NULL, NULL);"""

new_apply = """        manager->ambient_accumulator = (alpha * brightness) +
                (1.0 - alpha) * manager->ambient_accumulator;

        /* no valid readings yet */
        if (manager->ambient_accumulator < 0.f)
                goto out;

        if (manager->ambient_curve_n_points > 0) {
                if (fabs (manager->ambient_accumulator - brightness) < AMBIENT_SETTLE_EPSILON) {
                        manager->ambient_accumulator = brightness;
                        g_clear_handle_id (&manager->ambient_settle_id, g_source_remove);
                } else if (manager->ambient_settle_id == 0) {
                        manager->ambient_settle_id =
                                g_timeout_add (AMBIENT_SETTLE_INTERVAL_MS,
                                               ambient_settle_cb,
                                               manager);
                }
        }

        /* set new value */
        g_debug ("Setting brightness from ambient %.1f%%",
                 manager->ambient_accumulator);
        pc = (gint) lround (manager->ambient_accumulator);

        if (manager->backlight && pc != (gint) manager->ambient_percentage_old)
                gsd_backlight_set_brightness_async (manager->backlight, pc, NULL, NULL, NULL);"""

assert old_apply in src, "old_apply block not found"
src = src.replace(old_apply, new_apply, 1)

# 4b. Clear settle timer on release or proxy vanish
old_claim = """        if (active)
                g_signal_connect (manager->iio_proxy, "g-properties-changed",
                                  G_CALLBACK (iio_proxy_changed_cb), manager);"""
new_claim = """        if (!active)
                g_clear_handle_id (&manager->ambient_settle_id, g_source_remove);

        if (active)
                g_signal_connect (manager->iio_proxy, "g-properties-changed",
                                  G_CALLBACK (iio_proxy_changed_cb), manager);"""
assert old_claim in src, "old_claim block not found"
src = src.replace(old_claim, new_claim, 1)

old_vanish = """        GsdPowerManager *manager = GSD_POWER_MANAGER (user_data);
        g_clear_object (&manager->iio_proxy);"""
new_vanish = """        GsdPowerManager *manager = GSD_POWER_MANAGER (user_data);
        g_clear_handle_id (&manager->ambient_settle_id, g_source_remove);
        g_clear_object (&manager->iio_proxy);"""
assert old_vanish in src, "old_vanish block not found"
src = src.replace(old_vanish, new_vanish, 1)

# 5. Record manual brightness gamma on slider / key adjustments
old_step_cb = """        /* ambient brightness no longer valid */
        manager->ambient_percentage_old = brightness;
        manager->ambient_norm_required = TRUE;"""
new_step_cb = old_step_cb + "\n        ambient_curve_record_gamma (manager, brightness);"
assert old_step_cb in src, "old_step_cb block not found"
src = src.replace(old_step_cb, new_step_cb, 1)

old_set_cb = """        if (brightness >= 0) {
                manager->ambient_percentage_old = brightness;
                manager->ambient_norm_required = TRUE;
        }"""
new_set_cb = """        if (brightness >= 0) {
                manager->ambient_percentage_old = brightness;
                manager->ambient_norm_required = TRUE;
                ambient_curve_record_gamma (manager, brightness);
        }"""
assert old_set_cb in src, "old_set_cb block not found"
src = src.replace(old_set_cb, new_set_cb, 1)

# 6. Load curve + gamma at startup and free at shutdown
old_start = "        manager->ambient_last_time = 0;\n"
assert old_start in src
src = src.replace(
    old_start,
    old_start
    + "        manager->ambient_curve_gamma = 1.0;\n"
    + "        manager->ambient_curve_gamma_pending = FALSE;\n"
    + "        manager->ambient_settle_id = 0;\n"
    + "        ambient_curve_load (manager);\n"
    + "        if (manager->ambient_curve_n_points > 0)\n"
    + "                ambient_curve_gamma_load (manager);\n",
    1,
)

old_stop = '        g_debug ("Stopping power manager");\n'
assert old_stop in src
src = src.replace(
    old_stop,
    old_stop
    + "\n        g_clear_handle_id (&manager->ambient_settle_id, g_source_remove);\n"
    + "        g_clear_pointer (&manager->ambient_curve_levels, g_free);\n"
    + "        g_clear_pointer (&manager->ambient_curve_targets, g_free);\n"
    + "        manager->ambient_curve_n_points = 0;\n"
    + "        manager->ambient_curve_gamma = 1.0;\n"
    + "        manager->ambient_curve_gamma_pending = FALSE;\n",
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
