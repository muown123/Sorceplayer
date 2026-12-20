# -*- coding: utf-8 -*-
"""Sorce 内嵌 Python 宿主提供的 base.spider 兼容层。

TVBox/FongMi 的 py 源普遍 `from base.spider import Spider`（或 BaseSpider），
并调用宿主提供的 fetch / log 等方法。这里用标准库实现最小可用子集，
让绝大多数只用标准库 + requests 的源无需改动即可加载。
"""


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

    # ---- 宿主工具方法（部分源会调用）----
    def log(self, msg):
        print("[spider]", msg, flush=True)

    def fetch(self, url, headers=None, timeout=15):
        # FongMi 规范 fetch 返回带 .text/.status_code 的响应对象；
        # timeout 有的源传毫秒（15000），>1000 按毫秒换算，
        # 否则 urllib 会等 15000 秒。
        import urllib.request
        t = timeout / 1000.0 if timeout and timeout > 1000 else (timeout or 15)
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


# 两种导入名都支持
BaseSpider = Spider
