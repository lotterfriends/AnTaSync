package io.github.lotterfriends.antasync

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    private var links: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "antasync/style").setMethodCallHandler { call, result ->
            if (call.method != "read") {
                result.notImplemented()
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                // Follows the wallpaper or the color chosen in the settings.
                result.success(mapOf("accent" to getColor(android.R.color.system_accent1_500)))
            } else {
                result.success(emptyMap<String, Any>())
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "antasync/open").setMethodCallHandler { call, result ->
            if (call.method == "open") result.success(open(call.arguments as String)) else result.notImplemented()
        }
        links = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "antasync/links").apply {
            setMethodCallHandler { call, result ->
                if (call.method == "take") result.success(takeLink(intent)) else result.notImplemented()
            }
        }
    }

    /** Shows a file or web address in the app the user has chosen for it. Returns false if there is none. */
    private fun open(target: String): Boolean {
        val intent = Intent(Intent.ACTION_VIEW)
        if (target.startsWith("/")) {
            val file = File(target)
            val type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
            intent.setDataAndType(FileProvider.getUriForFile(this, "$packageName.files", file), type ?: "application/octet-stream")
            // What the other app changes is synced like any other change.
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        } else {
            intent.data = Uri.parse(target)
        }
        return try {
            startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    /** Hands the link that opened the app over, once. Flutter must not take it for a page of the app. */
    private fun takeLink(intent: Intent?): String? {
        if (intent?.action != Intent.ACTION_VIEW) return null
        // After a restart from the list of recent apps, Android delivers the old link again.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return null
        val link = intent.dataString
        intent.data = null
        return link
    }

    override fun shouldHandleDeeplinking() = false

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        takeLink(intent)?.let { links?.invokeMethod("open", it) }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Pairing codes and the recovery key must not end up in screenshots or the app switcher.
        window.setFlags(WindowManager.LayoutParams.FLAG_SECURE, WindowManager.LayoutParams.FLAG_SECURE)
    }
}
