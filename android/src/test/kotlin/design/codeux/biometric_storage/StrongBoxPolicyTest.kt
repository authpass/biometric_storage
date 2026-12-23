package design.codeux.biometric_storage

import java.io.IOException
import java.security.InvalidKeyException
import java.security.ProviderException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * Covers [createKeyWithStrongBoxPolicy] on a plain JVM. Neither StrongBox failure seen
 * in the field — `StrongBoxUnavailableException` on a Galaxy S24 Ultra (#123), a plain
 * `ProviderException` on a vivo device (#76) — can be produced on demand on a real
 * device, so these stand in for them.
 */
class StrongBoxPolicyTest {

    /** Records every attempt, and fails the StrongBox one when told to. */
    private class Generator(
        private val strongBoxFailure: Exception? = null,
        private val otherFailure: Exception? = null,
    ) {
        val attempts = mutableListOf<Boolean>()
        val failuresSeen = mutableListOf<Exception>()

        fun generate(strongBox: Boolean): String {
            attempts += strongBox
            if (strongBox) {
                strongBoxFailure?.let { throw it }
                return "strongbox-key"
            }
            otherFailure?.let { throw it }
            return "tee-key"
        }

        fun create(policy: StrongBoxPolicy, available: Boolean = true) =
            createKeyWithStrongBoxPolicy(
                policy = policy,
                strongBoxAvailable = available,
                generate = ::generate,
                onStrongBoxFailure = { failuresSeen += it },
            )
    }

    @Test
    fun `preferred uses StrongBox when it works`() {
        val g = Generator()
        val created = g.create(StrongBoxPolicy.Preferred)
        assertEquals(CreatedKey("strongbox-key", inStrongBox = true), created)
        assertEquals(listOf(true), g.attempts)
        assertTrue(g.failuresSeen.isEmpty())
    }

    @Test
    fun `preferred retries without StrongBox on a plain ProviderException`() {
        val refusal = ProviderException("Keystore key generation failed")
        val g = Generator(strongBoxFailure = refusal)
        val created = g.create(StrongBoxPolicy.Preferred)
        assertEquals(CreatedKey("tee-key", inStrongBox = false), created)
        assertEquals(listOf(true, false), g.attempts)
        assertEquals(listOf(refusal), g.failuresSeen)
    }

    @Test
    fun `preferred retries when the new StrongBox key cannot be used`() {
        val failure = InvalidKeyException("Keystore operation failed")
        val g = Generator(strongBoxFailure = failure)
        val created = g.create(StrongBoxPolicy.Preferred)
        assertEquals(CreatedKey("tee-key", inStrongBox = false), created)
        assertEquals(listOf(true, false), g.attempts)
        // The cleanup ran, so the unusable key is not picked up by the next write.
        assertEquals(listOf(failure), g.failuresSeen)
    }

    @Test
    fun `required reports a new StrongBox key that cannot be used`() {
        val failure = InvalidKeyException("Keystore operation failed")
        val g = Generator(strongBoxFailure = failure)
        try {
            g.create(StrongBoxPolicy.Required)
            fail("expected StrongBoxRequiredException")
        } catch (e: StrongBoxRequiredException) {
            assertSame(failure, e.cause)
        }
        assertEquals(listOf(true), g.attempts)
        assertEquals(listOf(failure), g.failuresSeen)
    }

    @Test
    fun `preferred retries on a ProviderException subclass too`() {
        // StrongBoxUnavailableException is one; it is an Android class, so a
        // stand-in subclass checks that the catch is by supertype.
        class StandIn : ProviderException("Failed to generate key")
        val g = Generator(strongBoxFailure = StandIn())
        assertFalse(g.create(StrongBoxPolicy.Preferred).inStrongBox)
        assertEquals(listOf(true, false), g.attempts)
    }

    @Test
    fun `preferred does not retry a failure that is not a ProviderException`() {
        val failure = IllegalStateException("not a keystore refusal")
        val g = Generator(strongBoxFailure = failure)
        try {
            g.create(StrongBoxPolicy.Preferred)
            fail("expected the failure to propagate")
        } catch (e: IllegalStateException) {
            assertSame(failure, e)
        }
        assertEquals(listOf(true), g.attempts)
        assertTrue(g.failuresSeen.isEmpty())
    }

    @Test
    fun `a failed retry is thrown with the StrongBox error attached`() {
        val refusal = ProviderException("strongbox")
        val teeFailure = ProviderException("tee")
        val g = Generator(strongBoxFailure = refusal, otherFailure = teeFailure)
        try {
            g.create(StrongBoxPolicy.Preferred)
            fail("expected the retry's failure to propagate")
        } catch (e: ProviderException) {
            assertSame(teeFailure, e)
            assertEquals(listOf<Throwable>(refusal), e.suppressed.toList())
        }
        assertEquals(listOf(true, false), g.attempts)
    }

    @Test
    fun `preferred without StrongBox on the device never asks for it`() {
        val g = Generator(strongBoxFailure = ProviderException("must not be reached"))
        val created = g.create(StrongBoxPolicy.Preferred, available = false)
        assertEquals(CreatedKey("tee-key", inStrongBox = false), created)
        assertEquals(listOf(false), g.attempts)
    }

    @Test
    fun `never does not ask for StrongBox even when the device has it`() {
        val g = Generator()
        val created = g.create(StrongBoxPolicy.Never)
        assertEquals(CreatedKey("tee-key", inStrongBox = false), created)
        assertEquals(listOf(false), g.attempts)
    }

    @Test
    fun `required uses StrongBox when it works`() {
        val g = Generator()
        assertEquals(CreatedKey("strongbox-key", inStrongBox = true), g.create(StrongBoxPolicy.Required))
        assertEquals(listOf(true), g.attempts)
    }

    @Test
    fun `required reports a refusal instead of retrying`() {
        val refusal = ProviderException("Keystore key generation failed")
        val g = Generator(strongBoxFailure = refusal)
        try {
            g.create(StrongBoxPolicy.Required)
            fail("expected StrongBoxRequiredException")
        } catch (e: StrongBoxRequiredException) {
            assertSame(refusal, e.cause)
        }
        // Only the StrongBox attempt: nothing was created anywhere else.
        assertEquals(listOf(true), g.attempts)
        // The cleanup still ran, so the refused alias is not left behind.
        assertEquals(listOf(refusal), g.failuresSeen)
    }

    @Test
    fun `required fails before generating anything on a device without StrongBox`() {
        val g = Generator()
        try {
            g.create(StrongBoxPolicy.Required, available = false)
            fail("expected StrongBoxRequiredException")
        } catch (e: StrongBoxRequiredException) {
            assertTrue(e.message!!.contains("no StrongBox"))
        }
        assertTrue(g.attempts.isEmpty())
    }

    @Test
    fun `required passes through a failure that is not a ProviderException`() {
        val failure = IOException("disk")
        val g = Generator(strongBoxFailure = failure)
        try {
            g.create(StrongBoxPolicy.Required)
            fail("expected the failure to propagate")
        } catch (e: IOException) {
            assertSame(failure, e)
        }
    }

    @Test
    fun `StrongBox is not believed on Android 9, whose AES generator ignores the request`() {
        // API 28 declares the feature on a Pixel 3, and generateKey succeeds there
        // with a StrongBox request it never forwarded: the key is in the TEE.
        assertFalse(isStrongBoxAvailable(sdkInt = 28, hasStrongBoxFeature = true))
        assertTrue(isStrongBoxAvailable(sdkInt = 29, hasStrongBoxFeature = true))
        assertTrue(isStrongBoxAvailable(sdkInt = 36, hasStrongBoxFeature = true))
        assertFalse(isStrongBoxAvailable(sdkInt = 36, hasStrongBoxFeature = false))
        assertFalse(isStrongBoxAvailable(sdkInt = 23, hasStrongBoxFeature = false))
    }

    @Test
    fun `the Dart wire values parse, and a missing one means preferred`() {
        assertEquals(StrongBoxPolicy.Never, StrongBoxPolicy.fromArgument("never"))
        assertEquals(StrongBoxPolicy.Preferred, StrongBoxPolicy.fromArgument("preferred"))
        assertEquals(StrongBoxPolicy.Required, StrongBoxPolicy.fromArgument("required"))
        assertEquals(StrongBoxPolicy.Preferred, StrongBoxPolicy.fromArgument(null))
    }

    @Test(expected = IllegalArgumentException::class)
    fun `an unknown wire value is refused rather than guessed`() {
        StrongBoxPolicy.fromArgument("sometimes")
    }
}
