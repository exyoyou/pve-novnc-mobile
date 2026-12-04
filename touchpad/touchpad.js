// novnc-touchpad — 给 PVE 自带 noVNC 加「触摸板模式」（手指滑动推动光标，轻点在光标处点击）
// 由 novnc-touchpad.sh 安装到 /usr/share/novnc-pve/app/touchpad.js，并在 index.html.tpl 中引入。
// 手势设计参考 noVNC PR #1835（未合并）：https://github.com/novnc/noVNC/pull/1835
//
//   单指滑动            推动光标（相对移动，带加速，速度可在设置里调）
//   单指轻点            在光标处左键单击（连点两下 = 双击）
//   轻点后立刻按住拖动  左键拖动（拖窗口、选文字）
//   双指轻点 / 长按     右键
//   三指轻点            中键
//   双指滑动            滚轮
//   双指捏合            本地放大/缩小画面（以光标为中心；缩回默认大小即恢复原显示）
//   光标推到边缘        画面被裁剪时（不缩放模式或放大后）画面跟着滚动
//
// 实现方式：不修改 noVNC 代码。
// - 单指移动直接读原始 touch 事件：noVNC 的 GestureHandler 要滑过 50px 才认作 drag，
//   短距离微调会丢失甚至被当成轻点，而且起手会一下跳 50px。
// - 其他手势仍由 GestureHandler 识别。在 document 上以捕获阶段监听
//   gesturestart/gesturemove/gestureend，开启时拦截（stopImmediatePropagation）并自行处理，
//   关闭时完全不干预。

const LS_ON = "novnc_touchpad_enabled";
const LS_SPEED = "novnc_touchpad_speed";
const DEF_SPEED = 10;          // 滑块值，/10 为倍率
const DOUBLE_TAP_MS = 350;     // 轻点结束后多久内再按下并拖动，算「左键拖动」
const TAP_SLOP = 8;            // 手指移动不超过这么多 CSS 像素仍算轻点/长按，光标不动

const store = {
    get(k, d) { try { const v = localStorage.getItem(k); return v === null ? d : v; } catch (e) { return d; } },
    set(k, v) { try { localStorage.setItem(k, v); } catch (e) { /* ignore */ } },
};
const enabled = () => store.get(LS_ON, "0") === "1";
const speed = () => (Number(store.get(LS_SPEED, DEF_SPEED)) || DEF_SPEED) / 10;

// 与页面里 `import UI from "/novnc/app.js?ver=..."` 用完全相同的 URL，才能拿到同一个 UI 实例
// （URL 不同就是另一个模块实例，UI.rfb 永远为空，触摸板完全不起作用）
function findAppUrl() {
    for (const s of document.querySelectorAll('script[type="module"]')) {
        const m = /import\s+UI\s+from\s+["']([^"']+)["']/.exec(s.textContent);
        if (m) return new URL(m[1], document.baseURI).href;
    }
    const loaded = performance.getEntriesByType("resource").map((e) => e.name)
        .filter((n) => /\/novnc\/app\.js(\?|$)/.test(n));
    if (loaded.length) return loaded.find((n) => n.includes("?")) || loaded[0];
    return null;
}
if (document.readyState === "loading") {
    await new Promise((res) => document.addEventListener("DOMContentLoaded", res, { once: true }));
}
const APP_URL = findAppUrl();
if (!APP_URL) throw new Error("novnc-touchpad: 找不到 noVNC 的 app.js 引用，未启用");
const UI = (await import(APP_URL)).default;

// ---- 版本 / 兼容性检查 ----
// 本脚本依赖 noVNC 的内部实现（非公开 API），noVNC 升级后可能变化。
// 硬检查：所需的内部函数/对象都在才启用，否则完全不干预、交还 noVNC 原逻辑。
// 软检查：app.js 地址里的版本号（PVE 的 novnc-pve 包版本）不在已测试列表时，设置里提示一下。
const TESTED_VERSIONS = ["1.7.0-3"];
const NOVNC_VER = (() => { try { return new URL(APP_URL).searchParams.get("ver") || "未知"; } catch (e) { return "未知"; } })();
const compat = { checked: false, ok: false, missing: [] };
function checkCompat(rfb) {
    if (compat.checked) return compat.ok;
    const miss = [];
    const fn = (o, k, name) => { if (!o || typeof o[k] !== "function") miss.push(name + "." + k); };
    for (const k of ["_handleGesture", "_fakeMouseMove", "_handleMouseButton", "_updateScale", "_updateClip", "_screenSize"]) fn(rfb, k, "RFB");
    const d = rfb._display;
    for (const k of ["viewportChangePos", "viewportChangeSize"]) fn(d, k, "Display");
    if (!d || !d._viewportLoc || !("scale" in d) || !("clipViewport" in d) || !("width" in d)) miss.push("Display 属性");
    for (const k of ["attach", "detach"]) fn(rfb._gestures, k, "GestureHandler");
    fn(rfb._cursor, "move", "Cursor");
    if (!(rfb._canvas instanceof HTMLCanvasElement) || !(rfb._screen instanceof HTMLElement)) miss.push("RFB._canvas/_screen");
    if (!("_mousePos" in rfb) || !("showDotCursor" in rfb)) miss.push("RFB 属性");
    Object.assign(compat, { checked: true, ok: miss.length === 0, missing: miss });
    if (!compat.ok) console.warn("novnc-touchpad: noVNC " + NOVNC_VER + " 不兼容，触摸板模式已停用。缺少：", miss);
    updateNote();
    return compat.ok;
}

// 光标位置用「远程桌面像素坐标」保存（fx, fy），这样画面滚动/缩放时光标指向的内容不变
const st = {
    rfb: null, fx: 0, fy: 0,
    // 当前这次单指触摸
    id: null, x0: 0, y0: 0, lx: 0, ly: 0, lt: 0, moved: false, multi: false,
    lastTapEnd: 0, dragArm: false, dragBtn: false,
};

const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));
const rectOf = (rfb) => rfb._canvas.getBoundingClientRect();
const usable = (rfb) => rfb && rfb._rfbConnectionState === "connected" && checkCompat(rfb) && !rfb.dragViewport && !rfb._viewOnly;
// 画布或它外面的黑边（竖屏时画面上下的空白）都算触摸板区域
const onSurface = (rfb, t) => t === rfb._canvas || t === rfb._screen;
const active = (ev) => { const rfb = UI.rfb; return enabled() && usable(rfb) && onSurface(rfb, ev.target) ? rfb : null; };

// noVNC 只在画布上识别手势。触摸板模式下在外层 _screen 上再挂一个 GestureHandler，
// 让空白区域也能轻点/多指操作。画布上的 touch 事件已被 noVNC stopPropagation，不会重复触发。
const extra = { rfb: null, gh: null };
function updateExtra() {
    const rfb = UI.rfb;
    const want = enabled() && rfb && rfb._screen && rfb._gestures && checkCompat(rfb) ? rfb : null;
    if (extra.rfb === want) return;
    if (extra.gh) { try { extra.gh.detach(); } catch (e) { /* ignore */ } }
    extra.rfb = want; extra.gh = null;
    if (want) {
        extra.gh = new want._gestures.constructor();
        extra.gh.attach(want._screen);
    }
}

function applyDot() {
    const rfb = UI.rfb;
    if (!rfb || !checkCompat(rfb)) return;
    let dot = false;
    try { dot = !!UI.getSetting("show_dot"); } catch (e) { /* ignore */ }
    // 触摸板模式下必须看得见光标：服务器没给光标形状时显示一个小点
    rfb.showDotCursor = enabled() || dot;
}

// ---- 坐标换算 ----
// noVNC Display：_viewportLoc 是可见区域（远程像素），scale 是 CSS 像素/远程像素。
// 画布内 CSS 坐标 ex = (fx - vp.x) * scale。
const disp = (rfb) => rfb._display;
function toCanvas(rfb) {
    const d = disp(rfb), vp = d._viewportLoc, s = d.scale || 1;
    return { ex: (st.fx - vp.x) * s, ey: (st.fy - vp.y) * s };
}
// 光标限制在当前可见区域内
function clampToView(rfb) {
    const vp = disp(rfb)._viewportLoc;
    st.fx = clamp(st.fx, vp.x, vp.x + Math.max(0, vp.w - 1));
    st.fy = clamp(st.fy, vp.y, vp.y + Math.max(0, vp.h - 1));
}

// 新连接（或重连）时初始化光标位置；可见区域变化（屏幕键盘弹出等）时把光标限制在里面
function sync(rfb) {
    if (st.rfb !== rfb) {
        st.rfb = rfb;
        st.dragBtn = false;
        zoom.scale = null;
        hookRfb(rfb);
        const d = disp(rfb), vp = d._viewportLoc, s = d.scale || 1;
        const mp = rfb._mousePos;
        if (mp && typeof mp.x === "number" && typeof mp.y === "number") {
            st.fx = vp.x + mp.x / s; st.fy = vp.y + mp.y / s;
        } else {
            st.fx = vp.x + vp.w / 2; st.fy = vp.y + vp.h / 2;
        }
        applyDot();
    }
    clampToView(rfb);
}

// ---- 画面跟随光标：画面被裁剪时（不缩放模式或放大后），光标推到边缘就滚动画面 ----
const EDGE = 24;               // 距可见区域边缘多少 CSS 像素开始滚动
function follow(rfb) {
    const d = disp(rfb);
    if (!d.clipViewport) return;
    const vp = d._viewportLoc, s = d.scale || 1;
    const { ex, ey } = toCanvas(rfb);
    const w = vp.w * s, h = vp.h * s;
    const m = Math.min(EDGE, w / 4, h / 4);
    let dx = 0, dy = 0;
    if (ex < m) dx = (ex - m) / s; else if (ex > w - m) dx = (ex - (w - m)) / s;
    if (ey < m) dy = (ey - m) / s; else if (ey > h - m) dy = (ey - (h - m)) / s;
    dx = Math.round(dx); dy = Math.round(dy);
    if (dx || dy) d.viewportChangePos(dx, dy);
}

// ---- 本地缩放（双指捏合）----
// zoom.scale 为 null 表示用 noVNC 原本的显示方式；否则是我们设置的 CSS像素/远程像素 比例。
const zoom = { scale: null, mode: null, s0: 0, dist0: 0, cx: 0, cy: 0 };
const resizeMode = () => { try { return UI.getSetting("resize"); } catch (e) { return ""; } };
function fitScale(rfb) {
    const S = rfb._screenSize(), d = disp(rfb);
    return d.width && d.height ? Math.min(S.w / d.width, S.h / d.height) : 1;
}
const baseScale = (rfb) => (rfb.scaleViewport ? fitScale(rfb) : 1);
function zoomRange(rfb) {
    const base = baseScale(rfb);
    return [Math.min(fitScale(rfb), base), Math.max(base * 4, 2)];
}

// 设置缩放比例，并让远程坐标 (fx,fy) 落在屏幕 client 坐标 (cx,cy) 处
function setView(rfb, scale, fx, fy, cx, cy) {
    const d = disp(rfb), S = rfb._screenSize(), vp = d._viewportLoc;
    if (!d.clipViewport) d.clipViewport = true;
    d.viewportChangeSize(S.w / scale, S.h / scale);
    d.scale = scale;
    const r = rectOf(rfb);    // 画布尺寸变了，重新取位置（居中显示时 left/top 会变）
    d.viewportChangePos(Math.round(fx - (cx - r.left) / scale - vp.x), Math.round(fy - (cy - r.top) / scale - vp.y));
}

// 恢复 noVNC 原本的显示方式
function resetZoom(rfb) {
    if (zoom.scale === null) return;
    zoom.scale = null;
    if (rfb) { rfb._updateClip(); rfb._updateScale(); clampToView(rfb); showCursor(); }
}

// noVNC 在窗口尺寸变化、远程分辨率变化、切换缩放模式时都会调用 _updateScale 重置显示，之后补上我们的缩放
function hookRfb(rfb) {
    if (rfb.__touchpadHooked) return;
    rfb.__touchpadHooked = true;
    const orig = rfb._updateScale;
    rfb._updateScale = function () {
        orig.call(this);
        if (zoom.scale === null || st.rfb !== this) return;
        if (!enabled() || resizeMode() !== zoom.mode) { zoom.scale = null; return; }  // 用户换了缩放模式：交还 noVNC
        const [lo, hi] = zoomRange(this);
        zoom.scale = clamp(zoom.scale, lo, hi);
        const r = rectOf(this), { ex, ey } = toCanvas(this);
        setView(this, zoom.scale, st.fx, st.fy, r.left + ex, r.top + ey);
        clampToView(this);
        showCursor();
    };
}

function onPinch(rfb, ev) {
    const d = disp(rfb), dist = Math.hypot(ev.detail.magnitudeX, ev.detail.magnitudeY);
    if (ev.type === "gesturestart") {
        const r = rectOf(rfb), { ex, ey } = toCanvas(rfb);
        Object.assign(zoom, { s0: d.scale || 1, dist0: Math.max(dist, 1), cx: r.left + ex, cy: r.top + ey });
        return;
    }
    if (ev.type === "gesturemove") {
        const [lo, hi] = zoomRange(rfb);
        const scale = clamp(zoom.s0 * dist / zoom.dist0, lo, hi);
        if (zoom.scale === null) zoom.mode = resizeMode();
        zoom.scale = scale;
        setView(rfb, scale, st.fx, st.fy, zoom.cx, zoom.cy);   // 以光标为中心缩放
        clampToView(rfb);
        showCursor();
        return;
    }
    // gestureend：缩回到默认大小附近就恢复 noVNC 原本的显示
    if (zoom.scale !== null && Math.abs(zoom.scale / baseScale(rfb) - 1) < 0.08) resetZoom(rfb);
}

// 构造一个「手指在光标处」的手势事件，交给 noVNC 原逻辑处理（双指/三指轻点、滚动）
function atCursor(rfb, ev) {
    const r = rectOf(rfb), { ex, ey } = toCanvas(rfb);
    return { type: ev.type, detail: Object.assign({}, ev.detail, { clientX: r.left + ex, clientY: r.top + ey }) };
}

function sendMove(rfb) {
    const r = rectOf(rfb), { ex, ey } = toCanvas(rfb);
    rfb._fakeMouseMove({ detail: { clientX: r.left + ex, clientY: r.top + ey } }, ex, ey);
}

function button(rfb, mask) {
    sendMove(rfb);
    const { ex, ey } = toCanvas(rfb);
    rfb._handleMouseButton(ex, ey, mask);
}

function click(rfb, mask) {
    button(rfb, mask);
    const { ex, ey } = toCanvas(rfb);
    rfb._handleMouseButton(ex, ey, 0);
}

// ---- 单指移动：原始 touch 事件 ----

function onTouchStart(ev) {
    const rfb = active(ev);
    if (!rfb) return;
    if (ev.touches.length !== 1) {          // 多指：交给手势（双指滚动、捏合等），本次不再移动光标
        st.multi = true;
        return;
    }
    sync(rfb);
    const t = ev.changedTouches[0];
    Object.assign(st, { id: t.identifier, x0: t.clientX, y0: t.clientY, lx: t.clientX, ly: t.clientY,
                        lt: ev.timeStamp, moved: false, multi: false });
    st.dragArm = Date.now() - st.lastTapEnd < DOUBLE_TAP_MS;
}

function onTouchMove(ev) {
    if (st.id === null || st.multi || ev.touches.length !== 1) return;
    const rfb = active(ev);
    if (!rfb) return;
    const t = [...ev.changedTouches].find((x) => x.identifier === st.id);
    if (!t) return;

    if (!st.moved) {
        if (Math.hypot(t.clientX - st.x0, t.clientY - st.y0) < TAP_SLOP) return;
        st.moved = true;                    // 越过抖动阈值：从这里开始移动（丢掉这几个像素，避免轻点时光标漂移）
        st.lx = t.clientX; st.ly = t.clientY; st.lt = ev.timeStamp;
        if (st.dragArm && !st.dragBtn) {    // 轻点后立刻按住并滑动 = 拖动
            st.dragBtn = true;
            button(rfb, 1);
        }
        return;
    }

    const dx = t.clientX - st.lx, dy = t.clientY - st.ly;
    const dt = Math.max(ev.timeStamp - st.lt, 4);
    st.lx = t.clientX; st.ly = t.clientY; st.lt = ev.timeStamp;
    // 加速：慢滑（<0.1px/ms）约 0.6 倍便于精确定位，快滑最多约 2.4 倍
    const v = Math.hypot(dx, dy) / dt;
    const k = speed() * (0.5 + 0.95 * Math.min(v, 2));
    // 手指位移按屏幕上的距离算（放大后同样滑动距离对应更少的远程像素，更精细）
    const d = disp(rfb), s = d.scale || 1;
    st.fx = clamp(st.fx + dx * k / s, 0, Math.max(0, d.width - 1));
    st.fy = clamp(st.fy + dy * k / s, 0, Math.max(0, d.height - 1));
    follow(rfb);
    clampToView(rfb);
    sendMove(rfb);
}

function onTouchEnd(ev) {
    if (st.id === null) return;
    if ([...ev.touches].some((x) => x.identifier === st.id)) return;   // 本指还在（松开的是别的手指）
    st.id = null;
    if (st.dragBtn) {
        st.dragBtn = false;
        const rfb = UI.rfb;
        if (usable(rfb)) { const { ex, ey } = toCanvas(rfb); rfb._handleMouseButton(ex, ey, 0); }
    }
}

// ---- 其他手势：拦截 GestureHandler 事件 ----

function onGesture(ev) {
    const rfb = active(ev);
    if (!rfb) return;                       // 交给 noVNC 原逻辑
    ev.stopImmediatePropagation();
    sync(rfb);
    const d = ev.detail;

    switch (d.type) {
    case "drag":                            // 单指移动已由原始 touch 事件处理
        break;

    case "longpress":                       // 原地按住约 1 秒 = 右键；按住时已经滑动过则不算
        if (ev.type === "gesturestart" && !st.moved && !st.dragBtn) click(rfb, 4);
        break;

    case "onetap":
        if (ev.type === "gesturestart") {
            if (!st.moved) click(rfb, 1);   // 左键，位置是光标而不是手指
        } else if (ev.type === "gestureend") {
            st.lastTapEnd = st.moved ? 0 : Date.now();
        }
        break;

    case "pinch":                           // 本地缩放画面（不再向虚拟机发 Ctrl+滚轮）
        onPinch(rfb, ev);
        break;

    default:                                // twotap(右键) / threetap(中键) / twodrag(滚轮)
        rfb._handleGesture(atCursor(rfb, ev));
    }
}

for (const t of ["gesturestart", "gesturemove", "gestureend"]) {
    document.addEventListener(t, onGesture, true);
}
document.addEventListener("touchstart", onTouchStart, { capture: true, passive: true });
document.addEventListener("touchmove", onTouchMove, { capture: true, passive: true });
document.addEventListener("touchend", onTouchEnd, { capture: true, passive: true });
document.addEventListener("touchcancel", onTouchEnd, { capture: true, passive: true });

// 让光标出现在当前位置（只更新显示，不向虚拟机发送移动）
function showCursor() {
    const rfb = UI.rfb;
    if (!enabled() || !usable(rfb)) return;
    sync(rfb);
    const r = rectOf(rfb), { ex, ey } = toCanvas(rfb);
    rfb._cursor.move(r.left + ex, r.top + ey);
}

// 新连接建立后自动应用设置
let seen = null;
setInterval(() => {
    updateExtra();
    const rfb = UI.rfb;
    if (rfb && rfb !== seen && rfb._rfbConnectionState === "connected") {
        seen = rfb;
        applyDot();
        showCursor();
    }
}, 1000);

// 在 noVNC 左侧「设置」面板里加开关和速度滑块
function addSettings() {
    if (document.getElementById("noVNC_setting_touchpad")) return;
    const anchor = document.getElementById("noVNC_setting_local_cursor");
    const anchorLi = anchor ? anchor.closest("li") : null;
    const ul = anchorLi ? anchorLi.parentNode : document.querySelector("#noVNC_settings ul");
    if (!ul) return;

    const li1 = document.createElement("li");
    li1.innerHTML = '<label><input id="noVNC_setting_touchpad" type="checkbox" class="toggle"> 触摸板模式</label>';
    const li2 = document.createElement("li");
    li2.innerHTML = '<label for="noVNC_setting_touchpad_speed">触摸板速度：</label>' +
        '<input id="noVNC_setting_touchpad_speed" type="range" min="4" max="30" step="1">';
    if (anchorLi) anchorLi.after(li1, li2); else ul.prepend(li1, li2);

    const cb = li1.querySelector("input");
    const sl = li2.querySelector("input");
    cb.checked = enabled();
    sl.value = String(Math.round(speed() * 10));
    li2.style.display = cb.checked ? "" : "none";

    cb.addEventListener("change", () => {
        store.set(LS_ON, cb.checked ? "1" : "0");
        li2.style.display = cb.checked ? "" : "none";
        if (!cb.checked) resetZoom(UI.rfb);   // 关闭时恢复 noVNC 原本的显示
        updateExtra();
        applyDot();
        showCursor();
    });
    sl.addEventListener("input", () => store.set(LS_SPEED, sl.value));

    const li3 = document.createElement("li");
    li3.id = "noVNC_setting_touchpad_note";
    li3.style.cssText = "display:none;font-size:0.85em;opacity:0.8;white-space:normal;";
    li2.after(li3);
    updateNote();
}

// 设置面板里的版本提示：不兼容时禁用开关并说明；版本未测试时提醒
function updateNote() {
    const note = document.getElementById("noVNC_setting_touchpad_note");
    const cb = document.getElementById("noVNC_setting_touchpad");
    if (!note || !cb) return;
    let text = "";
    if (compat.checked && !compat.ok) {
        text = "当前 noVNC（" + NOVNC_VER + "）与触摸板模式不兼容，已自动停用。请更新 pve-novnc-mobile。";
        cb.disabled = true;
    } else if (!TESTED_VERSIONS.includes(NOVNC_VER)) {
        text = "触摸板模式未在 noVNC " + NOVNC_VER + " 上测试过，如有异常请关闭。";
    }
    note.textContent = text;
    note.style.display = text ? "" : "none";
}
addSettings();
updateExtra();

window.novncTouchpad = { state: st, zoom, enabled, speed, UI, APP_URL, extra, compat, NOVNC_VER };   // 调试用
