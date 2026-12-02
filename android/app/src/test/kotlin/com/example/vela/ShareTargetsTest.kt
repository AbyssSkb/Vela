package com.example.vela

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

class ShareTargetsTest {
    @Test
    fun renameAndReorderPreserveDirectShareDestinationsEvenWithMatchingNames() {
        val a = "a".repeat(64)
        val b = "b".repeat(64)
        val old = updatedShareDevices(mapOf(a to mapOf("name" to "Before"), b to mapOf("name" to "Desk")), emptyList())
        assertEquals(ShareDeviceType.OTHER, old.first().type)
        assertNotEquals(a, old.first().shortcut)
        assertNotEquals(old.first().shortcut, old.last().shortcut)
        val next = updatedShareDevices(mapOf(
            b to mapOf("name" to "Desk", "type" to "desktop"),
            a to mapOf("name" to "Desk", "type" to "tablet")
        ), old)
        assertEquals(listOf(old.last().copy(type = ShareDeviceType.COMPUTER),
            old.first().copy(name = "Desk", type = ShareDeviceType.TABLET)), next)
    }

    @Test
    fun missingOrUnrecognizedMetadataNeverMasqueradesAsAPhone() {
        assertEquals(ShareDeviceType.OTHER, ShareDeviceType.fromWire(""))
        assertEquals(ShareDeviceType.OTHER, ShareDeviceType.fromWire("future-device"))
        assertEquals(ShareDeviceType.PHONE, ShareDeviceType.fromWire("mobile"))
    }
}
