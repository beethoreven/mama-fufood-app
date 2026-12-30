package tw.com.tutorarthur.mamafufood

import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.system.ErrnoException
import android.system.OsConstants
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.FileInputStream
import java.io.FileNotFoundException
import java.io.IOException
import java.util.concurrent.Executors

/**
 * 把 App 自己的一個檔案複製一份到手機相簿,放在跟 App 同名的相簿(Pictures/媽媽記副食品)。
 *
 * - Android 10 起,把檔案加進相簿不用任何權限(minSdk 是 30),App 也看不到相簿裡的其他東西。
 * - 複製出去的那一份是使用者的:App 不會刪它,移除 App 之後也還在。
 * - 整個檔案寫完之前先藏著(IS_PENDING):寫到一半失敗,相簿裡不會出現半張照片。
 */
class AlbumChannel(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "tw.com.tutorarthur.mamafufood/album").setMethodCallHandler { call, result ->
            if (call.method != "save") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val path = call.argument<String>("path")!!
            val name = call.argument<String>("name")!!
            val mime = call.argument<String>("mime")!!
            background.execute {
                val problem = try {
                    save(path, name, mime)
                    null
                } catch (e: Throwable) {
                    e
                }
                main.post {
                    if (problem == null) result.success(null)
                    else result.error(codeOf(problem), problem.javaClass.simpleName, null)
                }
            }
        }
    }

    private fun save(path: String, name: String, mime: String) {
        // 最先打開檔案:同步隨時可能刪掉或搬走它,已經打開的還是讀得完。
        FileInputStream(path).use { from ->
            val files = context.contentResolver
            val album = if (mime.startsWith("video/")) MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            else MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val entry = files.insert(album, ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/$ALBUM")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }) ?: throw IOException("no entry")
            try {
                (files.openOutputStream(entry) ?: throw IOException("no stream")).use { from.copyTo(it, 64 * 1024) }
                files.update(entry, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
            } catch (e: Throwable) {
                runCatching { files.delete(entry, null, null) }
                throw e
            }
        }
    }

    private fun codeOf(e: Throwable): String = when {
        e is FileNotFoundException -> "gone"
        (e.cause as? ErrnoException)?.errno == OsConstants.ENOSPC -> "no_room"
        else -> "save_failed"
    }

    private companion object {
        const val ALBUM = "媽媽記副食品"

        /** 一次複製一個,不在主執行緒做。 */
        val background = Executors.newSingleThreadExecutor()
    }
}
