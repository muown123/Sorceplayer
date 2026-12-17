# -*- coding: utf-8 -*-
"""Sorce 内嵌 Python 宿主（serious_python 打包的 app 入口）。

Flutter 侧启动 SeriousPython.run() 后，本文件在后台线程跑一个只监听
127.0.0.1 的 HTTP 服务，Dart 侧通过 JSON 接口调用 py 源的
home/category/detail/search/play，与现有 tvbox.dart 的数据结构对齐。

接口（POST JSON）：
  /load     {name, code, ext}        加载/切换源（code 为 py 源全文）
  /home     {}                       -> {class:[...], list:[...]}
  /category {tid, pg}                -> {list:[...]}
  /detail   {id}                     -> {list:[vod]}
  /search   {key, pg}                -> {list:[...]}
  /play     {flag, id}               -> {parse, url, header}
  /health   GET                      -> {ok:true, loaded:bool}
"""
import importlib.util
import json
import os
import sys
import threading
import traceback
import types
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = "127.0.0.1"
# 端口可用环境变量覆盖（本地调试/端口冲突时）；Dart 侧固定 18765，
# 打包版不要改这个默认值，除非同步改 py_spider.dart 的 _base。
PORT = int(os.environ.get("SORCE_PY_PORT", "18765"))

_spider = None
_loaded_key = None  # Dart 侧传入的源标识（apiUrl+ext），/health 回报供核对
_lock = threading.Lock()


def _install_requests_shim():
    """真实 requests 不可用时，用 urllib 顶一个最小子集（get/post/Session）。"""
    try:
        import requests  # noqa: F401
        return
    except Exception:
        pass

    import http.cookiejar
    import urllib.error
    import urllib.parse
    import urllib.request

    class Resp:
        def __init__(self, status, headers, body, url):
            self.status_code = status
            self.headers = headers
            self.content = body
            self.url = url

        @property
        def text(self):
            return self.content.decode("utf-8", "ignore")

        def json(self):
            return json.loads(self.text)

    class Session:
        def __init__(self):
            self.headers = {}
            self._opener = urllib.request.build_opener(
                urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

        def request(self, method, url, params=None, data=None, json=None,
                    headers=None, timeout=15, **kw):
            if params:
                url = url + ("&" if "?" in url else "?") + urllib.parse.urlencode(params)
            body = None
            hdrs = dict(self.headers)
            hdrs.update(headers or {})
            if json is not None:
                body = globals()["json"].dumps(json).encode()
                hdrs.setdefault("Content-Type", "application/json")
            elif data is not None:
                body = (urllib.parse.urlencode(data).encode()
                        if isinstance(data, dict) else data)
            req = urllib.request.Request(url, data=body, headers=hdrs, method=method)
            try:
                with self._opener.open(req, timeout=timeout) as r:
                    return Resp(r.status, dict(r.headers), r.read(), r.geturl())
            except urllib.error.HTTPError as e:
                return Resp(e.code, dict(e.headers or {}), e.read(), url)

        def get(self, url, **kw):
            return self.request("GET", url, **kw)

        def post(self, url, **kw):
            return self.request("POST", url, **kw)

    mod = types.ModuleType("requests")
    mod.Session = Session
    mod.get = lambda url, **kw: Session().get(url, **kw)
    mod.post = lambda url, **kw: Session().post(url, **kw)
    sys.modules["requests"] = mod


def load_spider(name, code, ext="", key=""):
    global _spider, _loaded_key
    _install_requests_shim()
    # 让 `from base.spider import Spider` 能找到随包的兼容层
    here = os.path.dirname(os.path.abspath(__file__))
    if here not in sys.path:
        sys.path.insert(0, here)
    mod = types.ModuleType("sorce_user_spider")
    mod.__file__ = os.path.join(here, "user_spider.py")
    exec(compile(code, "user_spider.py", "exec"), mod.__dict__)
    cls = getattr(mod, "Spider", None)
    if cls is None:
        raise ValueError("py 源里没有 Spider 类")
    sp = cls()
    try:
        sp.init(ext or "")
    except TypeError:
        sp.init()
    with _lock:
        _spider = sp
        _loaded_key = key or name
    return {"ok": True, "name": getattr(sp, "getName", lambda: name)() or name}


def _call(fn_name, *args):
    if _spider is None:
        raise RuntimeError("尚未加载 py 源")
    fn = getattr(_spider, fn_name)
    with _lock:
        out = fn(*args)
    if isinstance(out, str):
        out = json.loads(out)
    return out or {}


ROUTES = {
    "/load": lambda b: load_spider(b.get("name", ""), b["code"], b.get("ext", ""), b.get("key", "")),
    "/home": lambda b: _merge_home(),
    "/category": lambda b: _call("categoryContent", b["tid"], int(b.get("pg", 1)), False, {}),
    "/detail": lambda b: _call("detailContent", [b["id"]]),
    "/search": lambda b: _call("searchContent", b["key"], False, str(b.get("pg", "1"))),
    "/play": lambda b: _call("playerContent", b.get("flag", ""), b["id"], []),
}


def _merge_home():
    home = _call("homeContent", False)
    if not home.get("list"):
        try:
            video = _call("homeVideoContent")
            if video.get("list"):
                home["list"] = video["list"]
        except Exception:
            pass
    return home


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, obj, status=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._send({"ok": True, "loaded": _spider is not None,
                        "key": _loaded_key})
        else:
            self._send({"error": "not found"}, 404)

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length) or b"{}")
            route = ROUTES.get(self.path)
            if route is None:
                return self._send({"error": "not found"}, 404)
            self._send(route(body))
        except Exception as e:
            traceback.print_exc()
            msg = f"{type(e).__name__}: {e}"
            if isinstance(e, ModuleNotFoundError):
                # 多半是源依赖了未打包的原生库（lxml/Crypto 等），给明确提示
                msg += "（该源依赖的库未打包，原生库如 lxml/Crypto 第一版不支持）"
            self._send({"error": msg}, 500)


class _Server(ThreadingHTTPServer):
    daemon_threads = True  # 请求线程不阻塞进程退出
    allow_reuse_address = True


def main():
    # Windows 控制台/日志编码兜底，避免中文 print 报错
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass
    server = _Server((HOST, PORT), Handler)
    print(f"[sorce-py] listening {HOST}:{PORT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
