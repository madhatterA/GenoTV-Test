package com.genotv.video_player

import android.graphics.Rect
import android.os.Build
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // The shell opens its menu on a left-edge swipe (28 dp strip). Gesture navigation would take that swipe
    // as Back, so the strip's middle 200 dp (the system maximum) is excluded from the system back gesture.
    private fun excludeLeftEdgeFromBackGesture() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        window.decorView.addOnLayoutChangeListener { view, left, top, right, bottom, _, _, _, _ ->
            val density = resources.displayMetrics.density
            val height = (200 * density).toInt()
            val offset = ((bottom - top) - height) / 2
            view.systemGestureExclusionRects =
                listOf(Rect(0, offset, (28 * density).toInt(), offset + height))
        }
    }

    // Public Downloads through MediaStore (API 29+, no storage permission). Older Android has no such
    // permission-free route, so the log goes to the app's own Download folder and its path is reported.
    private fun saveToDownloads(name: String, text: String): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = android.content.ContentValues().apply {
                put(android.provider.MediaStore.Downloads.DISPLAY_NAME, name)
                put(android.provider.MediaStore.Downloads.MIME_TYPE, "text/plain")
                put(
                    android.provider.MediaStore.Downloads.RELATIVE_PATH,
                    android.os.Environment.DIRECTORY_DOWNLOADS,
                )
            }
            val uri = contentResolver.insert(
                android.provider.MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                values,
            ) ?: throw IllegalStateException("MediaStore refused the new file")
            contentResolver.openOutputStream(uri)!!.use { it.write(text.toByteArray(Charsets.UTF_8)) }
            return "Download/" + name
        }
        val dir = getExternalFilesDir(android.os.Environment.DIRECTORY_DOWNLOADS)
            ?: throw IllegalStateException("no storage available")
        val file = java.io.File(dir, name)
        file.writeText(text)
        return file.absolutePath
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        excludeLeftEdgeFromBackGesture()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.genotv.video_player/log")
            .setMethodCallHandler { call, result ->
                if (call.method == "debugInfo") {
                    result.success(
                        mapOf(
                            "logDir" to getExternalFilesDir(null)?.absolutePath,
                            "device" to "${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL} " +
                                "abi=${android.os.Build.SUPPORTED_ABIS.joinToString(",")} " +
                                "android=${android.os.Build.VERSION.RELEASE} sdk=${android.os.Build.VERSION.SDK_INT}",
                        ),
                    )
                    return@setMethodCallHandler
                }
                if (call.method == "saveDownload") {
                    val args = call.arguments as? Map<*, *>
                    val name = args?.get("name") as? String
                    val text = args?.get("text") as? String
                    if (name == null || text == null) {
                        result.error("invalid_argument", "name and text are required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        result.success(saveToDownloads(name, text))
                    } catch (error: Exception) {
                        result.error("save_failed", error.toString(), null)
                    }
                    return@setMethodCallHandler
                }
                if (call.method != "write") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val args = call.arguments as? Map<*, *>
                val priority = (args?.get("priority") as? Number)?.toInt()
                val message = args?.get("message") as? String
                if (priority == null || priority !in Log.DEBUG..Log.ERROR || message == null) {
                    result.error("invalid_argument", "Log priority and message are required", null)
                    return@setMethodCallHandler
                }
                Log.println(priority, "GenoTV", message)
                result.success(null)
            }
    }
}
