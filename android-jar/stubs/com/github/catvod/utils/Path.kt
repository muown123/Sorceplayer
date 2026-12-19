package com.github.catvod.utils

import android.content.Context
import android.os.Environment
import java.io.File

/**
 * 宿主桩类：catvod Path 常用方法。
 *
 * catvod 原版靠宿主 App 单例拿 Context；本桩由 JarSpiderPlugin 在
 * attach / init 时调 Path.init(context) 注入。未注入时退回外部存储
 * 公共目录，保证不崩（但 Android 10+ 分区存储下可能不可写）。
 */
object Path {

    @Volatile
    private var appContext: Context? = null

    /** 宿主注入 Context（JarSpiderPlugin 调用，spider 一般不调） */
    @JvmStatic
    fun init(context: Context?) {
        if (context != null) appContext = context.applicationContext
    }

    @JvmStatic
    fun root(): File = mkdir(
        appContext?.getExternalFilesDir(null)
            ?: File(Environment.getExternalStorageDirectory(), "Sorce")
    )

    @JvmStatic
    fun root(name: String?): File = if (name.isNullOrEmpty()) root() else File(root(), name)

    @JvmStatic
    fun files(): File = mkdir(appContext?.filesDir ?: File(root(), "files"))

    @JvmStatic
    fun files(name: String?): File = if (name.isNullOrEmpty()) files() else File(files(), name)

    @JvmStatic
    fun cache(): File = mkdir(appContext?.cacheDir ?: File(root(), "cache"))

    @JvmStatic
    fun cache(name: String?): File = if (name.isNullOrEmpty()) cache() else File(cache(), name)

    /** catvod 里 jar 落盘目录 */
    @JvmStatic
    fun jar(): File = mkdir(File(files(), "jar"))

    @JvmStatic
    fun so(): File = mkdir(File(files(), "so"))

    @JvmStatic
    fun download(): File = mkdir(File(root(), "download"))

    @JvmStatic
    fun mkdir(file: File?): File {
        val target = file ?: File(root(), "tmp")
        try {
            if (!target.exists()) target.mkdirs()
        } catch (_: Throwable) {
            // 目录建不出来时仍返回 File，由调用方处理写失败
        }
        return target
    }

    @JvmStatic
    fun exists(file: File?): Boolean = file?.exists() == true

    /** 递归删除文件/目录内容，返回是否成功 */
    @JvmStatic
    fun clear(file: File?): Boolean {
        if (file == null || !file.exists()) return true
        return try {
            if (file.isDirectory) {
                file.listFiles()?.forEach { clear(it) }
            }
            file.delete()
        } catch (_: Throwable) {
            false
        }
    }
}
