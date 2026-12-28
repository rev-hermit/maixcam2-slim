# Flashing Guide

Guide for flashing the minimal image to the MaixCAM2 eMMC storage.

**English** | [日本語](#日本語)

---

## English

**Where to run this:** the build must run on **Linux** (loop mount + ext4 tools).
Flashing can be done on **Windows** (Win32DiskImager, recommended) or
**Linux** (`dd`). This page covers flashing only.

### ⚠️ Important Notice

- **Flashing will completely erase all data on the eMMC.** Back up important files first.
- Target device is MaixCAM2 (boots from internal eMMC). Do not use `*_sd.img`, which is designed for TF card boot.

### Before Flashing: Back Up the Authenticated Runtime (existing devices)

If the device already has an authenticated runtime (`/maixapp/maixcam_lib.version` exists
and `/usr/lib/libmaixcam_lib.so` points to `libmaixcam_lib.so.<ver>`), back it up
**before flashing**. Flashing erases everything.

On the device:

```sh
cd / && tar -czf /tmp/maixcam2-runtime-backup.tar.gz \
  maixapp/maixcam_lib.version usr/lib/libmaixcam_lib.so*
```

Copy the archive to your PC. To restore it into the image at build time, run
`sudo RUNTIME_BACKUP=/path/to/maixcam2-runtime-backup.tar.gz make slim` on the Linux
build host before flashing (only `maixapp/maixcam_lib.version` and
`usr/lib/libmaixcam_lib.so*` are allowed in the archive). Alternatively, copy the archive
to the device after flashing and restore it with:

```sh
cd / && tar -xzf /path/to/maixcam2-runtime-backup.tar.gz
```

The build never fabricates `/maixapp/maixcam_lib.version`; an authenticated runtime is
preserved or restored, and an unauthenticated image is completed after first boot with
`install_runtime` (see below).

### 1. Enter Upgrade Mode

1. Power off the device (disconnect USB cable).
2. Connect the USB cable between the device and your PC.
3. Power on the device, and **press and hold the Func (boot) button within 1 second**.
4. **Release the button after approximately 3 seconds**.

Once recognized, a ~29 GB USB mass storage drive will appear on your PC (reported as `Linux File-Stor Gadget`, serial `maixcam2`).

### 2. Flashing Tool

Use **Win32DiskImager**:

```powershell
winget install Win32diskimager.win32diskimager
```

> **Rufus cannot be used.** Rufus rejects this image as "unsupported" due to the custom partition layout.

### 3. Flashing Process

1. Run Win32DiskImager **as administrator**.
2. Set **Image File** to `out/maixcam2-slim.img`.
3. In **Device**, select the 29 GB target drive (**verify drive letter carefully; do not select other drives**).
4. Click **Write** and confirm the prompt.
5. Wait for the write to finish (~5-10 minutes at ~40 MB/s for 10.05 GiB).

> If Windows prompts to "Format disk" after writing, click **Cancel**.

### 4. Alternative: Flashing with `dd` on Linux

```bash
lsblk -o NAME,SIZE,MODEL,TRAN     # Identify the ~29.1G USB disk (e.g., /dev/sdb)
sudo dd if=out/maixcam2-slim.img of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

> Double check size (~29.1G) and `TRAN=usb` before running `dd` on `/dev/sdX`.

### 5. After First Boot

Run the following commands on the device (via SSH or serial terminal):

```sh
# Expand rootfs to fill the full 29 GB eMMC (required)
resize2fs /dev/mmcblk0p17
df -h /

# Verify system status
uname -a
fw_printenv -n bootsystem
systemctl --failed
```

#### Runtime setup (`libmaixcam_lib`)

If the authenticated runtime was not restored via `RUNTIME_BACKUP`, the image uses the
official unauthenticated runtime. Install it as follows:

1. Connect to Wi-Fi or another network and confirm DNS and time (`date`).
2. Run `/maixapp/apps/settings/settings install_runtime`.
3. Verify:

   ```sh
   cat /maixapp/maixcam_lib.version
   ls -la /usr/lib/libmaixcam_lib.so*
   python3 -c "from maix import sys; print(repr(sys.runtime_version()))"
   ```

   Expected: a runtime version such as `1.2.5` in `/maixapp/maixcam_lib.version`,
   a symlink such as `libmaixcam_lib.so -> /usr/lib/libmaixcam_lib.so.1.2.5` matching
   that version, and a non-empty version string from `sys.runtime_version()`.

### 6. Recovery Methods

1. **Revert to slot B** (if SSH access is still possible):

   ```sh
   /etc/init.d/S99checkboot systemB
   reboot
   ```

2. **Full recovery via AXDL**:
   - Firmware package: `maixcam2-2026-05-29-maixpy-v4.12.5.axp`
   - AXDL tool: <https://dl.sipeed.com/fileList/MaixCAM/MaixCAM2/Software/Tools/AXDL_V1.24.22.1.7z>
   - USB driver: <https://dl.sipeed.com/fileList/MaixCAM/MaixCAM2/Software/Tools/Driver_V1.20.46.1.7z>

3. **Bootloader recovery only**: Flash `boot_parts_*.axp` using AXDL, then reflash the `.img` via Win32DiskImager.

---

## 日本語

**実行環境:** ビルドは **Linux** が必要です（loop マウントと ext4 ツール）。
書き込みは **Windows**（Win32DiskImager、推奨）または **Linux**（`dd`）で行えます。
このページは書き込み手順のみを扱います。

### ⚠️ 注意事項

- **書き込みを実行すると eMMC の全データが消去されます。** 必要なデータは必ず事前にバックアップしてください。
- 対象機種は MaixCAM2（内蔵 eMMC 起動）です。`*_sd.img` は TF カード起動専用のため使用しないでください。

### 焼き込み前: 認証済みランタイムの退避（既存の実機）

すでに認証済みランタイムがある実機（`/maixapp/maixcam_lib.version` が存在し、
`/usr/lib/libmaixcam_lib.so` が `libmaixcam_lib.so.<ver>` へのシンボリックリンクになっている）
を焼き直す場合は、**書き込み前に**ランタイムを退避してください。書き込みで eMMC の全データが消えます。

実機上で実行:

```sh
cd / && tar -czf /tmp/maixcam2-runtime-backup.tar.gz \
  maixapp/maixcam_lib.version usr/lib/libmaixcam_lib.so*
```

アーカイブを PC へコピーします。ビルド時にイメージへ戻す場合は、Linux ビルドホストで
書き込み前に `sudo RUNTIME_BACKUP=/path/to/maixcam2-runtime-backup.tar.gz make slim` を実行します
（アーカイブ内に許可されるのは `maixapp/maixcam_lib.version` と
`usr/lib/libmaixcam_lib.so*` のみです）。別の方法として、書き込み後にアーカイブを実機へ戻し、
以下で復元できます:

```sh
cd / && tar -xzf /path/to/maixcam2-runtime-backup.tar.gz
```

ビルドスクリプトは `/maixapp/maixcam_lib.version` を偽装生成しません。認証済みランタイムは
保護または復元され、未認証イメージは初回起動後に `install_runtime` で導入します（下記参照）。

### 1. アップグレードモードへの移行

1. 本機の電源を切ります（USB ケーブルを外す）。
2. PC と本機を USB ケーブルで接続します。
3. 電源を入れ、**1 秒以内に Func（boot）ボタンを長押し**します。
4. **約 3 秒押し続けた後に離します**。

正常に認識されると、PC 側に約 29 GB の USB ドライブ（デバイス名 `Linux File-Stor Gadget` / シリアル `maixcam2`）が表示されます。

### 2. 書き込みツールの準備

**Win32DiskImager** を使用します。

```powershell
winget install Win32diskimager.win32diskimager
```

> **注意**: Rufus は独自パーティションレイアウトを認識できず「非対応のイメージです」と拒否されるため使用できません。

### 3. イメージの書き込み

1. Win32DiskImager を**管理者権限で実行**します。
2. **Image File** に `out/maixcam2-slim.img` を選択します。
3. **Device** で認識された約 29 GB のドライブを選択します（**誤って別のディスクを選ばないよう慎重に確認してください**）。
4. **Write** をクリックし、確認ダイアログで「はい」を押します。
5. 書き込み完了まで待機します（10.05 GiB、約 40 MB/s で 5〜10 分程度）。

> 書き込み後に Windows から「フォーマットしますか？」と警告されても、必ず **キャンセル** してください。

### 4. 代替手順: Linux 上で `dd` を使う場合

```bash
lsblk -o NAME,SIZE,MODEL,TRAN     # 約 29.1G かつ TRAN=usb のデバイス名を確認（例: /dev/sdb）
sudo dd if=out/maixcam2-slim.img of=/dev/sdX bs=4M conv=fsync status=progress
sync
```

> `/dev/sdX` の指定を誤ると PC のディスクが破壊されます。サイズ（29.1G）と `TRAN=usb` を必ず再確認してください。

### 5. 初回起動後の作業

実機へ SSH またはシリアルコンソールでログインし、以下のコマンドを実行します。

```sh
# rootfs を 29 GB 全域に拡張（必須）
resize2fs /dev/mmcblk0p17
df -h /

# 状態確認
uname -a
fw_printenv -n bootsystem
systemctl --failed
```

#### ランタイムの導入（`libmaixcam_lib`）

`RUNTIME_BACKUP` で認証済みランタイムを復元しなかった場合、イメージは公式の未認証
ランタイムのまま起動します。以下の手順で導入してください:

1. Wi-Fi 等でインターネットに接続し、DNS と時刻（`date`）を確認する
2. `/maixapp/apps/settings/settings install_runtime` を実行する
3. 以下で検証する:

   ```sh
   cat /maixapp/maixcam_lib.version
   ls -la /usr/lib/libmaixcam_lib.so*
   python3 -c "from maix import sys; print(repr(sys.runtime_version()))"
   ```

   正常例: `/maixapp/maixcam_lib.version` に `1.2.5` 等のバージョンが入り、
   `libmaixcam_lib.so -> /usr/lib/libmaixcam_lib.so.1.2.5` のようにバージョンと一致した
   シンボリックリンクが張られ、`sys.runtime_version()` が空でないバージョン文字列を返す。

### 6. 起動トラブル時の復旧

1. **B スロットへの切り替え**（SSH ログインが可能な場合）:

   ```sh
   /etc/init.d/S99checkboot systemB
   reboot
   ```

2. **AXDL による完全復旧**:
   - ファームウェア: `maixcam2-2026-05-29-maixpy-v4.12.5.axp`
   - AXDL ツール: <https://dl.sipeed.com/fileList/MaixCAM/MaixCAM2/Software/Tools/AXDL_V1.24.22.1.7z>
   - USB ドライバ: <https://dl.sipeed.com/fileList/MaixCAM/MaixCAM2/Software/Tools/Driver_V1.20.46.1.7z>

3. **ブートローダーのみの復旧**: AXDL で `boot_parts_*.axp` を書き込んだ後、再度 Win32DiskImager で `.img` を書き込み直します。
