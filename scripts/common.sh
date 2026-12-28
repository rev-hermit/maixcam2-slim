#!/bin/bash
# 共通設定・ヘルパー
set -euo pipefail

# MaixCAM2 (AX630C eMMC) の固定レイアウト（U-Boot の blkdevparts 由来）
#   この基板は MBR/GPT ではなく、U-Boot がパーティションを定義している
ROOT_OFF=291241984      # rootfs (p17)
ROOT_SIZE=10502537216
BOOT_OFF=157024256      # boot (p16, FAT32)
BOOT_SIZE=134217728
KERNEL_OFF=22806528     # kernel A (p14)
KERNEL_B_OFF=89915392   # kernel B (p15)

# ベースイメージ（2026-05-29 / MaixPy 4.12.5）の総サイズ
EXPECTED_IMG_SIZE=10793779200

# 想定するベースイメージ
EXPECTED_VER="maixcam2-2026-05-29-maixpy-v4.12.5"

# Python パッケージの keep リスト（site-packages 直下の名前。`*` グロブ使用可）
# requests は settings / app_store の最新版確認・ランタイム取得で使われるため、
# その必須依存（urllib3 / charset_normalizer / idna / certifi）も含めて保持する。
# .dist-info はバージョンが変わっても消さないようワイルドカードで指定する。
KEEP_PKGS="maix maixpy maixpy-*.dist-info axengine axengine-*.dist-info \
PIL pillow.libs pillow-*.dist-info numpy numpy.libs numpy-*.dist-info \
yaml _yaml pyyaml-*.dist-info pip pip-*.dist-info \
setuptools setuptools-*.dist-info pkg_resources \
packaging packaging-*.dist-info psutil psutil-*.dist-info \
_distutils_hack distutils-precedence.pth typing_extensions.py \
typing_extensions-*.dist-info README.txt \
requests requests-*.dist-info urllib3 urllib3-*.dist-info \
charset_normalizer charset_normalizer-*.dist-info \
idna idna-*.dist-info certifi certifi-*.dist-info"

# アプリの keep リスト（/maixapp/apps 直下の名前）
KEEP_APPS=" launcher settings app_store gen_app_info.py app.info "

log()  { printf '\n=== %s ===\n' "$*"; }
info() { printf '  %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "root 権限が必要です（sudo で実行してください）"
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "$1 が見つかりません"
}

# ext4 のマジックがオフセット位置にあるか確認
check_ext4_at() {
    local img="$1" off="$2"
    local magic
    magic=$(od -An -tx1 -j $((off + 1080)) -N 2 "$img" | tr -d ' \n')
    [ "$magic" = "53ef" ] || die "ext4 マジックが見つかりません (offset=$off, magic=$magic)"
}

# イメージ内の指定範囲の SHA-256 を返す
# （dd | head は SIGPIPE で pipefail に引っかかるため、一時ファイル経由にする）
sha256_range() {
    local img="$1" off="$2" len="$3"
    [ $((off % 65536)) -eq 0 ] || die "offset は 64KiB 境界である必要があります: $off"
    local tmp blocks
    blocks=$(( (len + 65535) / 65536 ))
    tmp=$(mktemp)
    dd if="$img" bs=65536 skip=$((off / 65536)) count="$blocks" status=none of="$tmp"
    truncate -s "$len" "$tmp"
    sha256sum "$tmp" | awk '{print $1}'
    rm -f "$tmp"
}

# 2026-05-29 ベースイメージの boot_signed.bin のサイズ（B スロット確認用）
BASE_KERNEL_LEN=8556368

# rootfs マウントポイント内の認証済みランタイム状態を判定する
# 出力: authenticated <ver> | unauthenticated | fake <reason> | broken <reason>
# 注意: /usr/lib/libmaixcam_lib.so は /usr/lib/... への絶対シンボリックリンクに
#       なり得るため、ホスト側ではなくマウント先 ($mnt) 内でリンク先を解決する。
runtime_status() {
    local mnt="$1"
    local ver_file="$mnt/maixapp/maixcam_lib.version"
    local lib="$mnt/usr/lib/libmaixcam_lib.so"
    local has_ver=0 ver="" link="" base="" tpath="" rev="" revbase=""

    if [ -L "$ver_file" ] || { [ -e "$ver_file" ] && [ ! -f "$ver_file" ]; }; then
        printf 'fake maixcam_lib.version が通常ファイルではありません\n'
        return 0
    fi
    if [ -f "$ver_file" ]; then
        has_ver=1
        ver=$(tr -d '[:space:]' < "$ver_file" 2>/dev/null || true)
        if [ -z "$ver" ]; then
            printf 'broken maixcam_lib.version が空です\n'
            return 0
        fi
    fi

    if [ -L "$lib" ]; then
        link=$(readlink "$lib")
        base=$(basename "$link")
        if [ "$base" = "libmaixcam_lib.so" ]; then
            printf 'fake libmaixcam_lib.so が自分自身または libmaixcam_lib.so を指しています\n'
            return 0
        fi
        if [ "$has_ver" -eq 1 ] && [ "$base" = "libmaixcam_lib.so.$ver" ]; then
            if [ "$ver" = "4.12.5" ]; then
                printf 'fake version=4.12.5 は MaixPy バージョンであり runtime バージョンではありません\n'
                return 0
            fi
            case "$link" in
                "libmaixcam_lib.so.$ver"|"/usr/lib/libmaixcam_lib.so.$ver"|"./libmaixcam_lib.so.$ver")
                    ;;
                *)
                    printf 'broken libmaixcam_lib.so -> %s は許可外のリンク先です\n' "$link"
                    return 0 ;;
            esac
            tpath="$mnt/usr/lib/libmaixcam_lib.so.$ver"
            if [ -f "$tpath" ] && [ ! -L "$tpath" ]; then
                printf 'authenticated %s\n' "$ver"
                return 0
            fi
            printf 'broken libmaixcam_lib.so -> %s の実体が存在しません\n' "$link"
            return 0
        fi
        if [ "$has_ver" -eq 1 ] && [ -L "$mnt/usr/lib/libmaixcam_lib.so.$ver" ]; then
            rev=$(readlink "$mnt/usr/lib/libmaixcam_lib.so.$ver")
            revbase=$(basename "$rev")
            if [ "$revbase" = "libmaixcam_lib.so" ]; then
                printf 'fake libmaixcam_lib.so.%s が libmaixcam_lib.so への逆リンクです\n' "$ver"
                return 0
            fi
        fi
        printf 'broken libmaixcam_lib.so -> %s (version=%s)\n' "$link" "${ver:-missing}"
        return 0
    fi

    if [ -f "$lib" ]; then
        if [ "$has_ver" -eq 1 ]; then
            if [ -L "$mnt/usr/lib/libmaixcam_lib.so.$ver" ]; then
                rev=$(readlink "$mnt/usr/lib/libmaixcam_lib.so.$ver")
                revbase=$(basename "$rev")
                if [ "$revbase" = "libmaixcam_lib.so" ]; then
                    printf 'fake libmaixcam_lib.so.%s が libmaixcam_lib.so への逆リンクです\n' "$ver"
                    return 0
                fi
            fi
            printf 'fake maixcam_lib.version=%s があるのに libmaixcam_lib.so が通常ファイルです\n' "$ver"
            return 0
        fi
        printf 'unauthenticated\n'
        return 0
    fi

    if [ "$has_ver" -eq 1 ]; then
        printf 'broken maixcam_lib.version=%s はあるが libmaixcam_lib.so がありません\n' "$ver"
    else
        printf 'unauthenticated\n'
    fi
}
