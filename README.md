# pve-novnc-mobile

让 Proxmox VE 网页控制台（noVNC）在 **Android 手机**上更好用：

1. **修复「一直正在连接」**：部分安卓机打开虚拟机控制台永远卡在连接中（Chrome 和官方 PVE App 都会）。
2. **触摸板模式**：手指滑动推动光标、轻点在光标处点击，像笔记本触摸板一样操作，而不是「点哪儿鼠标就跳到哪儿」。开关在 noVNC 左侧设置面板里。

两个功能都**只改 PVE 服务器上的 noVNC 文件**，手机和电脑上什么都不用装。可选装 apt 钩子，PVE 升级覆盖文件后自动重新打上。

> 适用版本：PVE 9.x，`novnc-pve 1.7.0-3`（noVNC 1.7）。其它版本：H.264 修复找不到要改的代码就报错退出、不改文件；触摸板模式会在浏览器里检查 noVNC 内部接口，不兼容时自动停用并在设置里提示，版本未测试时也会提示。

## 一键安装

在 PVE 主机上以 **root** 运行（网页里的节点 `>_ Shell` 也可以）：

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/exyoyou/pve-novnc-mobile/main/install.sh)"
```

代码会下载到 `/opt/pve-novnc-mobile`（有 git 用 git，没有就用 curl 下载压缩包），然后安装两个功能。**再运行一次同样的命令就是更新。**

### 参数

参数写在命令最后，前面先加一个单独的 `--`（两个减号，后面空一格），例如：

```bash
# 安装 / 更新全部功能，并装 apt 钩子
bash -c "$(curl -fsSL https://raw.githubusercontent.com/exyoyou/pve-novnc-mobile/main/install.sh)" -- --hook

# 查看安装状态
bash -c "$(curl -fsSL https://raw.githubusercontent.com/exyoyou/pve-novnc-mobile/main/install.sh)" -- --check

# 全部卸载、恢复原样
bash -c "$(curl -fsSL https://raw.githubusercontent.com/exyoyou/pve-novnc-mobile/main/install.sh)" -- --uninstall
```

| 参数 | 作用 |
|---|---|
| （不加参数） | 安装 / 更新全部功能，**不装 apt 钩子** |
| `--hook` | 安装 / 更新全部功能，**并装 apt 钩子** |
| `--touchpad-only` | 只装触摸板模式 |
| `--h264-only` | 只装「卡在正在连接」修复 |
| `--check` | 查看状态，不做任何修改 |
| `--uninstall` | 全部卸载（含钩子）、恢复原样，并删除 `/opt/pve-novnc-mobile` |

`--hook` 可以和 `--touchpad-only` / `--h264-only` 同时用，例如 `-- --touchpad-only --hook`。

**关于 apt 钩子**：PVE 升级 `novnc-pve` 包时会覆盖被修改的文件，两个功能随之失效。
- 不装钩子（默认）：升级后再运行一次安装命令即可。
- 装钩子（`--hook`）：在 `/etc/apt/apt.conf.d/` 放两个钩子文件，每次 apt 运行完自动检查并重新打上。之后不带 `--hook` 更新时，已有的钩子会保留并同步更新；要去掉钩子用 `--uninstall`。

装好后：手机打开虚拟机控制台 → 左侧 noVNC 设置（齿轮）→ 打开 **触摸板模式**。

下面是两个功能的详细说明，以及不用一键脚本、单独安装的方法。

---

## 功能 1：修复控制台卡在「正在连接」

### 现象
- 手机浏览器 / 官方 App 打开 **虚拟机（KVM）** 控制台，一直显示连接中，没有任何报错。
- 同一台手机上，节点 `>_ Shell` 和 **LXC 控制台**正常（它们用 xterm.js，不受影响）。
- 电脑上一切正常。

### 原因（简述）
noVNC 1.7 加载时会在模块顶层 `await` 一次 H.264 硬件解码测试，**没有超时**。有些手机的硬件解码器（已确认：一加 7 Pro + LineageOS，骁龙 855 旧驱动）会声称支持 H.264，但 `VideoDecoder.flush()` 永不返回，于是 noVNC 永远停在初始化阶段，连 `vncproxy` 请求都不会发。

详细排查过程见 [docs/h264-hang.md](docs/h264-hang.md)。

### 修复
把那一行改成「最多等 2 秒，超时按不支持 H.264 处理」。PVE 的 QEMU VNC 本来就不输出 H.264（实际用 Tight 编码），**画质没有任何损失**，只是受影响的手机打开控制台会慢约 2 秒。

```bash
scp h264-fix/novnc-h264-fix.sh root@<PVE>:/root/
ssh root@<PVE> 'sh /root/novnc-h264-fix.sh --install-hook'
```

| 命令 | 作用 |
|---|---|
| `sh novnc-h264-fix.sh` | 打补丁（可重复运行，已打过会跳过） |
| `sh novnc-h264-fix.sh --check` | 只看状态 |
| `sh novnc-h264-fix.sh --install-hook` | 打补丁 + 装 apt 钩子（推荐） |
| `sh novnc-h264-fix.sh --uninstall` | 删钩子并重装 `novnc-pve` 恢复原版 |

不想改服务器的临时办法：手机 Chrome 打开 `chrome://flags` → `Hardware-accelerated video decode` → Disabled（只对 Chrome 有效，官方 App 不行）。

---

## 功能 2：触摸板模式

> 状态：已在 Android Chrome（一加 7 Pro）上实测可用。官方 PVE App（WebView）尚未验证。

### 手势（开启触摸板模式后）

| 手势 | 效果 |
|---|---|
| 单指滑动 | 推动光标（慢滑精确、快滑走得远，速度可调） |
| 单指轻点 / 连点两下 | 在**光标处**左键单击 / 双击 |
| 轻点后马上按住拖动 | 左键拖动 |
| 双指轻点 / 原地长按约 1 秒 | 右键 |
| 三指轻点 | 中键 |
| 双指滑动 | 滚轮 |
| 双指捏合 | 本地放大 / 缩小画面（以光标为中心；缩回默认大小即恢复原显示） |
| 光标推到屏幕边缘 | 画面有被裁掉的部分时（不缩放模式或放大后），画面跟着滚动 |

画面上下/左右的空白区域（例如全屏竖屏时）同样可以操作。

手势设计参考 noVNC 官方未合并的 [PR #1835](https://github.com/novnc/noVNC/pull/1835)。关闭开关时完全交还 noVNC 原逻辑；noVNC 的「拖动画面」和「仅查看」模式下不生效。

### 安装
```bash
scp -r touchpad root@<PVE>:/root/novnc-touchpad
ssh root@<PVE> 'sh /root/novnc-touchpad/novnc-touchpad.sh'
```
然后：打开虚拟机控制台 → 左侧 noVNC 设置（齿轮）→ 打开 **触摸板模式**，可调 **触摸板速度**。设置保存在浏览器本地。

| 命令 | 作用 |
|---|---|
| `sh novnc-touchpad.sh` | 安装或更新（改了 `touchpad.js` 后再跑一次） |
| `sh novnc-touchpad.sh --install-hook` | 安装或更新 + 装 apt 钩子 |
| `sh novnc-touchpad.sh --check` | 只看状态 |
| `sh novnc-touchpad.sh --uninstall` | 全部移除 |

### 它改了什么
- 新增 `/usr/share/novnc-pve/app/touchpad.js`（不属于任何包，升级不会被删）
- 在 `/usr/share/novnc-pve/index.html.tpl` 的 `</head>` 前加一行 `<script type="module" src="/novnc/app/touchpad.js?v=<哈希>">`
- 仅 `--install-hook` 时：备份副本 `/usr/local/share/novnc-touchpad/touchpad.js`、脚本 `/usr/local/sbin/novnc-touchpad.sh`、apt 钩子 `/etc/apt/apt.conf.d/99novnc-touchpad`

**不修改 noVNC 的 `app.js`**：单指移动直接读原始 touch 事件（noVNC 的手势识别要滑过 50px 才算拖动，不适合精确定位）；轻点、多指手势则在 `document` 上用捕获阶段拦截 noVNC 的手势事件，改到光标位置后调用 noVNC 内部的鼠标函数；捏合缩放和画面跟随通过 noVNC 显示层的视口（viewport）和缩放比例实现。

---

## 目录

```
install.sh                     一键安装 / 更新 / 卸载（下载代码后调用下面两个脚本）
h264-fix/novnc-h264-fix.sh     功能 1：给 app.js 的 H.264 检测加超时
touchpad/touchpad.js           功能 2：触摸板模式（运行在浏览器里）
touchpad/novnc-touchpad.sh     功能 2：安装/更新/卸载
tools/cdp.py                   开发工具：通过 adb 调试手机 Chrome（无第三方依赖），可注入脚本、模拟触摸
tools/touchpad-test.sh         开发工具：在手机上自动测试触摸板手势（临时注入，不改服务器）
docs/h264-hang.md              功能 1 的排查记录
```

## 恢复原状
推荐用一键脚本卸载（会自动处理顺序，并删除 `/opt/pve-novnc-mobile`）：
```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/exyoyou/pve-novnc-mobile/main/install.sh)" -- --uninstall
```

或者手动，用下载下来的代码（先卸触摸板，再卸修复）：
```bash
sh /opt/pve-novnc-mobile/touchpad/novnc-touchpad.sh --uninstall
sh /opt/pve-novnc-mobile/h264-fix/novnc-h264-fix.sh --uninstall   # 会重装 novnc-pve
rm -rf /opt/pve-novnc-mobile
```
