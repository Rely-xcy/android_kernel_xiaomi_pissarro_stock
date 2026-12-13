#!/data/data/com.termux/files/usr/bin/bash
# ============================================================================
# Rely 内核一键构建（Termux / ZeroTermux 内直接运行）
#
#   bash rely-build.sh                 默认装在 ~/rely-kernel
#   bash rely-build.sh /path/to/dir    指定目录
#
#   环境变量：
#     JOBS=8        并行度，默认 nproc
#     KEEP_OUT=1    复用已有 out/ 做增量构建
#     NO_LTO=1      关掉 CONFIG_LTO_CLANG（快一些，产物不同）
# ============================================================================
set -euo pipefail

REPO_URL="https://github.com/Rely-xcy/android_kernel_xiaomi_pissarro_stock.git"
REPO_BRANCH="main"
WORKDIR="${1:-$HOME/rely-kernel}"
JOBS="${JOBS:-$(nproc)}"
KEEP_OUT="${KEEP_OUT:-0}"
NO_LTO="${NO_LTO:-0}"

say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '  \033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m[WARN]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m[FAIL] %s\033[0m\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 0. 环境
# ---------------------------------------------------------------------------
say "环境检查"
[ -n "${PREFIX:-}" ] || die "不在 Termux 里（PREFIX 未设置）"
[ -d "$PREFIX" ]     || die "PREFIX 目录不存在：$PREFIX"
[ "$(uname -m)" = "aarch64" ] || die "本内核目标 arm64，当前是 $(uname -m)"

FREE_GB=$(( $(df -Pk "$HOME" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
say "可用空间 ${FREE_GB}GB（源码约 1GB，构建产物约 4-6GB）"
[ "$FREE_GB" -ge 8 ] || warn "空间偏紧，可能中途失败"

# ---------------------------------------------------------------------------
# 1. 工具链（用 Termux 自带 pkg，不拉 AOSP clang）
# ---------------------------------------------------------------------------
# 本树 CONFIG_LTO_CLANG=y（pissarro_user_defconfig:26），而 LTO 需要
# clang + lld（见 arch/Kconfig:617 对 ARCH_SUPPORTS_LTO_CLANG 的说明）。
# 4.14 的 Makefile:655 在 ld-name 不是 lld 时会改去用
# $(CROSS_COMPILE)ld.gold，Termux 没有那个二进制，所以必须显式 LD=ld.lld。
say "安装构建依赖"

PKGS="clang lld llvm binutils make bison flex bc openssl libelf git python3 rsync cpio zip unzip curl"

# Termux 的 pkg/apt 在镜像同步期间会报
#   File has unexpected size (598279 != 596768)
# 导致索引校验失败（Packages 文件正在被镜像改写）。这是临时故障，
# 重试通常就能过；连续失败则换一个镜像源再来。
install_deps() {
    pkg update -y >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    pkg install -y $PKGS
}

DEPS_OK=0
for attempt in 1 2 3; do
    say "安装依赖（第 $attempt 次尝试）"
    if install_deps; then
        DEPS_OK=1
        break
    fi
    warn "第 $attempt 次失败：镜像索引不同步，稍后重试"
    [ "$attempt" -lt 3 ] && sleep 10
done

APT_LIST="$PREFIX/etc/apt/sources.list"
APT_BAK="$APT_LIST.rely-bak"

if [ "$DEPS_OK" -ne 1 ]; then
    say "换源重试（termux-change-repo 会进入交互，这里直接改 sources.list）"
    # 先备份：万一所有镜像都不通，下面会把原文件还回去，
    # 避免把用户的 sources.list 留在不可用的镜像上。
    [ -f "$APT_BAK" ] || cp -f "$APT_LIST" "$APT_BAK" 2>/dev/null || true

    for MIRROR in \
        "https://mirrors.tuna.tsinghua.edu.cn/termux/termux-main" \
        "https://mirrors.ustc.edu.cn/termux/termux-main" \
        "https://mirrors.cloud.tencent.com/termux/termux-main" \
        "https://repo.huaweicloud.com/repository/termux" ; do
        warn "尝试镜像 $MIRROR"
        sed -i "s#^deb .*#deb $MIRROR stable main#" \
            "$APT_LIST" 2>/dev/null || continue
        rm -rf "$PREFIX/var/lib/apt/lists"/* 2>/dev/null || true
        if install_deps; then
            DEPS_OK=1
            break
        fi
    done
fi

if [ "$DEPS_OK" -ne 1 ]; then
    if [ -f "$APT_BAK" ]; then
        cp -f "$APT_BAK" "$APT_LIST" 2>/dev/null || true
        warn "已还原原来的 sources.list"
    fi
    die "依赖安装失败（镜像同步中）。手动执行 termux-change-repo 换源后重跑本脚本"
fi

for t in clang ld.lld make bison flex bc git curl; do
    command -v "$t" >/dev/null 2>&1 || die "缺少：$t"
done
ok "$(clang --version | head -1)"

# ---------------------------------------------------------------------------
# 2. 源码
# ---------------------------------------------------------------------------
if [ -d "$WORKDIR/.git" ]; then
    say "更新已有仓库"
    git -C "$WORKDIR" fetch --depth=1 origin "$REPO_BRANCH" \
        && git -C "$WORKDIR" reset --hard "origin/$REPO_BRANCH"
else
    say "克隆仓库（约 1GB）"
    mkdir -p "$(dirname "$WORKDIR")"
    git clone --depth=1 --branch "$REPO_BRANCH" "$REPO_URL" "$WORKDIR" \
        || die "克隆失败，检查网络"
fi
cd "$WORKDIR"
say "提交 $(git rev-parse --short HEAD) — $(git log -1 --format=%s | cut -c1-70)"

# ---------------------------------------------------------------------------
# 3. vendor git（BakaSU 的 Kbuild 硬性检查）
# ---------------------------------------------------------------------------
# 顺带向上游取 tag 和真实提交数，Kbuild 据此算 KSU_VERSION。
say "初始化 vendor 元数据"
[ -f scripts/init-vendor-git.sh ] || die "缺少 scripts/init-vendor-git.sh"
sh scripts/init-vendor-git.sh || die "init-vendor-git.sh 失败"

# ---------------------------------------------------------------------------
# 4. 配置
# ---------------------------------------------------------------------------
# Termux 的 clang 默认 target 带 __ANDROID__，而 4.14 的 Makefile:488
# 一旦检测到 __ANDROID__ 就直接 $(error) 中止。传 CROSS_COMPILE=
# aarch64-linux-gnu- 会让 --target 变成 aarch64-linux-gnu，绕开该检测。
#
# 另外 Makefile:491 要求存在 $(CROSS_COMPILE)elfedit 来推导
# GCC_TOOLCHAIN_DIR，Termux 没有这个二进制。给它一个指向 $PREFIX 的
# 替身，让 --prefix/--gcc-toolchain 落在 Termux 自己的工具链上。
SHIM_DIR="$WORKDIR/.toolshim"
mkdir -p "$SHIM_DIR"
if ! command -v aarch64-linux-gnu-elfedit >/dev/null 2>&1; then
    printf '#!/bin/sh\nexit 0\n' > "$SHIM_DIR/aarch64-linux-gnu-elfedit"
    chmod +x "$SHIM_DIR/aarch64-linux-gnu-elfedit"
    export PATH="$SHIM_DIR:$PATH"
    ok "已放置 elfedit 替身（Termux 无此工具）"
fi

MAKE_ARGS=(O=out ARCH=arm64 CC=clang LD=ld.lld CROSS_COMPILE=aarch64-linux-gnu-)

if [ "$KEEP_OUT" = "1" ] && [ -f out/.config ]; then
    say "复用已有 out/.config"
else
    rm -rf out
    say "生成 defconfig"
    make "${MAKE_ARGS[@]}" pissarro_user_defconfig || die "defconfig 失败"

    say "合入 rely.config"
    ./scripts/kconfig/merge_config.sh -O out out/.config \
        arch/arm64/configs/rely.config || die "merge_config 失败"

    if [ "$NO_LTO" = "1" ]; then
        say "NO_LTO=1：关闭 LTO"
        ./scripts/config --file out/.config -d LTO_CLANG -d LTO
    fi

    make "${MAKE_ARGS[@]}" olddefconfig || die "olddefconfig 失败"
fi

# ---------------------------------------------------------------------------
# 5. 自检
# ---------------------------------------------------------------------------
say "配置自检"
BAD=0
for sym in CONFIG_ROOT CONFIG_KSU CONFIG_KSU_SUSFS \
           CONFIG_KSU_SUSFS_SUS_PATH CONFIG_KSU_SUSFS_SUS_MOUNT \
           CONFIG_KSU_SUSFS_SUS_KSTAT \
           CONFIG_CRYPTO_ZSTD CONFIG_ZSTD_COMMON CONFIG_ZSTD_COMPRESS; do
    grep -qE "^${sym}=y" out/.config && ok "$sym=y" || { printf '  \033[1;31m[MISS]\033[0m %s\n' "$sym"; BAD=1; }
done

grep -qE '^CONFIG_ZRAM_DEFAULT_COMP_ALGO="zstd"' out/.config \
    && ok "zram 默认 zstd" || warn "zram 默认算法不是 zstd"
grep -qE '^CONFIG_KSU_MULTI_MANAGER_SUPPORT=y' out/.config \
    && ok "多管理器签名已启用" || warn "多管理器签名未启用"
if grep -qE '^CONFIG_KSU_DISABLE_MANAGER=y' out/.config; then
    printf '  \033[1;31m[MISS]\033[0m KSU_DISABLE_MANAGER=y 会让应用内管理失效\n'; BAD=1
else
    ok "应用内管理可用"
fi
grep -qE '^CONFIG_LTO_CLANG=y' out/.config && ok "LTO_CLANG=y（走 ld.lld）" || warn "LTO 已关闭"
[ "$BAD" -eq 0 ] || die "配置自检未通过"

# ---------------------------------------------------------------------------
# 6. 编译
# ---------------------------------------------------------------------------
LOG="build-$(date +%Y%m%d-%H%M).log"
say "开始编译 -j$JOBS"
warn "手机会很烫。保持前台，或先执行 termux-wake-lock。"

set +e
make -j"$JOBS" "${MAKE_ARGS[@]}" Image.gz 2>&1 | tee "$LOG"
RC=${PIPESTATUS[0]}
set -e

if [ "$RC" -ne 0 ]; then
    printf '\n\033[1;31m[FAIL] 编译失败，退出码 %s\033[0m\n' "$RC"
    printf '\n把下面这些行发我（只有它们有信息量）：\n'
    grep -aE 'error:|Error [0-9]+|undefined reference|No rule to make target' "$LOG" \
        | head -20 | sed 's/^/    /' || printf '    （没匹配到标准错误格式，请发日志末尾）\n'
    printf '\n完整日志：%s\n' "$WORKDIR/$LOG"
    exit 1
fi

# ---------------------------------------------------------------------------
# 7. 产物 + 打包
# ---------------------------------------------------------------------------
IMG="out/arch/arm64/boot/Image.gz"
[ -f "$IMG" ] || die "编译成功但没有 $IMG"

say "产物校验"
gzip -t "$IMG" || die "$IMG 不是有效 gzip"
ok "Image.gz $(du -h "$IMG" | cut -f1)"
ok "内核版本 $(cat out/include/config/kernel.release 2>/dev/null || echo unknown)"

if [ -f out/vmlinux ] && command -v llvm-nm >/dev/null 2>&1; then
    for s in ksu_handle_execveat ksu_handle_dynamic_manager \
             susfs_get_enabled_features zstd_compress_cctx; do
        llvm-nm out/vmlinux 2>/dev/null | grep -qw "$s" && ok "符号 $s" || warn "缺符号 $s"
    done
fi

say "打包 AnyKernel3"
[ -d anykernel3 ] || git clone --depth=1 --branch hydrogen-4.14.y \
    https://github.com/pissarro-development/anykernel3.git anykernel3 \
    || warn "AnyKernel3 拉取失败，只保留 Image.gz"

ZIP=""
if [ -d anykernel3 ]; then
    cp prebuilts/dtb.img prebuilts/dtbo.img "$IMG" anykernel3/
    ZIP="RelyKernel-$(date +%Y%m%d-%H%M).zip"
    ( cd anykernel3 && zip -r9 "../$ZIP" ./* -x '*.git*' README.md '*placeholder' >/dev/null )
    ok "$WORKDIR/$ZIP"
fi

say "完成"
printf '  源码  %s\n' "$WORKDIR"
printf '  镜像  %s\n' "$WORKDIR/$IMG"
[ -n "$ZIP" ] && printf '  刷机包 %s\n' "$WORKDIR/$ZIP"
printf '  日志  %s\n' "$WORKDIR/$LOG"
