#!/bin/bash
# rootfs を最小化する（デモアプリ・モデル・不要パッケージを削除）
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/common.sh

require_root
OUT_IMG=${OUT_IMG:-out/maixcam2-slim.img}
[ -f "$OUT_IMG" ] || die "OUT_IMG がありません。先に make prepare を実行してください: $OUT_IMG"

MNT=$(mktemp -d /tmp/maixcam2_root.XXXXXX)
cleanup() { set +e; umount "$MNT" 2>/dev/null; rmdir "$MNT" 2>/dev/null; }
trap cleanup EXIT

log "rootfs をマウント"
mount -o loop,offset=$ROOT_OFF,sizelimit=$ROOT_SIZE "$OUT_IMG" "$MNT"
df -h "$MNT" | tail -1

# ---------- 1. デモモデル ----------
log "デモモデルを削除 (/root/models)"
rm -rf "$MNT"/root/models/*
mkdir -p "$MNT/root/models"

# ---------- 2. デモアプリ ----------
log "デモアプリを削除"
for p in "$MNT"/maixapp/apps/*; do
    n=$(basename "$p")
    case "$KEEP_APPS" in
        *" $n "*) info "keep $n" ;;
        *)        rm -rf "$p" ;;
    esac
done
info "残り: $(ls "$MNT/maixapp/apps" | tr '\n' ' ')"

log "app.info を差し替え"
install -m 644 patches/rootfs/maixapp.app.info "$MNT/maixapp/apps/app.info"

# ---------- 3. デモ写真 ----------
log "デモ写真を削除 (/maixapp/share/picture)"
rm -rf "$MNT"/maixapp/share/picture/*
mkdir -p "$MNT/maixapp/share/picture"

# ---------- 4. Python パッケージ ----------
log "不要な Python パッケージを削除"
SITE="$MNT/usr/local/lib/python3.13/site-packages"
[ -d "$SITE" ] || die "site-packages が見つかりません: $SITE"
read -r -a keep_pkgs <<< "$KEEP_PKGS"
for p in "$SITE"/*; do
    [ -e "$p" ] || [ -L "$p" ] || continue
    n=$(basename "$p")
    keep=0
    for k in "${keep_pkgs[@]}"; do
        case "$n" in
            $k) keep=1; break ;;
        esac
    done
    [ $keep -eq 1 ] || rm -rf "$p"
done
rm -rf "$SITE/__pycache__"
info "残り $(ls "$SITE" | wc -l) エントリ / $(du -sh "$SITE" | cut -f1)"

# ---------- 5. LLM ヘルパー ----------
log "/opt/scripts/llm を削除"
rm -rf "$MNT/opt/scripts/llm"

# ---------- 6. ランタイム (libmaixcam_lib) の保護・復元 ----------
# 公式ベースイメージは未認証の /usr/lib/libmaixcam_lib.so のみを同梱し、
# /maixapp/maixcam_lib.version を持たない。正規の認証済みランタイムは
# 初回起動後にネットワーク接続・時刻同期を行い
#   /maixapp/apps/settings/settings install_runtime
# を実行して導入する。ここでは偽装ファイルの生成は一切行わず、
#   - 既に認証済みなら保護（上書き・削除しない）
#   - RUNTIME_BACKUP (tar.gz) が指定されれば検証して復元
#   - 未認証なら初回起動後の正規手順を案内
# のみを行う。

cleanup_fake_runtime() {
    local mnt="$1"
    local ver_file="$mnt/maixapp/maixcam_lib.version"
    local lib="$mnt/usr/lib/libmaixcam_lib.so"
    local f target

    # libmaixcam_lib.so の実体（通常ファイル）が無い場合は自動削除しない
    if [ ! -f "$lib" ] || [ -L "$lib" ]; then
        return 0
    fi
    if [ -f "$ver_file" ] || [ -L "$ver_file" ]; then
        rm -f "$ver_file"
        info "偽装ファイルを削除: /maixapp/maixcam_lib.version"
    fi
    for f in "$mnt"/usr/lib/libmaixcam_lib.so.*; do
        [ -L "$f" ] || continue
        target=$(readlink "$f")
        if [ "$(basename "$target")" = "libmaixcam_lib.so" ]; then
            rm -f "$f"
            info "偽装リンクを削除: /usr/lib/$(basename "$f") -> $target"
        fi
    done
}

restore_runtime_backup() {
    local mnt="$1" archive="$2"
    local stage entry norm suffix entries=0
    local ver link sver_file slib after

    [ -f "$archive" ] || die "RUNTIME_BACKUP が見つかりません: $archive"
    tar -tzf "$archive" >/dev/null 2>&1 || die "RUNTIME_BACKUP が tar.gz として読めません: $archive"

    # パス走査・絶対パス・許可外パスを拒否（許可: maixcam_lib.version と libmaixcam_lib.so* のみ）
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        entries=$((entries + 1))
        norm="$entry"
        while [ "${norm#./}" != "$norm" ]; do norm="${norm#./}"; done
        case "$norm" in
            /*|*..*|*\\*)
                die "RUNTIME_BACKUP に不正なパスが含まれます: $entry" ;;
            maixapp/maixcam_lib.version|usr/lib/libmaixcam_lib.so)
                ;;
            usr/lib/libmaixcam_lib.so.*)
                suffix="${norm#usr/lib/libmaixcam_lib.so.}"
                case "$suffix" in
                    ""|*/*|.*)
                        die "RUNTIME_BACKUP に不正なパスが含まれます: $entry" ;;
                esac
                ;;
            *)
                die "RUNTIME_BACKUP に許可外のパスが含まれます: $entry" ;;
        esac
    done < <(tar -tzf "$archive")
    [ "$entries" -gt 0 ] || die "RUNTIME_BACKUP が空です: $archive"

    stage=$(mktemp -d /tmp/maixcam2_runtime.XXXXXX)
    if ! tar -xzf "$archive" -C "$stage" --no-same-owner; then
        rm -rf "$stage"
        die "RUNTIME_BACKUP の展開に失敗しました: $archive"
    fi

    sver_file="$stage/maixapp/maixcam_lib.version"
    slib="$stage/usr/lib/libmaixcam_lib.so"

    if [ ! -f "$sver_file" ] || [ -L "$sver_file" ]; then
        rm -rf "$stage"
        die "RUNTIME_BACKUP に通常ファイルの /maixapp/maixcam_lib.version がありません"
    fi
    ver=$(tr -d '[:space:]' < "$sver_file")
    if [ -z "$ver" ] || [ "$ver" = "4.12.5" ] || ! [[ "$ver" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        rm -rf "$stage"
        die "RUNTIME_BACKUP のバージョンが認証済みランタイムとして不正です: '$ver'"
    fi
    if [ ! -L "$slib" ]; then
        rm -rf "$stage"
        die "RUNTIME_BACKUP の /usr/lib/libmaixcam_lib.so がシンボリックリンクではありません"
    fi
    link=$(readlink "$slib")
    case "$link" in
        "libmaixcam_lib.so.$ver"|"/usr/lib/libmaixcam_lib.so.$ver"|"./libmaixcam_lib.so.$ver")
            ;;
        *)
            rm -rf "$stage"
            die "RUNTIME_BACKUP の libmaixcam_lib.so のリンク先が不正です: $link" ;;
    esac
    if [ ! -f "$stage/usr/lib/libmaixcam_lib.so.$ver" ] || [ -L "$stage/usr/lib/libmaixcam_lib.so.$ver" ]; then
        rm -rf "$stage"
        die "RUNTIME_BACKUP に実体 /usr/lib/libmaixcam_lib.so.$ver がありません"
    fi
    for entry in "$stage"/usr/lib/libmaixcam_lib.so.*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        if [ "$(basename "$entry")" != "libmaixcam_lib.so.$ver" ]; then
            rm -rf "$stage"
            die "RUNTIME_BACKUP にバージョン不一致のファイルがあります: $(basename "$entry")"
        fi
    done

    # 既存のランタイム関連ファイルを置き換えて復元
    rm -f "$mnt/maixapp/maixcam_lib.version" "$mnt/usr/lib/libmaixcam_lib.so" \
          "$mnt"/usr/lib/libmaixcam_lib.so.*
    cp -a "$sver_file" "$mnt/maixapp/maixcam_lib.version"
    cp -a "$stage/usr/lib/libmaixcam_lib.so.$ver" "$mnt/usr/lib/"
    cp -a "$slib" "$mnt/usr/lib/"
    rm -rf "$stage"

    after=$(runtime_status "$mnt")
    [ "${after%% *}" = "authenticated" ] || die "復元後のランタイム検証に失敗しました: $after"
}

log "ランタイム (libmaixcam_lib) の状態確認"
RUNTIME_BACKUP=${RUNTIME_BACKUP:-}
if [ -n "$RUNTIME_BACKUP" ]; then
    log "認証済みランタイムを RUNTIME_BACKUP から復元"
    restore_runtime_backup "$MNT" "$RUNTIME_BACKUP"
    info "復元しました: $(runtime_status "$MNT")"
else
    status=$(runtime_status "$MNT")
    kind=${status%% *}
    case "$kind" in
        authenticated)
            info "認証済みランタイムを保護 (変更しません): version=${status#* }"
            ;;
        fake)
            info "警告: 偽装/不整合なランタイムを検出: ${status#* }"
            cleanup_fake_runtime "$MNT"
            status=$(runtime_status "$MNT")
            info "現在の状態: $status"
            info "初回起動後、Wi-Fi 等でインターネット接続・DNS・時刻 (date) を確認し、"
            info "/maixapp/apps/settings/settings install_runtime を実行してください。"
            ;;
        broken)
            info "警告: ランタイムが不完全です: ${status#* }"
            info "RUNTIME_BACKUP を指定して復元するか、初回起動後に"
            info "/maixapp/apps/settings/settings install_runtime を実行してください。"
            ;;
        *)
            info "未認証ランタイム（公式ベースのまま）。偽装ファイルは生成しません。"
            info "初回起動後、Wi-Fi 等でインターネット接続・DNS・時刻 (date) を確認し、"
            info "/maixapp/apps/settings/settings install_runtime を実行してください。"
            ;;
    esac
fi

# ---------- 7. 不要 unit の無効化・マスク ----------
log "不要な systemd unit を無効化・マスク"
require_cmd systemctl
for u in $DISABLED_UNITS; do
    if ! unit_installed_in_rootfs "$MNT" "$u"; then
        info "skip (not installed) $u"
        continue
    fi
    # static unit は disable で非ゼロになるため best-effort とし、残存リンク削除 + mask で確実に止める
    systemctl --root="$MNT" disable "$u" >/dev/null 2>&1 || true
    rm -f "$MNT"/etc/systemd/system/*.wants/"$u" \
          "$MNT"/lib/systemd/system/*.wants/"$u" \
          "$MNT"/usr/lib/systemd/system/*.wants/"$u" 2>/dev/null || true
    base="${u%.service}"
    if [ "$u" != "$base" ]; then
        rm -f "$MNT"/etc/rc*.d/S*"$base" 2>/dev/null || true
    fi
    mkdir -p "$MNT/etc/systemd/system"
    ln -sfn /dev/null "$MNT/etc/systemd/system/$u"
    info "masked $u"
done
if [ -f "$MNT/etc/default/motd-news" ]; then
    sed -i 's/^ENABLED=.*/ENABLED=0/' "$MNT/etc/default/motd-news"
    grep -q '^ENABLED=' "$MNT/etc/default/motd-news" || echo 'ENABLED=0' >> "$MNT/etc/default/motd-news"
    info "disabled /etc/default/motd-news (ENABLED=0)"
fi

# ---------- 8. /lib/modules/$KVER の同期と depmod ----------
log "カーネルモジュールの depmod 準備 (/lib/modules/$KVER)"
sync_lib_modules_and_depmod "$MNT"

# ---------- 9. ログ・キャッシュ整理 ----------
log "journal / apt キャッシュを整理"
rm -rf "$MNT"/var/log/journal/* 2>/dev/null || true
rm -f "$MNT"/var/cache/apt/archives/*.deb 2>/dev/null || true

log "結果"
du -sh "$MNT/maixapp/apps" "$MNT/usr/local/lib/python3.13/site-packages" "$MNT/root/models" 2>/dev/null || true
df -h "$MNT" | tail -1

log "アンマウント"
umount "$MNT"
trap - EXIT
rmdir "$MNT" 2>/dev/null || true

log "ファイルシステム検査"
LOOP=$(losetup -f --show --offset=$ROOT_OFF --sizelimit=$ROOT_SIZE "$OUT_IMG")
e2fsck -fy "$LOOP" 2>&1 | tail -5 || true
dumpe2fs -h "$LOOP" 2>/dev/null | grep -iE 'block count|free blocks|block size' || true
losetup -d "$LOOP"

log "完了"
