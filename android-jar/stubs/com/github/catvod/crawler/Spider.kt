package com.github.catvod.crawler

import android.content.Context

/**
 * 宿主桩类：catvod Spider 基类。
 *
 * spider jar 里的类通常 `extends Spider` 并 override 下面的方法。
 * 这里提供与 catvod 原签名一致的默认实现，使：
 *  - spider 类能正常加载/链接（父类存在）；
 *  - spider 调 super.xxx() 不会 NoSuchMethodError；
 *  - 未 override 的方法返回空串，由 Dart 侧按空结果处理。
 *
 * 参数用可空类型：Java 子类可能传 null，避免 Kotlin 非空检查误伤。
 * JVM 签名与 Java 版一致（如 categoryContent(String,String,boolean,HashMap)）。
 */
abstract class Spider {

    open fun init(context: Context?) {
    }

    open fun init(context: Context?, extend: String?) {
        init(context)
    }

    @Throws(Exception::class)
    open fun homeContent(filter: Boolean): String = ""

    @Throws(Exception::class)
    open fun homeVideoContent(): String = ""

    @Throws(Exception::class)
    open fun categoryContent(
        tid: String?,
        pg: String?,
        filter: Boolean,
        extend: HashMap<String, String>?
    ): String = ""

    @Throws(Exception::class)
    open fun detailContent(ids: List<String>?): String = ""

    @Throws(Exception::class)
    open fun searchContent(key: String?, quick: Boolean): String = ""

    @Throws(Exception::class)
    open fun searchContent(key: String?, quick: Boolean, pg: String?): String =
        searchContent(key, quick)

    @Throws(Exception::class)
    open fun playerContent(flag: String?, id: String?, vipFlags: List<String>?): String = ""

    @Throws(Exception::class)
    open fun liveContent(url: String?): String = ""

    /**
     * catvod 本地代理回调：原签名 Object[] proxyLocal(Map)。
     * Sorce 未起本地代理服务，默认返回 null；依赖 proxy 的 spider
     * （播放地址走 127.0.0.1 代理）无法工作，见 README 兼容边界。
     */
    open fun proxyLocal(params: Map<String, String>?): Array<Any>? = null

    open fun destroy() {
    }

    open fun manualVideoCheck(): Boolean = false

    open fun isVideoFormat(url: String?): Boolean = false
}
