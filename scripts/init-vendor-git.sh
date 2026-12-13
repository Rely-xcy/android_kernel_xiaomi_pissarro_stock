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
BAKASU_REPO="Baka-SU/BakaSU"

# 每次构建都向上游查一次：取最新 tag，以及该 tag 处的真实提交数。
# Kbuild 按 [30000 + commits + 700] 算版本号，所以提交数必须是真值。
# 全部失败（离线、被墙、仓库改名）时返回空，由调用方决定如何降级。
upstream_tag() {
    # 先走 API：git ls-remote 走 443 的 git 协议，某些网络下会被断，
    # 而 api.github.com 通常可用。两者都失败才返回空。
    if command -v curl >/dev/null 2>&1; then
        _t=$(curl -s -H 'Accept: application/vnd.github+json' \
            "https://api.github.com/repos/${BAKASU_REPO}/tags?per_page=100" \
            2>/dev/null \
            | tr ',' '\n' | sed -n 's/.*"name": *"\(v[0-9][^"]*\)".*/\1/p' \
            | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+' \
            | sort -V | tail -1)
        [ -n "${_t:-}" ] && { echo "$_t"; return 0; }
    fi
    if command -v git >/dev/null 2>&1; then
        git ls-remote --tags --refs "https://github.com/${BAKASU_REPO}.git" 2>/dev/null \
            | sed 's#.*refs/tags/##' \
            | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+' \
            | sort -V | tail -1
    fi
}

# 数某个 ref 上有多少提交：GitHub 的 commits 列表分页，响应头 Link
# 的 rel="last" 页号即提交数（per_page=1）。
upstream_commits() {
    _tag=$1
    command -v curl >/dev/null 2>&1 || return 1
    curl -sI -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/${BAKASU_REPO}/commits?per_page=1&sha=${_tag}" \
        2>/dev/null \
        | tr -d '\r' \
        | sed -n 's/.*[?&]page=\([0-9][0-9]*\)>; rel="last".*/\1/p' \
        | head -1
}

vendor_tag() {
    case "$1" in
        resukisu) echo "${BAKASU_TAG:-}" ;;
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

# 探测失败不阻断构建：打不出 tag 时 Kbuild 会回落到 rev-list 计数
BAKASU_TAG=$(upstream_tag || true)
if [ -n "${BAKASU_TAG:-}" ]; then
    echo "==> BakaSU 最新 tag: $BAKASU_TAG"
else
    echo "==> 无法读取 BakaSU 上游 tag（离线？），版本号将按本地提交数计算"
fi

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
    if git -C "$ROOT/$VENDOR_DIR" rev-parse -q --verify "refs/tags/$tag" >/dev/null 2>&1; then
        echo "==> $d 已有 tag $tag"
        continue
    fi

    commits=$(upstream_commits "$tag" || true)
    if [ -n "${commits:-}" ]; then
        echo "==> 为 $d 打标签 $tag（上游 $commits 个提交，KSU_VERSION=$((30000 + commits + 700))）"
        git -C "$ROOT/$VENDOR_DIR" tag -a "$tag" -m "upstream $tag commits=$commits"
    else
        echo "==> 为 $d 打标签 $tag（未取到提交数，版本号回落到本地计数）"
        git -C "$ROOT/$VENDOR_DIR" tag "$tag"
    fi
done
