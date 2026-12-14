package tw.com.tutorarthur.mamafufood

import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        DiagnosticsChannel(applicationContext).register(flutterEngine.dartExecutor.binaryMessenger)
        // 匯出這類要做很久的工作進行中,螢幕不要自動關掉。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "tw.com.tutorarthur.mamafufood/screen").setMethodCallHandler { call, result ->
            if (call.method == "keepOn") {
                if (call.arguments == true) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                result.success(null)
            } else {
                result.notImplemented()
            }
        }
    }
}
