package com.lan.rove

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.net.Uri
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
    private var platform: MethodChannel? = null
    private var voice: Voice? = null
    private val notifications get() = getSystemService(NotificationManager::class.java)!!
    private val noticeId = Regex("[0-9a-f]{32}")
    private val alertsChannel = "rove.work"
    private val quietChannel = "rove.quiet"

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        voice = Voice(this, engine.dartExecutor.binaryMessenger)
        capture(intent)
        platform = MethodChannel(engine.dartExecutor.binaryMessenger, "com.lan.rove/platform")
        platform?.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "toolSheets" -> {
                        val prefs = getSharedPreferences("rove_display", MODE_PRIVATE)
                        call.argument<Boolean>("enabled")?.let { prefs.edit().putBoolean("toolSheets", it).apply() }
                        result.success(prefs.getBoolean("toolSheets", false))
                    }
                    "storeDeviceCredential", "storeCredentialPage" -> {
                        val slot = credentialSlot(call)
                        val value = call.argument<String>("value") ?: error("Missing credential")
                        require(value.toByteArray().size <= 8192) { "Credential is too large" }
                        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                        cipher.init(Cipher.ENCRYPT_MODE, key())
                        if (slot != "connection") cipher.updateAAD(slot.toByteArray())
                        val encoded = Base64.encodeToString(cipher.iv + cipher.doFinal(value.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
                        check(getSharedPreferences("rove_secure", MODE_PRIVATE).edit().putString(slot, encoded).commit())
                        result.success(null)
                    }
                    "readDeviceCredential", "readCredentialPage" -> {
                        val slot = credentialSlot(call)
                        val encoded = getSharedPreferences("rove_secure", MODE_PRIVATE).getString(slot, null)
                        if (encoded == null) result.success(null) else {
                            val bytes = Base64.decode(encoded, Base64.NO_WRAP)
                            require(bytes.size in 29..16384)
                            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
                            if (slot != "connection") cipher.updateAAD(slot.toByteArray())
                            result.success(String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), Charsets.UTF_8))
                        }
                    }
                    "deleteCredentialPage" -> {
                        check(getSharedPreferences("rove_secure", MODE_PRIVATE).edit().remove(credentialSlot(call)).commit())
                        result.success(null)
                    }
                    "deleteDeviceCredential" -> {
                        check(getSharedPreferences("rove_secure", MODE_PRIVATE).edit().clear().commit())
                        KeyStore.getInstance("AndroidKeyStore").apply { load(null); deleteEntry(alias) }
                        result.success(null)
                    }
                    "consumeLaunchRequest" -> { result.success(launch); launch = null }
                    "hasLaunchRequest" -> result.success(launch != null)
                    "localAlerts" -> {
                        val prefs = getSharedPreferences("rove_alerts", MODE_PRIVATE)
                        call.argument<Boolean>("enabled")?.let { enabled ->
                            prefs.edit().putBoolean("enabled", enabled).apply()
                            if (!enabled) notifications.cancelAll()
                        }
                        if (prefs.getBoolean("enabled", false)) ensureChannels()
                        result.success(prefs.getBoolean("enabled", false))
                    }
                    "localNotice" -> {
                        val route = call.argument<String>("route") ?: error("Missing route")
                        val machine = call.argument<String>("machine") ?: error("Missing machine")
                        require(noticeId.matches(route) && noticeId.matches(machine))
                        if (call.argument<Boolean>("cancel") == true) notifications.cancel("$machine:$route", 1)
                        else postNotice(machine, route, call.argument<String>("text") ?: "工作提醒",
                            call.argument<Boolean>("sound") != false)
                        result.success(null)
                    }
                    "notificationEnabled" -> result.success(notifications.areNotificationsEnabled())
                    "notificationPresentation" -> {
                        val channel = if (Build.VERSION.SDK_INT >= 26) notifications.getNotificationChannel(alertsChannel) else null
                        result.success(mapOf("pushSupported" to false,
                            "sound" to channel?.let { it.importance >= NotificationManager.IMPORTANCE_DEFAULT && it.sound != null }))
                    }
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

    private fun ensureChannels() {
        if (Build.VERSION.SDK_INT < 26) return
        if (notifications.getNotificationChannel(alertsChannel) == null) {
            val work = NotificationChannel(alertsChannel, "工作提醒", NotificationManager.IMPORTANCE_HIGH)
            work.setSound(RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION),
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION).build())
            notifications.createNotificationChannel(work)
        }
        if (notifications.getNotificationChannel(quietChannel) == null) {
            val quiet = NotificationChannel(quietChannel, "静音提醒", NotificationManager.IMPORTANCE_LOW)
            quiet.setSound(null, null)
            notifications.createNotificationChannel(quiet)
        }
    }

    @Suppress("DEPRECATION")
    private fun postNotice(machine: String, route: String, text: String, sound: Boolean) {
        if (!notifications.areNotificationsEnabled()) return
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        val open = Intent(this, MainActivity::class.java).apply {
            action = "com.lan.rove.OPEN_NOTICE"
            data = Uri.parse("rove://notice/$machine/$route")
            flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val tap = PendingIntent.getActivity(this, 0, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            ensureChannels()
            Notification.Builder(this, if (sound) alertsChannel else quietChannel).setTimeoutAfter(600000L)
        } else {
            Notification.Builder(this).apply {
                if (sound) setDefaults(Notification.DEFAULT_SOUND).setPriority(Notification.PRIORITY_HIGH)
                else setPriority(Notification.PRIORITY_LOW)
            }
        }
        notifications.notify("$machine:$route", 1, builder.setSmallIcon(R.drawable.ic_notice)
            .setCategory(Notification.CATEGORY_REMINDER).setContentTitle("Rove")
            .setContentText(text.take(256)).setVisibility(Notification.VISIBILITY_PRIVATE)
            .setOnlyAlertOnce(true).setAutoCancel(true).setContentIntent(tap).build())
    }

    private fun credentialSlot(call: io.flutter.plugin.common.MethodCall): String {
        if (!call.method.endsWith("CredentialPage")) return "connection"
        val slot = requireNotNull(call.argument<String>("slot"))
        require(Regex("[01][.][0-9]+").matches(slot))
        return "connection.$slot"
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
        if (source.action == "com.lan.rove.OPEN_NOTICE" && uri.scheme == "rove" && uri.host == "notice") {
            val keys = uri.pathSegments
            if (keys.size == 2 && keys.all { noticeId.matches(it) }) {
                launch = mapOf("machine_id" to keys[0], "rove_route" to keys[1])
            }
            return
        }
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
        if (launch != null) platform?.invokeMethod("launchAvailable", null)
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
        if (requestCode == 104) voice?.permission(grants.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        if (requestCode == 102) { pending?.success(grants.firstOrNull() == PackageManager.PERMISSION_GRANTED); pending = null }
    }

    override fun onStop() {
        voice?.cancel()
        super.onStop()
    }

    override fun onDestroy() {
        voice?.close()
        voice = null
        platform?.setMethodCallHandler(null)
        platform = null
        pending?.error("activity_closed", "Platform operation was cancelled", null)
        pending = null
        download = null
        worker.shutdownNow()
        super.onDestroy()
    }
}
