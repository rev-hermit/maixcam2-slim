#!/bin/bash
# 完成したイメージの整合性を検証する / Verify the resulting image
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/common.sh

OUT_IMG=${OUT_IMG:-out/maixcam2-slim.img}
KERNEL_BIN=${KERNEL_BIN:-out/boot_signed.bin}
[ -f "$OUT_IMG" ] || die "OUT_IMG がありません: $OUT_IMG"

require_root
MNT=$(mktemp -d /tmp/maixcam2_verify.XXXXXX)
trap 'set +e; umount "$MNT" 2>/dev/null; rmdir "$MNT" 2>/dev/null' EXIT

FAILS=0
fail() {
    printf '  FAIL: %s\n' "$*" >&2
    FAILS=$((FAILS + 1))
}

log "image"
ls -l "$OUT_IMG"
sha256sum "$OUT_IMG"

log "kernel slots"
if [ -f "$KERNEL_BIN" ]; then
    klen=$(stat -c %s "$KERNEL_BIN")
    src_sha=$(sha256sum "$KERNEL_BIN" | awk '{print $1}')
    img_sha=$(sha256_range "$OUT_IMG" "$KERNEL_OFF" "$klen")
    info "p14 (slot A) : $img_sha"
    if [ "$src_sha" = "$img_sha" ]; then
        info "  -> $KERNEL_BIN と一致"
    else
        info "  -> 不一致（$KERNEL_BIN = $src_sha）"
    fi
else
    info "p14 (slot A) : $KERNEL_BIN が無いためスキップ"
fi
info "p15 (slot B) : $(sha256_range "$OUT_IMG" "$KERNEL_B_OFF" "$BASE_KERNEL_LEN")"

log "rootfs"
check_ext4_at "$OUT_IMG" "$ROOT_OFF"
mount -o loop,ro,offset=$ROOT_OFF,sizelimit=$ROOT_SIZE "$OUT_IMG" "$MNT"

info "--- apps ---"
ls "$MNT/maixapp/apps"
info "--- app.info ---"
grep -E '^\[' "$MNT/maixapp/apps/app.info" || true
info "--- models (should be empty) ---"
ls -A "$MNT/root/models" || true
info "--- site-packages ($(ls "$MNT/usr/local/lib/python3.13/site-packages" | wc -l) entries) ---"
ls "$MNT/usr/local/lib/python3.13/site-packages"
info "--- runtime (libmaixcam_lib) ---"
status=$(runtime_status "$MNT")
kind=${status%% *}
detail=${status#* }
case "$kind" in
    authenticated)
        info "認証済みランタイム: version=$detail"
        info "  /maixapp/maixcam_lib.version = $detail"
        info "  /usr/lib/libmaixcam_lib.so -> $(readlink "$MNT/usr/lib/libmaixcam_lib.so")"
        info "  実体サイズ: $(stat -c %s "$MNT/usr/lib/libmaixcam_lib.so.$detail" 2>/dev/null) bytes"
        ;;
    unauthenticated)
        info "未認証（公式ベースのまま）: 初回起動後にネットワーク接続・時刻 (date) を確認し"
        info "  /maixapp/apps/settings/settings install_runtime を実行してください"
        ;;
    fake)
        fail "偽装/不整合なランタイム状態を検出: $detail"
        ;;
    broken)
        fail "ランタイム状態が不完全: $detail"
        ;;
esac
if [ -e "$MNT/maixapp/maixcam_lib.version" ] || [ -L "$MNT/maixapp/maixcam_lib.version" ]; then
    info "--- /maixapp/maixcam_lib.version ---"
    ls -la "$MNT/maixapp/maixcam_lib.version"
    cat "$MNT/maixapp/maixcam_lib.version" 2>/dev/null || true
    printf '\n'
fi
info "--- /usr/lib/libmaixcam_lib.so* ---"
ls -la "$MNT"/usr/lib/libmaixcam_lib.so* 2>/dev/null || info "(missing)"
info "--- sizes ---"
du -sh "$MNT/maixapp" "$MNT/usr/local/lib/python3.13/site-packages" "$MNT/root/models" 2>/dev/null || true
df -h "$MNT" | tail -1

umount "$MNT"
trap - EXIT
rmdir "$MNT" 2>/dev/null || true

if [ "$FAILS" -gt 0 ]; then
    die "検証失敗: ${FAILS} 件の問題を検出しました"
fi

log "OK"
