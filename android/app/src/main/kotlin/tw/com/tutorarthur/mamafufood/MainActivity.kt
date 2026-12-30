package tw.com.tutorarthur.mamafufood

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        DiagnosticsChannel(applicationContext).register(flutterEngine.dartExecutor.binaryMessenger)
        AlbumChannel(applicationContext).register(flutterEngine.dartExecutor.binaryMessenger)
        WorkService.register(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        // 匯出這類要做很久的工作進行中,螢幕不要自動關掉。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tw.com.tutorarthur.mamafufood/screen").setMethodCallHandler { call, result ->
            if (call.method == "keepOn") {
                if (call.arguments == true) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    askForNotice()
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
                result.success(null)
            } else {
                result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        WorkService.stop()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    /** 進行中的通知要使用者允許才看得到(不允許的話工作照樣做)。拒絕兩次之後系統就不再問。 */
    private fun askForNotice() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) return
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTICE_REQUEST)
    }

    private companion object {
        const val NOTICE_REQUEST = 7301
    }
}
