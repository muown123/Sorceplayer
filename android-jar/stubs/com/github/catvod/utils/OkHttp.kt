package com.github.catvod.utils

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.nio.charset.Charset
import java.util.zip.GZIPInputStream

/**
 * 宿主桩类：catvod OkHttp 的常用静态方法，HttpURLConnection 实现。
 *
 * 覆盖 spider 最常用的 string(url[, headers]) 与 get/post 返回 String 的用法，
 * 不依赖 okhttp 三方库即可编译。注意：catvod 原版中 get/post 还有返回
 * okhttp3.Response 的签名，spider 若按 Response 签名编译调用本桩会
 * NoSuchMethodError——这类 spider 需要改用真 okhttp 实现，见 README 兼容边界。
 *
 * 失败（网络异常/非 2xx 且无 body）返回空串，与 catvod string() 习惯一致，
 * 不向上抛，避免 spider 因未捕获异常整体崩掉。
 */
object OkHttp {

    private const val CONNECT_TIMEOUT_MS = 15_000
    private const val READ_TIMEOUT_MS = 20_000
    private const val DEFAULT_UA =
        "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) " +
            "Chrome/120.0.0.0 Mobile Safari/537.36"

    @JvmStatic
    fun string(url: String?): String = string(url, null)

    @JvmStatic
    fun string(url: String?, headers: Map<String, String>?): String =
        request("GET", url, headers, null, null)

    @JvmStatic
    fun get(url: String?, headers: Map<String, String>?): String =
        request("GET", url, headers, null, null)

    /** 表单 POST（application/x-www-form-urlencoded） */
    @JvmStatic
    fun post(
        url: String?,
        params: Map<String, String>?,
        headers: Map<String, String>?
    ): String {
        val body = params?.entries?.joinToString("&") { (k, v) ->
            "${URLEncoder.encode(k, "UTF-8")}=${URLEncoder.encode(v, "UTF-8")}"
        } ?: ""
        return request("POST", url, headers, body.toByteArray(Charsets.UTF_8),
            "application/x-www-form-urlencoded; charset=UTF-8")
    }

    /** 原始 body POST（JSON 等由 headers 里的 Content-Type 决定） */
    @JvmStatic
    fun post(url: String?, body: String?, headers: Map<String, String>?): String =
        request("POST", url, headers, (body ?: "").toByteArray(Charsets.UTF_8),
            headers?.get("Content-Type") ?: "application/json; charset=UTF-8")

    // ------------------------------------------------------------------

    private fun request(
        method: String,
        url: String?,
        headers: Map<String, String>?,
        body: ByteArray?,
        contentType: String?
    ): String {
        if (url.isNullOrEmpty()) return ""
        var connection: HttpURLConnection? = null
        return try {
            connection = (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = method
                connectTimeout = CONNECT_TIMEOUT_MS
                readTimeout = READ_TIMEOUT_MS
                instanceFollowRedirects = true
                setRequestProperty("User-Agent", DEFAULT_UA)
                setRequestProperty("Accept-Encoding", "gzip")
                headers?.forEach { (k, v) -> setRequestProperty(k, v) }
                if (body != null) {
                    doOutput = true
                    if (contentType != null &&
                        headers?.keys?.none { it.equals("Content-Type", ignoreCase = true) } != false
                    ) {
                        setRequestProperty("Content-Type", contentType)
                    }
                    setRequestProperty("Content-Length", body.size.toString())
                    outputStream.use { it.write(body) }
                }
            }
            val code = connection.responseCode
            val stream: InputStream? =
                if (code in 200..399) connection.inputStream else connection.errorStream
            if (stream == null) return ""
            val bytes = readAll(
                if ("gzip".equals(connection.contentEncoding, ignoreCase = true)) {
                    GZIPInputStream(stream)
                } else {
                    stream
                }
            )
            String(bytes, charsetOf(connection.contentType))
        } catch (_: Throwable) {
            ""
        } finally {
            connection?.disconnect()
        }
    }

    private fun readAll(stream: InputStream): ByteArray =
        stream.use { input ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                val read = input.read(buffer)
                if (read <= 0) break
                out.write(buffer, 0, read)
            }
            out.toByteArray()
        }

    private fun charsetOf(contentType: String?): Charset {
        val name = contentType
            ?.substringAfter("charset=", "")
            ?.substringBefore(';')
            ?.trim()
            ?.trim('"')
        if (!name.isNullOrEmpty()) {
            try {
                return Charset.forName(name)
            } catch (_: Throwable) {
                // 落到 UTF-8
            }
        }
        return Charsets.UTF_8
    }
}
