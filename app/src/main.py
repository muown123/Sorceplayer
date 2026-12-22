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
  /proxy?do=py&...  GET              -> spider.localProxy(param) 原样返回
    蜂蜜/FongMi 的 py 源靠本地代理解密 m3u8（playerContent 返回
    http://127.0.0.1:9978/proxy?do=py&url=...，宿主在 9978 上把请求
    转给 localProxy）。Sorce 之前没有这条路由，播放器直连 9978
    无人监听 -> Could not connect to the server（草莓视频现场）。
    Dart 侧把 9978 改写到本宿主 18765，这里按蜂蜜四元组
    [status, mime, body, headers] 返回。
"""
import builtins
import importlib.util
import json
import os
import sys
import threading
import traceback
import types

# serious_python 在真机上是 exec 本文件内容启动的，globals 里没有
# __file__。之前 load_spider 里引用 __file__ 拼 base 路径，于是任何
# py 源（哪怕源本身根本不用 __file__，如看剧AI）一加载就
# NameError: name '__file__' is not defined。先把宿主自己的
# __file__ 补上，后面所有引用都走 globals().get 兜底。
try:
    __file__
except NameError:
    __file__ = os.path.join(os.getcwd(), "main.py")
# 嵌套 exec(decoded) 用全新 globals 时只能从 builtins 找 __file__，
# 必须在加载源之前就注入（之前注入在 exec_module 之后，太晚）。
if not getattr(builtins, "__file__", None):
    builtins.__file__ = __file__


def _log(msg):
    """启动阶段日志写到可写数据目录（cwd），Dart 侧启动失败时读出来展示。
    iOS 上 Python 进程的 stdout/stderr 用户看不到，这是唯一的现场证据。"""
    try:
        with open(os.path.join(os.getcwd(), "py_error.log"), "a",
                  encoding="utf-8") as f:
            f.write(msg + "\n")
    except Exception:
        pass


# 分阶段 import：http.server -> socket -> _socket 原生扩展。
# iOS 上每个 C 扩展是一个独立 .framework，全能签重签若没签到嵌套
# framework，dyld 会拒绝加载，这里能精确记下死在哪一步。
try:
    os.remove(os.path.join(os.getcwd(), "py_error.log"))
except Exception:
    pass
try:
    _log("[stage] main.py start, python=" + sys.version.split()[0])
    import _socket  # noqa: F401
    _log("[stage] _socket ok")
    import socket
    _log("[stage] socket ok")
except BaseException:
    _log("[fatal] import failed:\n" + traceback.format_exc())
    raise

HOST = "127.0.0.1"
PORT = 18765

_spider = None
_lock = threading.Lock()



def _dart_fetch(url, method="GET", headers=None, body=None, timeout=15):
    """经 Dart http 转发请求（SORCE_PY_FETCH 由 Dart 每次 /load 注入）。

    插件 urllib 直连在 CF 前置站点常被按 TLS 指纹无响应掐断，
    浏览器/Dart 却能通（91/51 现场）。返回
    (status, headers_dict, body_bytes, final_url)；转发端点不存在
    或连不上本地端口抛 ConnectionError，调用方回退 urllib；
    远端失败抛 RuntimeError 带 Dart 原始错误，不回退（避免双倍等待）。
    """
    base = os.environ.get("SORCE_PY_FETCH", "").rstrip("/")
    if not base or "127.0.0.1" in url or "localhost" in url:
        raise ConnectionError("no dart fetch endpoint")
    import base64
    import urllib.error
    import urllib.request
    payload = json.dumps({
        "url": url, "method": method, "headers": headers or {},
        "body_b64": base64.b64encode(body).decode() if body else "",
        "timeout": timeout,
    }).encode()
    req = urllib.request.Request(
        base + "/pyfetch", data=payload,
        headers={"Content-Type": "application/json"}, method="POST")
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=timeout + 5) as r:
            out = json.loads(r.read().decode("utf-8", "ignore"))
    except (urllib.error.URLError, OSError) as e:
        raise ConnectionError(str(e))
    if out.get("error"):
        raise RuntimeError("Dart转发失败: " + str(out["error"])[:160])
    return (int(out.get("status", 200)), out.get("headers") or {},
            base64.b64decode(out.get("body_b64") or ""),
            out.get("url") or url)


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
            try:
                st, hd, bd, fu = _dart_fetch(url, method, hdrs, body, timeout)
                return Resp(st, hd, bd, fu)
            except ConnectionError:
                pass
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


def _ensure_base_spider():
    """保证 `from base.spider import Spider` 可用。

    随包的 base/ 在真机上未必在 sys.path 里（exec 启动、cwd 是数据
    目录）。先在 sys.path/cwd 及其 app/src 子目录里找，找不到就用
    内嵌的最小兼容层注册进 sys.modules，源照样能加载。"""
    if "base.spider" in sys.modules:
        return
    candidates = list(sys.path) + [os.getcwd(),
                                   os.path.join(os.getcwd(), "app", "src")]
    host_file = globals().get("__file__")
    if host_file:
        candidates.insert(0, os.path.dirname(os.path.abspath(host_file)))
    for cand in candidates:
        if cand and os.path.isfile(os.path.join(cand, "base", "spider.py")):
            if cand not in sys.path:
                sys.path.insert(0, cand)
            return
    try:
        if importlib.util.find_spec("base.spider") is not None:
            return
    except Exception:
        pass

    class Spider:
        def getName(self):
            return ""

        def init(self, extend=""):
            pass

        def homeContent(self, filter=False):
            return {}

        def homeVideoContent(self):
            return {}

        def categoryContent(self, tid, pg, filter=False, extend=None):
            return {}

        def detailContent(self, ids):
            return {}

        def searchContent(self, key, quick=False, pg="1"):
            return {}

        def playerContent(self, flag, id, vipFlags=None):
            return {}

        def localProxy(self, param=None):
            return None

        def destroy(self):
            pass

        def log(self, msg):
            print("[spider]", msg, flush=True)

        def fetch(self, url, headers=None, timeout=15):
            # FongMi 规范 fetch 返回带 .text/.status_code 的响应对象；
            # timeout 有的源传毫秒（15000），>1000 按毫秒换算，
            # 否则 urllib 会等 15000 秒。
            import urllib.request
            t = timeout / 1000.0 if timeout and timeout > 1000 else (timeout or 15)
            try:
                status, _hd, _bd, _fu = _dart_fetch(
                    url, "GET", headers or {}, None, t)
                body = _bd.decode("utf-8", "ignore")
            except ConnectionError:
                req = urllib.request.Request(url, headers=headers or {})
                with urllib.request.urlopen(req, timeout=t) as resp:
                    body = resp.read().decode("utf-8", "ignore")
                    status = getattr(resp, "status", 200)

            class _Resp:
                text = body
                content = body
                status_code = status
                code = status

                def __str__(self):
                    return body

            return _Resp()

        @property
        def net(self):
            # 新版 FongMi 规范 self.net.req(url, {headers, timeout})
            # 返回 {code, headers, content, error}（POMO4K 等源用）。
            outer = self

            class _Net:
                def req(self, url, opts=None):
                    opts = opts or {}
                    try:
                        r = outer.fetch(
                            url,
                            headers=opts.get("headers"),
                            timeout=opts.get("timeout", 15),
                        )
                        return {"code": r.status_code, "headers": {},
                                "content": r.text, "error": ""}
                    except Exception as e:
                        return {"code": 0, "headers": {}, "content": "",
                                "error": str(e)}

            return _Net()

    base_mod = types.ModuleType("base")
    base_mod.__path__ = []
    spider_mod = types.ModuleType("base.spider")
    spider_mod.Spider = Spider
    spider_mod.BaseSpider = Spider
    base_mod.spider = spider_mod
    sys.modules.setdefault("base", base_mod)
    sys.modules["base.spider"] = spider_mod


def load_spider(name, code, ext="", fetch_base=""):
    global _spider
    if fetch_base:
        os.environ["SORCE_PY_FETCH"] = fetch_base
    _install_requests_shim()
    _ensure_base_spider()
    # 让 `from base.spider import Spider` 能找到随包的兼容层。
    # __file__ 在真机 exec 启动时可能不存在，绝不能直接引用。
    host_file = globals().get("__file__") or os.path.join(os.getcwd(),
                                                          "main.py")
    here = os.path.dirname(os.path.abspath(host_file))
    if here not in sys.path:
        sys.path.insert(0, here)
    # 源源码落盘到可写数据目录再按文件加载：不少 py 源在模块顶层
    # 或 init 里用 __file__ 拼相对路径（读同目录配置/缓存），
    # exec(compile(...), mod.__dict__) 在真机上出现过
    # NameError: name '__file__' is not defined（夜色短剧现场），
    # 且 bundle 内路径只读。用 importlib 按文件加载会完整注入
    # __file__/__name__/__package__/__loader__/__spec__/__cached__。
    work = os.getcwd()
    if work not in sys.path:
        sys.path.insert(0, work)
    path = os.path.join(work, "user_spider.py")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write(code)
    except Exception:
        # 落盘失败退回内存 exec，但 globals 必须手动补齐
        path = os.path.join(here, "user_spider.py")
    # 兜底必须在 exec_module 之前：混淆源在加载期就 exec(decoded)
    # 且用全新 globals，__file__ 只能从 builtins 找到。
    builtins.__file__ = path
    spec = importlib.util.spec_from_file_location("sorce_user_spider", path)
    if spec is not None and spec.loader is not None \
            and os.path.exists(path):
        mod = importlib.util.module_from_spec(spec)
        sys.modules["sorce_user_spider"] = mod
        spec.loader.exec_module(mod)
    else:
        mod = types.ModuleType("sorce_user_spider")
        mod.__dict__.update({
            "__name__": "sorce_user_spider",
            "__file__": path,
            "__package__": "",
            "__loader__": None,
            "__spec__": None,
            "__cached__": path + "c",
            "__builtins__": __builtins__,
        })
        sys.modules["sorce_user_spider"] = mod
        exec(compile(code, path, "exec"), mod.__dict__)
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
    "/load": lambda b: load_spider(b.get("name", ""), b["code"], b.get("ext", ""), b.get("fetch_base", "")),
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


def _local_proxy(query):
    """GET /proxy?do=py&... -> 当前源 localProxy(param)。

    param 按蜂蜜约定是扁平 dict（同名参数取第一个）。返回
    (status, mime, body_bytes, headers_dict)。源没实现/返回
    空/异常一律 404 纯文本，播放器侧能看到明确失败而不是挂死。"""
    import urllib.parse
    if _spider is None:
        return 404, "text/plain; charset=utf-8", "py 源未加载".encode(), {}
    param = {k: v[0] for k, v in urllib.parse.parse_qs(query).items() if v}
    fn = getattr(_spider, "localProxy", None)
    if fn is None:
        return 404, "text/plain; charset=utf-8", "源未实现 localProxy".encode(), {}
    with _lock:
        out = fn(param)
    if not out:
        return 404, "text/plain; charset=utf-8", b"localProxy empty", {}
    status, mime, body, headers = (list(out) + [None] * 4)[:4]
    if isinstance(body, str):
        body = body.encode("utf-8")
    elif body is None:
        body = b""
    hdrs = {}
    if isinstance(headers, dict):
        hdrs = {str(k): str(v) for k, v in headers.items()}
    elif isinstance(headers, (list, tuple)):
        for item in headers:
            if isinstance(item, (list, tuple)) and len(item) >= 2:
                hdrs[str(item[0])] = str(item[1])
    return int(status or 200), str(mime or "application/octet-stream"), body, hdrs


def _handle_conn(conn):
    try:
        conn.settimeout(120)
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(65536)
            if not chunk:
                return
            buf += chunk
            if len(buf) > 1048576:
                return
        head, _, body = buf.partition(b"\r\n\r\n")
        lines = head.decode("iso-8859-1").split("\r\n")
        method, path = (lines[0].split(" ") + ["", ""])[:2]
        length = 0
        for line in lines[1:]:
            if line.lower().startswith("content-length:"):
                length = int(line.split(":", 1)[1].strip() or 0)
        while len(body) < length:
            chunk = conn.recv(65536)
            if not chunk:
                break
            body += chunk
        route, _, query = path.partition("?")
        try:
            if method == "GET" and route in ("/proxy", "/proxy.m3u8"):
                status, mime, payload, hdrs = _local_proxy(query)
                extra = "".join(f"{k}: {v}\r\n" for k, v in hdrs.items()
                                if k.lower() not in ("content-length",
                                                     "content-type",
                                                     "connection"))
                conn.sendall(
                    f"HTTP/1.1 {status} OK\r\nContent-Type: {mime}\r\n"
                    f"Content-Length: {len(payload)}\r\n{extra}"
                    "Connection: close\r\n\r\n".encode() + payload)
                return
            if method == "GET" and route == "/health":
                obj, status = {"ok": True, "loaded": _spider is not None}, 200
            elif method == "POST" and route in ROUTES:
                obj, status = ROUTES[route](json.loads(body or b"{}")), 200
            else:
                obj, status = {"error": "not found"}, 404
        except Exception as e:
            _log("[error] " + path + ":\n" + traceback.format_exc())
            obj, status = {"error": f"{type(e).__name__}: {e}"}, 500
        payload = json.dumps(obj, ensure_ascii=False).encode()
        conn.sendall(
            f"HTTP/1.1 {status} OK\r\nContent-Type: application/json; charset=utf-8\r\n"
            f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n".encode()
            + payload)
    except Exception:
        _log("[error] conn:\n" + traceback.format_exc())
    finally:
        try:
            conn.close()
        except Exception:
            pass


def _serve_once():
    # 裸 socket 而不用 http.server.ThreadingHTTPServer：后者构造时
    # server_bind 里调 socket.getfqdn() 做反向解析，iOS 上这一步
    # 无日志地让程序结束（Build #32 现场：日志停在 main() 后、
    # 无 listening、无 fatal、run() 正常返回）。裸 socket 每步打日志。
    _log("[stage] creating socket")
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    _log(f"[stage] binding {HOST}:{PORT}")
    srv.bind((HOST, PORT))
    srv.listen(16)
    _log(f"[stage] listening {HOST}:{PORT}")
    print(f"[sorce-py] listening {HOST}:{PORT}", flush=True)
    while True:
        conn, _addr = srv.accept()
        threading.Thread(target=_handle_conn, args=(conn,),
                         daemon=True).start()


def main():
    _log("[stage] main() cwd=" + os.getcwd())
    # 永不返回：serious_python 的 run() 以 main 结束为程序退出，
    # bind 失败（端口被旧实例占）/accept 异常都记日志后重试，
    # 而不是让整个 Python 程序退出、Dart 侧只看到「已退出」。
    import time
    while True:
        try:
            _serve_once()
            _log("[stage] serve loop returned, restarting")
        except BaseException:
            _log("[fatal] serve failed, retry in 1s:\n"
                 + traceback.format_exc())
        time.sleep(1)


if __name__ == "__main__":
    try:
        main()
    except BaseException:
        _log("[fatal] main failed:\n" + traceback.format_exc())
        raise
