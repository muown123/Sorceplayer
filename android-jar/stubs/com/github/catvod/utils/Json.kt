package com.github.catvod.utils

import org.json.JSONArray
import org.json.JSONObject

/**
 * 宿主桩类：catvod Json 常用方法，org.json 实现（Android 内置，无三方依赖）。
 *
 * 注意：catvod 原版 Json.parse 返回 gson 的 JsonElement；本桩返回 org.json
 * 的 JSONObject，签名不同。spider 若按 gson 签名编译调用 Json.parse /
 * Json.safeString(JsonElement) 等会 NoSuchMethodError，需引入 gson 并换
 * gson 版桩，见 README 兼容边界。本桩覆盖的是直接用 org.json 或只用
 * toJson / safeString(JSONObject, key) 的 spider。
 */
object Json {

    @JvmStatic
    fun parse(text: String?): JSONObject? {
        if (text.isNullOrBlank()) return null
        return try {
            JSONObject(text)
        } catch (_: Throwable) {
            null
        }
    }

    @JvmStatic
    fun parseArray(text: String?): JSONArray? {
        if (text.isNullOrBlank()) return null
        return try {
            JSONArray(text)
        } catch (_: Throwable) {
            null
        }
    }

    @JvmStatic
    fun toJson(value: Any?): String {
        if (value == null) return ""
        return try {
            when (value) {
                is String -> value
                is JSONObject, is JSONArray -> value.toString()
                is Map<*, *> -> JSONObject(value).toString()
                is Collection<*> -> JSONArray(value).toString()
                is Array<*> -> JSONArray(value.toList()).toString()
                else -> JSONObject.wrap(value)?.toString() ?: value.toString()
            }
        } catch (_: Throwable) {
            value.toString()
        }
    }

    @JvmStatic
    fun safeString(obj: JSONObject?, key: String?): String = safeString(obj, key, "")

    @JvmStatic
    fun safeString(obj: JSONObject?, key: String?, defaultValue: String?): String {
        if (obj == null || key.isNullOrEmpty() || obj.isNull(key)) return defaultValue ?: ""
        return try {
            obj.optString(key, defaultValue ?: "")
        } catch (_: Throwable) {
            defaultValue ?: ""
        }
    }

    @JvmStatic
    fun safeInt(obj: JSONObject?, key: String?): Int = safeInt(obj, key, 0)

    @JvmStatic
    fun safeInt(obj: JSONObject?, key: String?, defaultValue: Int): Int {
        if (obj == null || key.isNullOrEmpty() || obj.isNull(key)) return defaultValue
        return try {
            obj.optInt(key, defaultValue)
        } catch (_: Throwable) {
            defaultValue
        }
    }

    @JvmStatic
    fun safeLong(obj: JSONObject?, key: String?): Long = safeLong(obj, key, 0L)

    @JvmStatic
    fun safeLong(obj: JSONObject?, key: String?, defaultValue: Long): Long {
        if (obj == null || key.isNullOrEmpty() || obj.isNull(key)) return defaultValue
        return try {
            obj.optLong(key, defaultValue)
        } catch (_: Throwable) {
            defaultValue
        }
    }

    @JvmStatic
    fun safeBoolean(obj: JSONObject?, key: String?): Boolean =
        safeBoolean(obj, key, false)

    @JvmStatic
    fun safeBoolean(obj: JSONObject?, key: String?, defaultValue: Boolean): Boolean {
        if (obj == null || key.isNullOrEmpty() || obj.isNull(key)) return defaultValue
        return try {
            obj.optBoolean(key, defaultValue)
        } catch (_: Throwable) {
            defaultValue
        }
    }
}
