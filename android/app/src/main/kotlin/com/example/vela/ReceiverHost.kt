package com.example.vela

import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/** Main-thread ownership of the handoff between a UI engine and the native listener. */
internal class ReceiverHost(private val app: VelaApplication) {
    private val main = Handler(Looper.getMainLooper())
    private var idle = false
    private var parking = false
    private var requested = false
    private var networkChanged = false
    private var sleeping = false
    private val release = Runnable { park() }
    var nativeOnly = false
        private set
    var releases = 0L
        private set
    var offerWakes = 0L
        private set

    private fun canRelease() = app.currentActivity == null && app.nodeReady &&
        !app.activityRequests.busy && !app.channels.busy && !ShareTransferService.busy

    fun activityChanged() {
        main.removeCallbacks(release)
        if (idle && !parking && app.engine != null && canRelease()) {
            // Coalesce Activity recreation and back-to-back offers, never poll.
            main.postDelayed(release, 10_000L)
        }
    }

    fun idleChanged(value: Boolean) {
        idle = value
        activityChanged()
    }

    fun engineRequested() {
        main.removeCallbacks(release)
        if (parking) requested = true
    }

    fun attached() {
        nativeOnly = false
        engineRequested()
    }

    fun incoming() {
        main.post {
            if (!ReceivingService.running || !ReceivingService.isEnabled(app)) return@post
            if (parking) {
                requested = true
            } else if (nativeOnly) {
                offerWakes++
                ReceivingService.wakeForOffer()
            }
        }
    }

    fun stopped() {
        // Stop even if a wake is still waiting for a new isolate to initialize.
        app.stopReceiver()
        if (nativeOnly) app.nodeReady = false
        nativeOnly = false
        activityChanged()
    }

    fun policyChanged(sleep: Boolean) {
        sleeping = sleep
        if (nativeOnly || parking) app.updateReceiver(sleeping, false)
        channel()?.invokeMethod("receivePolicyChanged", sleep)
    }

    fun networkChanged() {
        if (parking) networkChanged = true
        if (nativeOnly) app.updateReceiver(sleeping, true)
        else channel()?.invokeMethod("networkChanged", null)
    }

    private fun channel() = app.engine?.let { MethodChannel(it.dartExecutor.binaryMessenger, BACKGROUND_CHANNEL) }

    private fun park() {
        val owner = app.engine ?: return
        if (parking || !idle || !canRelease()) return
        val retain = ReceivingService.running && ReceivingService.isEnabled(app)
        parking = true
        requested = false
        networkChanged = false
        MethodChannel(owner.dartExecutor.binaryMessenger, BACKGROUND_CHANNEL).invokeMethod(
            "parkReceiver", retain,
            object : MethodChannel.Result {
                override fun success(result: Any?) { finish(owner, retain, result == true) }
                override fun error(code: String, message: String?, details: Any?) {
                    Log.w("Vela", "Could not hand off receiver: $code")
                    finish(owner, retain, false)
                }
                override fun notImplemented() { finish(owner, retain, false) }
            },
        )
    }

    private fun finish(owner: FlutterEngine, retained: Boolean, prepared: Boolean) {
        parking = false
        if (app.engine !== owner) return
        if (!prepared) {
            activityChanged()
            return
        }
        idle = false
        val service = ReceivingService.running && ReceivingService.isEnabled(app)
        if (retained && !service) app.stopReceiver()
        if (retained && service) app.updateReceiver(sleeping, networkChanged)
        if (requested || !canRelease() || (service && !retained)) {
            // An Activity, share or offer arrived while Dart was draining. It
            // already owns this engine. Reattach here, never create a second one.
            channel()?.invokeMethod("resumeReceiver", null)
            return
        }
        nativeOnly = retained && service
        app.nodeReady = nativeOnly
        app.releaseEngine(owner)
        releases++
    }
}
