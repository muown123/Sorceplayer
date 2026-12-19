package com.github.catvod.crawler

import android.util.Log

/**
 * 宿主桩类：catvod SpiderDebug，spider 内部打日志用。
 * 全部转发到 Android Log（tag = SpiderDebug），不抛异常。
 */
object SpiderDebug {

    private const val TAG = "SpiderDebug"

    @JvmStatic
    fun log(msg: String?) {
        if (!msg.isNullOrEmpty()) Log.d(TAG, msg)
    }

    @JvmStatic
    fun log(throwable: Throwable?) {
        if (throwable != null) Log.w(TAG, throwable.message ?: throwable.toString(), throwable)
    }

    @JvmStatic
    fun log(tag: String?, msg: String?) {
        if (!msg.isNullOrEmpty()) Log.d(tag ?: TAG, msg)
    }
}
