#!/usr/bin/env python3
"""Minimal Chrome DevTools Protocol client (stdlib only).
usage: cdp.py targets
       cdp.py eval <targetId> <js>
       cdp.py watch <targetId> <seconds>   # reload page, print console/exceptions/network
       cdp.py inject <targetId> <file.js>  # temporarily import a local JS module into the page
       cdp.py touch <targetId> '<json steps>'  # synthesize touches (see code)
"""
import base64, json, os, socket, struct, sys, time

HOST, PORT = "127.0.0.1", 9222


class WS:
    def __init__(self, path):
        self.s = socket.create_connection((HOST, PORT), timeout=10)
        key = base64.b64encode(os.urandom(16)).decode()
        req = (f"GET {path} HTTP/1.1\r\nHost: {HOST}:{PORT}\r\nUpgrade: websocket\r\n"
               f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n")
        self.s.sendall(req.encode())
        buf = b""
        while b"\r\n\r\n" not in buf:
            buf += self.s.recv(4096)
        head, self.buf = buf.split(b"\r\n\r\n", 1)
        if b" 101 " not in head.split(b"\r\n")[0]:
            raise SystemExit("handshake failed: " + head.decode(errors="replace"))
        self.id = 0

    def _read(self, n):
        while len(self.buf) < n:
            chunk = self.s.recv(65536)
            if not chunk:
                raise EOFError
            self.buf += chunk
        d, self.buf = self.buf[:n], self.buf[n:]
        return d

    def recv(self):
        msg = b""
        while True:
            b1, b2 = self._read(2)
            ln = b2 & 0x7F
            if ln == 126:
                ln = struct.unpack(">H", self._read(2))[0]
            elif ln == 127:
                ln = struct.unpack(">Q", self._read(8))[0]
            msg += self._read(ln)
            if b1 & 0x80:
                return json.loads(msg)

    def send(self, method, params=None, session=None):
        self.id += 1
        o = {"id": self.id, "method": method, "params": params or {}}
        if session:
            o["sessionId"] = session
        data = json.dumps(o).encode()
        mask = os.urandom(4)
        hdr = bytes([0x81])
        n = len(data)
        if n < 126:
            hdr += bytes([0x80 | n])
        elif n < 65536:
            hdr += bytes([0x80 | 126]) + struct.pack(">H", n)
        else:
            hdr += bytes([0x80 | 127]) + struct.pack(">Q", n)
        self.s.sendall(hdr + mask + bytes(c ^ mask[i % 4] for i, c in enumerate(data)))
        return self.id

    def call(self, method, params=None, session=None):
        i = self.send(method, params, session)
        while True:
            m = self.recv()
            if m.get("id") == i:
                return m


def attach(ws, tid):
    r = ws.call("Target.attachToTarget", {"targetId": tid, "flatten": True})
    return r["result"]["sessionId"]


def main():
    ws = WS("/devtools/browser")
    cmd = sys.argv[1]
    if cmd == "targets":
        for t in ws.call("Target.getTargets")["result"]["targetInfos"]:
            print(t["targetId"], t["type"], t.get("attached"), t["url"][:150])
    elif cmd == "eval":
        sid = attach(ws, sys.argv[2])
        r = ws.call("Runtime.evaluate", {"expression": sys.argv[3], "returnByValue": True,
                                          "awaitPromise": True}, sid)
        print(json.dumps(r.get("result"), ensure_ascii=False, indent=1))
    elif cmd == "inject":
        # 把本地 JS 文件以 module 形式临时加载进页面（刷新即失效）
        sid = attach(ws, sys.argv[2])
        with open(sys.argv[3], "rb") as f:
            b64 = base64.b64encode(f.read()).decode()
        js = ("(async()=>{try{const s=new TextDecoder().decode(Uint8Array.from(atob('%s'),c=>c.charCodeAt(0)));"
              "await import(URL.createObjectURL(new Blob([s],{type:'text/javascript'})));return 'ok'}"
              "catch(e){return 'ERR '+(e&&e.stack||e)}})()" % b64)
        r = ws.call("Runtime.evaluate", {"expression": js, "returnByValue": True, "awaitPromise": True}, sid)
        print(r.get("result", {}).get("result", {}).get("value", r))
    elif cmd == "touch":
        # 模拟触摸。参数是 JSON 步骤列表，坐标为页面 CSS 像素：
        #   ["down", [[x,y], ...]]  ["move", [[x,y], ...]]  ["up"]  ["wait", ms]
        #   ["slide", [x0,y0], [x1,y1], ms, steps]   单指按下-匀速滑动-（不松开）
        sid = attach(ws, sys.argv[2])
        pts = []

        def tp(lst):
            return [{"x": x, "y": y, "id": i} for i, (x, y) in enumerate(lst)]

        for s in json.loads(sys.argv[3]):
            op = s[0]
            if op == "down":
                pts = s[1]
                ws.call("Input.dispatchTouchEvent", {"type": "touchStart", "touchPoints": tp(pts)}, sid)
            elif op == "move":
                pts = s[1]
                ws.call("Input.dispatchTouchEvent", {"type": "touchMove", "touchPoints": tp(pts)}, sid)
            elif op == "up":
                ws.call("Input.dispatchTouchEvent", {"type": "touchEnd", "touchPoints": []}, sid)
                pts = []
            elif op == "wait":
                time.sleep(s[1] / 1000)
            elif op == "slide":
                (x0, y0), (x1, y1), ms, n = s[1], s[2], s[3], s[4]
                for k in range(1, n + 1):
                    t = k / n
                    ws.call("Input.dispatchTouchEvent", {"type": "touchMove", "touchPoints":
                            tp([[x0 + (x1 - x0) * t, y0 + (y1 - y0) * t]])}, sid)
                    time.sleep(ms / 1000 / n)
        print("done")
    elif cmd == "watch":
        sid = attach(ws, sys.argv[2])
        for d in ("Runtime.enable", "Log.enable", "Network.enable", "Page.enable"):
            ws.call(d, None, sid)
        ws.send("Page.reload", {"ignoreCache": True}, sid)
        end = time.time() + float(sys.argv[3])
        ws.s.settimeout(1)
        reqs = {}
        while time.time() < end:
            try:
                m = ws.recv()
            except (socket.timeout, TimeoutError):
                continue
            meth, p = m.get("method"), m.get("params", {})
            if meth == "Runtime.consoleAPICalled":
                print("CONSOLE", p["type"], " ".join(str(a.get("value", a.get("description", ""))) for a in p["args"])[:500])
            elif meth == "Runtime.exceptionThrown":
                ex = p["exceptionDetails"]
                print("EXCEPTION", ex.get("text"), (ex.get("exception") or {}).get("description", "")[:800],
                      ex.get("url"), ex.get("lineNumber"))
            elif meth == "Log.entryAdded":
                e = p["entry"]
                print("LOG", e["level"], e.get("source"), e["text"][:500], e.get("url", ""))
            elif meth == "Network.requestWillBeSent":
                reqs[p["requestId"]] = p["request"]["url"]
                print("REQ ", p["request"]["method"], p["request"]["url"][:160])
            elif meth == "Network.responseReceived":
                print("RESP", p["response"]["status"], p["response"]["url"][:160])
                reqs.pop(p["requestId"], None)
            elif meth == "Network.loadingFailed":
                print("FAIL", p.get("errorText"), p.get("blockedReason"), reqs.pop(p["requestId"], "?")[:160])
            elif meth in ("Network.webSocketCreated",):
                print("WS  ", p["url"][:200])
            elif meth in ("Network.webSocketClosed", "Network.webSocketFrameError"):
                print(meth, p)
        print("PENDING (no response):", list(reqs.values()))


main()
