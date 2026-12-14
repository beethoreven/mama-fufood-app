package tw.com.tutorarthur.mamafufood

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 匯出、匯入、下載或上傳很多照片時,讓 App 切到背景後還能繼續做:沒有它的話,手機很快就會停掉 App 的網路,
 * 或整個暫停。它自己不做任何工作,只負責掛著 Android 規定要有的那則通知。
 */
class WorkService : Service() {
    private var lock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            startForeground(ID, notice(this, intent?.getStringExtra(TEXT) ?: ""), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } catch (e: Exception) {
            // 例如今天的 6 小時額度用完了:工作照樣進行,手機什麼時候停住它就什麼時候停。
            Log.w("MamaFufood", "work service refused: ${e.javaClass.simpleName}")
            stopSelf()
            return START_NOT_STICKY
        }
        here = this
        if (!wanted) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (lock == null) {
            // 螢幕可能被使用者關掉,處理器不要跟著睡。
            lock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mamafufood:work")
                .apply { acquire(LONGEST_MS) }
        }
        return START_NOT_STICKY
    }

    /** 從最近使用滑掉:工作已經跟著畫面一起結束了。 */
    override fun onTaskRemoved(rootIntent: Intent?) = stopSelf()

    /** Android 15 起這種服務一天最多 6 小時;時間到了還不停,系統會關掉整個 App。 */
    override fun onTimeout(startId: Int, fgsType: Int) = stopSelf()

    override fun onDestroy() {
        lock?.let { if (it.isHeld) it.release() }
        lock = null
        here = null
        super.onDestroy()
    }

    companion object {
        private const val ID = 1
        private const val CHANNEL = "work"
        private const val TEXT = "text"
        private const val LONGEST_MS = 6 * 60 * 60 * 1000L

        // ★ 服務被要求啟動、還沒掛上通知就被停掉的話,Android 會關掉整個 App。所以工作一開始就結束時不去停它,
        //   由它啟動後自己看 wanted 決定。兩個都只在主執行緒上用。
        private var wanted = false
        private var here: WorkService? = null

        private fun notice(context: Context, text: String): Notification {
            context.getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, "進行中的工作", NotificationManager.IMPORTANCE_LOW)
                    .apply { description = "匯出、匯入、下載或上傳很多照片時顯示，讓手機不要中途暫停" })
            val open = PendingIntent.getActivity(
                context, 0,
                Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            return Notification.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_work)
                .setContentTitle("媽媽記副食品")
                .setContentText(text)
                .setContentIntent(open)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setCategory(Notification.CATEGORY_PROGRESS)
                .build()
        }

        /** 工作做完了,或跟著畫面的引擎一起沒了:不停掉的話,服務會白白讓手機醒著好幾個小時。 */
        fun stop() {
            wanted = false
            here?.stopSelf()
        }

        fun register(context: Context, messenger: BinaryMessenger) {
            MethodChannel(messenger, "tw.com.tutorarthur.mamafufood/work").setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "show" -> {
                            context.startForegroundService(
                                Intent(context, WorkService::class.java).putExtra(TEXT, call.arguments as String))
                            wanted = true
                        }
                        "update" -> if (here != null) context.getSystemService(NotificationManager::class.java)
                            .notify(ID, notice(context, call.arguments as String))
                        "stop" -> stop()
                        else -> return@setMethodCallHandler result.notImplemented()
                    }
                    result.success(null)
                } catch (e: Exception) {
                    // 例如 App 已經在背景,不能再啟動服務。
                    result.error("work_failed", e.javaClass.simpleName, null)
                }
            }
        }
    }
}
