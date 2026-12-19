package com.github.catvod.utils

import android.util.Base64
import java.net.URLEncoder
import java.security.MessageDigest
import java.util.Locale

/**
 * 宿主桩类：catvod Util 常用静态方法（纯函数部分）。
 * 依赖宿主 App 单例的方法（如取版本号、Toast）不在此列，见 README 兼容边界。
 */
object Util {

    @JvmStatic
    fun md5(text: String?): String = digest("MD5", text)

    @JvmStatic
    fun sha1(text: String?): String = digest("SHA-1", text)

    @JvmStatic
    fun sha256(text: String?): String = digest("SHA-256", text)

    private fun digest(algorithm: String, text: String?): String {
        if (text == null) return ""
        return try {
            MessageDigest.getInstance(algorithm)
                .digest(text.toByteArray(Charsets.UTF_8))
                .joinToString("") { "%02x".format(it) }
        } catch (_: Throwable) {
            ""
        }
    }

    @JvmStatic
    fun base64Encode(text: String?): String {
        if (text == null) return ""
        return Base64.encodeToString(text.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)
    }

    @JvmStatic
    fun base64Decode(text: String?): String {
        if (text.isNullOrEmpty()) return ""
        return try {
            String(Base64.decode(text, Base64.DEFAULT), Charsets.UTF_8)
        } catch (_: Throwable) {
            ""
        }
    }

    @JvmStatic
    fun encodeUrl(text: String?): String {
        if (text == null) return ""
        return try {
            URLEncoder.encode(text, "UTF-8")
        } catch (_: Throwable) {
            text
        }
    }

    /** 字节数 -> 人类可读，如 1.23 MB */
    @JvmStatic
    fun getSize(size: Long): String {
        if (size <= 0) return "0 B"
        val units = arrayOf("B", "KB", "MB", "GB", "TB")
        var value = size.toDouble()
        var index = 0
        while (value >= 1024 && index < units.lastIndex) {
            value /= 1024
            index++
        }
        return if (index == 0) {
            "$size B"
        } else {
            String.format(Locale.US, "%.2f %s", value, units[index])
        }
    }

    @JvmStatic
    fun isVideoFormat(url: String?): Boolean {
        if (url.isNullOrEmpty()) return false
        val lower = url.lowercase(Locale.US)
        return VIDEO_SUFFIXES.any { suffix ->
            lower.contains("$suffix?") || lower.endsWith(suffix)
        }
    }

    @JvmStatic
    fun substring(text: String?, start: String?, end: String?): String {
        if (text.isNullOrEmpty()) return ""
        var result = text
        if (!start.isNullOrEmpty()) {
            val index = result.indexOf(start)
            if (index < 0) return ""
            result = result.substring(index + start.length)
        }
        if (!end.isNullOrEmpty()) {
            val index = result.indexOf(end)
            if (index >= 0) result = result.substring(0, index)
        }
        return result
    }

    private val VIDEO_SUFFIXES = arrayOf(
        ".m3u8", ".mp4", ".mkv", ".flv", ".avi", ".mov", ".ts", ".webm"
    )
}
