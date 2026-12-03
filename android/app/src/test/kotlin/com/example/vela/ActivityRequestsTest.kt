package com.example.vela

import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class ActivityRequestsTest {
    @get:Rule val temporary = TemporaryFolder()

    private class Reply : MethodChannel.Result {
        val replies = mutableListOf<Any?>()
        override fun success(result: Any?) { replies.add(result) }
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            replies.add(errorCode)
        }
        override fun notImplemented() { error("unexpected", null, null) }
    }

    @Test
    fun finishingHostCompletesEveryPendingDialogAndRemovesExportSnapshot() {
        val requests = ActivityRequests()
        val media = Reply()
        val folder = Reply()
        val directory = Reply()
        val save = Reply()
        val export = Reply()
        val notifications = Reply()
        val snapshot = File(temporary.newFolder(), "export.txt").apply { writeText("copy") }
        requests.pendingMedia = media
        requests.pendingFolderPick = folder
        requests.pendingDirectory = directory
        requests.pendingSave = listOf("received.txt") to save
        requests.pendingExport = snapshot to export
        requests.beginNotifications(notifications)

        requests.finishHost()
        requests.finishHost()
        requests.finishNotifications(true)

        assertEquals(listOf(emptyList<String>()), media.replies)
        assertEquals(listOf(null), folder.replies)
        assertEquals(listOf(false), directory.replies)
        assertEquals(listOf("cancelled"), save.replies)
        assertEquals(listOf(false), export.replies)
        assertEquals(listOf(false), notifications.replies)
        assertFalse(snapshot.parentFile!!.exists())
        assertNull(requests.takeMedia())
        assertNull(requests.takeFolderPick())
        assertNull(requests.takeDirectory())
        assertNull(requests.takeSave())
        assertNull(requests.takeExport())
    }

    @Test
    fun repeatedNotificationTapSharesOneDialogAndBothReceiveItsDecision() {
        val requests = ActivityRequests()
        for (granted in listOf(false, true)) {
            val first = Reply()
            val repeat = Reply()
            assertTrue(requests.beginNotifications(first))
            assertFalse(requests.beginNotifications(repeat))
            assertTrue(first.replies.isEmpty())
            assertTrue(repeat.replies.isEmpty())

            requests.finishNotifications(granted)
            requests.finishHost()

            assertEquals(listOf(granted), first.replies)
            assertEquals(listOf(granted), repeat.replies)
        }
    }

    @Test
    fun lateExportPreparationCannotConsumeAnotherRequest() {
        val requests = ActivityRequests()
        val original = Reply()
        val replacement = Reply()
        requests.exportPreparing = original
        requests.finishHost()
        requests.exportPreparing = replacement

        assertFalse(requests.finishPreparation(original))
        assertTrue(requests.finishPreparation(replacement))
        assertFalse(requests.finishPreparation(replacement))
        assertEquals(listOf(false), original.replies)
        assertTrue(replacement.replies.isEmpty())
    }
}
