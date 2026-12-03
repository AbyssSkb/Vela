package com.example.vela

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon
import android.os.Build
import android.os.PersistableBundle
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

internal enum class ShareDeviceType(val wire: String, val label: Int, val icon: Int) {
    PHONE("mobile", R.string.share_type_phone, R.drawable.ic_transfer_phone),
    TABLET("tablet", R.string.share_type_tablet, R.drawable.ic_share_tablet),
    COMPUTER("desktop", R.string.share_type_computer, R.drawable.ic_transfer_computer),
    OTHER("other", R.string.share_type_other, R.drawable.ic_share_device);

    companion object {
        fun fromWire(value: String?) = entries.firstOrNull { it.wire == value } ?: OTHER
    }
}

internal data class ShareDevice(
    val peer: String, val name: String, val shortcut: String, val type: ShareDeviceType
)

private fun shareTargets(context: Context) =
    context.getSharedPreferences("share_targets", Context.MODE_PRIVATE)

// Available before the headless Dart node has reloaded its pairing state.
internal fun hasPublishedShareTargets(context: Context): Boolean =
    shareTargets(context).getString("devices", "[]") != "[]"

internal fun shareDevices(context: Context): List<ShareDevice> =
    runCatching {
        val stored = JSONArray(shareTargets(context).getString("devices", "[]"))
        List(stored.length()) { index ->
            val device = stored.getJSONObject(index)
            ShareDevice(device.getString("peer"), device.getString("name"), device.getString("shortcut"),
                ShareDeviceType.fromWire(device.optString("type")))
        }
    }.getOrDefault(emptyList())

internal fun updatedShareDevices(
    metadata: Map<String, Map<String, String?>>, previous: List<ShareDevice>
): List<ShareDevice> {
    val shortcutsByPeer = previous.associate { it.peer to it.shortcut }
    return metadata.mapNotNull { (peer, fields) ->
        val name = fields["name"]
        if (!shareDeviceId.matches(peer) || name.isNullOrBlank()) return@mapNotNull null
        // Exported direct-share intents must use an unguessable shortcut, not a public peer ID.
        ShareDevice(peer, name, shortcutsByPeer[peer] ?: UUID.randomUUID().toString(),
            ShareDeviceType.fromWire(fields["type"]))
    }
}

internal fun publishShareShortcuts(context: Context, metadata: Map<String, Map<String, String?>>) {
    val previous = shareDevices(context)
    val devices = updatedShareDevices(metadata, previous)
    if (devices != previous) {
        val stored = JSONArray()
        devices.forEach {
            stored.put(JSONObject().put("peer", it.peer).put("name", it.name)
                .put("shortcut", it.shortcut).put("type", it.type.wire))
        }
        shareTargets(context).edit().putString("devices", stored.toString()).apply()
    }
    ReceivingService.peersPublished(devices.isNotEmpty())
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
    val manager = context.getSystemService(ShortcutManager::class.java)
    val targets = devices.take(manager.maxShortcutCountPerActivity)
    val current = manager.dynamicShortcuts.sortedBy { it.rank }
    if (current.size == targets.size && targets.indices.all { index ->
        val target = targets[index]
        val published = current[index]
        published.id == target.shortcut && published.shortLabel.toString() == target.name &&
            published.extras?.getString("type") == target.type.wire
    }) return

    val ids = targets.map { it.shortcut }.toSet()
    manager.removeDynamicShortcuts(current.map { it.id }.filterNot(ids::contains))
    if (targets.isEmpty()) return

    val activity = ComponentName(context, MainActivity::class.java)
    val shortcuts = targets.mapIndexed { rank, device ->
        ShortcutInfo.Builder(context, device.shortcut)
            .setActivity(activity)
            .setShortLabel(device.name)
            .setRank(rank)
            .setCategories(setOf("com.example.vela.SHARE_DEVICE"))
            .setExtras(PersistableBundle().apply { putString("type", device.type.wire) })
            .setIcon(Icon.createWithResource(context, device.type.icon))
            .setIntent(Intent(Intent.ACTION_MAIN).setComponent(activity))
            .build()
    }
    check(manager.setDynamicShortcuts(shortcuts)) { "Sharing shortcuts are temporarily rate limited" }
}
