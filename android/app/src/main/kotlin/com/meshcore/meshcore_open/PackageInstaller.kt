package com.meshcore.meshcore_open

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Installs an APK the app downloaded from the GitHub release. Dart saves it
 * in the app cache directory; this hands it to the system installer through a
 * FileProvider (bare file:// URIs are rejected since Android 7).
 *
 * Answers `launched`, `permissionNeeded` (the "install unknown apps" settings
 * page was opened instead), or `failed`.
 */
class PackageInstaller(activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "meshcore_open/package_install")

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method == "install") {
                val path = call.argument<String>("path")
                result.success(path?.let { installApk(activity, it) } ?: "failed")
            } else {
                result.notImplemented()
            }
        }
    }

    private fun installApk(activity: Activity, path: String): String {
        val file = File(path)
        if (!file.exists()) return "failed"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            !activity.packageManager.canRequestPackageInstalls()
        ) {
            val settings = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${activity.packageName}"),
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            return try {
                activity.startActivity(settings)
                "permissionNeeded"
            } catch (e: ActivityNotFoundException) {
                "failed"
            }
        }
        val uri = FileProvider.getUriForFile(
            activity,
            "${activity.packageName}.meshcore.fileprovider",
            file,
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            activity.startActivity(intent)
            "launched"
        } catch (e: ActivityNotFoundException) {
            "failed"
        }
    }
}
