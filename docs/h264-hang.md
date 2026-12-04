# noVNC 控制台在部分安卓机上卡在「正在连接」—— 排查记录

日期：2026-12-05
环境：PVE 9（kernel 7.0.14-30-pve），`novnc-pve 1.7.0-3`；手机一加 7 Pro（GM1911）+ LineageOS，Chrome 158.0.8127.x，系统 WebView `com.android.webview` 158（LineageOS 自编译）。

## 现象
| 场景 | 结果 |
|---|---|
| 电脑浏览器打开 VM 控制台 | 正常 |
| 手机 Chrome（局域网 IP 直连）打开 VM 控制台 | 永远「正在连接」，无报错 |
| 手机官方 PVE App 打开 VM 控制台 | 同上 |
| 手机打开节点 Shell / LXC 控制台 | 正常（xterm.js） |
| 不同 VM（Ubuntu 26 桌面、Windows） | 都卡 |

结论 1：WebSocket、证书、网络都没问题（xterm.js 也走 WebSocket），问题只在 noVNC 这条路径。

## 服务器日志
`/var/log/pveproxy/access.log` 显示手机请求了页面、CSS、`/novnc/app.js?ver=1.7.0-3`（200），**之后再无请求**：没有 `POST .../vncproxy`，也没有 `.../vncwebsocket`。

结论 2：noVNC 的 JS 下载了但没跑起来。

## 用 adb + Chrome DevTools Protocol 查手机页面
（工具：`tools/cdp.py`，先 `adb forward tcp:9222 localabstract:chrome_devtools_remote`）

- `document.documentElement.className` 一直是 `noVNC_loading` → 初始化没完成。
- `isSecureContext: true`、`crypto.subtle` 可用 → 不是安全上下文问题。
- 没有任何 JS 异常；`app.js` 之后连 `app/locale/zh_CN.json` 都没请求。
- 页面启动代码：`import UI from "/novnc/app.js?ver=1.7.0-3"; UI.start(...)`，在页面里 `await import(同一 URL)` **超时** → 模块求值卡住。

## 卡住的位置
`app.js`（打包后）第 420–468 行：

```js
async function _checkWebCodecsH264DecodeSupport() {
  if (!("VideoDecoder" in window)) return false;
  ...
  let support = await VideoDecoder.isConfigSupported(config);   // 手机上: supported = true
  ...
  decoder.configure(config);
  decoder.decode(chunk);           // 只送一帧
  try { await decoder.flush(); }   // ← 手机上永不 resolve，也不报错
  ...
}
supportsWebCodecsH264Decode = await _checkWebCodecsH264DecodeSupport();   // 模块顶层 await，无超时
```

在手机上单独复现：`isConfigSupported → true`，`flush()` 8 秒无返回，无 `output`、无 `error`，`decoder.state` 停在 `configured`。

## 推测的根因
- Chrome 在 Android 上的 WebCodecs H.264 走 MediaCodec → 高通闭源驱动。LineageOS 只能沿用一加最后的官方驱动，新 Chromium + 旧驱动组合。
- 测试只喂一帧（且 SPS 里的分辨率与 config 的 1920×1080 不一致），依赖 EOS 让硬件解码器吐帧；旧驱动没处理好，既不出帧也不报错。
- noVNC 侧没有超时，任何一个「假装支持然后挂住」的解码器都会让整个 UI 卡死。

## 验证
- 关闭 Chrome 硬件解码（`chrome://flags` → Hardware-accelerated video decode → Disabled）后：同一测试 `flush` 正常、出 1 帧，noVNC 正常加载并连接。
- 连接后统计 10 秒的帧编码：`Tight: 780`，`H264: 0`。即使 noVNC 把 H.264 放在首位，PVE 的 QEMU 也选了 Tight —— **QEMU VNC 没有启用 H.264**，所以 H.264 检测结果对实际画面没有影响。

## 修复
`h264-fix/novnc-h264-fix.sh`：把第 468 行改为
```js
supportsWebCodecsH264Decode = await Promise.race([_checkWebCodecsH264DecodeSupport(), new Promise((r) => setTimeout(() => r(false), 2000))]); /* novnc-h264-fix */
```
用户部署后反馈「可以用了」。**未确认**：是否在 Chrome flag 恢复 Default、以及官方 App 里分别验证过（见 CLAUDE.md TODO）。

## 可以上报
noVNC 上游：`core/util/browser.js` 的 `_checkWebCodecsH264DecodeSupport` 缺超时。附机型与现象即可。
