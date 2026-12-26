package io.github.lotterfriends.antasync

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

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
        links = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "antasync/links").apply {
            setMethodCallHandler { call, result ->
                if (call.method == "take") result.success(takeLink(intent)) else result.notImplemented()
            }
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
