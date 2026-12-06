# Debian 13 (trixie) arm64 for OnePlus Pad 2 Pro (`erhai`) — `debian13-v1.0.2-2`

基于上游 [yzddmr6/onepluspad-2pro-mainline](https://github.com/yzddmr6/onepluspad-2pro-mainline)（`v1.0.2` / `c028588`）构建的 **Debian 13 (`trixie`) arm64** 桌面镜像（修订版 `-2`）。原仓库 Ubuntu 26.04 构建入口与版本锁保持未改动。

## 相对 `debian13-v1.0.2-1` 的修复

- **摄像头（`build-rootfs.sh`）**：从 `trixie-backports` 补充安装 `libspa-0.2-libcamera`、`libcamera0.7`、`libcamera-ipa`、`gstreamer1.0-libcamera`，修复 PipeWire 缺少 `api.libcamera.enum.manager` 及 `trixie/main` `libcamera 0.4` 与 `erhai-device-support` 的 SoftISP 调优文件（`sc820cs.yaml` / `sc1300cs.yaml`）不兼容导致前后摄无法使用的问题。
- **自动亮度（`build-gsd.sh`）**：为 GNOME 48.1 `gsd-power` 曲线模式新增 Android 风格的 Gamma 幂曲线缩放（`ambient_curve_gamma`，持久化至 `$XDG_STATE_HOME/gsd-power/ambient-curve-gamma`），保留用户手动亮度调整；同时新增 200 ms 按需收敛定时器（`ambient_settle_id`），修复环境光骤降到稳态 `0.0 lux` 时 EWMA 卡在高位不自动变暗的问题，并在 `idle-dim`、熄屏、传感器释放、代理退出及手动调光时自动取消定时器。

## 相对上游 Ubuntu 26.04 的主要改动

### 1. 基础系统与软件包
- 基础系统切换为 Debian 13 (`trixie`) + `trixie-backports`（`mmdebstrap` 生成），不含 Snap。
- 音频与摄像头栈使用 `trixie-backports` 的 PipeWire 1.6 + WirePlumber 0.5.12 + libcamera 0.7（含 `libspa-0.2-libcamera`、`libcamera-ipa`、`gstreamer1.0-libcamera`），`erhai-audio` 放宽 `wireplumber` 依赖下限至 `>= 0.5.8`。
- 电源配置服务由 `power-profiles-daemon` 替代 `tuned-ppd`；预装 `rtkit` 并默认开启 Mutter `experimental-features`（`scale-monitor-framebuffer`、`xwayland-native-scaling`、`variable-refresh-rate`）以保障 120Hz 流畅度。
- 通过 `/etc/apt/preferences.d/erhai-deb13-hold` 锁定全部自编定制包，防止常规 `apt upgrade` 覆盖。
- 直接复用上游发行版无关的内核（`erhai-kernel*`）、固件（`erhai-firmware`、`erhai-npu-firmware`）、NPU 运行库和视频默认配置包。

### 2. 针对 Debian 13 (`trixie`) 重编的用户态组件
- **Mesa 26.2.6**：合入全部 11 个 SM8750 / Adreno 830 补丁，针对 Debian 13 arm64 交叉编译。
- **Iris VA-API**：交叉编译 `erhai-iris-vaapi`（V4L2 视频硬解）。
- **传感器栈**：交叉编译 `erhai-sensors`（`hexagonrpc` + `libssc` + 合入全部 24 个补丁的 `iio-sensor-proxy`），并将 `ssc-sample-gate` 静止重力下限由 `9.51` 放宽至 `9.3 m/s²`。
- **GNOME 48 桌面栈**（移植上游平板补丁到 Debian 13 原生版本）：
  - `mutter 48.7`（`native-release-power-save-onscreens-in-dispose`、`ignore-cancelled-touch-grabs` 适配 `touch_surface` 字段）
  - `gnome-shell 48.7`（`external-touch-output`、`lock-reply-when-shown`、`osk-null-event-actor`、`screenshield-lock-before-sleep`）
  - `gnome-settings-daemon 48.1`（平板电源键锁屏、环境光绝对曲线、手动亮度 Gamma 持久化与 0 lux 平滑收敛定时器）
  - `gnome-control-center 48.4`（关于页移植作者信息、电源键锁屏选项）
  - `ibus 1.5.32-2`（`engineproxy-cancel-use-after-free` 补丁）
- **蓝牙地址服务**：`erhai-bt-address` 增加 Python 3.13 `AF_BLUETOOTH` 绑定兼容回退。

### 3. GNOME Shell 48 扩展适配（`erhai-device-support`）
- `osk-tablet@tablet-linux`（平板屏幕键盘，默认关闭）：
  - `metadata.json` 增加 `"48"` 版本支持；
  - `rebuildKeyboard()` 兼容 GNOME 48 的 `_bottomDragAction`；
  - `_animateShowComplete()` 去掉 `affectsStruts: true`，避免弹出键盘缩放 Chrome 导致焦点丢失与键盘收起；
  - `layoutPurpose()` 将 `Purpose.URL` 归入 `us-extended` 布局，Chrome 地址栏同样显示 `Ctrl` 与方向键。
- `charge-indicator@tablet-linux`：`metadata.json` 增加 `"48"` 版本支持。
- `erhai-torch@erhai.local`：`TorchSlider._init()` 兼容 GNOME 48 缺少 `menuButtonAccessibleName` 构造属性的情况。
- 默认通过 `96_erhai-deb13-extensions.gschema.override` 启用 `kimpanel@kde.org`、`charge-indicator@tablet-linux`、`erhai-torch@erhai.local`（与上游 `ubuntu.json` 一致）。

### 4. 安装脚本改进
- `tools/install.py` 与 `tools/lib/install-images.sh` 新增 `--hostname` 参数（默认 `erhai`），支持在 `prepare` 阶段自定义 `/etc/hostname` 与 `/etc/hosts`。

## 发布文件说明

- `*-rootfs.squashfs`（如超过 1900 MiB 则分为 `.part0`/`.part1`）：Debian 13 arm64 根文件系统镜像。
- `manifest.json`：镜像校验清单，安装时需与 `rootfs.squashfs` 放在同一目录。
- `*-debs.tar.gz`：本次构建的全部 `.deb` 离线包集合（可用于已装机设备本地升级）。
- `*-packages.txt`：镜像内已安装软件包清单。
- `SHA256SUMS`：上述文件的 SHA-256 校验和。

首次分区镜像（`setup-boot.img`）与双系统切换模块（`erhai-switch-*.zip`）与发行版无关，请直接从上游 Release 下载；完整安装步骤及 macOS/Linux 宿主机说明见 [debian13/INSTALL.md](debian13/INSTALL.md)。

---

# English (`debian13-v1.0.2-2`)

Debian 13 (`trixie`) arm64 desktop image built on top of [yzddmr6/onepluspad-2pro-mainline](https://github.com/yzddmr6/onepluspad-2pro-mainline) (`v1.0.2` / `c028588`, Debian revision `-2`). Upstream Ubuntu 26.04 build entry points and version locks remain untouched.

## Fixes Since `debian13-v1.0.2-1`

- **Cameras (`build-rootfs.sh`)**: Install `libspa-0.2-libcamera`, `libcamera0.7`, `libcamera-ipa`, and `gstreamer1.0-libcamera` from `trixie-backports`, fixing missing `api.libcamera.enum.manager` in WirePlumber and SoftISP incompatibility between `trixie/main`'s `libcamera 0.4` and the `sc820cs.yaml` / `sc1300cs.yaml` tuning files in `erhai-device-support`.
- **Automatic brightness (`build-gsd.sh`)**: Add Android-style Gamma curve scaling (`ambient_curve_gamma`, persisted to `$XDG_STATE_HOME/gsd-power/ambient-curve-gamma`) to GSD 48.1 so manual brightness adjustments survive subsequent ambient-light updates and restarts; add an on-demand 200 ms settle timer (`ambient_settle_id`) so EWMA converges smoothly when the light sensor settles at `0.0 lux`, with guards for `idle-dim`, blanking, sensor release, proxy vanish, and manual adjustments.

## Changes Relative to Upstream Ubuntu 26.04

### 1. Base System & Packages
- Base OS switched to Debian 13 (`trixie`) + `trixie-backports` via `mmdebstrap`, with no Snap.
- Audio and camera stack uses PipeWire 1.6 + WirePlumber 0.5.12 + libcamera 0.7 (`libspa-0.2-libcamera`, `libcamera-ipa`, `gstreamer1.0-libcamera`) from `trixie-backports`; `erhai-audio` relaxes its `wireplumber` dependency to `>= 0.5.8`.
- Power profiles daemon switched from `tuned-ppd` to `power-profiles-daemon`; preinstalled `rtkit` and enabled Mutter `experimental-features` (`scale-monitor-framebuffer`, `xwayland-native-scaling`, `variable-refresh-rate`) for smooth 120 Hz rendering.
- Pinned all custom rebuilt packages in `/etc/apt/preferences.d/erhai-deb13-hold` so `apt upgrade` does not overwrite them.
- Distro-independent upstream packages are reused directly: `erhai-kernel*`, `erhai-firmware`, `erhai-npu-firmware`, NPU runtime/demo, and `erhai-video-defaults`.

### 2. Rebuilt Debian 13 (`trixie`) Userspace Stack
- **Mesa 26.2.6**: cross-built for Debian 13 arm64 with all 11 SM8750 / Adreno 830 patches.
- **Iris VA-API**: cross-built `erhai-iris-vaapi` (V4L2 hardware video decode).
- **Sensors stack**: cross-built `erhai-sensors` (`hexagonrpc` + `libssc` + `iio-sensor-proxy` with all 24 patches), and relaxed `ssc-sample-gate` static gravity lower bound from `9.51` to `9.3 m/s²`.
- **GNOME 48 stack** (upstream tablet patches ported to Debian 13 versions):
  - `mutter 48.7` (`native-release-power-save-onscreens-in-dispose`, `ignore-cancelled-touch-grabs` adapted for `touch_surface`)
  - `gnome-shell 48.7` (`external-touch-output`, `lock-reply-when-shown`, `osk-null-event-actor`, `screenshield-lock-before-sleep`)
  - `gnome-settings-daemon 48.1` (power-button lock, ambient brightness curve, persisted manual Gamma scaling, and 0-lux EWMA settle timer)
  - `gnome-control-center 48.4` (port author on About page, power-button lock option)
  - `ibus 1.5.32-2` (`engineproxy-cancel-use-after-free` patch)
- **Bluetooth address service**: `erhai-bt-address` adds a Python 3.13 `AF_BLUETOOTH` bind compatibility fallback.

### 3. GNOME Shell 48 Extension Adaptations (`erhai-device-support`)
- `osk-tablet@tablet-linux` (tablet OSK, off by default):
  - Added `"48"` to `shell-version` in `metadata.json`.
  - Adapted `rebuildKeyboard()` for GNOME 48's `_bottomDragAction`.
  - Removed `affectsStruts: true` in `_animateShowComplete()` so opening the OSK does not resize Chrome and dismiss input focus.
  - Included `Purpose.URL` in the `us-extended` layout so Chrome's address bar also exposes `Ctrl` and arrow keys.
- `charge-indicator@tablet-linux`: added `"48"` to `shell-version` in `metadata.json`.
- `erhai-torch@erhai.local`: guarded `menuButtonAccessibleName` in `TorchSlider._init()` for GNOME 48 `QuickSlider`.
- Enabled `kimpanel@kde.org`, `charge-indicator@tablet-linux`, and `erhai-torch@erhai.local` by default via `96_erhai-deb13-extensions.gschema.override` (matching upstream `ubuntu.json`).

### 4. Installer Addition
- Added `--hostname` (default: `erhai`) to `tools/install.py` and `tools/lib/install-images.sh` to configure `/etc/hostname` and `/etc/hosts` during `prepare`.

## Release Assets

- `*-rootfs.squashfs` (or `.part0`/`.part1` if > 1900 MiB): Debian 13 arm64 root filesystem image.
- `manifest.json`: checksum manifest required alongside `rootfs.squashfs` by `tools/install.py`.
- `*-debs.tar.gz`: archive of all built `.deb` packages for offline/local upgrades.
- `*-packages.txt`: installed package list inside the image.
- `SHA256SUMS`: SHA-256 checksums for all release assets.

Initial partitioning (`setup-boot.img`) and dual-boot switching (`erhai-switch-*.zip`) are distro-independent; download them from the upstream Release. See [debian13/INSTALL.en.md](debian13/INSTALL.en.md) for installation instructions and host notes.
