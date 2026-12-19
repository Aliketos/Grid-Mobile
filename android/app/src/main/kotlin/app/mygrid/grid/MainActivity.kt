package app.mygrid.grid

import android.content.pm.ApplicationInfo
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterActivity() {
    // Must match AppLifecycleChannel.channelName on the Dart side.
    private val lifecycleChannel = "app.mygrid.grid/lifecycle"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            lifecycleChannel,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                // Send the task to the background instead of finishing the
                // Activity. Finishing tears down the Flutter engine and stops
                // the location foreground service (GH #302); moveTaskToBack
                // keeps the service alive, matching Home-button behaviour.
                "moveTaskToBack" -> result.success(moveTaskToBack(true))
                // DEBUG + EMULATOR ONLY: lets the Dart side show the
                // "Force moving" testing switch. Always false in release
                // builds and on real phones. See emulator_motion_override.dart.
                "isDebugEmulator" -> result.success(isDebuggable() && isEmulator())
                else -> result.notImplemented()
            }
        }
    }

    private fun isDebuggable(): Boolean =
        (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    // Standard Android emulator signatures (Google's "ranchu"/"goldfish"
    // virtual hardware and sdk_gphone system images).
    private fun isEmulator(): Boolean =
        Build.HARDWARE.contains("ranchu") ||
            Build.HARDWARE.contains("goldfish") ||
            Build.PRODUCT.contains("sdk_gphone") ||
            Build.MODEL.contains("sdk_gphone") ||
            Build.FINGERPRINT.startsWith("generic")
}
