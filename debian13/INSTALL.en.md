# Debian 13 (trixie) Installation & Troubleshooting Guide

[中文](INSTALL.md)

---

This guide documents the complete installation of Debian 13 (trixie, arm64, GNOME 48) on the OnePlus Pad 2 Pro (OPD2413 / `erhai`) starting from **stock Android with KernelSU only**, together with every issue encountered on a macOS host and on-device testing and how each was resolved.

> **Prerequisites**
> - Device: 512 GB OPD2413 (`erhai`), unlocked bootloader, active slot **A**, stock ColorOS firmware in `packaging/installation.json` (C.34 / C.35).
> - Android has **USB Debugging** enabled, **KernelSU** installed, and **Shell (ADB)** granted root in KernelSU Superuser.
> - **First-time partitioning wipes all Android data.** Back up personal files beforehand.
> - `debian13-v1.0.2-1-rootfs.squashfs` and `manifest.json` downloaded from this repository's Releases into the same directory (or built locally into `out/debian13/` using `debian13/` scripts).

---

### 1. First-Time Partitioning (Skip if `linux_rootfs` / `linux_data` Already Exist)

#### 1.1 Prepare Official Release Setup Images

First-time partitioning runs from a temporary RAM desktop. The official `setup-boot.img` hardcodes the SHA256 of the matching official Ubuntu `rootfs.squashfs` in its kernel cmdline, so **the temporary RAM desktop must serve the matching official `rootfs.squashfs`** (used only to partition, never written to storage). The Debian 13 `rootfs.squashfs` is installed in Section 3.

Download the matching release assets into `out/setup-ram/`:
- `ubuntu-pad2pro-<version>-setup-boot.img`
- `ubuntu-pad2pro-<version>-rootfs.squashfs.part*` and `SHA256SUMS`
- `erhai-switch-<version>.zip` (or build locally with `python3 tools/package-switch.py`)

In Terminal 1, assemble, verify, and serve over HTTP (keep running):

```bash
cd out/setup-ram
cat ubuntu-pad2pro-*-rootfs.squashfs.part* > rootfs.squashfs
shasum -a 256 rootfs.squashfs   # verify against SHA256SUMS
ln -sf "$PWD/../../tools/prepare-dualboot.py" prepare-dualboot.py
python3 -m http.server 8088 --bind 0.0.0.0
```

#### 1.2 Check Device, Back Up Stock Boot Triplet, and Boot RAM Desktop

In Terminal 2 (repository root):

```bash
set -e
adb devices   # note your serial number
export device_serial=<DEVICE_SERIAL>
device_backup="$PWD/out/device-backup-$device_serial"

# Verify model, firmware fingerprint, and active slot A
python3 tools/install.py --serial "$device_serial" --work out/device-check --phase check-device

# Back up stock boot / init_boot / vendor_boot (keep private and safe)
mkdir -p "$device_backup"
for part in boot init_boot vendor_boot; do
  adb -s "$device_serial" exec-out su -c "cat /dev/block/by-name/${part}_a" > "$device_backup/$part.img"
done

# Inject ephemeral SSH public key and boot temporarily (flashes nothing)
adb -s "$device_serial" reboot bootloader
ssh-keygen -t ed25519 -f "$device_backup/setup-ssh" -N ''
python3 tools/authorize-setup-ssh.py \
  out/setup-ram/ubuntu-pad2pro-*-setup-boot.img \
  "$device_backup/setup-ssh.pub" \
  "$device_backup/setup-boot.img"
fastboot -s "$device_serial" boot "$device_backup/setup-boot.img"
```

#### 1.3 Configure USB Network and Partition

1. Once the tablet exposes its USB CDC-NCM interface, assign `192.168.77.10/24` on macOS if DHCP did not assign it automatically:
   ```bash
   networksetup -listallhardwareports
   sudo ifconfig <enX> 192.168.77.10 netmask 255.255.255.0 up
   ```
2. After Terminal 1 logs `GET /rootfs.squashfs` `200` and the RAM desktop appears (this takes a moment; you will see Ubuntu kernel boot logs), connect over SSH:
   ```bash
   ssh -o HostKeyAlias=erhai-setup -o UserKnownHostsFile="$device_backup/setup-known-hosts" \
     -i "$device_backup/setup-ssh" root@192.168.77.2
   ```
3. In the tablet root shell, preview the partition plan (defaults: 200 GiB Android, 60 GiB `linux_rootfs`, remainder ~200 GiB `linux_data`; pass `--android-gib <16..N>` to customize Android size):
   ```sh
   /usr/bin/busybox wget -O /run/prepare-dualboot.py http://192.168.77.10:8088/prepare-dualboot.py &&
   python3 /run/prepare-dualboot.py
   ```
4. From another host terminal, copy the GPT backup off the tablet before applying:
   ```bash
   ssh -o HostKeyAlias=erhai-setup -o UserKnownHostsFile="$device_backup/setup-known-hosts" \
     -i "$device_backup/setup-ssh" root@192.168.77.2 cat /run/erhai-gpt-backup.bin > "$device_backup/gpt.bin"
   ssh -o HostKeyAlias=erhai-setup -o UserKnownHostsFile="$device_backup/setup-known-hosts" \
     -i "$device_backup/setup-ssh" root@192.168.77.2 cat /run/erhai-gpt-backup.json > "$device_backup/gpt.json"
   ```
5. Back in the tablet root shell, apply the plan and reboot to Fastboot (pass the same `--android-gib` if used above):
   ```sh
   python3 /run/prepare-dualboot.py --erase-android && reboot bootloader
   ```
6. On the host in Fastboot, erase old Android data partitions and reboot:
   ```bash
   fastboot -s "$device_serial" erase userdata
   fastboot -s "$device_serial" erase metadata
   fastboot -s "$device_serial" erase frp || true   # may be blocked by ABL critical-partition policy; see Issue #2
   fastboot -s "$device_serial" reboot
   ```

> **To change partition sizes later**: in the RAM desktop root shell, restore the stock GPT first:
> ```sh
> sgdisk --load-backup=/run/erhai-gpt-backup.bin /dev/sda && sgdisk --verify /dev/sda
> rm -f /run/erhai-gpt-backup.bin /run/erhai-gpt-backup.json
> ```
> Then re-run `prepare-dualboot.py` with the desired `--android-gib`.

---

### 2. Re-Initialize Android and Install the KernelSU Switcher Module

1. Complete Android setup (confirm data format if stock recovery prompts for it).
2. Reinstall the KernelSU manager, re-enable **USB Debugging**, and re-grant root to **Shell (ADB)** in KernelSU Superuser.
3. Push the switcher module ZIP to the tablet:
   ```bash
   adb -s "$device_serial" push out/setup-ram/erhai-switch-*.zip /sdcard/Download/
   ```
4. Install the ZIP in **KernelSU → Modules**, **then reboot Android once** so KernelSU promotes `/data/adb/modules_update/erhai_switch` to `/data/adb/modules/erhai_switch`.

---

### 3. Install Debian 13 (`out/debian13/rootfs.squashfs`)

#### 3.1 Back Up Device State (macOS Host)

```bash
export device_serial=<DEVICE_SERIAL>
export install_work="$PWD/out/install-debian13"
python3 tools/install.py --serial "$device_serial" --work "$install_work" --phase backup
```

#### 3.2 Prepare Sparse ext4 Images Offline

- **Linux host (recommended)**: run directly (optional `--hostname`, default `erhai`):
  ```bash
  python3 tools/install.py --serial "$device_serial" --work "$install_work" --phase prepare \
    --rootfs "$PWD/out/debian13/rootfs.squashfs" --hostname erhai
  ```
- **macOS host (Docker Linux container)**: `--phase prepare` requires Linux `dpkg-deb`, `gcc`, `mke2fs`, `e2fsck`, and `ext2simg`. On macOS:
  - Temporarily change `root=/work/install-root` to `root=/tmp/install-root` in `tools/lib/install-images.sh` (avoids macOS case-insensitive APFS collisions and VirtioFS `mknod` failures; note this breaks `--resume-prepare` after `unsquashfs` and is a macOS-only workaround, not for upstream).
  - Pass `LD_LIBRARY_PATH` pointing to `cache/install-tools/sysroot/usr/lib/x86_64-linux-gnu/android` so GNU `ld` in the Debian 13 container resolves `libbase.so.0` when linking `libsparse.so.0`.

```bash
REPO="$PWD"
WORK=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$install_work")
rm -rf "$WORK/install-root" "$WORK/images"

docker run --rm --platform linux/amd64 \
  -e "LD_LIBRARY_PATH=$REPO/cache/install-tools/sysroot/usr/lib/x86_64-linux-gnu/android" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$REPO:$REPO" \
  -v "$WORK:$WORK" \
  -w "$REPO" \
  debian:trixie bash -c "
    apt-get update -qq && apt-get install -y --no-install-recommends python3 dpkg-dev gcc docker-cli ca-certificates >/dev/null
    python3 '$REPO/tools/install.py' --serial '$device_serial' --work '$WORK' --phase prepare \
      --rootfs '$REPO/out/debian13/rootfs.squashfs' --hostname erhai
  "
```

Wait for `Private installation images prepared; no tablet partition written` (typically 1–3 minutes).

#### 3.3 Flash and Boot Debian 13 (macOS Host)

```bash
python3 tools/install.py --serial "$device_serial" --work "$install_work" --phase install --erase-linux
```

The installer verifies state, flashes `linux_rootfs` (~5 GB) and `linux_data` in Fastboot, reboots into Android, invokes `erhai-switch to-ubuntu --no-reboot` to activate the Linux boot triplet, and reboots a second time into Debian 13.

> **Recovering back to Android**: hold **Power + Volume Up for ~15 seconds** to enter Fastboot, then run:
> ```bash
> python3 tools/install.py --serial "$device_serial" --work "$install_work" --phase restore-android
> ```

---

### 4. Post-Install Setup and Incremental Upgrades

- **Enable SSH server** (only `openssh-client` is preinstalled):
  ```bash
  sudo apt update && sudo apt install -y openssh-server
  ```
- **Set root password** (optional): `sudo passwd root`
- **Chinese input method (Fcitx 5)**:
  ```bash
  sudo apt install -y fcitx5 fcitx5-chinese-addons fcitx5-frontend-gtk3 fcitx5-frontend-gtk4
  ```
  Log out and back in; `tablet-fcitx5.service` takes over from IBus and `kimpanel@kde.org` provides touch-selectable candidates.
- **Tablet on-screen keyboard (off by default)**: enables the full-width layout with `Ctrl`, arrow keys, and Fcitx 5 key routing:
  ```bash
  gnome-extensions enable osk-tablet@tablet-linux
  ```
- **Change hostname later**: if `--hostname` was not passed to `prepare`, change it anytime in **Settings → System → About → Device Name**.
- **In-place upgrade on an existing Debian 13 tablet** (without reflashing):
  Copy the updated `erhai-kernel*.deb`, `erhai-device-support_*.deb`, `erhai-settings_*.deb`, and patched `ibus*.deb` packages into one directory on the tablet and run:
  ```bash
  sudo apt install ./*.deb
  sudo reboot
  ```
  Keep all `*+erhai1~deb13*` packages (including the 8 `ibus` packages) pinned in `/etc/apt/preferences.d/erhai-deb13-hold`.

---

### 5. Issues Encountered and Resolutions

| # | Symptom / Error | Root Cause | Resolution |
|---|---|---|---|
| 1 | SSH to RAM desktop fails with `Connection refused` | USB NCM is up but `sshd` is not running yet: download/hash still in progress, HTTP server started after the 60 s `wget` timeout, or `rootfs.squashfs` did not match `setup-boot.img`'s `erhai.rootfs.sha256` (`SHA256 MISMATCH` in `initramfs/init-ncm`) | Start the HTTP server before `fastboot boot`, and serve the official `rootfs.squashfs` matching `setup-boot.img` during partitioning |
| 2 | `fastboot erase frp` fails with `Erase is not allowed for Critical Partitions` | OnePlus ABL marks `frp` as a protected critical partition | Skip `erase frp` and run `fastboot reboot` (do not run `unlock_critical`). If Android later refuses to set a screen lock, zero `/dev/block/by-name/frp` from Android root (`dd if=/dev/zero of=/dev/block/by-name/frp`) and reboot |
| 3 | `prepare` on macOS fails with `FileNotFoundError: 'dpkg-deb'`; inside Debian 13 container fails with `libsparse.so.0: undefined reference to android::base::MappedFile::FromFd` | `prepare` needs Linux tools and `docker` CLI; GNU `ld` in Debian 13 needs an explicit search path for `libbase.so.0` when linking `libsparse.so.0` | Run `prepare` inside a `debian:trixie` (amd64) container with `/var/run/docker.sock`, `python3 dpkg-dev gcc docker-cli`, and `-e LD_LIBRARY_PATH=$REPO/cache/install-tools/sysroot/usr/lib/x86_64-linux-gnu/android` |
| 4 | `prepare` fails with `file /work/install-root/usr/bin/head already exists` and `Operation not permitted` on `/dev/console` | Default macOS APFS is case-insensitive (`/usr/bin/HEAD` vs `/usr/bin/head`), and VirtioFS rejects `mknod` for character devices | Temporarily set `root=/tmp/install-root` in `tools/lib/install-images.sh` (native Linux container FS), remove leftover staging files, and re-run |
| 5 | `prepare` prints `Running timeout`; `fastboot devices` shows nothing in another terminal during `install` | `Running timeout` is normal progress logging for `ext2simg \| tee \| sha256sum`; macOS gives the active `fastboot flash` exclusive USB access | Normal behavior; do not unplug or interrupt. Monitor progress with `ls -lh "$install_work/images/"` or `tail -n 3 "$install_work/commands.jsonl"` |
| 6 | `install.py` prints `Ubuntu boot requested.` but tablet boots back into Android | `erhai-switch` module was not activated by an Android reboot (files remained in `/data/adb/modules_update/erhai_switch`), and `adb exec-out` did not propagate the non-zero exit status | No need to reflash partitions. Reboot Android once to activate the module, then run `adb shell 'su -c "/data/adb/modules/erhai_switch/system/bin/erhai-switch to-ubuntu"'` |
| 7 | Noticeable UI stutter at 120 Hz | `gnome-shell` logged `Name "org.freedesktop.RealtimeKit1" does not exist` (`rtkit` missing, so KMS thread ran in normal `TS` class) and Mutter `experimental-features` was empty | Install and enable `rtkit`; enable `scale-monitor-framebuffer`, `xwayland-native-scaling`, and `variable-refresh-rate` in `org.gnome.mutter experimental-features` (synced to `debian13/build-rootfs.sh` and `debian13/build-erhai-meta.sh`) |
| 8 | Bluetooth unavailable: `erhai-bt-address` fails with `bind(): wrong format`, and boot logs `Blocked through rfkill (0x12)` | `erhai-bt-address` uses Python 3.14's 2-tuple `AF_BLUETOOTH` `bind()`, unsupported in Debian 13's Python 3.13; `systemd-rfkill` restored the previous soft-blocked state | Patch `erhai-bt-address` to fall back to `ctypes` `libc.bind` with 6-byte `sockaddr_hci` (synced to `debian13/build-erhai-meta.sh`); enable Bluetooth once so `systemd-rfkill` persists `0` |
| 9 | Auto-rotation broken: `erhai-sensors-gate.service` fails and blocks `iio-sensor-proxy` | `ssc-sample-gate` requires gravity norm `>= 9.51 m/s²`, while some units measure `9.48–9.51 m/s²` at rest | Lower the threshold in `/usr/libexec/erhai-sensors/ssc-sample-gate` from `9.51` to `9.3` (synced to `debian13/build-sensors.sh`) and start both services |
| 10 | `erhai-torch@erhai.local` fails with `No property menuButtonAccessibleName`; `charge-indicator@tablet-linux` / `osk-tablet@tablet-linux` show `OUT OF DATE` | `menuButtonAccessibleName` was added in GNOME 49/50, and the other two extensions declared `"shell-version": ["50"]` only | Adapted all three extensions for GNOME Shell 48 in `debian13/build-erhai-meta.sh` (property guard in `erhai-torch`, `"48"` added to `shell-version`), with `kimpanel`, `charge-indicator`, and `erhai-torch` enabled by default |
| 11 | Chrome address bar does not auto-summon OSK; hard to resize windows by touch | Upstream Chromium Wayland `text-input-v3` limitation with GNOME OSK; Mutter default `draggable-border-width=10` is narrow and `edge-tiling=false` | Swipe up from the bottom edge to summon OSK manually in Chrome (or use Firefox ESR); enable **Settings → Multitasking → Active Screen Edges** and increase `org.gnome.mutter draggable-border-width` to `28` |
