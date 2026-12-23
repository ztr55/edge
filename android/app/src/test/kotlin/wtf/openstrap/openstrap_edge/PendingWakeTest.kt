package wtf.openstrap.openstrap_edge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The hand-over between [WearableSyncWorker] and Dart. An engine that is
 * already running may both be nudged and ask on its own; the sync must run
 * once, and the worker must always be released.
 */
class PendingWakeTest {
    @Test
    fun nothingToTakeWithoutAWake() = assertFalse(PendingWake().take())

    @Test
    fun aWakeIsTakenOnceAndReleasesTheWorker() {
        val wake = PendingWake()
        val latch = wake.begin()
        assertTrue(wake.take())
        assertFalse(wake.take())
        assertEquals(1L, latch.count)
        wake.finish()
        assertEquals(0L, latch.count)
        assertFalse(wake.take())
    }

    @Test
    fun aNewWakeCanBeTakenAgain() {
        val wake = PendingWake()
        wake.begin()
        wake.take()
        wake.finish()
        wake.begin()
        assertTrue(wake.take())
    }
}
