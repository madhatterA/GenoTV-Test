package com.genotv.platform_services

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import java.io.File

/**
 * Pure helper mapping TV detection + supported ABI list to GenoTV's update
 * platform target key consumed by Dart (`UpdatePlatformTarget`).
 */
internal fun resolveAndroidUpdateTarget(
    isTelevision: Boolean,
    supportedAbis: Array<String>,
): String = when {
    !isTelevision -> "androidPhone"
    supportedAbis.any { it.equals("arm64-v8a", ignoreCase = true) } -> "androidTv64"
    else -> "androidTv32"
}

internal fun canRequestPackageInstallsCompat(context: Context): Boolean {
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        context.packageManager.canRequestPackageInstalls()
    } else {
        true
    }
}

internal fun openUnknownSourcesSettingsCompat(context: Context): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
    return runCatching {
        val intent = Intent(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:${context.packageName}"),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        true
    }.getOrDefault(false)
}

internal fun installApkCompat(context: Context, path: String?): Map<String, Any> {
    if (path.isNullOrBlank() || !path.startsWith("/")) {
        return mapOf("launched" to false, "reason" to "Absolute APK path required")
    }
    val apkFile = File(path)
    if (!apkFile.exists() || !apkFile.isFile) {
        return mapOf("launched" to false, "reason" to "APK file not found")
    }
    val canonicalCache = runCatching { context.cacheDir.canonicalPath }.getOrNull()
    val canonicalApk = runCatching { apkFile.canonicalPath }.getOrNull()
    if (canonicalCache == null || canonicalApk == null ||
        !canonicalApk.startsWith("$canonicalCache/")
    ) {
        return mapOf("launched" to false, "reason" to "APK must reside inside app cache directory")
    }
    if (!canRequestPackageInstallsCompat(context)) {
        return mapOf(
            "launched" to false,
            "permissionRequired" to true,
            "reason" to "Install unknown apps permission is required",
        )
    }
    return try {
        val authority = "${context.packageName}.update_fileprovider"
        val fileProviderClass = Class.forName("androidx.core.content.FileProvider")
        val getUriForFile = fileProviderClass.getMethod(
            "getUriForFile",
            Context::class.java,
            String::class.java,
            File::class.java,
        )
        val contentUri = getUriForFile.invoke(null, context, authority, apkFile) as Uri
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(contentUri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
        mapOf("launched" to true, "supported" to true)
    } catch (error: Throwable) {
        mapOf(
            "launched" to false,
            "reason" to "Failed to launch installer: ${error.message ?: error::class.simpleName}",
        )
    }
}
