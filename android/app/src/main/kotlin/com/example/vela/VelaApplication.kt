package com.example.vela

import android.app.Application
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import androidx.annotation.Keep
import java.lang.ref.WeakReference
import java.util.concurrent.atomic.AtomicLong

class VelaApplication : Application() {
    private external fun initializeIroh(context: android.content.Context)
    external fun updateReceiver(sleeping: Boolean, networkChanged: Boolean)
    external fun stopReceiver()

    internal val receiver = ReceiverHost(this)

    @Keep
    fun onIncomingRequest() = receiver.incoming()

    private val callbackCount = AtomicLong()
    val networkCallbacks: Long get() = callbackCount.get()

    var engine: FlutterEngine? = null
        private set
    var nodeReady: Boolean = false
    var networkBlocked: Boolean = false
        private set
    private var activity: WeakReference<MainActivity>? = null
    val channels by lazy { AppChannels(this) }
    internal val activityRequests = ActivityRequests()
    val currentActivity: MainActivity? get() = activity?.get()

    fun getOrCreateEngine(): FlutterEngine {
        receiver.engineRequested()
        engine?.let { return it }
        val created = FlutterEngine(this)
        try {
            channels.install(created)
        } catch (e: Exception) {
            created.destroy()
            throw e
        }
        engine = created
        receiver.attached()
        return created
    }

    internal fun releaseEngine(owner: FlutterEngine) {
        check(engine === owner && currentActivity == null)
        channels.releaseEngine()
        engine = null
        owner.destroy()
    }

    fun attachActivity(value: MainActivity) {
        receiver.engineRequested()
        activity = WeakReference(value)
    }

    fun detachActivity(value: MainActivity) {
        if (activity?.get() !== value) return
        activity = null
        receiver.activityChanged()
        engine?.let {
            if (ReceivingService.running && !it.dartExecutor.isExecutingDart) startHeadlessEngine()
        }
    }

    fun startHeadlessEngine() {
        val existing = engine
        if (existing?.dartExecutor?.isExecutingDart == true || activity?.get() != null) {
            if (ShareTransferService.busy) receiver.engineRequested()
            return
        }
        val created = getOrCreateEngine()
        try {
            created.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        } catch (e: Exception) {
            channels.releaseEngine()
            engine = null
            created.destroy()
            throw e
        }
    }

    override fun onCreate() {
        super.onCreate()
        System.loadLibrary("rust_lib_vela")
        initializeIroh(applicationContext)
        val handler = Handler(Looper.getMainLooper())
        val coalescer =
            NetworkChangeCoalescer({ task, delay -> handler.postDelayed(task, delay) }) {
                receiver.networkChanged()
            }
        fun changed() {
            handler.post { coalescer.changed() }
        }
        val callback =
            object : ConnectivityManager.NetworkCallback() {
                private val links = mutableMapOf<Network, LinkProperties>()

                override fun onAvailable(network: Network) {
                    callbackCount.incrementAndGet()
                    changed()
                }

                override fun onLost(network: Network) {
                    callbackCount.incrementAndGet()
                    links.remove(network)
                    changed()
                }

                override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                    callbackCount.incrementAndGet()
                    if (links.put(network, properties) != properties) changed()
                }
            }
        val request =
            NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build()
        val connectivity = getSystemService(ConnectivityManager::class.java)
        connectivity.registerNetworkCallback(request, callback)
        connectivity.registerDefaultNetworkCallback(
            object : ConnectivityManager.NetworkCallback() {
                private var current: Network? = null
                private var routeState: List<Boolean>? = null

                private fun setBlocked(blocked: Boolean) {
                    handler.post {
                        if (networkBlocked == blocked) return@post
                        networkBlocked = blocked
                        ReceivingService.networkChanged(this@VelaApplication)
                    }
                }

                override fun onAvailable(network: Network) {
                    callbackCount.incrementAndGet()
                    if (current != network) {
                        current = network
                        routeState = null
                        setBlocked(false)
                        changed()
                    }
                }

                override fun onLost(network: Network) {
                    callbackCount.incrementAndGet()
                    if (current == network) {
                        current = null
                        routeState = null
                        setBlocked(false)
                        changed()
                    }
                }

                override fun onBlockedStatusChanged(network: Network, blocked: Boolean) {
                    callbackCount.incrementAndGet()
                    if (current != network) return
                    setBlocked(blocked)
                    if (!blocked) changed()
                }

                override fun onCapabilitiesChanged(
                    network: Network,
                    capabilities: NetworkCapabilities,
                ) {
                    callbackCount.incrementAndGet()
                    if (current != network) return
                    val currentState =
                        listOf(
                                NetworkCapabilities.TRANSPORT_WIFI,
                                NetworkCapabilities.TRANSPORT_CELLULAR,
                                NetworkCapabilities.TRANSPORT_ETHERNET,
                                NetworkCapabilities.TRANSPORT_VPN,
                                NetworkCapabilities.TRANSPORT_BLUETOOTH,
                            )
                            .map { capabilities.hasTransport(it) } +
                            listOf(
                                    NetworkCapabilities.NET_CAPABILITY_INTERNET,
                                    NetworkCapabilities.NET_CAPABILITY_VALIDATED,
                                    NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED,
                                )
                                .map { capabilities.hasCapability(it) }
                    if (routeState != null && routeState != currentState) changed()
                    routeState = currentState
                }
            }
        )
    }
}
