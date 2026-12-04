#!/bin/sh
# pve-novnc-mobile 一键安装 / 更新 / 卸载（在 PVE 主机上以 root 运行）
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/exyoyou/pve-novnc-mobile/main/install.sh)"
#
# 带参数：
#   bash -c "$(curl -fsSL .../install.sh)" -- --check
#   curl -fsSL .../install.sh | sh -s -- --uninstall
#
# 参数：
#   （无）           下载/更新代码到 /opt/pve-novnc-mobile，安装全部功能（再次运行 = 更新）
#                    不装 apt 钩子：novnc-pve 升级后需重新运行（已装过的钩子会保留并同步更新）
#   --hook           同上，并安装 apt 钩子（novnc-pve 升级后自动重新打上）
#   --touchpad-only  只装触摸板模式
#   --h264-only      只装 H.264 卡死修复
#   --check          查看安装状态，不修改
#   --uninstall      卸载全部功能和钩子（会重装 novnc-pve 恢复原版文件）并删除下载的代码
#
# 环境变量：
#   REPO=owner/name   GitHub 仓库（默认见下）
#   BRANCH=main       分支
#   DIR=/opt/pve-novnc-mobile  代码存放目录
#   SRC_URL=...       直接指定 tar.gz 地址（测试用，支持 file://）
#   DRYRUN=1          只下载代码并打印将执行的命令（本地测试用，不需要 root / PVE）

set -eu

REPO=${REPO:-exyoyou/pve-novnc-mobile}
BRANCH=${BRANCH:-main}
DIR=${DIR:-/opt/pve-novnc-mobile}

ACTION=install
WANT_TP=1
WANT_H264=1
WANT_HOOK=0
# bash -c "..." 后面的第一个词会被当成 $0（脚本名）而不是参数。正确写法是 -- --check，
# 但如果漏写了前面的 --，--check 会落到 $0 里被吞掉、变成默认安装。这里把它捡回来。
case "$0" in --?*) set -- "$0" "$@" ;; esac
for a in "$@"; do
    case "$a" in
        --) ;;
        --hook) WANT_HOOK=1 ;;
        --touchpad-only) WANT_H264=0 ;;
        --h264-only) WANT_TP=0 ;;
        --check) ACTION=check ;;
        --uninstall) ACTION=uninstall ;;
        -h|--help) sed -n '2,27p' "$0" 2>/dev/null || echo "见 https://github.com/$REPO"; exit 0 ;;
        *) echo "未知参数: $a（用 --help 查看用法）" >&2; exit 2 ;;
    esac
done

say() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m错误:\033[0m %s\n' "$*" >&2; exit 1; }

# DRYRUN=1：只下载代码、打印将执行的命令（本地测试用，不需要 root / PVE）
run() { if [ "${DRYRUN:-0}" = 1 ]; then echo "[dry-run] $*"; else "$@"; fi; }
if [ "${DRYRUN:-0}" != 1 ]; then
    [ "$(id -u)" = 0 ] || die "请用 root 运行"
    [ -d /usr/share/novnc-pve ] || die "没找到 /usr/share/novnc-pve，这台机器好像不是 Proxmox VE（或没装 novnc-pve）"
fi

# 如果是在已下载的仓库里直接运行（sh ./install.sh），就用本地代码，不再下载。
# 通过 curl 管道 / bash -c 运行时 $0 是 sh、bash 或 --，不会误判。
case "$0" in
    */install.sh|install.sh) SELF_DIR=$(cd "$(dirname "$0")" && pwd) ;;
    *) SELF_DIR=/nonexistent ;;
esac
is_repo() { [ -f "$1/touchpad/novnc-touchpad.sh" ] && [ -f "$1/h264-fix/novnc-h264-fix.sh" ]; }

fetch() {
    # 防止 DIR 被误设成其它已有目录（例如 /root）而被整个删掉：只接受不存在、空目录或本项目的代码
    if [ -e "$DIR" ] && ! is_repo "$DIR" && [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
        die "$DIR 已存在且不是本项目的代码，为安全起见不覆盖。请换一个 DIR 或手动处理。"
    fi
    if [ -z "${SRC_URL:-}" ] && command -v git >/dev/null 2>&1 && [ -d "$DIR/.git" ]; then
        # 目录完全由本脚本管理：直接对齐到远程最新（远程历史被改写过也能更新，pull --ff-only 会失败）
        say "更新代码：git fetch（$DIR）"
        git -C "$DIR" fetch -q --depth 1 origin "$BRANCH" || die "git fetch 失败"
        git -C "$DIR" reset -q --hard FETCH_HEAD
        git -C "$DIR" clean -q -fdx
        return
    fi
    if [ -z "${SRC_URL:-}" ] && command -v git >/dev/null 2>&1 && [ ! -e "$DIR" ]; then
        say "下载代码：git clone https://github.com/$REPO → $DIR"
        git clone -q --depth 1 -b "$BRANCH" "https://github.com/$REPO.git" "$DIR"
        return
    fi
    url=${SRC_URL:-https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH}
    say "下载代码：$url → $DIR"
    command -v curl >/dev/null 2>&1 || die "需要 curl"
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    curl -fsSL "$url" -o "$tmp/src.tar.gz" || die "下载失败：$url"
    mkdir "$tmp/src"
    tar -xzf "$tmp/src.tar.gz" -C "$tmp/src" --strip-components=1 || die "解压失败"
    is_repo "$tmp/src" || die "下载的内容不完整（缺少 touchpad/ 或 h264-fix/）"
    mkdir -p "$(dirname "$DIR")"
    rm -rf "$DIR.new"
    mv "$tmp/src" "$DIR.new"
    rm -rf "$DIR"
    mv "$DIR.new" "$DIR"
}

# 已有的代码：仓库里直接运行用本地，其次用之前下载的 $DIR
local_src() {
    if is_repo "$SELF_DIR"; then echo "$SELF_DIR"; elif is_repo "$DIR"; then echo "$DIR"; fi
}

HOOK_H264=/etc/apt/apt.conf.d/99novnc-h264-fix
HOOK_TP=/etc/apt/apt.conf.d/99novnc-touchpad
tp_installed() {
    grep -qF '<!-- novnc-touchpad -->' /usr/share/novnc-pve/index.html.tpl 2>/dev/null ||
        [ -f /usr/share/novnc-pve/app/touchpad.js ] || [ -f "$HOOK_TP" ]
}
h264_installed() {
    grep -qF '/* novnc-h264-fix */' /usr/share/novnc-pve/app.js 2>/dev/null || [ -f "$HOOK_H264" ]
}

case "$ACTION" in
    check)
        SRC=$(local_src)
        echo "代码目录: ${SRC:-未下载（$DIR 不存在）}"
        echo "--- H.264 卡死修复"
        if [ -n "$SRC" ]; then sh "$SRC/h264-fix/novnc-h264-fix.sh" --check || true
        elif [ -x /usr/local/sbin/novnc-h264-fix.sh ]; then sh /usr/local/sbin/novnc-h264-fix.sh --check || true
        else echo "无法检查（代码未下载）"; fi
        echo "--- 触摸板模式"
        if [ -n "$SRC" ]; then sh "$SRC/touchpad/novnc-touchpad.sh" --check || true
        elif [ -x /usr/local/sbin/novnc-touchpad.sh ]; then sh /usr/local/sbin/novnc-touchpad.sh --check || true
        else echo "无法检查（代码未下载）"; fi
        ;;

    install)
        if is_repo "$SELF_DIR"; then
            SRC=$SELF_DIR
            say "使用本地代码：$SRC"
        else
            fetch
            SRC=$DIR
        fi
        HOOKARG=
        [ "$WANT_HOOK" = 1 ] && HOOKARG=--install-hook
        if [ "$WANT_H264" = 1 ]; then
            say "安装 H.264 卡死修复${HOOKARG:+（含 apt 钩子）}"
            run sh "$SRC/h264-fix/novnc-h264-fix.sh" $HOOKARG
        fi
        if [ "$WANT_TP" = 1 ]; then
            say "安装触摸板模式${HOOKARG:+（含 apt 钩子）}"
            run sh "$SRC/touchpad/novnc-touchpad.sh" $HOOKARG
        fi
        say "完成。手机上重新打开虚拟机控制台即可（如仍是旧版，清一下浏览器缓存）。"
        if [ "$WANT_HOOK" = 1 ] || [ -f "$HOOK_H264" ] || [ -f "$HOOK_TP" ]; then
            say "以后更新：再运行一次同样的命令；卸载：加参数 --uninstall"
        else
            say "未装 apt 钩子：PVE 升级 novnc-pve 后功能会失效，再运行一次本命令即可（加 -- --hook 可自动恢复）"
        fi
        ;;

    uninstall)
        if tp_installed || h264_installed; then
            SRC=$(local_src)
            if [ -z "$SRC" ]; then fetch; SRC=$DIR; fi
        fi
        # 先卸触摸板（只改模板），再卸 H.264 修复（会重装 novnc-pve，覆盖模板）
        if tp_installed; then
            say "卸载触摸板模式"
            run sh "$SRC/touchpad/novnc-touchpad.sh" --uninstall
        fi
        if h264_installed; then
            say "卸载 H.264 卡死修复（重装 novnc-pve）"
            run sh "$SRC/h264-fix/novnc-h264-fix.sh" --uninstall
        fi
        if [ -d "$DIR" ] && is_repo "$DIR"; then
            run rm -rf "$DIR"
            say "已删除 $DIR"
        fi
        say "已全部恢复原样。"
        ;;
esac
