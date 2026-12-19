package com.muown.muown_player

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.github.catvod.utils.Path
import dalvik.system.DexClassLoader
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Jar 爬虫源（TVBox / catvod spider jar）Android 原生引擎。
 *
 * MethodChannel: "sorce/jar_spider"
 * 方法：
 *  - init     {jarPath, className, ext}          -> {ok, cached, className}
 *  - home     {jarPath?, className?}             -> JSON String
 *  - category {tid, page, extend?, jarPath?, className?} -> JSON String
 *  - detail   {id, jarPath?, className?}         -> JSON String
 *  - search   {key, jarPath?, className?}        -> JSON String
 *  - play     {flag, id, jarPath?, className?}   -> JSON String
 *  - destroy  {jarPath?, className?}             -> {ok}（不带参数销毁全部）
 *
 * home/category/detail/search/play 若不带 jarPath+className，
 * 使用最近一次 init 成功的实例（active 实例）。
 *
 * 所有 spider 调用在后台线程池执行，结果切回主线程回 Dart；
 * 异常统一转 result.error（Dart 侧即 PlatformException），message 为可读原因。
 */
class JarSpiderPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {

    private var channel: MethodChannel? = null
    private var appContext: Context? = null

    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newCachedThreadPool { runnable ->
        Thread(runnable, "sorce-jar-spider").apply { isDaemon = true }
    }

    /** jarPath|className -> 已初始化实例 */
    private val instances = ConcurrentHashMap<String, Entry>()

    @Volatile
    private var activeKey: String? = null

    private class Entry(
        val jarPath: String,
        val className: String,
        val instance: Any,
        val classLoader: ClassLoader,
        @Volatile var ext: String
    )

    private class SpiderException(val code: String, message: String, cause: Throwable? = null) :
        Exception(message, cause)

    companion object {
        private const val TAG = "JarSpiderPlugin"
        const val CHANNEL_NAME = "sorce/jar_spider"

        /**
         * MainActivity.configureFlutterEngine 里调用：
         * JarSpiderPlugin.register(flutterEngine)
         */
        @JvmStatic
        fun register(engine: FlutterEngine) {
            engine.plugins.add(JarSpiderPlugin())
        }
    }

    // ------------------------------------------------------------------
    // FlutterPlugin 生命周期
    // ------------------------------------------------------------------

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        // 宿主桩类 Path 需要 Context 才能返回 files/cache 目录
        Path.init(binding.applicationContext)
        channel = MethodChannel(binding.binaryMessenger, CHANNEL_NAME).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        destroyAllQuietly()
        executor.shutdownNow()
        appContext = null
    }

    // ------------------------------------------------------------------
    // MethodChannel 分发
    // ------------------------------------------------------------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val method = call.method
        if (method !in KNOWN_METHODS) {
            result.notImplemented()
            return
        }
        // 参数在主线程先取出来（MethodCall 不跨线程持有）
        @Suppress("UNCHECKED_CAST")
        val args: Map<String, Any?> = (call.arguments as? Map<String, Any?>) ?: emptyMap()
        executor.execute {
            try {
                val value: Any? = when (method) {
                    "init" -> doInit(args)
                    "home" -> callSpider(args, "homeContent", arrayOf(Boolean::class.javaPrimitiveType!!), arrayOf(true))
                    "category" -> doCategory(args)
                    "detail" -> callSpider(
                        args, "detailContent",
                        arrayOf(List::class.java),
                        arrayOf(listOf(requireString(args, "id")))
                    )
                    "search" -> callSpider(
                        args, "searchContent",
                        arrayOf(String::class.java, Boolean::class.javaPrimitiveType!!),
                        arrayOf(requireString(args, "key"), false)
                    )
                    "play" -> callSpider(
                        args, "playerContent",
                        arrayOf(String::class.java, String::class.java, List::class.java),
                        arrayOf(
                            (args["flag"] as? String) ?: "",
                            requireString(args, "id"),
                            emptyList<String>()
                        )
                    )
                    "destroy" -> doDestroy(args)
                    else -> throw SpiderException("NO_METHOD", "未知方法: $method")
                }
                mainHandler.post { result.success(value) }
            } catch (e: SpiderException) {
                Log.w(TAG, "$method failed: ${e.message}", e.cause ?: e)
                mainHandler.post { result.error(e.code, e.message, e.cause?.toString()) }
            } catch (e: Throwable) {
                val cause = unwrap(e)
                Log.w(TAG, "$method failed", cause)
                mainHandler.post {
                    result.error("SPIDER_ERROR", readable(cause), cause.toString())
                }
            }
        }
    }

    // ------------------------------------------------------------------
    // init：DexClassLoader 加载 + 反射实例化 + spider.init(context, ext)
    // ------------------------------------------------------------------

    private fun doInit(args: Map<String, Any?>): Map<String, Any?> {
        val jarPath = requireString(args, "jarPath")
        val className = requireString(args, "className")
        val ext = (args["ext"] as? String) ?: ""
        val key = keyOf(jarPath, className)

        instances[key]?.let { entry ->
            if (entry.ext != ext) {
                // ext 变了：同一实例重新 init，不重复加载 dex
                invokeInit(entry.instance, ext)
                entry.ext = ext
            }
            activeKey = key
            return mapOf("ok" to true, "cached" to true, "className" to className)
        }

        val context = appContext
            ?: throw SpiderException("NO_CONTEXT", "插件尚未 attach 到 FlutterEngine")
        val jarFile = File(jarPath)
        if (!jarFile.isFile) {
            throw SpiderException("JAR_NOT_FOUND", "jar 文件不存在: $jarPath")
        }
        if (jarFile.length() <= 0L) {
            throw SpiderException("JAR_EMPTY", "jar 文件为空（可能下载未完成）: $jarPath")
        }

        // Android 14 (API 34)+：动态加载的 dex/jar 文件必须只读，
        // 否则 DexClassLoader 抛 SecurityException。
        // 注意：设为只读后覆盖更新需先删文件再重新下载（Dart 侧处理），
        // 或每次下载到带版本号的新文件名。
        if (Build.VERSION.SDK_INT >= 34) {
            try {
                jarFile.setReadOnly()
            } catch (e: Throwable) {
                Log.w(TAG, "setReadOnly failed for $jarPath", e)
            }
        }

        val optimizedDir = context.codeCacheDir
        if (!optimizedDir.exists()) optimizedDir.mkdirs()

        // parent 用 App 的 classLoader：spider 引用的宿主桩类
        // (com.github.catvod.*) 与 App 内 okhttp/gson/jsoup 由父加载器提供，
        // 保证与宿主同一份类，避免 ClassCast / NoSuchMethod。
        val classLoader = try {
            DexClassLoader(
                jarFile.absolutePath,
                optimizedDir.absolutePath,
                null, // librarySearchPath：jar 内 .so 不在此解压，见 README 兼容边界
                context.classLoader
            )
        } catch (e: Throwable) {
            throw SpiderException("LOAD_FAILED", "加载 jar 失败: ${readable(unwrap(e))}", unwrap(e))
        }

        val fullClassName = if (className.contains('.')) {
            className
        } else {
            "com.github.catvod.spider.$className"
        }
        val clazz = try {
            classLoader.loadClass(fullClassName)
        } catch (e: ClassNotFoundException) {
            throw SpiderException(
                "CLASS_NOT_FOUND",
                "jar 中找不到类 $fullClassName（className 是否正确、jar 是否为 spider jar）", e
            )
        } catch (e: Throwable) {
            throw SpiderException("LOAD_FAILED", "加载类 $fullClassName 失败: ${readable(unwrap(e))}", unwrap(e))
        }

        val instance = try {
            val constructor = clazz.getDeclaredConstructor()
            constructor.isAccessible = true
            constructor.newInstance()
        } catch (e: Throwable) {
            throw SpiderException(
                "INSTANTIATE_FAILED",
                "实例化 $fullClassName 失败（需要无参构造）: ${readable(unwrap(e))}", unwrap(e)
            )
        }

        invokeInit(instance, ext)

        instances[key] = Entry(jarPath, className, instance, classLoader, ext)
        activeKey = key
        return mapOf("ok" to true, "cached" to false, "className" to className)
    }

    /** 依次尝试 init(Context, String) / init(Context) / init(String) / 无 init */
    private fun invokeInit(instance: Any, ext: String) {
        val context = appContext
            ?: throw SpiderException("NO_CONTEXT", "插件尚未 attach 到 FlutterEngine")
        Path.init(context)
        // 显式写死元素类型：Array 不变性下 arrayOf(context, ext) 推断为
        // Array<Any>、arrayOf(Context::class.java, ...) 推断为
        // Array<Class<out Any>>，与声明的 Array<Any?> / Array<Class<*>>
        // 不匹配，build39 在此行报类型不匹配。
        val candidates: List<Pair<Array<Class<*>>, Array<Any?>>> = listOf(
            arrayOf<Class<*>>(Context::class.java, String::class.java) to
                arrayOf<Any?>(context, ext),
            arrayOf<Class<*>>(Context::class.java) to arrayOf<Any?>(context),
            arrayOf<Class<*>>(String::class.java) to arrayOf<Any?>(ext)
        )
        for ((types, values) in candidates) {
            val method = findMethod(instance.javaClass, "init", types) ?: continue
            invoke(instance, method, values)
            return
        }
        // 没有任何 init 方法的 spider 也允许继续（部分简单源如此）
        Log.w(TAG, "${instance.javaClass.name} has no init method, continue")
    }

    // ------------------------------------------------------------------
    // category：单独处理 page 类型与 extend 过滤参数
    // ------------------------------------------------------------------

    private fun doCategory(args: Map<String, Any?>): String {
        val tid = requireString(args, "tid")
        // page 可能是 int 或 String，catvod 签名是 String
        val page = when (val p = args["page"]) {
            null -> "1"
            is Number -> p.toInt().toString()
            else -> p.toString()
        }
        val extend = HashMap<String, String>()
        (args["extend"] as? Map<*, *>)?.forEach { (k, v) ->
            if (k != null && v != null) extend[k.toString()] = v.toString()
        }
        return callSpider(
            args, "categoryContent",
            arrayOf(
                String::class.java, String::class.java,
                Boolean::class.javaPrimitiveType!!, HashMap::class.java
            ),
            arrayOf(tid, page, true, extend)
        )
    }

    // ------------------------------------------------------------------
    // 通用 spider 方法调用
    // ------------------------------------------------------------------

    private fun callSpider(
        args: Map<String, Any?>,
        methodName: String,
        paramTypes: Array<Class<*>>,
        values: Array<Any?>
    ): String {
        val entry = resolveEntry(args)
        val method = findMethod(entry.instance.javaClass, methodName, paramTypes)
            ?: throw SpiderException(
                "NO_METHOD",
                "${entry.className} 没有方法 $methodName(${paramTypes.joinToString { it.simpleName }})"
            )
        val returned = invoke(entry.instance, method, values)
        return when (returned) {
            null -> "{}"
            is String -> returned
            else -> returned.toString()
        }
    }

    private fun resolveEntry(args: Map<String, Any?>): Entry {
        val jarPath = args["jarPath"] as? String
        val className = args["className"] as? String
        if (!jarPath.isNullOrEmpty() && !className.isNullOrEmpty()) {
            return instances[keyOf(jarPath, className)]
                ?: throw SpiderException(
                    "NOT_INITIALIZED",
                    "该 jar 源尚未 init: $className（请先调用 init）"
                )
        }
        val key = activeKey
            ?: throw SpiderException("NOT_INITIALIZED", "尚无已 init 的 jar 源（请先调用 init）")
        return instances[key]
            ?: throw SpiderException("NOT_INITIALIZED", "jar 源实例已被 destroy，请重新 init")
    }

    private fun doDestroy(args: Map<String, Any?>): Map<String, Any?> {
        val jarPath = args["jarPath"] as? String
        val className = args["className"] as? String
        if (!jarPath.isNullOrEmpty() && !className.isNullOrEmpty()) {
            val key = keyOf(jarPath, className)
            instances.remove(key)?.let { destroyQuietly(it) }
            if (activeKey == key) activeKey = instances.keys.firstOrNull()
        } else {
            destroyAllQuietly()
        }
        return mapOf("ok" to true)
    }

    private fun destroyAllQuietly() {
        val all = instances.values.toList()
        instances.clear()
        activeKey = null
        all.forEach { destroyQuietly(it) }
    }

    private fun destroyQuietly(entry: Entry) {
        try {
            findMethod(entry.instance.javaClass, "destroy", emptyArray())
                ?.let { invoke(entry.instance, it, emptyArray()) }
        } catch (e: Throwable) {
            Log.w(TAG, "destroy ${entry.className} failed", unwrap(e))
        }
    }

    // ------------------------------------------------------------------
    // 反射工具
    // ------------------------------------------------------------------

    /** 沿类层级找方法（spider 可能继承宿主桩 Spider，方法在父类上） */
    private fun findMethod(clazz: Class<*>, name: String, paramTypes: Array<Class<*>>): Method? {
        var current: Class<*>? = clazz
        while (current != null && current != Any::class.java) {
            try {
                val method = current.getDeclaredMethod(name, *paramTypes)
                method.isAccessible = true
                return method
            } catch (_: NoSuchMethodException) {
                current = current.superclass
            }
        }
        return null
    }

    private fun invoke(instance: Any, method: Method, values: Array<Any?>): Any? {
        return try {
            method.invoke(instance, *values)
        } catch (e: InvocationTargetException) {
            val cause = e.targetException ?: e
            throw SpiderException(
                "SPIDER_ERROR",
                "${instance.javaClass.simpleName}.${method.name} 执行失败: ${readable(cause)}",
                cause
            )
        } catch (e: Throwable) {
            throw SpiderException(
                "SPIDER_ERROR",
                "调用 ${method.name} 失败: ${readable(unwrap(e))}", unwrap(e)
            )
        }
    }

    private fun unwrap(e: Throwable): Throwable =
        if (e is InvocationTargetException && e.targetException != null) e.targetException else e

    /** 把常见链接错误翻成可读原因（多半是缺宿主类/依赖） */
    private fun readable(e: Throwable): String {
        val detail = e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName
        return when (e) {
            is NoClassDefFoundError, is ClassNotFoundException ->
                "缺少类 $detail（spider 依赖的宿主类/三方库未提供，见 README 兼容边界）"
            is NoSuchMethodError ->
                "缺少方法 $detail（宿主桩类签名与 spider 编译时不一致）"
            is NoSuchFieldError ->
                "缺少字段 $detail（宿主桩类与 spider 编译时不一致）"
            is UnsatisfiedLinkError ->
                "native 库加载失败: $detail（jar 内 .so 未解压/架构不符）"
            else -> "${e.javaClass.simpleName}: $detail"
        }
    }

    private fun requireString(args: Map<String, Any?>, name: String): String {
        val value = args[name] as? String
        if (value.isNullOrEmpty()) {
            throw SpiderException("BAD_ARGS", "缺少参数 $name")
        }
        return value
    }

    private fun keyOf(jarPath: String, className: String): String = "$jarPath|$className"
}

private val KNOWN_METHODS = setOf(
    "init", "home", "category", "detail", "search", "play", "destroy"
)
