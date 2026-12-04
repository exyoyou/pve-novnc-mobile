#!/bin/sh
# novnc-touchpad.sh — 安装 / 更新 / 卸载 PVE noVNC 的「触摸板模式」(touchpad.js)
#
# 做的事：
#   1. 复制到 /usr/share/novnc-pve/app/touchpad.js（网页地址 /novnc/app/touchpad.js）
#   2. 在 /usr/share/novnc-pve/index.html.tpl 的 </head> 前加一行 <script> 引入它
#      （带内容哈希 ?v=xxxx，更新 JS 后浏览器不会用旧缓存）
#   3. （--install-hook）把本脚本和 touchpad.js 存一份到 /usr/local，并安装 apt 钩子：
#      novnc-pve 升级覆盖模板后自动重新注入
#
# 用法（root，在 touchpad.js 所在目录运行）：
#   sh novnc-touchpad.sh                 安装或更新（改了 touchpad.js 后再运行一次即可）
#                                        已装过 apt 钩子时会一并更新钩子使用的副本
#   sh novnc-touchpad.sh --install-hook  安装或更新，并安装 apt 钩子
#   sh novnc-touchpad.sh --check         查看状态，不修改
#   sh novnc-touchpad.sh --uninstall     移除钩子、注入行和所有文件
#   sh novnc-touchpad.sh --apply         只重新注入（apt 钩子用，加 --quiet 静默）
#
# 测试用：NOVNC_DIR=/some/dir 指定 noVNC 目录（里面要有 index.html.tpl），
#         跳过 root 检查、apt 钩子和 /usr/local 的安装。

set -eu

MARK='<!-- novnc-touchpad -->'
TESTED_VERSIONS="1.7.0-3"      # 与 touchpad.js 里的 TESTED_VERSIONS 保持一致
NOVNC_DIR_DEFAULT=/usr/share/novnc-pve
NOVNC_DIR=${NOVNC_DIR:-$NOVNC_DIR_DEFAULT}
TPL=$NOVNC_DIR/index.html.tpl
JS_DST=$NOVNC_DIR/app/touchpad.js
SHARE=/usr/local/share/novnc-touchpad
SELF_DST=/usr/local/sbin/novnc-touchpad.sh
HOOK=/etc/apt/apt.conf.d/99novnc-touchpad
TESTMODE=0
[ "$NOVNC_DIR" = "$NOVNC_DIR_DEFAULT" ] || TESTMODE=1

QUIET=0
ACTION=install
WANT_HOOK=0
for a in "$@"; do
    case "$a" in
        --quiet) QUIET=1 ;;
        --install-hook) WANT_HOOK=1 ;;
        --check) ACTION=check ;;
        --apply) ACTION=apply ;;
        --uninstall) ACTION=uninstall ;;
        -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
        *) echo "未知参数: $a（用 --help 查看用法）" >&2; exit 2 ;;
    esac
done

say() { [ "$QUIET" = 1 ] || echo "$@"; }
die() { echo "novnc-touchpad: 错误: $*" >&2; exit 1; }
need_root() { [ "$TESTMODE" = 1 ] || [ "$(id -u)" = 0 ] || die "请用 root 运行"; }

SELF_DIR=$(cd "$(dirname "$0")" && pwd)

# 找 touchpad.js 的来源：脚本同目录优先，其次是已安装的那份
src_js() {
    if [ -f "$SELF_DIR/touchpad.js" ]; then echo "$SELF_DIR/touchpad.js"
    elif [ -f "$SHARE/touchpad.js" ]; then echo "$SHARE/touchpad.js"
    else die "找不到 touchpad.js（应与本脚本放在同一目录）"
    fi
}

hash_of() { md5sum "$1" | cut -c1-10; }

# 在模板里（重新）写入引入行：先删掉旧的标记行，再在 </head> 前插入
inject() {
    js=$1
    [ -f "$TPL" ] || die "找不到模板：$TPL"
    n=$(grep -c '</head>' "$TPL" || true)
    [ "$n" = 1 ] || die "模板里 </head> 出现 $n 次（应为 1 次），noVNC 可能已改版，未修改。"
    line="    <script type=\"module\" src=\"/novnc/app/touchpad.js?v=$(hash_of "$js")\"></script> $MARK"
    if grep -qF "$line" "$TPL"; then
        return 1   # 已是最新，无需修改
    fi
    tmp="$TPL.tmp.$$"
    awk -v mark="$MARK" -v line="$line" '
        index($0, mark) { next }
        index($0, "</head>") { print line }
        { print }' "$TPL" > "$tmp"
    chmod --reference="$TPL" "$tmp" 2>/dev/null || true
    chown --reference="$TPL" "$tmp" 2>/dev/null || true
    grep -qF "$line" "$tmp" || { rm -f "$tmp"; die "注入后校验失败，未修改模板。"; }
    mv "$tmp" "$TPL"
    return 0
}

copy_js() {
    js=$1
    if [ -f "$JS_DST" ] && cmp -s "$js" "$JS_DST"; then return 1; fi
    install -m 0644 "$js" "$JS_DST"
    return 0
}

apply() {
    js=$(src_js)
    changed=0
    copy_js "$js" && changed=1
    inject "$JS_DST" && changed=1
    if [ "$changed" = 1 ]; then
        echo "novnc-touchpad: 已注入 $JS_DST 并更新 $TPL"
    else
        say "novnc-touchpad: 已是最新，无需修改"
    fi
}

case "$ACTION" in
    check)
        echo "模板: $TPL"
        if grep -qF "$MARK" "$TPL" 2>/dev/null; then
            echo "注入行: $(grep -F "$MARK" "$TPL" | sed 's/^ *//')"
        else
            echo "注入行: 无"
        fi
        if [ -f "$JS_DST" ]; then echo "touchpad.js: 已安装 ($JS_DST, $(hash_of "$JS_DST"))"; else echo "touchpad.js: 未安装"; fi
        if [ -f "$HOOK" ]; then echo "apt 钩子: 已安装"; else echo "apt 钩子: 未安装"; fi
        ;;
    apply)
        need_root
        apply
        ;;
    install)
        need_root
        js=$(src_js)
        # 版本提醒（不阻止安装：浏览器端会检查 noVNC 内部接口，不兼容时自动停用）
        if [ "$TESTMODE" = 0 ]; then
            ver=$(dpkg-query -W -f='${Version}' novnc-pve 2>/dev/null || echo 未知)
            case " $TESTED_VERSIONS " in
                *" $ver "*) ;;
                *) echo "提示：novnc-pve $ver 未经测试（已测试：$TESTED_VERSIONS）。照常安装；若不兼容，触摸板模式会自动停用。" ;;
            esac
        fi
        apply
        # 要求装钩子，或以前已装过钩子（更新时同步钩子用的副本，否则升级后会恢复成旧版）
        if [ "$TESTMODE" = 0 ] && { [ "$WANT_HOOK" = 1 ] || [ -f "$HOOK" ]; }; then
            mkdir -p "$SHARE"
            [ "$js" = "$SHARE/touchpad.js" ] || install -m 0644 "$js" "$SHARE/touchpad.js"
            [ "$(readlink -f "$0")" = "$SELF_DST" ] || install -m 0755 "$0" "$SELF_DST"
            cat > "$HOOK" <<EOF
// 由 novnc-touchpad.sh 安装：dpkg 运行后若 novnc-pve 模板被覆盖，则重新注入 touchpad.js
DPkg::Post-Invoke { "if [ -x $SELF_DST ]; then $SELF_DST --apply --quiet || true; fi"; };
EOF
            echo "apt 钩子：$HOOK（使用 $SELF_DST、$SHARE/touchpad.js，已更新）"
        else
            say "未安装 apt 钩子：novnc-pve 升级后需要重新运行安装（或用 --install-hook 自动处理）"
        fi
        echo "使用：打开虚拟机控制台 → 左侧 noVNC 设置 → 打开「触摸板模式」。"
        ;;
    uninstall)
        need_root
        if [ -f "$TPL" ] && grep -qF "$MARK" "$TPL"; then
            tmp="$TPL.tmp.$$"
            awk -v mark="$MARK" 'index($0, mark) { next } { print }' "$TPL" > "$tmp"
            chmod --reference="$TPL" "$tmp" 2>/dev/null || true
            mv "$tmp" "$TPL"
        fi
        rm -f "$JS_DST"
        if [ "$TESTMODE" = 0 ]; then
            rm -f "$HOOK" "$SHARE/touchpad.js"
            rmdir "$SHARE" 2>/dev/null || true
            [ "$(readlink -f "$0")" = "$SELF_DST" ] || rm -f "$SELF_DST"
        fi
        echo "已卸载触摸板模式。"
        [ "$(readlink -f "$0")" = "$SELF_DST" ] && rm -f "$SELF_DST"
        exit 0
        ;;
esac
