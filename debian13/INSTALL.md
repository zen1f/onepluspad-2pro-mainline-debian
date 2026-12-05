# Debian 13 (trixie) 安装与排障指南

[English](INSTALL.en.md)

---

本文记录在 OnePlus Pad 2 Pro（OPD2413 / `erhai`）上从 **仅安装 KernelSU 的原厂 Android** 完整安装 Debian 13（trixie, arm64, GNOME 48）的操作步骤，以及在 macOS 宿主机与真机实测中遇到的全部问题和解决方法。

> **适用前提**
> - 机型：512 GB OPD2413（`erhai`），Bootloader 已解锁，活动槽为 **A**，原厂 ColorOS 固件在 `packaging/installation.json` 已验证列表中（C.34 / C.35）。
> - Android 已开启 **USB 调试**，已安装 **KernelSU**，并在 KernelSU「超级用户」中授权 **Shell（ADB）** 使用 root。
> - **首次分区会清除 Android 全部数据**，操作前先备份个人文件。
> - 已从本仓库 Releases 下载 `debian13-v1.0.2-1-rootfs.squashfs` 与同目录 `manifest.json`（或本机已通过 `debian13/` 脚本产出 `out/debian13/rootfs.squashfs` 与 `manifest.json`）。

---

### 一、首次分区（已有 `linux_rootfs` / `linux_data` 分区可跳过）

#### 1. 准备官方 Release 临时启动镜像

首次分区需要通过临时 RAM 桌面运行分区脚本。官方 `setup-boot.img` 的内核 cmdline 硬编码了同版本官方 Ubuntu `rootfs.squashfs` 的 SHA256，因此**临时 RAM 桌面必须配官方同版本 `rootfs.squashfs`**（仅用于分区，不写入硬盘），正式安装阶段再写入 Debian 13 的 `rootfs.squashfs`。

从项目 GitHub Releases 下载同版本附件到 `out/setup-ram/`：
- `ubuntu-pad2pro-<版本>-setup-boot.img`
- `ubuntu-pad2pro-<版本>-rootfs.squashfs.part*` 与 `SHA256SUMS`
- `erhai-switch-<版本>.zip`（也可运行 `python3 tools/package-switch.py` 本地生成）

在终端 1 拼接校验并启动 HTTP 服务（保持该终端运行）：

```bash
cd out/setup-ram
cat ubuntu-pad2pro-*-rootfs.squashfs.part* > rootfs.squashfs
shasum -a 256 rootfs.squashfs   # 与 SHA256SUMS 核对一致
ln -sf "$PWD/../../tools/prepare-dualboot.py" prepare-dualboot.py
python3 -m http.server 8088 --bind 0.0.0.0
```

#### 2. 检查设备、备份原厂启动三件套并启动 RAM 桌面

在终端 2（仓库根目录）执行：

```bash
set -e
adb devices   # 记下设备序列号
export device_serial=<DEVICE_SERIAL>
device_backup="$PWD/out/device-backup-$device_serial"

# 检查机型、固件版本与活动槽 A
python3 tools/install.py --serial "$device_serial" --work out/device-check --phase check-device

# 备份原厂 boot / init_boot / vendor_boot（私密保存，切勿删除）
mkdir -p "$device_backup"
for part in boot init_boot vendor_boot; do
  adb -s "$device_serial" exec-out su -c "cat /dev/block/by-name/${part}_a" > "$device_backup/$part.img"
done

# 注入临时 SSH 公钥并临时启动（不刷写任何分区）
adb -s "$device_serial" reboot bootloader
ssh-keygen -t ed25519 -f "$device_backup/setup-ssh" -N ''
python3 tools/authorize-setup-ssh.py \
  out/setup-ram/ubuntu-pad2pro-*-setup-boot.img \
  "$device_backup/setup-ssh.pub" \
  "$device_backup/setup-boot.img"
fastboot -s "$device_serial" boot "$device_backup/setup-boot.img"
```

#### 3. 配置 USB 网卡并划分分区

1. 平板启动后通过 USB 暴露出 CDC-NCM 网卡。若 macOS 未自动通过 DHCP 获取 `192.168.77.10`，手动配置：
   ```bash
   networksetup -listallhardwareports
   sudo ifconfig <enX> 192.168.77.10 netmask 255.255.255.0 up
   ```
2. 等终端 1 出现 `GET /rootfs.squashfs` 返回 `200` 且平板进入临时桌面后（这个过程需要写时间, 你会看到 ubuntu 内核加载日志），SSH 连入平板：
   ```bash
   ssh -o HostKeyAlias=erhai-setup -o UserKnownHostsFile="$device_backup/setup-known-hosts" \
     -i "$device_backup/setup-ssh" root@192.168.77.2
   ```
3. 在平板 root shell 中预览分区方案（默认 Android 200 GiB / `linux_rootfs` 60 GiB / `linux_data` 约 200 GiB；若要自定义 Android 大小，加 `--android-gib <16..N>`）：
   ```sh
   /usr/bin/busybox wget -O /run/prepare-dualboot.py http://192.168.77.10:8088/prepare-dualboot.py &&
   python3 /run/prepare-dualboot.py
   ```
4. 在电脑另开终端拉回 GPT 分区表备份（必须确认拉回后再应用）：
   ```bash
   ssh -o HostKeyAlias=erhai-setup -o UserKnownHostsFile="$device_backup/setup-known-hosts" \
     -i "$device_backup/setup-ssh" root@192.168.77.2 cat /run/erhai-gpt-backup.bin > "$device_backup/gpt.bin"
   ssh -o HostKeyAlias=erhai-setup -o UserKnownHostsFile="$device_backup/setup-known-hosts" \
     -i "$device_backup/setup-ssh" root@192.168.77.2 cat /run/erhai-gpt-backup.json > "$device_backup/gpt.json"
   ```
5. 回到平板 root shell 应用分区并进 Fastboot（如前一步加了 `--android-gib`，此处必须传相同值）：
   ```sh
   python3 /run/prepare-dualboot.py --erase-android && reboot bootloader
   ```
6. 在电脑 Fastboot 擦除旧 Android 数据分区并重启：
   ```bash
   fastboot -s "$device_serial" erase userdata
   fastboot -s "$device_serial" erase metadata
   fastboot -s "$device_serial" erase frp || true   # 若 ABL 拒绝擦除 critical 分区可跳过，见排障第 2 条
   fastboot -s "$device_serial" reboot
   ```

> **如需重新调整分区大小**：在临时 RAM 桌面的平板 root shell 中先用备份恢复原厂 GPT：
> ```sh
> sgdisk --load-backup=/run/erhai-gpt-backup.bin /dev/sda && sgdisk --verify /dev/sda
> rm -f /run/erhai-gpt-backup.bin /run/erhai-gpt-backup.json
> ```
> 再用新的 `--android-gib` 重新走预览、备份、应用与擦除流程即可。

---

### 二、初始化 Android 并安装 KernelSU 切换模块

1. 完成 Android 开机向导（若原厂 Recovery 提示格式化数据，按提示确认）。
2. 重新安装 KernelSU 管理器，打开 **USB 调试**，并在 KernelSU「超级用户」中重新授权 **Shell（ADB）** root。
3. 推送切换模块到平板：
   ```bash
   adb -s "$device_serial" push out/setup-ram/erhai-switch-*.zip /sdcard/Download/
   ```
4. 在平板 **KernelSU → 模块** 中安装该 ZIP，**然后必须重启一次 Android**，使模块从 `/data/adb/modules_update/erhai_switch` 正式激活到 `/data/adb/modules/erhai_switch`。

---

### 三、安装 Debian 13（`out/debian13/rootfs.squashfs`）

#### 1. 备份本机启动三件套与传感器校准（macOS 宿主机）

```bash
export device_serial=<DEVICE_SERIAL>
export install_work="$PWD/out/install-debian13"
python3 tools/install.py --serial "$device_serial" --work "$install_work" --phase backup
```

#### 2. 离线生成 ext4 sparse 刷机镜像

- **Linux 宿主机（推荐）**：直接运行即可（可用 `--hostname` 自定义主机名，默认 `erhai`）：
  ```bash
  python3 tools/install.py --serial "$device_serial" --work "$install_work" --phase prepare \
    --rootfs "$PWD/out/debian13/rootfs.squashfs" --hostname erhai
  ```
- **macOS 宿主机（通过 Docker 容器）**：`--phase prepare` 依赖 Linux 的 `dpkg-deb`、`gcc`、`mke2fs`、`e2fsck` 与 `ext2simg`。在 macOS 上运行时：
  - 需临时将 `tools/lib/install-images.sh` 中的 `root=/work/install-root` 改为 `root=/tmp/install-root`（避开 macOS APFS 大小写不敏感与 VirtioFS 不支持 `mknod`；该改动会破坏 `unsquashfs` 阶段后的 `--resume-prepare`，仅限 macOS 临时使用，不要提交上游）。
  - 传入 `LD_LIBRARY_PATH` 指向 `cache/install-tools/sysroot/usr/lib/x86_64-linux-gnu/android`（解决 Debian 13 容器内 `ld` 链接 `libsparse.so.0` 时找不到 `libbase.so.0`）。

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

输出 `Private installation images prepared; no tablet partition written` 即完成（通常耗时 1～3 分钟）。

#### 3. 刷入系统并首次启动（macOS 宿主机）

```bash
python3 tools/install.py --serial "$device_serial" --work "$install_work" --phase install --erase-linux
```

流程会先后经历：校验 → 进 Fastboot 擦写 `linux_rootfs`（约 5 GB）与 `linux_data` → 重启回 Android → 调用 `erhai-switch to-ubuntu --no-reboot` 写入启动三件套 → 第二次重启进入 Debian 13。

> **异常回退 Android**：长按 **电源键 + 音量上键约 15 秒** 强制重启进入 Fastboot，在电脑执行：
> ```bash
> python3 tools/install.py --serial "$device_serial" --work "$install_work" --phase restore-android
> ```

---

### 四、首次开机后的常用配置与增量升级

- **开启 SSH 服务**（镜像默认仅含 `openssh-client`）：
  ```bash
  sudo apt update && sudo apt install -y openssh-server
  ```
- **设置 root 密码**（可选）：`sudo passwd root`
- **安装中文输入法（Fcitx 5）**：
  ```bash
  sudo apt install -y fcitx5 fcitx5-chinese-addons fcitx5-frontend-gtk3 fcitx5-frontend-gtk4
  ```
  注销重新登录后 `tablet-fcitx5.service` 自动接管 IBus，`kimpanel@kde.org` 显示可触摸点选的候选框。
- **开启平板屏幕键盘（默认关闭）**：启用全宽扩展布局（含 `Ctrl` 与方向键，且屏幕键盘按键会交给 Fcitx 5 输入中文）：
  ```bash
  gnome-extensions enable osk-tablet@tablet-linux
  ```
- **修改主机名**：如安装时未传 `--hostname`，可在「设置 → 系统 → 关于 → 设备名称」中随时修改。
- **已有 Debian 13 增量升级到新版本 deb**（不重刷）：
  将新版 `erhai-kernel*.deb`、`erhai-device-support_*.deb`、`erhai-settings_*.deb` 及 patched `ibus*.deb` 拷到平板同一目录：
  ```bash
  sudo apt install ./*.deb
  sudo reboot
  ```
  并确保 `/etc/apt/preferences.d/erhai-deb13-hold` 包含所有 `*+erhai1~deb13*` 定制包（含 8 个 `ibus` 相关包）。

---

### 五、常见问题与解决方法

| # | 现象 / 报错 | 根因 | 解决方法 |
|---|---|---|---|
| 1 | RAM 桌面 SSH 报 `Connection refused` | USB 网络已通但 `sshd` 未启动：要么 `rootfs.squashfs` 仍在下载/校验，要么 HTTP 服务启动晚于 60 秒 `wget` 超时，要么提供了与 `setup-boot.img` 摘要不匹配的 Debian `rootfs.squashfs`（`initramfs/init-ncm` 报 `SHA256 MISMATCH`） | 先启动 HTTP 服务再 `fastboot boot`；临时分区阶段必须提供与 `setup-boot.img` 同版本的官方 `rootfs.squashfs` |
| 2 | `fastboot erase frp` 报 `Erase is not allowed for Critical Partitions` | OnePlus ABL 将 `frp` 划为受保护的 critical 分区 | 跳过 `erase frp` 直接 `fastboot reboot`（勿运行 `unlock_critical`）；若后续 Android 无法设锁屏，在 Android 拿到 KernelSU root 后执行 `adb shell su -c "dd if=/dev/zero of=/dev/block/by-name/frp"` 并重启 |
| 3 | macOS 直接跑 `prepare` 报 `FileNotFoundError: 'dpkg-deb'`；切进 Debian 13 容器报 `libsparse.so.0: undefined reference to android::base::MappedFile::FromFd` | `prepare` 需 Linux 工具链与 Docker CLI；Debian 13 下 `ld` 链接提取出的 `libsparse.so.0` 需显式查找同目录 `libbase.so.0` | 在 `debian:trixie`（amd64）容器中挂载 `/var/run/docker.sock`、安装 `python3 dpkg-dev gcc docker-cli`，并传 `-e LD_LIBRARY_PATH=$REPO/cache/install-tools/sysroot/usr/lib/x86_64-linux-gnu/android` |
| 4 | `prepare` 解压报 `file /work/install-root/usr/bin/head already exists` 以及 `/dev/console` `Operation not permitted` | macOS APFS 默认大小写不敏感（`/usr/bin/HEAD` 与 `/usr/bin/head` 冲突），且 VirtioFS 不支持 `mknod` 创建字符设备节点 | 将 `tools/lib/install-images.sh` 临时改为 `root=/tmp/install-root`（使用容器内 Linux 原生文件系统），清理残留后重跑 |
| 5 | `prepare` 停在 `Running timeout`；`install` 期间另一终端 `fastboot devices` 看不到设备 | `Running timeout` 是 `ext2simg \| tee \| sha256sum` 的正常进度日志；macOS 下 `fastboot flash` 独占 USB 接口 | 均属正常，切勿拔线或中断；可用 `ls -lh "$install_work/images/"` 或 `tail -n 3 "$install_work/commands.jsonl"` 查看进度 |
| 6 | `install.py` 输出 `Ubuntu boot requested.` 但重启仍进 Android | `erhai-switch` 模块装完后未重启 Android 激活（文件停留在 `/data/adb/modules_update/erhai_switch`），且 `adb exec-out` 未透传非零退出码 | 无需重刷分区；重启一次 Android 使模块激活后，执行 `adb shell 'su -c "/data/adb/modules/erhai_switch/system/bin/erhai-switch to-ubuntu"'` 即可进入 Debian 13 |
| 7 | 桌面 120Hz 滑动明显卡顿 | `gnome-shell` 报 `Name "org.freedesktop.RealtimeKit1" does not exist`（未装 `rtkit`，KMS 线程落回普通 `TS` 调度）；同时 Mutter `experimental-features` 未开启 | 安装 `rtkit` 并启用 `rtkit-daemon.service`；开启 `org.gnome.mutter experimental-features`（`scale-monitor-framebuffer`、`xwayland-native-scaling`、`variable-refresh-rate`）；已固化至 `debian13/build-rootfs.sh` 与 `debian13/build-erhai-meta.sh` |
| 8 | 蓝牙无法使用：`erhai-bt-address` 报 `bind(): wrong format`，以及开机 `Blocked through rfkill (0x12)` | `erhai-bt-address` 使用 Python 3.14 的 `AF_BLUETOOTH` 2 元组 `bind()`，Debian 13 为 Python 3.13 不支持；且 `systemd-rfkill` 恢复了上次关机时的软屏蔽状态 | 用 `ctypes` 调 `libc.bind` 传 6 字节 `sockaddr_hci`（已固化至 `debian13/build-erhai-meta.sh`）；在设置中打开一次蓝牙后 `systemd-rfkill` 会保存为 `0`，后续开机正常开启 |
| 9 | 自动旋转失效：`erhai-sensors-gate.service` 失败并阻断 `iio-sensor-proxy` | `ssc-sample-gate` 写死重力下限 `9.51 m/s²`，部分个体静止合加速度在 `9.48 ～ 9.51 m/s²`，反复误判失败 | 将 `/usr/libexec/erhai-sensors/ssc-sample-gate` 下限放宽至 `9.3`（已同步至 `debian13/build-sensors.sh`），并启动 `erhai-sensors-gate` 与 `iio-sensor-proxy` |
| 10 | `erhai-torch@erhai.local` 报 `No property menuButtonAccessibleName`；`charge-indicator@tablet-linux` / `osk-tablet@tablet-linux` 状态为 `OUT OF DATE` | `menuButtonAccessibleName` 为 GNOME 49/50 新增属性，后两个扩展原仅声明 `"shell-version": ["50"]` | 已在 `debian13/build-erhai-meta.sh` 中全部适配 GNOME Shell 48：`erhai-torch` 按原型检测该属性、三个扩展补齐 `"48"`，并默认启用 `kimpanel`、`charge-indicator` 与 `erhai-torch` |
| 11 | Chrome 地址栏不自动弹虚拟键盘；触屏不好调窗口大小 | Chromium 上游在 Wayland `text-input-v3` 下地址栏不自动触发 GNOME OSK；Mutter 默认 `draggable-border-width=10` 过窄、`edge-tiling=false` | Chrome 地址栏点出光标后从屏幕底边上滑手动呼出键盘（或使用 Firefox ESR）；在 **Settings → Multitasking → Active Screen Edges** 打开边缘分屏，并将 `org.gnome.mutter draggable-border-width` 调大至 `28` |
