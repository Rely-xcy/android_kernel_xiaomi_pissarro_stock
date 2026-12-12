#!/bin/sh
# ============================================================================
# 为 vendor 的内核源码目录补齐可用的本地 git 仓库
#
#   drivers/root/resukisu/Kbuild 会检查 ../.git 是否存在，缺失时用 $(error) 中断，
#   并用 `git rev-list --count HEAD` 推导 KSU_VERSION、
#   用 `git describe --tags` 决定管理器显示的核心驱动版本名。
#   git 不提交嵌套的 .git 目录，克隆主仓库后这些目录天然没有历史，
#   必须就地重建并补上版本 tag，否则 describe 失败会回落成写死的旧版本号。
#
#   用法：
#     sh scripts/init-vendor-git.sh
#
#   幂等：目录自有的仓库已存在且 HEAD 可解析时只补 tag，不改动内容。
# ============================================================================
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
VENDOR_DIR="drivers/root"

# 各 vendor 对外宣称的版本 tag。resukisu 是 BakaSU 内核侧源码，
# 用其对应上游发布版本，管理器里显示的核心驱动版本名才是真实值。
vendor_tag() {
    case "$1" in
        resukisu) echo "v4.2.0-rc3" ;;
        *) echo "" ;;
    esac
}

# 判断 $VENDOR_DIR/$1 的 git 仓库属于自己。必须在子目录里执行 rev-parse，
# 否则嵌套目录会向上找到主仓库，把主仓库误判成自己的历史。
has_own_git() {
    [ -e "$ROOT/$VENDOR_DIR/.git" ] || return 1
    top=$(git -C "$ROOT/$VENDOR_DIR" rev-parse --show-toplevel 2>/dev/null) || return 1
    [ "$top" = "$ROOT/$VENDOR_DIR" ]
}

[ -d "$ROOT/$VENDOR_DIR" ] || exit 0

if ! has_own_git . ||
   ! git -C "$ROOT/$VENDOR_DIR" rev-parse --verify -q HEAD >/dev/null 2>&1; then
    echo "==> 初始化 $VENDOR_DIR/.git"
    rm -rf "$ROOT/$VENDOR_DIR/.git"
    git -C "$ROOT/$VENDOR_DIR" init -q
    git -C "$ROOT/$VENDOR_DIR" config user.name "rely-build"
    git -C "$ROOT/$VENDOR_DIR" config user.email "rely-build@localhost"
    git -C "$ROOT/$VENDOR_DIR" config commit.gpgsign false
    git -C "$ROOT/$VENDOR_DIR" add -A
    git -C "$ROOT/$VENDOR_DIR" commit -q -m "vendored Rely kernel source snapshot"

    has_own_git . || {
        echo "初始化 $VENDOR_DIR/.git 后仍未建立自有仓库" >&2
        exit 1
    }
    git -C "$ROOT/$VENDOR_DIR" rev-parse --verify -q HEAD >/dev/null 2>&1 || {
        echo "初始化 $VENDOR_DIR/.git 后仍无法解析 HEAD" >&2
        exit 1
    }
fi

for d in $(ls "$ROOT/$VENDOR_DIR" 2>/dev/null); do
    [ -d "$ROOT/$VENDOR_DIR/$d" ] || continue
    tag=$(vendor_tag "$d")
    [ -n "$tag" ] || continue
    if ! git -C "$ROOT/$VENDOR_DIR" rev-parse -q --verify "refs/tags/$tag" >/dev/null 2>&1; then
        echo "==> 为 $d 打标签 $tag"
        git -C "$ROOT/$VENDOR_DIR" tag "$tag"
    fi
done
