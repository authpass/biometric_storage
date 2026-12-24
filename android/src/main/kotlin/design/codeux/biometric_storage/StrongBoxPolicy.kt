package design.codeux.biometric_storage

import java.security.InvalidKeyException
import java.security.ProviderException

/**
 * Whether a new key is placed in StrongBox: `androidStrongBoxPolicy` on the Dart side.
 * Applies only when a key is created; an existing key is never moved or re-checked.
 */
enum class StrongBoxPolicy {
    /** Never request StrongBox. */
    Never,

    /** Request StrongBox when the device has it; if that fails, retry once without. */
    Preferred,

    /** Request StrongBox, and fail rather than create the key anywhere else. */
    Required,
    ;

    companion object {
        /** The value the Dart side sends, or [Preferred] when there is none. */
        fun fromArgument(value: String?): StrongBoxPolicy = when (value) {
            null, "preferred" -> Preferred
            "never" -> Never
            "required" -> Required
            else -> throw IllegalArgumentException("Unknown androidStrongBoxPolicy '$value'")
        }
    }
}

/**
 * Raised when [StrongBoxPolicy.Required] could not be honored. Reaches Dart as the
 * platform error code [CODE], which becomes
 * `BiometricStorageExceptionCode.androidStrongBoxUnavailable`.
 */
class StrongBoxRequiredException(message: String, cause: Throwable? = null) :
    Exception(message, cause) {
    companion object {
        const val CODE = "AndroidStrongBoxUnavailable"
    }
}

/**
 * The first API level on which a StrongBox request for this plugin's key means
 * anything: Android 10. `setIsStrongBoxBacked` exists from API 28, but Android 9's
 * `AndroidKeyStoreKeyGeneratorSpi`, which generates AES keys, never reads it. It
 * passes `flags = 0` to the keystore, so the key is created in the TEE and the call
 * succeeds. Only the key *pair* generator honored the request there. Android 10 added
 * `FLAG_STRONGBOX` and `StrongBoxUnavailableException` to the symmetric generator.
 */
const val STRONGBOX_MIN_SDK = 29

/**
 * Whether StrongBox may be asked for at all, and its answer believed: the device
 * declares `FEATURE_STRONGBOX_KEYSTORE` ([hasStrongBoxFeature]) and runs
 * [STRONGBOX_MIN_SDK] or later. Treating Android 9 as having StrongBox would let
 * [StrongBoxPolicy.Required] succeed with a TEE key, and record that key as StrongBox.
 */
fun isStrongBoxAvailable(sdkInt: Int, hasStrongBoxFeature: Boolean): Boolean =
    sdkInt >= STRONGBOX_MIN_SDK && hasStrongBoxFeature

/** A key just created, and whether it was created with a StrongBox request that succeeded. */
data class CreatedKey<K>(val key: K, val inStrongBox: Boolean)

/**
 * The decision of where a new key goes, apart from the keystore, so that it can be
 * tested on a plain JVM where no key can be generated.
 *
 * [strongBoxAvailable] is whether StrongBox may be asked for at all, which is
 * [isStrongBoxAvailable]. [generate] creates the key with or without a
 * StrongBox request, and tries a StrongBox key once before returning it.
 * [onStrongBoxFailure] runs after any failed StrongBox attempt, before anything else
 * happens, to log it and clear what it may have left.
 *
 * An [InvalidKeyException] is a StrongBox that created the key and then failed to use
 * it. [generate] must not let one through that only asks for authentication.
 *
 * Any [ProviderException] from a StrongBox request counts as StrongBox failing.
 * `StrongBoxUnavailableException` is one, but a StrongBox can also fail with a plain
 * `ProviderException` that nothing distinguishes from an unrelated failure, and below
 * API 33 the cause cannot be classified at all. An unrelated failure fails again on
 * the retry and is thrown with the StrongBox error attached as suppressed.
 */
fun <K> createKeyWithStrongBoxPolicy(
    policy: StrongBoxPolicy,
    strongBoxAvailable: Boolean,
    generate: (strongBox: Boolean) -> K,
    onStrongBoxFailure: (Exception) -> Unit,
): CreatedKey<K> {
    if (policy == StrongBoxPolicy.Never) {
        return CreatedKey(generate(false), inStrongBox = false)
    }
    if (!strongBoxAvailable) {
        if (policy == StrongBoxPolicy.Required) {
            throw StrongBoxRequiredException(
                "androidStrongBoxPolicy is required, but this device has no StrongBox."
            )
        }
        return CreatedKey(generate(false), inStrongBox = false)
    }
    val strongBoxError = try {
        return CreatedKey(generate(true), inStrongBox = true)
    } catch (e: ProviderException) {
        e
    } catch (e: InvalidKeyException) {
        e
    }
    onStrongBoxFailure(strongBoxError)
    if (policy == StrongBoxPolicy.Required) {
        throw StrongBoxRequiredException(
            "androidStrongBoxPolicy is required, but StrongBox could not create a usable key: " +
                strongBoxError.message,
            strongBoxError,
        )
    }
    try {
        return CreatedKey(generate(false), inStrongBox = false)
    } catch (e: Exception) {
        e.addSuppressed(strongBoxError)
        throw e
    }
}
