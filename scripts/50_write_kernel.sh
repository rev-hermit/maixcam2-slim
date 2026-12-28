#!/bin/bash
# ビルドしたカーネル (p14)・DTB (p12)・カーネルモジュール (/soc/ko + /lib/modules + depmod) をイメージへ反映する
# Write the built kernel (p14), DTB (p12), and kernel modules (/soc/ko + /lib/modules + depmod) into the image.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/common.sh

require_root
require_cmd depmod
require_cmd modinfo

OUT_IMG=${OUT_IMG:-out/maixcam2-slim.img}
KERNEL_BIN=${KERNEL_BIN:-out/boot_signed.bin}
DTB_BIN=${DTB_BIN:-$DEFAULT_DTB_BIN}
MODULES_DIR=${MODULES_DIR:-$DEFAULT_MODULES_DIR}

[ -f "$OUT_IMG" ] || die "OUT_IMG がありません: $OUT_IMG"
[ -f "$KERNEL_BIN" ] || die "カーネルがありません: $KERNEL_BIN（先に make kernel）"
[ -f "$DTB_BIN" ] || die "署名済み DTB がありません: $DTB_BIN（先に make kernel）"
[ -d "$MODULES_DIR/soc" ] || die "カーネルモジュールがありません: $MODULES_DIR/soc（先に make kernel）"

ksize=$(stat -c %s "$KERNEL_BIN")
[ "$ksize" -le "$KERNEL_SIZE" ] || die "カーネルが p14 のサイズ (64MiB) を超えています: $ksize"

dtb_size=$(stat -c %s "$DTB_BIN")
[ "$dtb_size" -le "$DTB_SIZE" ] || die "DTB が p12 のサイズ (1MiB) を超えています: $dtb_size"

# ---------- 1. p14 (kernel slot A) ----------
log "p14 (kernel slot A) に書き込み"
dd if="$KERNEL_BIN" of="$OUT_IMG" bs=65536 seek=$((KERNEL_OFF / 65536)) conv=notrunc,fsync status=none

src_sha=$(sha256sum "$KERNEL_BIN" | awk '{print $1}')
img_sha=$(sha256_range "$OUT_IMG" "$KERNEL_OFF" "$ksize")
info "kernel file : $src_sha"
info "p14 in image: $img_sha"
[ "$src_sha" = "$img_sha" ] || die "p14 の内容が一致しません"
info "p15 (kernel slot B) はベースイメージのカーネルのまま（フォールバック）"

# ---------- 2. p12 (dtb slot A) ----------
log "p12 (dtb slot A) に書き込み"
# 旧 DTB の末尾ゴミを残さないため 1MiB 領域をゼロ埋めしてから書き込む
dd if=/dev/zero of="$OUT_IMG" bs=65536 seek=$((DTB_OFF / 65536)) count=$((DTB_SIZE / 65536)) conv=notrunc status=none
dd if="$DTB_BIN" of="$OUT_IMG" bs=65536 seek=$((DTB_OFF / 65536)) conv=notrunc,fsync status=none

dtb_src_sha=$(sha256sum "$DTB_BIN" | awk '{print $1}')
dtb_img_sha=$(sha256_range "$OUT_IMG" "$DTB_OFF" "$dtb_size")
info "dtb file    : $dtb_src_sha ($dtb_size bytes)"
info "p12 in image: $dtb_img_sha"
[ "$dtb_src_sha" = "$dtb_img_sha" ] || die "p12 (DTB) の内容が一致しません"
info "p13 (dtb slot B) はベースイメージの DTB のまま（フォールバック）"

# ---------- 3. rootfs (p17) へカーネルモジュール配置 + depmod ----------
MNT=$(mktemp -d /tmp/maixcam2_root.XXXXXX)
cleanup() { set +e; umount "$MNT" 2>/dev/null; rmdir "$MNT" 2>/dev/null; }
trap cleanup EXIT

log "rootfs (p17) をマウントしてカーネルモジュールを配置"
check_ext4_at "$OUT_IMG" "$ROOT_OFF"
mount -o loop,offset=$ROOT_OFF,sizelimit=$ROOT_SIZE "$OUT_IMG" "$MNT"
mkdir -p "$MNT/soc/ko" "$MNT/lib/modules/$KVER"

installed=0
for f in "$MODULES_DIR"/soc/*.ko; do
    [ -f "$f" ] || continue
    name=$(basename "$f")
    vm=$(modinfo -F vermagic "$f" 2>/dev/null || true)
    case "$vm" in
        "$KVER "*) ;;
        *) die "vermagic 不一致: $name -> '$vm'" ;;
    esac
    install -m 644 "$f" "$MNT/soc/ko/$name"
    installed=$((installed + 1))
done
[ "$installed" -gt 0 ] || die "配置する .ko が 0 件です: $MODULES_DIR/soc"
info "/soc/ko へ $installed 個の .ko を反映しました"

for mf in modules.order modules.builtin; do
    if [ -f "$MODULES_DIR/lib/modules/$KVER/$mf" ]; then
        install -m 644 "$MODULES_DIR/lib/modules/$KVER/$mf" "$MNT/lib/modules/$KVER/$mf"
    fi
done

log "depmod を実行 (/lib/modules/$KVER)"
sync_lib_modules_and_depmod "$MNT"

sync
umount "$MNT"
trap - EXIT
rmdir "$MNT" 2>/dev/null || true

log "完了（kernel p14 + dtb p12 + modules + depmod）"
