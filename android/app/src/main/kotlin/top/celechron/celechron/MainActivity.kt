package top.celechron.celechron

import android.app.Activity
import android.content.ClipData
import android.content.ClipDescription
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StrictMode
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    companion object {
        const val WIDGET_CHANNEL = "top.celechron.celechron/widget"
        const val PREFS_NAME = "HelechronWidgetPrefs"
        const val EXTRA_TARGET = "target"
        private const val REQ_PICK_DIRECTORY = 4201
        private const val REQ_FULLSCREEN_VIDEO = 4202
        private const val PREF_DIR_URI_MAP = "pickedDirTreeUriMap"
        private const val PREF_FILE_URI_MAP = "pickedFileUriMap"
        private const val EXTRA_SHARE_HANDLED = "__helechron_share_handled"
    }

    private var widgetChannel: MethodChannel? = null
    private var pendingRoute: String? = null
    private val pendingSharedFilesLock = Any()
    private val pendingSharedFiles = ArrayList<Map<String, Any>>()
    private var pendingDirPickResult: MethodChannel.Result? = null
    private var pendingFullscreenVideoResult: MethodChannel.Result? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIntent(intent)
    }

    private fun handleIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: ""
        if ((action == Intent.ACTION_SEND || action == Intent.ACTION_SEND_MULTIPLE) &&
            !intent.getBooleanExtra(EXTRA_SHARE_HANDLED, false)
        ) {
            intent.putExtra(EXTRA_SHARE_HANDLED, true)
            val uris = extractIncomingShareUris(intent)
            if (uris.isNotEmpty()) {
                stageIncomingSharedUris(uris)
            }
            return
        }

        val target = intent.getStringExtra(EXTRA_TARGET)
            ?: intent.data?.takeIf { it.scheme == "celechron" }?.host?.takeIf { it.isNotEmpty() }
        if (!target.isNullOrEmpty()) {
            pendingRoute = target
            widgetChannel?.invokeMethod("onWidgetRoute", mapOf("target" to target))
        }
    }

    @Suppress("DEPRECATION")
    private fun extractIncomingShareUris(intent: Intent): List<Uri> {
        val uris = LinkedHashSet<Uri>()
        when (intent.action) {
            Intent.ACTION_SEND -> {
                val streamUri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM) as? Uri
                }
                if (streamUri != null) {
                    uris.add(streamUri)
                }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                }
                list?.forEach { u -> uris.add(u) }
            }
        }
        val clip = intent.clipData
        if (clip != null) {
            for (i in 0 until clip.itemCount) {
                clip.getItemAt(i)?.uri?.let { u -> uris.add(u) }
            }
        }
        return uris.filter { it.scheme != "celechron" }
    }

    private fun resolveDisplayNameForUri(uri: Uri, index: Int): String {
        var displayName = ""
        if (uri.scheme == "content") {
            try {
                contentResolver.query(
                    uri,
                    arrayOf(OpenableColumns.DISPLAY_NAME),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0 && cursor.moveToFirst()) {
                        displayName = cursor.getString(idx)?.trim().orEmpty()
                    }
                }
            } catch (_: Exception) {
            }
        }
        if (displayName.isEmpty()) {
            displayName = uri.lastPathSegment?.substringAfterLast('/')?.trim().orEmpty()
        }
        if (displayName.isEmpty()) {
            displayName = "shared_attachment_${index + 1}"
        }
        if (!displayName.contains('.')) {
            val mime = try {
                contentResolver.getType(uri)
            } catch (_: Exception) {
                null
            }
            val ext = if (!mime.isNullOrBlank()) {
                MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
            } else {
                null
            }
            if (!ext.isNullOrBlank()) {
                displayName = "$displayName.$ext"
            }
        }
        return displayName.replace(Regex("[\\\\/:*?\"<>|\\r\\n]"), "_").trim()
            .ifEmpty { "shared_attachment_${index + 1}" }
    }

    private fun pruneStaleDirectorySlots(baseDir: File, maxAgeMs: Long = 24L * 60L * 60L * 1000L) {
        if (!baseDir.exists()) return
        val cutoff = System.currentTimeMillis() - maxAgeMs
        baseDir.listFiles()?.forEach { child ->
            if (child.lastModified() in 1 until cutoff) {
                try {
                    child.deleteRecursively()
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun stageIncomingSharedUris(uris: List<Uri>) {
        Thread {
            val stagedBatch = ArrayList<Map<String, Any>>()
            val baseDir = File(context.cacheDir, "shared_homework")
            pruneStaleDirectorySlots(baseDir)
            val ts = System.currentTimeMillis()
            uris.take(20).forEachIndexed { idx, uri ->
                try {
                    val fileName = resolveDisplayNameForUri(uri, idx)
                    val slotDir = File(baseDir, "${ts}_$idx")
                    if (!slotDir.exists()) slotDir.mkdirs()
                    val destFile = File(slotDir, fileName)
                    contentResolver.openInputStream(uri)?.use { inp ->
                        destFile.outputStream().use { out ->
                            inp.copyTo(out, 64 * 1024)
                        }
                    }
                    val len = destFile.length()
                    if (destFile.exists() && len > 0L) {
                        stagedBatch.add(
                            mapOf(
                                "name" to fileName,
                                "size" to len,
                                "path" to destFile.absolutePath
                            )
                        )
                    }
                } catch (_: Exception) {
                }
            }
            if (stagedBatch.isNotEmpty()) {
                var totalCount = 0
                synchronized(pendingSharedFilesLock) {
                    pendingSharedFiles.addAll(stagedBatch)
                    totalCount = pendingSharedFiles.size
                }
                mainHandler.post {
                    widgetChannel?.invokeMethod(
                        "onSharedFilesAvailable",
                        mapOf("count" to totalCount)
                    )
                }
            }
        }.start()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        flutterEngine.platformViewsController.registry.registerViewFactory(
            "helechron/zhiyun_inline_player",
            ZhiyunInlinePlayerFactory(flutterEngine.dartExecutor.binaryMessenger)
        )
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, WIDGET_CHANNEL)
        widgetChannel = channel

        channel.setMethodCallHandler { call, result ->
            val prefs = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            when (call.method) {
                "updateCourseWidget" -> {
                    val coursesJson = call.argument<String>("coursesJson") ?: "[]"
                    val leadWindowMinutes = call.argument<Int>("leadWindowMinutes") ?: 120
                    prefs.edit()
                        .putString("coursesJson", coursesJson)
                        .putInt("leadWindowMinutes", leadWindowMinutes)
                        .apply()
                    CourseWidgetProvider.updateAll(context)
                    result.success(true)
                }
                "updatePaymentCodeWidget" -> {
                    val paymentCode = call.argument<String>("paymentCode") ?: ""
                    val displayName = call.argument<String>("displayName") ?: "付款码"
                    prefs.edit()
                        .putString("paymentCode", paymentCode)
                        .putString("displayName", displayName)
                        .apply()
                    PaymentCodeWidgetProvider.updateAll(context)
                    result.success(true)
                }
                "setWidgetData" -> {
                    val key = call.argument<String>("key")
                    val value = call.argument<String>("value")
                    if (key != null && value != null) {
                        prefs.edit().putString(key, value).apply()
                        if (key == "themePrimaryHex") {
                            CourseWidgetProvider.updateAll(context)
                            PaymentCodeWidgetProvider.updateAll(context)
                        }
                    }
                    result.success(true)
                }
                "consumePendingRoute" -> {
                    val route = pendingRoute
                    pendingRoute = null
                    result.success(route)
                }
                "consumePendingSharedFiles" -> {
                    val drained: List<Map<String, Any>>
                    synchronized(pendingSharedFilesLock) {
                        drained = ArrayList(pendingSharedFiles)
                        pendingSharedFiles.clear()
                    }
                    result.success(drained)
                }
                "getOrCreateVaultKey" -> {
                    result.success(getOrCreateVaultKey())
                }
                "openFileWithSystem" -> {
                    val filePath = call.argument<String>("filePath") ?: ""
                    val rawMime = call.argument<String>("mimeType") ?: ""
                    val title = call.argument<String>("title") ?: "选择打开方式"
                    result.success(openFileWithSystem(filePath, rawMime, title))
                }
                "shareFiles" -> {
                    val paths = (call.argument<List<*>>("paths") ?: emptyList<Any>())
                        .filterIsInstance<String>()
                    val mimes = (call.argument<List<*>>("mimeTypes") ?: emptyList<Any>())
                        .filterIsInstance<String>()
                    val subject = call.argument<String>("subject") ?: ""
                    val text = call.argument<String>("text") ?: ""
                    result.success(shareFilesNative(paths, mimes, subject, text))
                }
                "checkSavedFileExists" -> {
                    val filePath = call.argument<String>("filePath") ?: ""
                    result.success(checkSavedFileExists(filePath))
                }
                "copySavedFileToCache" -> {
                    val filePath = call.argument<String>("filePath") ?: ""
                    val destPath = call.argument<String>("destPath") ?: ""
                    copySavedFileToCache(filePath, destPath, result)
                }
                "openInAppVideoPlayer" -> {
                    val url = call.argument<String>("url") ?: ""
                    val title = call.argument<String>("title") ?: "智云课堂"
                    val rawStreams = call.argument<List<Map<String, Any?>>>("streams") ?: emptyList()
                    val streams = rawStreams.mapNotNull { item ->
                        val sUrl = item["url"]?.toString()?.trim() ?: ""
                        if (sUrl.isEmpty()) null else Pair(
                            item["label"]?.toString()?.trim()?.ifEmpty { "视频源" } ?: "视频源",
                            sUrl
                        )
                    }
                    val livingroomUrl = call.argument<String>("livingroomUrl") ?: ""
                    val token = call.argument<String>("token") ?: ""
                    val ssoCookie = call.argument<String>("ssoCookie") ?: ""
                    val zhiyunCookies = call.argument<String>("zhiyunCookies") ?: ""
                    val isLive = call.argument<Boolean>("isLive") ?: false
                    val preferWeb = call.argument<Boolean>("preferWeb") ?: false
                    result.success(
                        showInAppVideoDialog(
                            url,
                            title,
                            streams,
                            livingroomUrl,
                            token,
                            isLive,
                            ssoCookie,
                            preferWeb,
                            zhiyunCookies
                        )
                    )
                }
                "openFullscreenVideoPlayer" -> {
                    val url = call.argument<String>("url") ?: ""
                    val title = call.argument<String>("title") ?: "智云课堂"
                    val rawStreams = call.argument<List<Map<String, Any?>>>("streams") ?: emptyList()
                    val streams = rawStreams.mapNotNull { item ->
                        val sUrl = item["url"]?.toString()?.trim() ?: ""
                        if (sUrl.isEmpty()) null else Pair(
                            item["label"]?.toString()?.trim()?.ifEmpty { "视频源" } ?: "视频源",
                            sUrl
                        )
                    }
                    val livingroomUrl = call.argument<String>("livingroomUrl") ?: ""
                    val token = call.argument<String>("token") ?: ""
                    val ssoCookie = call.argument<String>("ssoCookie") ?: ""
                    val zhiyunCookies = call.argument<String>("zhiyunCookies") ?: ""
                    val isLive = call.argument<Boolean>("isLive") ?: false
                    val preferWeb = call.argument<Boolean>("preferWeb") ?: false
                    val initialPositionMs = call.argument<Number>("initialPositionMs")?.toLong() ?: 0L
                    val initialStreamIndex = call.argument<Number>("initialStreamIndex")?.toInt() ?: 0
                    val initialSpeedIndex = call.argument<Number>("initialSpeedIndex")?.toInt() ?: 1
                    val autoPlay = call.argument<Boolean>("autoPlay") ?: true
                    launchFullscreenVideoForResult(
                        url = url,
                        title = title,
                        streams = streams,
                        livingroomUrl = livingroomUrl,
                        token = token,
                        isLive = isLive,
                        ssoCookie = ssoCookie,
                        preferWeb = preferWeb,
                        zhiyunCookies = zhiyunCookies,
                        initialPositionMs = initialPositionMs,
                        initialStreamIndex = initialStreamIndex,
                        initialSpeedIndex = initialSpeedIndex,
                        autoPlay = autoPlay,
                        result = result
                    )
                }
                "installApk" -> {
                    val filePath = call.argument<String>("filePath") ?: ""
                    result.success(installApk(filePath))
                }
                "pickDirectory" -> {
                    launchNativeDirectoryPicker(result)
                }
                "copyFileToDirectory" -> {
                    val sourcePath = call.argument<String>("sourcePath") ?: ""
                    val targetDir = call.argument<String>("targetDir") ?: ""
                    val fileName = call.argument<String>("fileName") ?: "courseware_file"
                    val rawMime = call.argument<String>("mimeType") ?: ""
                    copyFileToDirectory(sourcePath, targetDir, fileName, rawMime, result)
                }
                else -> result.notImplemented()
            }
        }

        // Deliver pending route if opened from widget before engine ready
        pendingRoute?.let { target ->
            channel.invokeMethod("onWidgetRoute", mapOf("target" to target))
        }
        val initialSharedCount = synchronized(pendingSharedFilesLock) {
            pendingSharedFiles.size
        }
        if (initialSharedCount > 0) {
            channel.invokeMethod("onSharedFilesAvailable", mapOf("count" to initialSharedCount))
        }
    }

    private fun installApk(filePath: String): Boolean {
        if (filePath.isEmpty()) return false
        return try {
            val file = File(filePath)
            if (!file.exists()) return false
            val uri = androidx.core.content.FileProvider.getUriForFile(
                context,
                "${context.packageName}.fileprovider",
                file
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (e: Exception) {
            openFileWithSystem(filePath, "application/vnd.android.package-archive", "安装更新")
        }
    }

    private fun loadJsonStringMap(prefKey: String): JSONObject {
        val prefs = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val raw = prefs.getString(prefKey, "{}") ?: "{}"
        return try {
            JSONObject(raw)
        } catch (_: Exception) {
            JSONObject()
        }
    }

    private fun saveJsonStringMapEntry(prefKey: String, key: String, value: String) {
        val map = loadJsonStringMap(prefKey)
        map.put(key, value)
        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(prefKey, map.toString())
            .apply()
    }

    private fun resolveReadablePathFromTreeUri(treeUri: Uri): String {
        try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            if (docId == "downloads") {
                return Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS).path
            }
            if (docId.startsWith("raw:")) {
                val rawPath = docId.removePrefix("raw:")
                if (rawPath.isNotEmpty()) return rawPath
            }
            val split = docId.split(":", limit = 2)
            if (split.size == 2) {
                val volumeId = split[0]
                val rel = split[1].trimStart('/')
                if (volumeId.equals("primary", ignoreCase = true)) {
                    val base = Environment.getExternalStorageDirectory().path.trimEnd('/')
                    return if (rel.isEmpty()) base else "$base/$rel"
                }
                if (volumeId.equals("home", ignoreCase = true)) {
                    val base = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS).path.trimEnd('/')
                    return if (rel.isEmpty()) base else "$base/$rel"
                }
                return if (rel.isEmpty()) "/storage/$volumeId" else "/storage/$volumeId/$rel"
            }
        } catch (_: Exception) {
        }
        return treeUri.toString()
    }

    private fun launchNativeDirectoryPicker(result: MethodChannel.Result) {
        pendingDirPickResult?.success(null)
        pendingDirPickResult = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
                )
            }
            startActivityForResult(intent, REQ_PICK_DIRECTORY)
        } catch (e: Exception) {
            val pending = pendingDirPickResult
            pendingDirPickResult = null
            pending?.error("PICK_DIR_UNAVAILABLE", e.message ?: "无法调起系统目录选择器", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_PICK_DIRECTORY) {
            val pending = pendingDirPickResult
            pendingDirPickResult = null
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                pending?.success(null)
                return
            }
            val treeUri = data.data!!
            val takeFlags = (data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION))
                .let { if (it != 0) it else (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION) }
            try {
                contentResolver.takePersistableUriPermission(treeUri, takeFlags)
            } catch (_: Exception) {
            }
            val displayPath = resolveReadablePathFromTreeUri(treeUri).trimEnd('/')
            saveJsonStringMapEntry(PREF_DIR_URI_MAP, displayPath, treeUri.toString())
            pending?.success(displayPath)
            return
        }
        if (requestCode == REQ_FULLSCREEN_VIDEO) {
            val pending = pendingFullscreenVideoResult
            pendingFullscreenVideoResult = null
            if (resultCode == Activity.RESULT_OK && data != null) {
                pending?.success(
                    mapOf(
                        "positionMs" to data.getLongExtra(ZhiyunPlayerActivity.RESULT_POSITION_MS, 0L),
                        "streamIndex" to data.getIntExtra(ZhiyunPlayerActivity.RESULT_STREAM_INDEX, 0),
                        "speedIndex" to data.getIntExtra(ZhiyunPlayerActivity.RESULT_SPEED_INDEX, 1),
                        "wasPlaying" to data.getBooleanExtra(ZhiyunPlayerActivity.RESULT_WAS_PLAYING, false),
                        "isWebMode" to data.getBooleanExtra(ZhiyunPlayerActivity.RESULT_IS_WEB_MODE, false)
                    )
                )
            } else {
                pending?.success(null)
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun findExistingChildDocumentUri(treeUri: Uri, treeDocId: String, fileName: String): Uri? {
        return try {
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, treeDocId)
            val projection = arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME
            )
            contentResolver.query(childrenUri, projection, null, null, null)?.use { cursor ->
                val idIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
                val nameIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                while (cursor.moveToNext()) {
                    if (nameIdx >= 0 && idIdx >= 0 && cursor.getString(nameIdx) == fileName) {
                        val docId = cursor.getString(idIdx)
                        return DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                    }
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    private fun copyFileToDirectory(
        sourcePath: String,
        targetDir: String,
        fileName: String,
        rawMime: String,
        result: MethodChannel.Result
    ) {
        if (sourcePath.isEmpty() || targetDir.isEmpty()) {
            result.success(null)
            return
        }
        Thread {
            try {
                val srcFile = File(sourcePath)
                if (!srcFile.exists() || srcFile.length() <= 0) {
                    mainHandler.post { result.success(null) }
                    return@Thread
                }

                val dirMap = loadJsonStringMap(PREF_DIR_URI_MAP)
                val normalizedTargetDir = targetDir.trimEnd('/')
                val treeUriStr = when {
                    targetDir.startsWith("content://") -> targetDir
                    dirMap.has(normalizedTargetDir) -> dirMap.optString(normalizedTargetDir, "")
                    dirMap.has(targetDir) -> dirMap.optString(targetDir, "")
                    else -> ""
                }

                if (treeUriStr.isNotEmpty()) {
                    val treeUri = Uri.parse(treeUriStr)
                    val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
                    val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeDocId)
                    val ext = MimeTypeMap.getFileExtensionFromUrl(fileName)?.lowercase() ?: ""
                    val mime = when {
                        rawMime.isNotEmpty() -> rawMime
                        ext.isNotEmpty() -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
                        else -> "application/octet-stream"
                    }
                    val existingUri = findExistingChildDocumentUri(treeUri, treeDocId, fileName)
                    val destUri = existingUri
                        ?: DocumentsContract.createDocument(contentResolver, parentDocUri, mime, fileName)
                    if (destUri != null) {
                        val mode = if (existingUri != null) "wt" else "w"
                        contentResolver.openOutputStream(destUri, mode)?.use { out ->
                            srcFile.inputStream().use { inp -> inp.copyTo(out) }
                        } ?: throw IllegalStateException("openOutputStream returned null")
                        val displayResult = if (targetDir.startsWith("content://")) {
                            destUri.toString()
                        } else {
                            val combined = "${targetDir.trimEnd('/')}/$fileName"
                            saveJsonStringMapEntry(PREF_FILE_URI_MAP, combined, destUri.toString())
                            combined
                        }
                        mainHandler.post { result.success(displayResult) }
                        return@Thread
                    }
                }

                if (!targetDir.startsWith("content://")) {
                    val outDir = File(targetDir)
                    if (!outDir.exists()) outDir.mkdirs()
                    val outFile = File(outDir, fileName)
                    srcFile.copyTo(outFile, overwrite = true)
                    mainHandler.post { result.success(outFile.absolutePath) }
                    return@Thread
                }

                mainHandler.post { result.success(null) }
            } catch (_: Exception) {
                mainHandler.post { result.success(null) }
            }
        }.start()
    }

    private fun openFileWithSystem(filePath: String, rawMime: String, title: String): Boolean {
        if (filePath.isEmpty()) return false
        return try {
            val builder = StrictMode.VmPolicy.Builder()
            StrictMode.setVmPolicy(builder.build())
            val fileUriMap = loadJsonStringMap(PREF_FILE_URI_MAP)
            val resolvedTarget = if (fileUriMap.has(filePath)) fileUriMap.optString(filePath, filePath) else filePath
            val uri = if (resolvedTarget.startsWith("content://") || resolvedTarget.startsWith("file://")) {
                Uri.parse(resolvedTarget)
            } else {
                val file = File(resolvedTarget)
                try {
                    androidx.core.content.FileProvider.getUriForFile(
                        context,
                        "${context.packageName}.fileprovider",
                        file
                    )
                } catch (_: Exception) {
                    Uri.fromFile(file)
                }
            }
            val ext = MimeTypeMap.getFileExtensionFromUrl(filePath)?.lowercase() ?: ""
            val mime = when {
                rawMime.isNotEmpty() -> rawMime
                ext.isNotEmpty() -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "*/*"
                else -> "*/*"
            }
            val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            val chooser = Intent.createChooser(viewIntent, title.ifEmpty { "选择打开方式" }).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(chooser)
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun resolveShareUriForFile(file: File): Uri {
        val authority = "${context.packageName}.fileprovider"
        return try {
            androidx.core.content.FileProvider.getUriForFile(context, authority, file)
        } catch (_: Exception) {
            val hash = Integer.toHexString((file.parent ?: file.absolutePath).hashCode())
            val cacheDir = File(File(context.cacheDir, "celechron_share_native"), hash)
            if (!cacheDir.exists()) cacheDir.mkdirs()
            val target = File(cacheDir, file.name)
            if (file.canonicalPath != target.canonicalPath) {
                file.copyTo(target, overwrite = true)
            }
            androidx.core.content.FileProvider.getUriForFile(context, authority, target)
        }
    }

    private fun resolveSafDocumentUri(filePath: String): String {
        val fileUriMap = loadJsonStringMap(PREF_FILE_URI_MAP)
        if (fileUriMap.has(filePath)) {
            val mapped = fileUriMap.optString(filePath, "")
            if (mapped.startsWith("content://")) return mapped
        }
        val dirMap = loadJsonStringMap(PREF_DIR_URI_MAP)
        val sepIdx = filePath.lastIndexOf('/')
        if (sepIdx > 0) {
            val parentDir = filePath.substring(0, sepIdx)
            val fileName = filePath.substring(sepIdx + 1)
            val treeStr = dirMap.optString(parentDir, "")
            if (treeStr.startsWith("content://") && fileName.isNotEmpty()) {
                val treeUri = Uri.parse(treeStr)
                val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
                val found = findExistingChildDocumentUri(treeUri, treeDocId, fileName)
                if (found != null) {
                    val foundStr = found.toString()
                    saveJsonStringMapEntry(PREF_FILE_URI_MAP, filePath, foundStr)
                    return foundStr
                }
            }
        }
        return ""
    }

    private fun checkSavedFileExists(filePath: String): Boolean? {
        if (filePath.isBlank()) return false
        return try {
            val uriStr = if (filePath.startsWith("content://")) {
                filePath
            } else {
                resolveSafDocumentUri(filePath)
            }
            if (uriStr.isNotEmpty()) {
                val uri = Uri.parse(uriStr)
                return try {
                    contentResolver.openAssetFileDescriptor(uri, "r")?.use { afd ->
                        afd.length != 0L
                    } ?: false
                } catch (_: SecurityException) {
                    null
                } catch (_: java.io.FileNotFoundException) {
                    false
                } catch (_: Exception) {
                    null
                }
            }
            val f = File(filePath)
            if (f.exists() && f.length() > 0) return true
            val appDataRoot = context.filesDir.parentFile?.absolutePath ?: ""
            val cacheRoot = context.cacheDir.absolutePath
            val extAppRoot = context.getExternalFilesDir(null)?.parentFile?.absolutePath ?: ""
            val inAppSandbox = (appDataRoot.isNotEmpty() && filePath.startsWith(appDataRoot)) ||
                filePath.startsWith(cacheRoot) ||
                (extAppRoot.isNotEmpty() && filePath.startsWith(extAppRoot))
            if (inAppSandbox) false else null
        } catch (_: Exception) {
            null
        }
    }

    private fun copySavedFileToCache(
        filePath: String,
        destPath: String,
        result: MethodChannel.Result
    ) {
        if (filePath.isBlank() || destPath.isBlank()) {
            result.success(false)
            return
        }
        Thread {
            val ok = try {
                val destFile = File(destPath)
                destFile.parentFile?.let { if (!it.exists()) it.mkdirs() }
                val uriStr = if (filePath.startsWith("content://")) {
                    filePath
                } else {
                    resolveSafDocumentUri(filePath)
                }
                if (uriStr.isNotEmpty()) {
                    val uri = Uri.parse(uriStr)
                    contentResolver.openInputStream(uri)?.use { inp ->
                        destFile.outputStream().use { out -> inp.copyTo(out) }
                    } ?: throw IllegalStateException("openInputStream returned null")
                    destFile.exists() && destFile.length() > 0
                } else {
                    val src = File(filePath)
                    if (src.exists() && src.length() > 0) {
                        if (src.canonicalPath != destFile.canonicalPath) {
                            src.copyTo(destFile, overwrite = true)
                        }
                        destFile.exists() && destFile.length() > 0
                    } else {
                        false
                    }
                }
            } catch (_: Exception) {
                false
            }
            mainHandler.post { result.success(ok) }
        }.start()
    }

    private fun shareFilesNative(
        paths: List<String>,
        rawMimes: List<String>,
        subject: String,
        text: String
    ): Boolean {
        if (paths.isEmpty()) return false
        return try {
            val uris = ArrayList<Uri>()
            val resolvedMimes = ArrayList<String>()
            paths.forEachIndexed { idx, rawPath ->
                val f = File(rawPath)
                if (f.exists() && f.length() > 0) {
                    uris.add(resolveShareUriForFile(f))
                    val supplied = rawMimes.getOrNull(idx)?.trim().orEmpty()
                    val mime = if (supplied.isNotEmpty()) {
                        supplied
                    } else {
                        val ext = MimeTypeMap.getFileExtensionFromUrl(f.name)?.lowercase().orEmpty()
                        if (ext.isNotEmpty()) {
                            MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
                                ?: "application/octet-stream"
                        } else {
                            "application/octet-stream"
                        }
                    }
                    resolvedMimes.add(mime)
                }
            }
            if (uris.isEmpty()) return false

            val distinctMimes = resolvedMimes
                .map { it.trim() }
                .filter { it.isNotEmpty() }
                .distinct()
                .toTypedArray()

            val resolvedType = if (uris.size == 1) {
                resolvedMimes.firstOrNull() ?: "*/*"
            } else {
                val baseTypes = resolvedMimes
                    .map { it.trim().substringBefore('/', "") }
                    .filter { it.isNotEmpty() }
                    .toSet()
                if (baseTypes.size == 1 && baseTypes.first() in setOf("image", "video", "audio")) {
                    "${baseTypes.first()}/*"
                } else {
                    "*/*"
                }
            }

            val shareIntent = if (uris.size == 1) {
                Intent(Intent.ACTION_SEND).apply {
                    type = resolvedType
                    putExtra(Intent.EXTRA_STREAM, uris.first())
                }
            } else {
                Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                    type = resolvedType
                    if (distinctMimes.isNotEmpty()) {
                        putExtra(Intent.EXTRA_MIME_TYPES, distinctMimes)
                    }
                    putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                }
            }

            val clipMimes = if (distinctMimes.isNotEmpty()) distinctMimes else arrayOf("*/*")
            val clip = ClipData(
                ClipDescription(subject.ifBlank { "shared_files" }, clipMimes),
                ClipData.Item(uris.first())
            )
            for (i in 1 until uris.size) {
                clip.addItem(ClipData.Item(uris[i]))
            }
            shareIntent.clipData = clip

            shareIntent.apply {
                if (subject.isNotBlank()) {
                    putExtra(Intent.EXTRA_SUBJECT, subject)
                    if (uris.size == 1) {
                        putExtra(Intent.EXTRA_TITLE, subject)
                    }
                }
                if (text.isNotBlank()) {
                    putExtra(Intent.EXTRA_TEXT, text)
                }
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }

            val chooser = Intent.createChooser(
                shareIntent,
                subject.ifBlank { "分享文件" }
            ).apply {
                clipData = clip
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }

            val queryFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PackageManager.MATCH_DEFAULT_ONLY or PackageManager.MATCH_ALL
            } else {
                PackageManager.MATCH_DEFAULT_ONLY
            }
            val resolveActivities = packageManager.queryIntentActivities(shareIntent, queryFlags) +
                packageManager.queryIntentActivities(chooser, queryFlags)
            resolveActivities.map { it.activityInfo.packageName }.distinct().forEach { pkg ->
                uris.forEach { uri ->
                    try {
                        grantUriPermission(pkg, uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    } catch (_: Exception) {
                    }
                }
            }

            startActivity(chooser)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun launchFullscreenVideoForResult(
        url: String,
        title: String,
        streams: List<Pair<String, String>>,
        livingroomUrl: String,
        token: String,
        isLive: Boolean,
        ssoCookie: String,
        preferWeb: Boolean,
        zhiyunCookies: String,
        initialPositionMs: Long,
        initialStreamIndex: Int,
        initialSpeedIndex: Int,
        autoPlay: Boolean,
        result: MethodChannel.Result
    ) {
        if (url.isEmpty() && livingroomUrl.isEmpty() && streams.isEmpty()) {
            result.success(null)
            return
        }
        pendingFullscreenVideoResult?.success(null)
        pendingFullscreenVideoResult = result
        try {
            val labels = ArrayList<String>(streams.map { it.first })
            val urls = ArrayList<String>(streams.map { it.second })
            val playerIntent = Intent(this, ZhiyunPlayerActivity::class.java).apply {
                putExtra(ZhiyunPlayerActivity.EXTRA_URL, url)
                putExtra(ZhiyunPlayerActivity.EXTRA_TITLE, title)
                putExtra(ZhiyunPlayerActivity.EXTRA_LIVINGROOM_URL, livingroomUrl)
                putExtra(ZhiyunPlayerActivity.EXTRA_TOKEN, token)
                putExtra(ZhiyunPlayerActivity.EXTRA_SSO_COOKIE, ssoCookie)
                putExtra(ZhiyunPlayerActivity.EXTRA_ZHIYUN_COOKIES, zhiyunCookies)
                putExtra(ZhiyunPlayerActivity.EXTRA_IS_LIVE, isLive)
                putExtra(ZhiyunPlayerActivity.EXTRA_PREFER_WEB, preferWeb)
                putExtra(ZhiyunPlayerActivity.EXTRA_START_FULLSCREEN, true)
                putExtra(ZhiyunPlayerActivity.EXTRA_RETURN_TO_INLINE, true)
                putExtra(ZhiyunPlayerActivity.EXTRA_INITIAL_POSITION_MS, initialPositionMs)
                putExtra(ZhiyunPlayerActivity.EXTRA_INITIAL_STREAM_INDEX, initialStreamIndex)
                putExtra(ZhiyunPlayerActivity.EXTRA_INITIAL_SPEED_INDEX, initialSpeedIndex)
                putExtra(ZhiyunPlayerActivity.EXTRA_AUTO_PLAY, autoPlay)
                putStringArrayListExtra(ZhiyunPlayerActivity.EXTRA_STREAM_LABELS, labels)
                putStringArrayListExtra(ZhiyunPlayerActivity.EXTRA_STREAM_URLS, urls)
            }
            startActivityForResult(playerIntent, REQ_FULLSCREEN_VIDEO)
        } catch (e: Exception) {
            val pending = pendingFullscreenVideoResult
            pendingFullscreenVideoResult = null
            pending?.success(null)
        }
    }

    private fun showInAppVideoDialog(
        url: String,
        title: String,
        streams: List<Pair<String, String>> = emptyList(),
        livingroomUrl: String = "",
        token: String = "",
        isLive: Boolean = false,
        ssoCookie: String = "",
        preferWeb: Boolean = false,
        zhiyunCookies: String = ""
    ): Boolean {
        if (url.isEmpty() && livingroomUrl.isEmpty() && streams.isEmpty()) return false
        return try {
            val labels = ArrayList<String>(streams.map { it.first })
            val urls = ArrayList<String>(streams.map { it.second })
            val playerIntent = Intent(this, ZhiyunPlayerActivity::class.java).apply {
                putExtra(ZhiyunPlayerActivity.EXTRA_URL, url)
                putExtra(ZhiyunPlayerActivity.EXTRA_TITLE, title)
                putExtra(ZhiyunPlayerActivity.EXTRA_LIVINGROOM_URL, livingroomUrl)
                putExtra(ZhiyunPlayerActivity.EXTRA_TOKEN, token)
                putExtra(ZhiyunPlayerActivity.EXTRA_SSO_COOKIE, ssoCookie)
                putExtra(ZhiyunPlayerActivity.EXTRA_ZHIYUN_COOKIES, zhiyunCookies)
                putExtra(ZhiyunPlayerActivity.EXTRA_IS_LIVE, isLive)
                putExtra(ZhiyunPlayerActivity.EXTRA_PREFER_WEB, preferWeb)
                putStringArrayListExtra(ZhiyunPlayerActivity.EXTRA_STREAM_LABELS, labels)
                putStringArrayListExtra(ZhiyunPlayerActivity.EXTRA_STREAM_URLS, urls)
            }
            startActivity(playerIntent)
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun getOrCreateAndroidKeyStoreMasterKey(alias: String): SecretKey {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = keyStore.getKey(alias, null)
        if (existing is SecretKey) return existing

        val keyGenerator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            "AndroidKeyStore"
        )
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setKeySize(256)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }

    private fun getOrCreateVaultKey(): String? {
        return try {
            val vaultPrefs = getSharedPreferences("HelechronVaultPrefs", Context.MODE_PRIVATE)
            val prefKey = "wrapped_vault_key_v1"
            val alias = "helechron_vault_master_key"
            val masterKey = getOrCreateAndroidKeyStoreMasterKey(alias)
            val wrapped = vaultPrefs.getString(prefKey, null)
            if (!wrapped.isNullOrBlank()) {
                val parts = wrapped.split(":")
                if (parts.size == 2) {
                    val iv = Base64.decode(parts[0], Base64.NO_WRAP)
                    val cipherBytes = Base64.decode(parts[1], Base64.NO_WRAP)
                    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                    cipher.init(Cipher.DECRYPT_MODE, masterKey, GCMParameterSpec(128, iv))
                    val raw = cipher.doFinal(cipherBytes)
                    if (raw.size == 32) {
                        return Base64.encodeToString(raw, Base64.NO_WRAP)
                    }
                }
            }

            val freshKey = ByteArray(32)
            SecureRandom().nextBytes(freshKey)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, masterKey)
            val encrypted = cipher.doFinal(freshKey)
            val ivB64 = Base64.encodeToString(cipher.iv, Base64.NO_WRAP)
            val cipherB64 = Base64.encodeToString(encrypted, Base64.NO_WRAP)
            vaultPrefs.edit().putString(prefKey, "$ivB64:$cipherB64").commit()
            Base64.encodeToString(freshKey, Base64.NO_WRAP)
        } catch (_: Exception) {
            null
        }
    }
}
