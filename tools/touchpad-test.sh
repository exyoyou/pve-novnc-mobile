#!/bin/sh
# 在手机上自动测试 touchpad.js（不改服务器）：
# 刷新控制台页 → 临时注入 touchpad.js → 打开触摸板模式 → 记录发给虚拟机的指针消息 → 模拟各种手势。
# 用法：先 adb forward tcp:9222 localabstract:chrome_devtools_remote，控制台页保持前台
#       sh tools/touchpad-test.sh <targetId>
# 注意：会真的在虚拟机里点击（光标在屏幕中央附近），用一个无关紧要的桌面测试。
set -e
T=$1
[ -n "$T" ] || { echo "usage: $0 <targetId>"; exit 1; }
cd "$(dirname "$0")/.."
CDP="python3 -I tools/cdp.py"
val() { $CDP eval "$T" "$1" | python3 -I -c 'import json,sys; r=json.load(sys.stdin)["result"]; print(r.get("value", r))'; }

$CDP eval "$T" 'setTimeout(()=>location.reload(),50),1' >/dev/null
sleep 3
i=0
until [ "$(timeout 5 $CDP eval "$T" '(async()=>{const UI=(await import("/novnc/app.js?ver=1.7.0-3")).default;return String(UI.rfb&&UI.rfb._rfbConnectionState)})()' 2>/dev/null | grep -c '"connected"')" = 1 ]; do
    i=$((i+1)); [ $i -lt 20 ] || { echo "not connected (page in background?)"; exit 1; }; sleep 2
done
echo "inject: $($CDP inject "$T" touchpad/touchpad.js)"
sleep 3   # 等首帧到达、画布按远程分辨率缩放完成，否则布局还会变
val '(async()=>{const UI=(await import("/novnc/app.js?ver=1.7.0-3")).default;const r=UI.rfb;
  if(!r||r._rfbConnectionState!=="connected")return "NOT CONNECTED";
  if(!window.novncTouchpad||novncTouchpad.UI!==UI)return "TOUCHPAD NOT LOADED OR DIFFERENT UI INSTANCE";
  localStorage.setItem("novnc_touchpad_enabled","1");localStorage.setItem("novnc_touchpad_speed","10");
  const cb=document.getElementById("noVNC_setting_touchpad");cb.checked=true;cb.dispatchEvent(new Event("change"));
  window.__log=[];window.__err=[];const o=r._sendMouse.bind(r);
  r._sendMouse=(x,y,m)=>{__log.push([Math.round(x),Math.round(y),m]);o(x,y,m)};
  addEventListener("error",e=>__err.push(String(e.message)));
  const c=r._canvas.getBoundingClientRect();
  return "connected canvas="+Math.round(c.width)+"x"+Math.round(c.height)+" dot="+r.showDotCursor})()' | tee /dev/stderr | grep -q '^connected' || exit 1

# 每个用例：清空记录 → 模拟 → 等手势结束 → 打印 光标位置 和 发出的 [x,y,mask]（只列按键变化与首末移动）
run() {
    name=$1; steps=$2
    val '(()=>{__log=[];const s=novncTouchpad.state;return 1})()' >/dev/null
    $CDP touch "$T" "$steps" >/dev/null
    sleep 1.3
    echo "== $name"
    val '(()=>{const s=novncTouchpad.state;const L=__log;let out=[],pm=-1;
      L.forEach((e,i)=>{if(e[2]!==pm||i===0||i===L.length-1)out.push(e.join(","));pm=e[2]});
      return "cursor="+Math.round(s.ex)+","+Math.round(s.ey)+" msgs="+L.length+" -> "+out.join(" | ")+(__err.length?" ERR "+__err:"")})()'
}

run "单指轻点（应在光标处 mask1 点一下，不是手指位置）" \
    '[["down",[[100,600]]],["wait",60],["up"]]'
run "单指右滑 100px / 300ms（光标右移，无按键）" \
    '[["down",[[100,600]]],["slide",[100,600],[200,600],300,15],["up"]]'
run "慢速微调 20px / 400ms（光标小幅移动，不应点击）" \
    '[["down",[[100,600]]],["slide",[100,600],[100,580],400,20],["up"]]'
run "轻点后立即按住拖动（mask1 按下 → 移动 → 松开）" \
    '[["down",[[100,600]]],["wait",60],["up"],["wait",120],["down",[[100,600]]],["slide",[100,600],[160,640],300,15],["up"]]'
run "连点两下（两次 mask1 = 双击）" \
    '[["down",[[100,600]]],["wait",50],["up"],["wait",120],["down",[[102,601]]],["wait",50],["up"]]'
run "双指轻点（mask4 右键，在光标处）" \
    '[["down",[[100,600],[160,600]]],["wait",60],["up"]]'
run "双指上滑（滚轮 mask 8/16）" \
    '[["down",[[100,600],[160,600]]],["move",[[100,590],[160,590]]],["move",[[100,560],[160,560]]],["move",[[100,520],[160,520]]],["move",[[100,480],[160,480]]],["move",[[100,440],[160,440]]],["up"]]'
run "原地长按 1.2s（mask4 右键）" \
    '[["down",[[100,600]]],["wait",1200],["up"]]'
run "三指轻点（mask2 中键）" \
    '[["down",[[100,600],[160,600],[220,600]]],["wait",60],["up"]]'
# 竖屏且画面按比例缩小时，画面上下是空白（noVNC 的 _screen），这里也要能用
run "顶部空白处轻点（mask1，在光标处）" \
    '[["down",[[200,100]]],["wait",60],["up"]]'
run "顶部空白处左滑 100px（光标左移）" \
    '[["down",[[250,100]]],["slide",[250,100],[150,100],300,15],["up"]]'
run "顶部空白处双指上滑（滚轮）" \
    '[["down",[[100,200],[160,200]]],["move",[[100,190],[160,190]]],["move",[[100,150],[160,150]]],["move",[[100,110],[160,110]]],["move",[[100,70],[160,70]]],["up"]]'
run "画面中间轻点（mask1，在光标处）" \
    '[["down",[[200,445]]],["wait",60],["up"]]'
