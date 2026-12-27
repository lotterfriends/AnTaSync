package io.github.lotterfriends.antasync

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlin.concurrent.thread

private const val PICK_FILES = 0x4154

class MainActivity : FlutterActivity() {
    private var links: MethodChannel? = null
    private var picking: MethodChannel.Result? = null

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
            when (call.method) {
                "open" -> result.success(open(call.arguments as String))
                "install" -> try {
                    install(File(call.arguments as String))
                    result.success(null)
                } catch (error: ActivityNotFoundException) {
                    result.error("no-installer", error.message, null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "antasync/files").setMethodCallHandler { call, result ->
            if (call.method == "pick") pick(result) else result.notImplemented()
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

    /** Hands a newer version of this app to the installer of the system. It only takes one with the same signature. */
    private fun install(file: File) {
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(FileProvider.getUriForFile(this, "$packageName.files", file), "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        startActivity(intent)
    }

    private fun pick(result: MethodChannel.Result) {
        picking?.success(emptyList<String>())
        picking = null
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*")
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        try {
            startActivityForResult(intent, PICK_FILES)
            picking = result
        } catch (_: ActivityNotFoundException) {
            result.success(emptyList<String>())
        }
    }

    @Deprecated("The new way needs another kind of activity than Flutter has.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != PICK_FILES) {
            @Suppress("DEPRECATION")
            return super.onActivityResult(requestCode, resultCode, data)
        }
        val result = picking ?: return
        picking = null
        val clip = data?.clipData
        val files = when {
            resultCode != RESULT_OK -> emptyList()
            clip != null -> List(clip.itemCount) { clip.getItemAt(it).uri }
            else -> listOfNotNull(data?.data)
        }
        thread {
            val copies = mutableListOf<String>()
            try {
                files.mapTo(copies, ::copyToCache)
                runOnUiThread { result.success(copies) }
            } catch (error: Exception) {
                // The app the file comes from can fail in any way.
                copies.forEach { File(it).parentFile?.deleteRecursively() }
                runOnUiThread { result.error("unreadable", error.message, null) }
            }
        }
    }

    /** Copies a file that another app offers, alone into a new folder, so that it can keep its name. */
    private fun copyToCache(file: Uri): String {
        // Otherwise another app could have the private files of this one copied to where it can read them.
        // Android also takes `<user id>@` in front of the name.
        val provider = file.authority?.substringAfterLast('@')
        if (file.scheme != "content" || provider == "$packageName.files") throw IOException("Not a file of another app")
        val name = contentResolver.query(file, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
        val folder = File(cacheDir, "upload/${UUID.randomUUID()}").apply { mkdirs() }
        // The other app chooses the name, which must not lead out of the folder.
        val copy = File(folder, name?.replace('/', '_')?.takeUnless { it.isBlank() || it == "." || it == ".." } ?: "file")
        try {
            val input = contentResolver.openInputStream(file) ?: throw IOException("Cannot be read")
            input.use { from -> copy.outputStream().use { from.copyTo(it) } }
        } catch (error: Exception) {
            folder.deleteRecursively()
            throw error
        }
        return copy.path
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
