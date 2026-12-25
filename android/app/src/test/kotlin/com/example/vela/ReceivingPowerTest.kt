package com.example.vela

import org.junit.Assert.assertEquals
import org.junit.Test

class ReceivingPowerTest {
    private fun ReceiveMode.waiting(paired: Boolean, interactive: Boolean = false) =
        power(enabled = true, interactive = interactive, receiving = false, hasPeers = paired)

    @Test
    fun onlyContinuousHoldsWhileWaitingForPairedDevicesWithScreenOff() {
        assertEquals(ReceivePower.IDLE, ReceiveMode.CONTINUOUS.waiting(paired = false))
        assertEquals(ReceivePower.HOLD_LOCK, ReceiveMode.CONTINUOUS.waiting(paired = true))
        for (paired in listOf(false, true)) {
            assertEquals(ReceivePower.IDLE, ReceiveMode.BALANCED.waiting(paired))
            assertEquals(ReceivePower.SLEEP, ReceiveMode.SAVER.waiting(paired))
            for (mode in ReceiveMode.entries) {
                assertEquals(ReceivePower.IDLE, mode.waiting(paired, interactive = true))
            }
        }
    }

    @Test
    fun receivingThroughSaveOverridesSleepEvenAfterUnpairing() {
        for (mode in ReceiveMode.entries) {
            for (interactive in listOf(false, true)) {
                for (paired in listOf(false, true)) {
                    assertEquals(
                        ReceivePower.HOLD_LOCK,
                        mode.power(
                            enabled = true, interactive = interactive, receiving = true, hasPeers = paired,
                        ),
                    )
                }
            }
        }
    }

    @Test
    fun disablingBackgroundReceivingOverridesBothSleepAndWakeLock() {
        for (mode in ReceiveMode.entries) {
            for (receiving in listOf(false, true)) {
                assertEquals(
                    ReceivePower.IDLE,
                    mode.power(
                        enabled = false, interactive = false, receiving = receiving, hasPeers = true,
                    ),
                )
            }
        }
    }

    @Test
    fun wakeTimeIncludesCurrentIntervalButNotGapsOrRepeatedReads() {
        val time = ReceivingWakeTime()
        time.acquired(100)
        assertEquals(50L, time.total(150))
        assertEquals(60L, time.total(160))
        time.released(180)
        assertEquals(80L, time.total(300))
        time.acquired(450)
        assertEquals(105L, time.total(475))
        time.released(500)
        assertEquals(130L, time.total(900))
    }
}
