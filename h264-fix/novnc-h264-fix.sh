#!/bin/sh
# novnc-h264-fix.sh — 给 PVE 自带的 noVNC (novnc-pve) 的 H.264 解码检测加超时
#
# 背景：noVNC 1.7 启动时会在模块顶层 await 一次 WebCodecs H.264 解码测试，
#       且没有超时。部分安卓机（如一加 7 Pro + LineageOS）的硬件解码器
#       flush() 永不返回，导致控制台永远卡在「正在连接」。
#       本补丁让该检测最多等 2 秒，超时按「不支持 H.264」处理。
#       PVE 的 QEMU VNC 本来就不输出 H.264（实际用 Tight），所以没有任何画质损失。
#
# 用法（root 运行）：
#   sh novnc-h264-fix.sh                打补丁（可重复运行，已打过会跳过；已装过钩子时同步更新其副本）
#   sh novnc-h264-fix.sh --check        只检查状态，不修改
#   sh novnc-h264-fix.sh --install-hook 打补丁 + 安装到 /usr/local/sbin 并加 apt 钩子，
#                                        以后 novnc-pve 升级后自动重新打补丁
#   sh novnc-h264-fix.sh --uninstall    删除 apt 钩子和已安装的脚本，并重装 novnc-pve 恢复原文件
#   加 --quiet 只在出错/实际修改时输出（apt 钩子用）
#
# 测试用：APPJS=/path/to/app.js sh novnc-h264-fix.sh  可指定文件，跳过自动查找和 pveproxy 重载

set -eu

MARK='/* novnc-h264-fix */'
OLD='supportsWebCodecsH264Decode = await _checkWebCodecsH264DecodeSupport();'
NEW='supportsWebCodecsH264Decode = await Promise.race([_checkWebCodecsH264DecodeSupport(), new Promise((r) => setTimeout(() => r(false), 2000))]); '"$MARK"

SELF_DST=/usr/local/sbin/novnc-h264-fix.sh
HOOK=/etc/apt/apt.conf.d/99novnc-h264-fix

QUIET=0
ACTION=patch
for a in "$@"; do
    case "$a" in
        --quiet) QUIET=1 ;;
        --check) ACTION=check ;;
        --install-hook) ACTION=install ;;
        --uninstall) ACTION=uninstall ;;
        -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
        *) echo "未知参数: $a（用 --help 查看用法）" >&2; exit 2 ;;
    esac
done

say() { [ "$QUIET" = 1 ] || echo "$@"; }
die() { echo "novnc-h264-fix: 错误: $*" >&2; exit 1; }

need_root() { [ -n "${APPJS:-}" ] || [ "$(id -u)" = 0 ] || die "请用 root 运行"; }

find_appjs() {
    if [ -n "${APPJS:-}" ]; then
        echo "$APPJS"; return
    fi
    f=$(dpkg -L novnc-pve 2>/dev/null | grep '/app\.js$' | head -n1 || true)
    [ -n "$f" ] || f=/usr/share/novnc-pve/app.js
    echo "$f"
}

pkg_ver() { dpkg-query -W -f='${Version}' novnc-pve 2>/dev/null || echo unknown; }

reload_proxy() {
    [ -n "${APPJS:-}" ] && return 0
    systemctl reload pveproxy 2>/dev/null || true
}

status() {   # 输出: patched / unpatched / unknown
    if grep -qF "$MARK" "$1"; then echo patched
    elif grep -qF "$OLD" "$1"; then echo unpatched
    else echo unknown
    fi
}

do_patch() {
    f=$(find_appjs)
    [ -f "$f" ] || die "找不到 app.js：$f"
    st=$(status "$f")
    case "$st" in
        patched)
            say "已打过补丁，跳过：$f (novnc-pve $(pkg_ver))"
            return 0 ;;
        unknown)
            die "在 $f 里找不到要替换的那一行，noVNC 可能已改版（novnc-pve $(pkg_ver)）。未做任何修改，请人工检查。" ;;
    esac

    cnt=$(grep -cF "$OLD" "$f")
    [ "$cnt" = 1 ] || die "目标行出现了 $cnt 次（应为 1 次），为安全起见不修改。"

    bak="$f.orig-$(pkg_ver)"
    [ -e "$bak" ] || cp -p "$f" "$bak"

    tmp="$f.tmp.$$"
    # 用 awk 做纯字符串替换，避免 sed 的正则/转义问题
    awk -v old="$OLD" -v new="$NEW" '
        { i = index($0, old)
          if (i) { $0 = substr($0, 1, i-1) new substr($0, i+length(old)) }
          print }' "$f" > "$tmp"
    chmod --reference="$f" "$tmp" 2>/dev/null || true
    chown --reference="$f" "$tmp" 2>/dev/null || true

    [ "$(status "$tmp")" = patched ] || { rm -f "$tmp"; die "替换后校验失败，未修改原文件。"; }
    mv "$tmp" "$f"
    reload_proxy
    echo "novnc-h264-fix: 已打补丁：$f (novnc-pve $(pkg_ver))，原文件备份在 $bak"
    echo "提示：手机浏览器可能缓存了旧的 app.js，请清除该网站缓存或用无痕标签页验证。"
}

case "$ACTION" in
    check)
        f=$(find_appjs)
        [ -f "$f" ] || die "找不到 app.js：$f"
        echo "文件: $f"
        echo "novnc-pve 版本: $(pkg_ver)"
        echo "补丁状态: $(status "$f")"
        if [ -f "$HOOK" ]; then echo "apt 钩子: 已安装 ($HOOK)"; else echo "apt 钩子: 未安装"; fi
        ;;
    patch)
        need_root
        do_patch
        # 以前装过钩子：同步更新钩子调用的脚本副本
        if [ -z "${APPJS:-}" ] && [ -f "$HOOK" ] && [ "$(readlink -f "$0")" != "$SELF_DST" ]; then
            install -m 0755 "$0" "$SELF_DST"
            say "已有 apt 钩子，已同步更新 $SELF_DST"
        fi
        ;;
    install)
        need_root
        do_patch
        if [ "$(readlink -f "$0")" != "$SELF_DST" ]; then
            install -m 0755 "$0" "$SELF_DST"
        fi
        cat > "$HOOK" <<EOF
// 由 novnc-h264-fix.sh 安装：每次 dpkg 运行后，若 novnc-pve 的 app.js 被覆盖则重新打补丁
DPkg::Post-Invoke { "if [ -x $SELF_DST ]; then $SELF_DST --quiet || true; fi"; };
EOF
        echo "已安装：$SELF_DST"
        echo "已安装 apt 钩子：$HOOK（以后 apt 升级 novnc-pve 后会自动重新打补丁）"
        ;;
    uninstall)
        need_root
        rm -f "$HOOK"
        [ "$(readlink -f "$0")" = "$SELF_DST" ] || rm -f "$SELF_DST"
        echo "已删除 apt 钩子和 $SELF_DST，正在重装 novnc-pve 恢复原版 app.js ..."
        apt-get install --reinstall -y novnc-pve
        [ "$(readlink -f "$0")" = "$SELF_DST" ] && rm -f "$SELF_DST"
        reload_proxy
        echo "已恢复原版。"
        ;;
esac
