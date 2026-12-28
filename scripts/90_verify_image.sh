#!/bin/bash
# 完成したイメージの整合性を検証する / Verify the resulting image
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/common.sh

OUT_IMG=${OUT_IMG:-out/maixcam2-slim.img}
KERNEL_BIN=${KERNEL_BIN:-out/boot_signed.bin}
DTB_BIN=${DTB_BIN:-$DEFAULT_DTB_BIN}
MODULES_DIR=${MODULES_DIR:-$DEFAULT_MODULES_DIR}
[ -f "$OUT_IMG" ] || die "OUT_IMG がありません: $OUT_IMG"

require_root
require_cmd depmod
require_cmd modinfo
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
        fail "p14 (slot A) が $KERNEL_BIN と不一致（expected=$src_sha actual=$img_sha）"
    fi
else
    info "p14 (slot A) : $KERNEL_BIN が無いためスキップ"
fi
info "p15 (slot B) : $(sha256_range "$OUT_IMG" "$KERNEL_B_OFF" "$BASE_KERNEL_LEN")"

log "dtb slots"
if [ -f "$DTB_BIN" ]; then
    dlen=$(stat -c %s "$DTB_BIN")
    if [ "$dlen" -gt "$DTB_SIZE" ]; then
        fail "DTB サイズ超過: $dlen > $DTB_SIZE"
    else
        dsrc_sha=$(sha256sum "$DTB_BIN" | awk '{print $1}')
        dimg_sha=$(sha256_range "$OUT_IMG" "$DTB_OFF" "$dlen")
        info "p12 (slot A) : $dimg_sha ($dlen bytes)"
        if [ "$dsrc_sha" = "$dimg_sha" ]; then
            info "  -> $DTB_BIN と一致"
        else
            fail "p12 (slot A) が $DTB_BIN と不一致（expected=$dsrc_sha actual=$dimg_sha）"
        fi
    fi
else
    info "p12 (slot A) : $DTB_BIN が無いためスキップ"
fi
info "p13 (slot B) : $(sha256_range "$OUT_IMG" "$DTB_B_OFF" "$DTB_B_SIZE") (1MiB raw)"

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

info "--- kernel modules (/soc/ko & /lib/modules/$KVER) ---"
for ko in $EXPECTED_INTREE_KO $EXPECTED_AXERA_KO; do
    path="$MNT/soc/ko/$ko"
    if [ ! -f "$path" ]; then
        fail "/soc/ko/$ko が存在しません"
        continue
    fi
    vm=$(modinfo -F vermagic "$path" 2>/dev/null || true)
    case "$vm" in
        "$KVER "*) ;;
        *) fail "/soc/ko/$ko の vermagic が不正: '$vm'" ;;
    esac
done
if [ -d "$MODULES_DIR/soc" ]; then
    matched_ko=0
    for f in "$MODULES_DIR"/soc/*.ko; do
        [ -f "$f" ] || continue
        name=$(basename "$f")
        if [ ! -f "$MNT/soc/ko/$name" ]; then
            fail "ステージ済みモジュールが /soc/ko に未反映: $name"
            continue
        fi
        s1=$(sha256sum "$f" | awk '{print $1}')
        s2=$(sha256sum "$MNT/soc/ko/$name" | awk '{print $1}')
        if [ "$s1" != "$s2" ]; then
            fail "/soc/ko/$name の SHA-256 が $MODULES_DIR/soc/$name と不一致"
        else
            matched_ko=$((matched_ko + 1))
        fi
    done
    info "ステージ済み .ko 照合 OK: $matched_ko 件"
else
    info "ステージ済みモジュール ($MODULES_DIR/soc) 無し — /soc/ko の存在・vermagic のみ検証"
fi

MOD_DEP="$MNT/lib/modules/$KVER/modules.dep"
MOD_ALIAS="$MNT/lib/modules/$KVER/modules.alias"
if [ ! -f "$MOD_DEP" ] || [ ! -f "$MOD_ALIAS" ]; then
    fail "/lib/modules/$KVER/modules.dep または modules.alias が存在しません"
else
    # /soc/ko 由来モジュールを /lib/modules/$KVER/extra へ置くと udev が ax_cmm 等を
    # 引数なしで自動ロードしてカーネルパニックを起こすため、混入を禁止する
    extra_kos=$(find "$MNT/lib/modules/$KVER/extra" -type f -name '*.ko' 2>/dev/null || true)
    if [ -n "$extra_kos" ]; then
        fail "/lib/modules/$KVER/extra に .ko が残存しています（udev 誤ロードによるブートループ原因）: $extra_kos"
    fi
    for f in "$MNT"/soc/ko/*.ko; do
        [ -f "$f" ] || continue
        base=$(basename "$f" .ko)
        alt="${base//-/_}"
        if grep -qE "(^|[[:space:]/])(${base}|${alt})(\.ko)?(:|[[:space:]]|$)" "$MOD_DEP"; then
            fail "modules.dep に /soc/ko 由来モジュールが混入しています: $base"
        fi
        if grep -qE "(^|[[:space:]])(${base}|${alt})([[:space:]]|$)" "$MOD_ALIAS"; then
            fail "modules.alias に /soc/ko 由来モジュールが混入しています: $base"
        fi
    done
    if depmod -n -b "$MNT" "$KVER" >/dev/null 2>&1; then
        info "depmod 検証 OK: /soc/ko 由来モジュールの modules.dep/alias 混入なし ($(wc -l < "$MOD_DEP") エントリ)"
    else
        fail "depmod -n -b \"$MNT\" $KVER が失敗しました"
    fi
fi

info "--- disabled/masked systemd units ---"
masked_ok=0
for u in $DISABLED_UNITS; do
    if ! unit_installed_in_rootfs "$MNT" "$u"; then
        info "skip (not installed) $u"
        continue
    fi
    link_target=$(readlink "$MNT/etc/systemd/system/$u" 2>/dev/null || true)
    if [ "$link_target" != "/dev/null" ]; then
        fail "$u が mask されていません (/etc/systemd/system/$u -> '${link_target:-missing}')"
    fi
    wants_left=$(find "$MNT/etc/systemd/system" "$MNT/lib/systemd/system" "$MNT/usr/lib/systemd/system" \
        -maxdepth 2 -path '*.wants/*' -name "$u" 2>/dev/null || true)
    if [ -n "$wants_left" ]; then
        fail "$u の wants リンクが残存: $wants_left"
    fi
    base="${u%.service}"
    if [ "$u" != "$base" ]; then
        rc_left=$(find "$MNT"/etc/rc*.d -maxdepth 1 -name "S*${base}" 2>/dev/null || true)
        if [ -n "$rc_left" ]; then
            fail "$u の SysV 起動リンクが残存: $rc_left"
        fi
    fi
    if command -v systemctl >/dev/null 2>&1; then
        st=$(systemctl --root="$MNT" is-enabled "$u" 2>/dev/null || true)
        if [ -n "$st" ] && [ "$st" != "masked" ]; then
            fail "systemctl is-enabled $u = '$st' (expected 'masked')"
        fi
    fi
    masked_ok=$((masked_ok + 1))
done
info "不要 unit 無効化・マスク検証完了: $masked_ok 件チェック"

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
du -sh "$MNT/maixapp" "$MNT/usr/local/lib/python3.13/site-packages" "$MNT/root/models" "$MNT/soc/ko" "$MNT/lib/modules/$KVER" 2>/dev/null || true
df -h "$MNT" | tail -1

umount "$MNT"
trap - EXIT
rmdir "$MNT" 2>/dev/null || true

if [ "$FAILS" -gt 0 ]; then
    die "検証失敗: ${FAILS} 件の問題を検出しました"
fi

log "OK"
