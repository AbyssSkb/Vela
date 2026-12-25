package com.example.vela

import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import java.io.FileDescriptor
import java.io.PrintWriter

internal enum class ReceivePower { IDLE, SLEEP, HOLD_LOCK }

internal enum class ReceiveMode(val id: String) {
    SAVER("saver"),
    BALANCED("balanced"),
    CONTINUOUS("continuous");

    fun power(enabled: Boolean, interactive: Boolean, receiving: Boolean, hasPeers: Boolean) =
        when {
            !enabled -> ReceivePower.IDLE
            receiving -> ReceivePower.HOLD_LOCK
            interactive -> ReceivePower.IDLE
            this == SAVER -> ReceivePower.SLEEP
            this == CONTINUOUS && hasPeers -> ReceivePower.HOLD_LOCK
            else -> ReceivePower.IDLE
        }

    companion object {
        fun fromId(id: String?): ReceiveMode? = entries.firstOrNull { it.id == id }
    }
}

internal class ReceivingWakeTime {
    private var heldSince = -1L
    private var completed = 0L

    fun acquired(now: Long) {
        heldSince = now
    }

    fun released(now: Long) {
        completed = total(now)
        heldSince = -1L
    }

    fun total(now: Long): Long = completed + if (heldSince < 0) 0L else now - heldSince
}

class ReceivingService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var hasPeers = false
    private val screenState = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = refreshPower(context)
    }
    private val handler = Handler(Looper.getMainLooper())
    private var engineRetryDelay = 1000L
    private val retryEngine = Runnable { startEngine() }
    private var message: String? = null
    private var readyMessage: String? = null

    companion object {
        const val CHANNEL = "receiving_service"
        const val OFFERS = "incoming_offers"
        const val SERVICE_ID = 31
        const val OFFER_ID = 32
        private const val ENABLED_KEY = "flutter.background_receive_default"
        private const val MODE_KEY = "flutter.background_receive_mode_default"
        @Volatile var running = false
            private set
        private var active: ReceivingService? = null
        // Main-thread only. The counter survives stopping and restarting the service.
        private val wakeTime = ReceivingWakeTime()
        internal val wakeLockMs: Long get() = wakeTime.total(SystemClock.elapsedRealtime())
        private var sleeping: Boolean? = null
        private var receiving = false

        // Dart brackets the whole accepted transfer, including publication to storage.
        internal fun receiveActive(context: Context, value: Boolean) {
            receiving = value
            refreshPower(context)
        }

        internal fun peersPublished(hasPeers: Boolean) {
            active?.let {
                if (it.hasPeers != hasPeers) {
                    it.hasPeers = hasPeers
                    refreshPower(it)
                }
            }
        }

        fun isEnabled(context: Context): Boolean =
            preferences(context).getBoolean(ENABLED_KEY, true)

        internal fun receiveMode(context: Context): ReceiveMode =
            ReceiveMode.fromId(preferences(context).getString(MODE_KEY, null)) ?: ReceiveMode.BALANCED

        internal fun policy(enabled: Boolean, mode: ReceiveMode, interactive: Boolean): ReceivePower =
            mode.power(enabled, interactive, receiving, active?.hasPeers == true)

        private fun refreshPower(context: Context) {
            val interactive = context.getSystemService(PowerManager::class.java).isInteractive
            val power = policy(isEnabled(context), receiveMode(context), interactive)
            active?.setWakeLock(running && power == ReceivePower.HOLD_LOCK)
            val sleep = power == ReceivePower.SLEEP
            if (sleeping == sleep) return
            sleeping = sleep
            (context.applicationContext as VelaApplication).receiver.policyChanged(sleep)
        }

        internal fun changeMode(context: Context, value: String?) {
            val mode = requireNotNull(ReceiveMode.fromId(value)) { "Invalid receiving mode" }
            val prefs = preferences(context)
            val previous = prefs.getString(MODE_KEY, null)
            if (previous == mode.id) return
            try {
                check(prefs.edit().putString(MODE_KEY, mode.id).commit()) {
                    "Could not save background receiving mode"
                }
                refreshPower(context)
            } catch (error: RuntimeException) {
                // Failed commits can still update the in-memory preferences.
                if (!prefs.edit().putString(MODE_KEY, previous).commit()) {
                    error.addSuppressed(IllegalStateException("Could not restore background receiving mode"))
                }
                refreshPower(context)
                throw error
            }
        }

        // Both settings and Quick Settings call this on the main thread.
        fun changeEnabled(context: Context, enabled: Boolean, message: String? = null) {
            val prefs = preferences(context)
            val previous = isEnabled(context)
            try {
                check(prefs.edit().putBoolean(ENABLED_KEY, enabled).commit()) {
                    "Could not save background reception preference"
                }
                val service = Intent(context, ReceivingService::class.java).putExtra("message", message)
                if (enabled) ContextCompat.startForegroundService(context, service)
                else context.stopService(service)
            } catch (error: RuntimeException) {
                if (!prefs.edit().putBoolean(ENABLED_KEY, previous).commit()) {
                    error.addSuppressed(IllegalStateException("Could not restore background reception preference"))
                }
                throw error
            } finally {
                ReceivingTileService.refresh()
            }
            refreshPower(context)
        }

        private fun preferences(context: Context) =
            context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)

        fun ready(app: VelaApplication): Boolean =
            running && app.nodeReady && !app.networkBlocked

        internal fun wakeForOffer() {
            active?.startEngine()
        }

        fun markStarting() {
            active?.updateStatus(R.string.background_starting)
        }

        fun markReady(message: String?) {
            active?.let {
                if (message != null) it.readyMessage = message
                it.updateStatus(R.string.background_ready)
            }
        }

        fun markFailed() {
            active?.updateStatus(R.string.background_failed)
        }

        fun networkChanged(app: VelaApplication) {
            if (app.nodeReady) markReady(null)
        }
    }

    override fun onCreate() {
        super.onCreate()
        NotificationChannels.ensure(this)
        hasPeers = hasPublishedShareTargets(this)
        ContextCompat.registerReceiver(this, screenState, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
        }, ContextCompat.RECEIVER_NOT_EXPORTED)
        active = this
    }

    private fun startEngine() {
        try {
            (application as VelaApplication).startHeadlessEngine()
            engineRetryDelay = 1000L
        } catch (e: Exception) {
            android.util.Log.e("Vela", "Could not start background engine; retrying", e)
            (application as VelaApplication).nodeReady = false
            markFailed()
            handler.removeCallbacks(retryEngine)
            handler.postDelayed(retryEngine, engineRetryDelay)
            engineRetryDelay = (engineRetryDelay * 2).coerceAtMost(60000L)
        }
    }

    private fun updateStatus(status: Int) {
        val app = application as VelaApplication
        val display = when {
            app.networkBlocked && status == R.string.background_ready ->
                getString(R.string.background_network_blocked)
            status == R.string.background_ready ->
                readyMessage ?: getString(R.string.background_ready)
            else -> getString(status)
        }
        if (message != display) {
            showForeground(display)
            message = display
        }
        ReceivingTileService.refresh()
    }

    private fun showForeground(message: String) {
        val pending =
            PendingIntent.getActivity(
                this,
                0,
                Intent(this, MainActivity::class.java)
                    .addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP or
                            Intent.FLAG_ACTIVITY_CLEAR_TOP
                    ),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        val notification: Notification =
            NotificationCompat.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_vela)
                .setContentTitle(message)
                .setShowWhen(false)
                .setOnlyAlertOnce(true)
                .setContentIntent(pending)
                .setOngoing(true)
                .build()
        startForeground(SERVICE_ID, notification)
    }

    private fun setWakeLock(hold: Boolean) {
        if (!hold) {
            wakeLock?.let {
                if (it.isHeld) {
                    it.release()
                    wakeTime.released(SystemClock.elapsedRealtime())
                }
            }
            return
        }
        val lock = wakeLock ?: getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$packageName:receiving")
            .also { wakeLock = it }
        if (!lock.isHeld) {
            lock.acquire()
            wakeTime.acquired(SystemClock.elapsedRealtime())
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!isEnabled(this)) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        val application = application as VelaApplication
        intent?.getStringExtra("message")?.let { readyMessage = it }
        running = true
        if (application.nodeReady) markReady(null) else markStarting()
        refreshPower(this)
        handler.removeCallbacks(retryEngine)
        if (!application.receiver.nativeOnly) startEngine()
        return START_STICKY
    }

    override fun onDestroy() {
        handler.removeCallbacks(retryEngine)
        unregisterReceiver(screenState)
        if (active === this) active = null
        running = false
        (application as VelaApplication).receiver.stopped()
        setWakeLock(false)
        stopForeground(STOP_FOREGROUND_REMOVE)
        ReceivingTileService.refresh()
        super.onDestroy()
    }

    override fun dump(fd: FileDescriptor, writer: PrintWriter, args: Array<out String>) {
        val app = application as VelaApplication
        writer.println("nativeOnly=${app.receiver.nativeOnly} engine=${app.engine != null} ready=${app.nodeReady}")
        writer.println("engineReleases=${app.receiver.releases} offerWakes=${app.receiver.offerWakes}")
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
