package com.example.vela

import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/** Pending system dialogs outlive the Activity but not the shared Flutter engine. */
internal class ActivityRequests {
    val executor = Executors.newSingleThreadExecutor()
    var pendingExport: Pair<File, MethodChannel.Result>? = null
    var exportPreparing: MethodChannel.Result? = null
    var pendingDirectory: MethodChannel.Result? = null
    var pendingFolderPick: MethodChannel.Result? = null
    var pendingSave: Pair<List<String>, MethodChannel.Result>? = null
    var saveCancelled = false
    var pendingMedia: MethodChannel.Result? = null

    fun takeExport() = pendingExport.also { pendingExport = null }
    fun takeDirectory() = pendingDirectory.also { pendingDirectory = null }
    fun takeFolderPick() = pendingFolderPick.also { pendingFolderPick = null }
    fun takeSave() = pendingSave.also { pendingSave = null }

    fun finishPreparation(result: MethodChannel.Result): Boolean {
        if (exportPreparing !== result) return false
        exportPreparing = null
        return true
    }
    fun takeMedia() = pendingMedia.also { pendingMedia = null }

    fun finishHost() {
        takeFolderPick()?.success(null)
        takeMedia()?.success(emptyList<String>())
        takeDirectory()?.success(false)
        takeSave()?.second?.error("cancelled", "Activity closed", null)
        takeExport()?.let { (file, result) ->
            file.parentFile?.deleteRecursively()
            result.success(false)
        }
        val preparing = exportPreparing
        exportPreparing = null
        preparing?.success(false)
    }
}
