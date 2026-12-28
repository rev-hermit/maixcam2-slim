#!/bin/bash
# Sipeed SDK を取得し、カーネルへパッチを当ててビルド・署名する
# Fetch the Sipeed SDK, apply kernel patches, build and sign.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/common.sh

SDK_DIR=${SDK_DIR:-$HOME/maix/maix_ax620e_sdk}
PROJECT=${PROJECT:-$PROJECT_NAME}
OUT_BASE=$SDK_DIR/build/out/$PROJECT
KOBJ_DIR=$OUT_BASE/objs/kernel/linux/linux-$KVER
OSDRV_KO_DIR=$SDK_DIR/kernel/osdrv/out/arm64_glibc_linux-$KVER/ko
SDK_URL=https://github.com/sipeed/maix_ax620e_sdk
KERNEL_URL=https://github.com/sipeed/maix_ax620e_sdk_kernel.git

# 一部の submodule は git@github.com: 形式。SSH 鍵が無い環境（root など）でも
# 動くよう、https へ読み替える。
GIT_HTTPS=(-c url."https://github.com/".insteadOf="git@github.com:")

[ -n "${TC_DIR:-}" ] || die "TC_DIR を指定してください（aarch64 ツールチェーン）"
[ -x "$TC_DIR/bin/aarch64-none-linux-gnu-gcc" ] || die "ツールチェーンが見つかりません: $TC_DIR"

# ---------- 1. SDK ----------
if [ ! -d "$SDK_DIR/.git" ]; then
    log "SDK を clone（数 GB / 時間がかかります）"
    mkdir -p "$(dirname "$SDK_DIR")"
    git "${GIT_HTTPS[@]}" clone --depth 1 --shallow-submodules --recursive \
        "$SDK_URL" "$SDK_DIR"
fi

log "SDK のバージョン"
git -C "$SDK_DIR" log -1 --format='%h %ad %s' --date=short || true

# ---------- 2. kernel を HEAD へ ----------
# 明示的な https URL を使う（git@github.com: のままだと SSH 鍵が必要になる）
log "kernel を origin/main へ更新"
git "${GIT_HTTPS[@]}" -C "$SDK_DIR/kernel" fetch --depth 1 "$KERNEL_URL" main
git -C "$SDK_DIR/kernel" checkout FETCH_HEAD
git -C "$SDK_DIR/kernel" log -1 --format='%h %ad %s' --date=short

# ---------- 3. パッチ ----------
# git am は user.name/user.email を要求するため使わない。
# apply で作業ツリーに当てるだけにする（ビルドには十分）。
log "カーネルパッチを適用"
shopt -s nullglob
patches=(patches/kernel/*.patch)
[ ${#patches[@]} -gt 0 ] || die "patches/kernel/*.patch がありません"
for p in "${patches[@]}"; do
    abs=$(realpath "$p")
    name=$(basename "$p")
    if git -C "$SDK_DIR/kernel" apply --check "$abs" 2>/dev/null; then
        git -C "$SDK_DIR/kernel" apply "$abs"
        info "applied  $name"
    elif git -C "$SDK_DIR/kernel" apply --check --reverse "$abs" 2>/dev/null; then
        info "already applied  $name"
    else
        die "パッチを適用できません: $name"
    fi
done
git -C "$SDK_DIR/kernel" status --short | head -20 || true

# ---------- 4. ビルド ----------
export PATH="$TC_DIR/bin:$PATH"

log "initramfs を生成（プロジェクト prepare）"
make -C "$SDK_DIR/build/projects/$PROJECT" p=$PROJECT prepare

log "カーネル + モジュールをビルド"
make -C "$SDK_DIR/kernel/linux" p=$PROJECT all -j"$(nproc)"

log "署名（boot_signed.bin / _signed.dtb）"
make -C "$SDK_DIR/kernel/linux" p=$PROJECT install

log "生成物"
KERNEL_OUT="$OUT_BASE/images/boot_signed.bin"
DTB_OUT="$OUT_BASE/images/${PROJECT}_signed.dtb"
[ -f "$KERNEL_OUT" ] || die "boot_signed.bin が見つかりません: $KERNEL_OUT"
[ -f "$DTB_OUT" ] || die "署名済み DTB が見つかりません: $DTB_OUT"

dtb_sz=$(stat -c %s "$DTB_OUT")
[ "$dtb_sz" -le "$DTB_SIZE" ] || die "DTB が p12 のサイズ (1MiB) を超えています: $dtb_sz"

ls -l "$KERNEL_OUT" "$DTB_OUT"
sha256sum "$KERNEL_OUT" "$DTB_OUT"
mkdir -p out
cp -f "$KERNEL_OUT" out/boot_signed.bin
cp -f "$DTB_OUT" "out/${PROJECT}_signed.dtb"
info "out/boot_signed.bin と out/${PROJECT}_signed.dtb にコピーしました"

log "カーネルモジュールをステージング ($DEFAULT_MODULES_DIR)"
rm -rf "$DEFAULT_MODULES_DIR"
mkdir -p "$DEFAULT_MODULES_DIR/soc" "$DEFAULT_MODULES_DIR/lib/modules/$KVER"

# 1) カーネルツリー由来の再ビルド済み .ko（パッチ対象を含む）
for ko in $EXPECTED_INTREE_KO; do
    found=$(find "$KOBJ_DIR" -type f -name "$ko" 2>/dev/null | head -n 1 || true)
    [ -n "$found" ] || die "再ビルド済みモジュールが見つかりません: $ko (in $KOBJ_DIR)"
    install -m 644 "$found" "$DEFAULT_MODULES_DIR/soc/$ko"
    info "staged (in-tree) $ko"
done

# 2) AXERA 私有ドライバ .ko（既存の再ビルド済み .ko は上書きしない）
if [ -d "$OSDRV_KO_DIR" ]; then
    for f in "$OSDRV_KO_DIR"/*.ko; do
        [ -f "$f" ] || continue
        name=$(basename "$f")
        if [ ! -f "$DEFAULT_MODULES_DIR/soc/$name" ]; then
            install -m 644 "$f" "$DEFAULT_MODULES_DIR/soc/$name"
        fi
    done
fi
if [ -d "$OUT_BASE/rootfs/soc/ko" ]; then
    for f in "$OUT_BASE/rootfs/soc/ko"/*.ko; do
        [ -f "$f" ] || continue
        name=$(basename "$f")
        if [ ! -f "$DEFAULT_MODULES_DIR/soc/$name" ]; then
            install -m 644 "$f" "$DEFAULT_MODULES_DIR/soc/$name"
        fi
    done
fi

# 3) vermagic 検証と modules.order / modules.builtin のステージング
# 注意: /soc/ko/*.ko は auto_load_all_drv.sh / wifi.sh が引数付き insmod で読むため、
#       /lib/modules/$KVER/extra へはコピーしない（udev 自動ロードによる ax_cmm パニック防止）。
require_cmd modinfo
ko_count=0
for f in "$DEFAULT_MODULES_DIR"/soc/*.ko; do
    [ -f "$f" ] || continue
    ko_count=$((ko_count + 1))
    vm=$(modinfo -F vermagic "$f" 2>/dev/null || true)
    case "$vm" in
        "$KVER "*) ;;
        *) die "vermagic 不一致: $(basename "$f") -> '$vm' (expected prefix '$KVER ')" ;;
    esac
done
[ "$ko_count" -gt 0 ] || die "ステージされた .ko が 0 件です"
for mf in modules.order modules.builtin; do
    if [ -f "$KOBJ_DIR/$mf" ]; then
        install -m 644 "$KOBJ_DIR/$mf" "$DEFAULT_MODULES_DIR/lib/modules/$KVER/$mf"
    fi
done
(cd "$DEFAULT_MODULES_DIR/soc" && sha256sum *.ko > ../SHA256SUMS)
info "合計 $ko_count 個の .ko をステージングしました（全件 vermagic=$KVER* 確認済み）"
