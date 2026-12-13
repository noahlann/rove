package com.lan.rove

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.OpenableColumns
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    private val alias = "com.lan.rove.connection.v1"
    private val worker = Executors.newSingleThreadExecutor()
    private var pending: MethodChannel.Result? = null
    private var download: ByteArray? = null
    private var launch: Map<String, Any>? = null

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        capture(intent)
        MethodChannel(engine.dartExecutor.binaryMessenger, "com.lan.rove/platform").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "toolSheets" -> {
                        val prefs = getSharedPreferences("rove_display", MODE_PRIVATE)
                        call.argument<Boolean>("enabled")?.let { prefs.edit().putBoolean("toolSheets", it).apply() }
                        result.success(prefs.getBoolean("toolSheets", false))
                    }
                    "storeDeviceCredential" -> {
                        val value = call.argument<String>("value") ?: error("Missing credential")
                        require(value.toByteArray().size <= 8192) { "Credential is too large" }
                        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                        cipher.init(Cipher.ENCRYPT_MODE, key())
                        val encoded = Base64.encodeToString(cipher.iv + cipher.doFinal(value.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
                        check(getSharedPreferences("rove_secure", MODE_PRIVATE).edit().putString("connection", encoded).commit())
                        result.success(null)
                    }
                    "readDeviceCredential" -> {
                        val encoded = getSharedPreferences("rove_secure", MODE_PRIVATE).getString("connection", null)
                        if (encoded == null) result.success(null) else {
                            val bytes = Base64.decode(encoded, Base64.NO_WRAP)
                            require(bytes.size in 29..16384)
                            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
                            result.success(String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), Charsets.UTF_8))
                        }
                    }
                    "deleteDeviceCredential" -> {
                        check(getSharedPreferences("rove_secure", MODE_PRIVATE).edit().remove("connection").commit())
                        KeyStore.getInstance("AndroidKeyStore").apply { load(null); deleteEntry(alias) }
                        result.success(null)
                    }
                    "consumeLaunchRequest" -> { result.success(launch); launch = null }
                    "requestNotificationPermission" -> {
                        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                            reserve(result)
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 102)
                        } else result.success(Build.VERSION.SDK_INT < 24 || getSystemService(NotificationManager::class.java)?.areNotificationsEnabled() == true)
                    }
                    "openNotificationSettings" -> {
                        if (Build.VERSION.SDK_INT >= 26) startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
                        else startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.parse("package:$packageName")))
                        result.success(null)
                    }
                    "registerPush" -> result.error("push_not_configured", "Configure a push provider for this application identity", null)
                    "pickAttachments" -> {
                        reserve(result)
                        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = if (call.argument<Boolean>("photosOnly") == true) "image/*" else "*/*"
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, (call.argument<Int>("limit") ?: 4) > 1)
                        }, 100)
                    }
                    "saveDownload" -> {
                        val bytes = call.argument<ByteArray>("bytes") ?: error("Missing download")
                        require(bytes.size <= 10485760)
                        val name = (call.argument<String>("name") ?: "artifact").substringAfterLast('/').substringAfterLast('\\').take(200)
                        reserve(result)
                        download = bytes
                        startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/octet-stream"
                            putExtra(Intent.EXTRA_TITLE, name)
                        }, 101)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                if (pending === result) { pending = null; download = null }
                result.error("platform_error", error.message, null)
            }
        }
    }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }

    private fun reserve(result: MethodChannel.Result) {
        check(pending == null) { "Another platform operation is active" }
        pending = result
    }

    private fun capture(source: Intent?) {
        val uri = source?.data ?: return
        if (uri.scheme != "rove" || uri.host != "request" || uri.toString().length > 2048) return
        val values = mutableMapOf<String, Any>()
        for (field in listOf("machine_id", "session_id", "runtime_epoch", "request_id")) {
            val value = uri.getQueryParameter(field) ?: return
            if (value.isEmpty() || value.length > 256) return
            values[field] = value
        }
        val revision = uri.getQueryParameter("revision")?.toIntOrNull() ?: return
        if (revision < 1) return
        values["revision"] = revision
        launch = values
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        capture(intent)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != 100 && requestCode != 101) return
        val result = pending ?: return
        val bytes = download
        download = null
        if (resultCode != Activity.RESULT_OK) {
            pending = null
            result.success(if (requestCode == 100) emptyList<Any>() else null)
            return
        }
        worker.execute {
            try {
                val response: Any? = if (requestCode == 100) {
                    val uris = if (data?.clipData != null) {
                        val clips = data.clipData!!
                        require(clips.itemCount <= 4) { "At most four attachments" }
                        (0 until clips.itemCount).map { clips.getItemAt(it).uri ?: error("Missing attachment URI") }
                    } else listOfNotNull(data?.data)
                    uris.map { uri ->
                        var name = "attachment"
                        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                            if (cursor.moveToFirst()) name = cursor.getString(0)?.take(200) ?: name
                        }
                        val content = contentResolver.openInputStream(uri)?.use { it.readBytesBounded() } ?: error("Cannot read attachment")
                        mapOf("name" to name, "bytes" to content, "mime" to (contentResolver.getType(uri) ?: "application/octet-stream"))
                    }
                } else {
                    val uri = data?.data ?: error("Missing download destination")
                    contentResolver.openOutputStream(uri, "wt")?.use { it.write(bytes ?: error("Download expired")) } ?: error("Cannot write download")
                    null
                }
                runOnUiThread { if (pending === result) { pending = null; result.success(response) } }
            } catch (error: Exception) {
                runOnUiThread { if (pending === result) { pending = null; result.error("attachment_error", error.message, null) } }
            }
        }
    }

    private fun java.io.InputStream.readBytesBounded(): ByteArray {
        val output = java.io.ByteArrayOutputStream()
        val block = ByteArray(65536)
        while (true) {
            val count = read(block)
            if (count < 0) break
            require(output.size() + count <= 10485760) { "Attachment exceeds 10 MiB" }
            output.write(block, 0, count)
        }
        return output.toByteArray()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grants: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grants)
        if (requestCode == 102) { pending?.success(grants.firstOrNull() == PackageManager.PERMISSION_GRANTED); pending = null }
    }

    override fun onDestroy() {
        pending?.error("activity_closed", "Platform operation was cancelled", null)
        pending = null
        download = null
        worker.shutdownNow()
        super.onDestroy()
    }
}
