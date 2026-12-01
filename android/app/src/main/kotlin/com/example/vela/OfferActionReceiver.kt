package com.example.vela

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.widget.Toast
import androidx.core.app.NotificationManagerCompat
import io.flutter.plugin.common.MethodChannel

class OfferActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getStringExtra("id") ?: return
        val cancelling = intent.action == "com.example.vela.CANCEL_TRANSFER"
        val engine = (context.applicationContext as VelaApplication).engine
        if (engine == null) {
            if (!cancelling) {
                NotificationManagerCompat.from(context).cancel(ReceivingService.OFFER_ID)
                expired(context)
            }
            return
        }
        val background = MethodChannel(engine.dartExecutor.binaryMessenger, BACKGROUND_CHANNEL)
        if (cancelling) {
            background.invokeMethod("cancelTransfer", id)
        } else {
            val accepted = intent.getBooleanExtra("accepted", false)
            background.invokeMethod(
                "offerDecision",
                mapOf("id" to id, "accepted" to accepted),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        if (result != true) expired(context)
                    }
                    override fun error(code: String, message: String?, details: Any?) = expired(context)
                    override fun notImplemented() = expired(context)
                },
            )
        }
    }

    private fun expired(context: Context) {
        Toast.makeText(context, R.string.incoming_request_expired, Toast.LENGTH_SHORT).show()
    }
}
