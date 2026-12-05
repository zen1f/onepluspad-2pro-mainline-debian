#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Build Debian 13 (trixie) gnome-control-center 48.4 arm64 with ported tablet patches:
#   - about-author (ported to GNOME 48 cc-about-page.ui + cc-about-page.c)
#   - power-button-lock (ported to GNOME 48 cc-power-panel.c)
set -euo pipefail

WORK=/build/gnome48-build/gcc
OUT=/out/gnome48
REPO=/repo

mkdir -p "$WORK" "$OUT"

if ls "$OUT"/gnome-control-center_48.4*+erhai1~deb13_arm64.deb >/dev/null 2>&1; then
    echo "[cached] gnome-control-center 48.4+erhai1~deb13 already built"
    exit 0
fi

apt-get update -qq
apt-get build-dep -y --no-install-recommends gnome-control-center

# Install our patched gnome-settings-daemon-dev so GSD_POWER_BUTTON_ACTION_LOCK is available
apt-get install -y --no-install-recommends --allow-downgrades \
    "$OUT"/gnome-settings-daemon-common_48.1*+erhai1~deb13_all.deb \
    "$OUT"/gnome-settings-daemon_48.1*+erhai1~deb13_arm64.deb \
    "$OUT"/gnome-settings-daemon-dev_48.1*+erhai1~deb13_arm64.deb

rm -rf "$WORK"/*
if [[ -d /build/gnome48-src/gnome-control-center-48.4 ]]; then
    SRC="$WORK/gnome-control-center-48.4"
    cp -a /build/gnome48-src/gnome-control-center-48.4 "$SRC"
else
    (cd "$WORK" && apt-get source gnome-control-center)
    SRC=$(find "$WORK" -maxdepth 1 -mindepth 1 -type d -name 'gnome-control-center-*' | head -n 1)
fi
cd "$SRC"

python3 - <<'PYEOF'
from pathlib import Path

# 1. Port about-author to cc-about-page.ui (XML) + cc-about-page.c
ui_path = Path("panels/system/about/cc-about-page.ui")
ui = ui_path.read_text()
old_ui_tail = """                <!-- System Details -->
                <child>
                  <object class="CcListRow">
                    <property name="title" translatable="yes">_System Details</property>
                    <property name="show-arrow">True</property>
                    <signal name="activated" handler="cc_about_page_open_system_details" swapped="yes"/>
                  </object>
                </child>

              </object>
            </child>"""

new_ui_tail = """                <!-- System Details -->
                <child>
                  <object class="CcListRow">
                    <property name="title" translatable="yes">_System Details</property>
                    <property name="show-arrow">True</property>
                    <signal name="activated" handler="cc_about_page_open_system_details" swapped="yes"/>
                  </object>
                </child>

              </object>
            </child>

            <child>
              <object class="AdwPreferencesGroup" id="author_group">
                <property name="visible">False</property>
                <child>
                  <object class="AdwActionRow" id="author_row">
                    <property name="activatable">True</property>
                    <signal name="activated" handler="on_author_row_activated_cb" swapped="yes"/>
                    <child type="suffix">
                      <object class="GtkImage">
                        <property name="valign">center</property>
                        <property name="icon-name">adw-external-link-symbolic</property>
                      </object>
                    </child>
                  </object>
                </child>
              </object>
            </child>"""

assert old_ui_tail in ui, "cc-about-page.ui tail not found"
ui_path.write_text(ui.replace(old_ui_tail, new_ui_tail, 1))

c_path = Path("panels/system/about/cc-about-page.c")
c_src = c_path.read_text()

old_fields = "  AdwActionRow    *processor_row;\n"
assert old_fields in c_src
c_src = c_src.replace(
    old_fields,
    old_fields
    + "  AdwPreferencesGroup *author_group;\n"
    + "  AdwActionRow    *author_row;\n"
    + "  char            *author_uri;\n",
    1,
)

author_funcs = """static void
on_author_row_activated_cb (CcAboutPage *self)
{
  if (self->author_uri != NULL)
    g_app_info_launch_default_for_uri (self->author_uri, NULL, NULL);
}

static void
setup_author_group (CcAboutPage *self)
{
  const char * const *languages = g_get_language_names ();
  g_autoptr(GKeyFile) config = g_key_file_new ();
  g_autofree char *name = NULL;
  g_autofree char *uri = NULL;

  if (!g_key_file_load_from_file (config, "/usr/share/gnome-control-center/port-author.ini",
                                  G_KEY_FILE_NONE, NULL))
    return;
  name = g_key_file_get_string (config, "Author", "Name", NULL);
  uri = g_key_file_get_string (config, "Author", "URL", NULL);
  if (name == NULL || *name == '\\0' || uri == NULL || !g_str_has_prefix (uri, "https://"))
    return;
  self->author_uri = g_steal_pointer (&uri);
  adw_preferences_row_set_title (ADW_PREFERENCES_ROW (self->author_row), name);
  adw_action_row_set_subtitle (self->author_row, self->author_uri);
  gtk_widget_set_visible (GTK_WIDGET (self->author_group), TRUE);
  adw_preferences_group_set_title (self->author_group,
                                   g_str_has_prefix (languages[0], "zh") ? "作者" : "Author");
}

"""

old_dispose = "static void\ncc_about_page_dispose (GObject *object)\n{\n  CcAboutPage *self = CC_ABOUT_PAGE (object);\n"
assert old_dispose in c_src
c_src = c_src.replace(
    old_dispose,
    author_funcs + old_dispose + "\n  g_clear_pointer (&self->author_uri, g_free);\n",
    1,
)

old_bind = "  gtk_widget_class_bind_template_child (widget_class, CcAboutPage, processor_row);\n"
assert old_bind in c_src
c_src = c_src.replace(
    old_bind,
    old_bind
    + "  gtk_widget_class_bind_template_child (widget_class, CcAboutPage, author_group);\n"
    + "  gtk_widget_class_bind_template_child (widget_class, CcAboutPage, author_row);\n",
    1,
)

old_cb = "  gtk_widget_class_bind_template_callback (widget_class, cc_about_page_open_system_details);\n"
assert old_cb in c_src
c_src = c_src.replace(
    old_cb,
    old_cb + "  gtk_widget_class_bind_template_callback (widget_class, on_author_row_activated_cb);\n",
    1,
)

old_init = "  about_page_setup_overview (self);\n"
assert old_init in c_src
c_src = c_src.replace(old_init, old_init + "  setup_author_group (self);\n", 1)
c_path.write_text(c_src)

# 2. Port power-button-lock to panels/power/cc-power-panel.c
pp_path = Path("panels/power/cc-power-panel.c")
pp = pp_path.read_text()

old_actions = '    { N_("Nothing"), GSD_POWER_BUTTON_ACTION_NOTHING }\n'
new_actions = '    { N_("Nothing"), GSD_POWER_BUTTON_ACTION_NOTHING },\n    { N_("Lock Screen"), GSD_POWER_BUTTON_ACTION_LOCK }\n'
assert old_actions in pp
pp = pp.replace(old_actions, new_actions, 1)

old_chassis = """  if ((can_hibernate || can_suspend) &&
      g_strcmp0 (self->chassis_type, "vm") != 0 &&
      g_strcmp0 (self->chassis_type, "tablet") != 0 &&
      g_strcmp0 (self->chassis_type, "handset") != 0)"""
new_chassis = """  if ((can_hibernate || can_suspend) &&
      g_strcmp0 (self->chassis_type, "vm") != 0)"""
assert old_chassis in pp
pp = pp.replace(old_chassis, new_chassis, 1)
pp_path.write_text(pp)

cl = Path("debian/changelog")
entry = (
    "gnome-control-center (1:48.4-1~deb13u1+erhai1~deb13) trixie; urgency=medium\n\n"
    "  * Apply about-author and power-button-lock patches for Debian 13.\n\n"
    " -- erhai-deb13-builder <builder@localhost>  Wed, 02 Dec 2026 00:00:00 +0000\n\n"
)
cl.write_text(entry + cl.read_text())
PYEOF

export DEB_BUILD_OPTIONS="nocheck parallel=$(nproc)"
export DPKG_DEB_THREADS_MAX="$(nproc)"
dpkg-buildpackage -b -us -uc -j"$(nproc)"

cp -v "$WORK"/*.deb "$OUT/"
echo "Built gnome-control-center 48.4+erhai1~deb13 packages in $OUT"
