// based on https://github.com/isaidamier/blogs.biometrics.cryptoBlog/blob/cryptoObject/app/src/main/java/com/example/android/biometricauth/CryptographyManager.kt

/*
 * Copyright (C) 2020 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License
 */

package design.codeux.biometric_storage

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.security.keystore.UserNotAuthenticatedException
import java.io.File
import java.io.IOException
import java.nio.charset.Charset
import java.security.InvalidKeyException
import java.security.KeyStore
import java.security.KeyStoreException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec

private val logger = PluginLog

interface CryptographyManager {

    /**
     * This method first gets or generates an instance of SecretKey and then initializes the Cipher
     * with the key. The secret key uses [ENCRYPT_MODE][Cipher.ENCRYPT_MODE] is used.
     */
    fun getInitializedCipherForEncryption(keyName: String): Cipher

    /**
     * A [Cipher] in [DECRYPT_MODE][Cipher.DECRYPT_MODE] for the existing key, or null when
     * the keystore positively reports that there is no such key. Decryption never creates a
     * key: a key minted here could not decrypt anything, and would make the file fail the
     * tag check for good. A keystore that could not answer throws, as it always did.
     */
    fun getInitializedCipherForDecryption(keyName: String, initializationVector: ByteArray): Cipher?
    fun getInitializedCipherForDecryption(keyName: String, encryptedDataFile: File): Cipher?

    /**
     * The Cipher created with [getInitializedCipherForEncryption] is used here
     */
    fun encryptData(plaintext: String, cipher: Cipher): EncryptedData

    /**
     * The Cipher created with [getInitializedCipherForDecryption] is used here
     */
    fun decryptData(ciphertext: ByteArray, cipher: Cipher): String

}

@Suppress("ArrayInDataClass")
data class EncryptedData(val encryptedPayload: ByteArray)

/**
 * [configure] adds the caller's parameters to every new key; whether it goes to
 * StrongBox is decided here from [strongBoxPolicy] and [strongBoxAvailable], and set
 * after [configure]. [onKeyCreated] is told, after each key created, whether it was
 * created with a StrongBox request that succeeded.
 */
class CryptographyManagerImpl(
    private val strongBoxPolicy: StrongBoxPolicy,
    private val strongBoxAvailable: Boolean,
    private val onKeyCreated: (inStrongBox: Boolean) -> Unit,
    private val configure: KeyGenParameterSpec.Builder.() -> Unit,
) :
    CryptographyManager {

    companion object {

        private const val KEY_SIZE: Int = 256

        /**
         * Prefix for the key name, to distinguish it from previously written key.
         * kind of namespacing it.
         */
        private const val KEY_PREFIX = "_CM_"
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val ENCRYPTION_BLOCK_MODE = KeyProperties.BLOCK_MODE_GCM
        private const val ENCRYPTION_PADDING = KeyProperties.ENCRYPTION_PADDING_NONE
        private const val ENCRYPTION_ALGORITHM = KeyProperties.KEY_ALGORITHM_AES

        private const val IV_SIZE_IN_BYTES = 12
        private const val TAG_SIZE_IN_BYTES = 16

    }

    override fun getInitializedCipherForEncryption(keyName: String): Cipher {
        val cipher = getCipher()
        val secretKey = getOrCreateSecretKey(keyName)
        cipher.init(Cipher.ENCRYPT_MODE, secretKey)
        return cipher
    }

    override fun getInitializedCipherForDecryption(
        keyName: String,
        initializationVector: ByteArray
    ): Cipher? {
        val secretKey = getSecretKey(keyName) ?: return null
        val cipher = getCipher()
        cipher.init(Cipher.DECRYPT_MODE, secretKey, GCMParameterSpec(TAG_SIZE_IN_BYTES * 8, initializationVector))
        return cipher
    }
    override fun getInitializedCipherForDecryption(
        keyName: String,
        encryptedDataFile: File,
    ): Cipher? {
        val iv = ByteArray(IV_SIZE_IN_BYTES)
        val count = encryptedDataFile.inputStream().use { it.read(iv) }
        if (count != IV_SIZE_IN_BYTES) {
            throw IOException("$encryptedDataFile is too short to hold an IV ($count bytes)")
        }
        return getInitializedCipherForDecryption(keyName, iv)
    }

    override fun encryptData(plaintext: String, cipher: Cipher): EncryptedData {
        val input = plaintext.toByteArray(Charsets.UTF_8)
        val ciphertext = ByteArray(IV_SIZE_IN_BYTES + input.size + TAG_SIZE_IN_BYTES)
        val bytesWritten = cipher.doFinal(input, 0, input.size, ciphertext, IV_SIZE_IN_BYTES)
        cipher.iv.copyInto(ciphertext)
        assert(bytesWritten == input.size + TAG_SIZE_IN_BYTES)
        assert(cipher.iv.size == IV_SIZE_IN_BYTES)
        logger.debug { "encrypted ${input.size} (${ciphertext.size} output)" }
//        val ciphertext = cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8))
        return EncryptedData(ciphertext)
    }

    override fun decryptData(ciphertext: ByteArray, cipher: Cipher): String {
        logger.debug { "decrypting ${ciphertext.size} bytes (iv: ${IV_SIZE_IN_BYTES}, tag: ${TAG_SIZE_IN_BYTES})" }
        val iv = ciphertext.sliceArray(IntRange(0, IV_SIZE_IN_BYTES - 1))
        if (!iv.contentEquals(cipher.iv)) {
            throw IllegalStateException("expected first bytes of ciphertext to equal cipher iv.")
        }
        val plaintext = cipher.doFinal(ciphertext, IV_SIZE_IN_BYTES, ciphertext.size - IV_SIZE_IN_BYTES)
        return String(plaintext, Charset.forName("UTF-8"))
    }

    private fun getCipher(): Cipher {
        val transformation = "$ENCRYPTION_ALGORITHM/$ENCRYPTION_BLOCK_MODE/$ENCRYPTION_PADDING"
        return Cipher.getInstance(transformation)
    }

    /**
     * The key for [keyName], or null when the keystore positively reports that it does not
     * exist. Deliberately [KeyStore.getKey] and not [KeyStore.containsAlias]: on Android 12+
     * `containsAlias` answers false for *every* keystore failure except "not found" — the
     * daemon restarting, a locked user, a busy backend — while `getKey` throws for those and
     * returns null only for KEY_NOT_FOUND. A caller that removes data on a null here must
     * not be able to do so on a hiccup. (Below Android 12 both go through a binder `exist`
     * call that answers false on a lost connection; nothing on the API surface can tell the
     * two apart there, which is why the file is set aside rather than deleted.)
     */
    private fun getSecretKey(keyName: String): SecretKey? {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE)
        keyStore.load(null) // Keystore must be loaded before it can be accessed
        return keyStore.getKey(KEY_PREFIX + keyName, null) as SecretKey?
    }

    fun deleteKey(keyName: String) {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE)
        keyStore.load(null) // Keystore must be loaded before it can be accessed
        try {
            keyStore.deleteEntry(KEY_PREFIX + keyName)
        } catch (e: KeyStoreException) {
            logger.warn(e) { "Unable to delete key from KeyStore $KEY_PREFIX$keyName" }
        }
    }

    /**
     * The key for [keyName], generated if it is not there yet.
     *
     * A device that advertises `FEATURE_STRONGBOX_KEYSTORE` promises the hardware is
     * there, not that it will hold *this* key. When the keystore answers a StrongBox
     * request with `HARDWARE_TYPE_UNAVAILABLE`, `generateKey` throws
     * [StrongBoxUnavailableException]. That extends `ProviderException`, so nothing
     * ever forced it to be handled, and unhandled it reached Flutter as
     * `PlatformException(Unexpected Error)` on the store's first write — the store
     * simply did not work on that device, with nothing to say why.
     *
     * That refusal is not the only one. Other StrongBox implementations fail key
     * generation with a plain `ProviderException` — a vivo device on Android 17 answers
     * every StrongBox request with KeyMint `UNKNOWN_ERROR` (#76). Under
     * [StrongBoxPolicy.Preferred] any of them is retried once without StrongBox, which
     * is what the Android Keystore guide prescribes under "Use StrongBox KeyMint";
     * under [StrongBoxPolicy.Required] it is reported instead. The decision itself is
     * [createKeyWithStrongBoxPolicy], where the reasoning is spelled out.
     *
     * A StrongBox can also create the key and then fail to use it, so a new StrongBox
     * key is tried once, in [checkUsable], and a failure there is handled the same way.
     *
     * The retry is safe at this moment and at no other: nothing was encrypted under the
     * new key yet. A StrongBox key that works at first and misbehaves later is a
     * different problem that this cannot reach, the file being sealed under it by then.
     */
    private fun getOrCreateSecretKey(keyName: String): SecretKey {
        getSecretKey(keyName)?.let { return it }

        // if you reach here, then a new SecretKey must be generated for that keyName
        val created = createKeyWithStrongBoxPolicy(
            policy = strongBoxPolicy,
            strongBoxAvailable = strongBoxAvailable,
            generate = { strongBox ->
                val key = generateKey(buildKeyGenParams(keyName, strongBox))
                if (strongBox) {
                    checkUsable(key)
                }
                key
            },
            onStrongBoxFailure = { e ->
                logger.warn(e) { "StrongBox could not create a usable $KEY_PREFIX$keyName ($strongBoxPolicy)." }
                // Removes a key that was created but does not work. After a failed
                // generation no keystore whose source is readable leaves anything (API
                // 28-30 clean up in the generator, 31+ keep no partial state), but the
                // alias has to be free for the retry.
                deleteKey(keyName)
            },
        )
        onKeyCreated(created.inStrongBox)
        return created.key
    }

    /**
     * Throws if the keystore cannot start an encryption with the new [key].
     *
     * The two exceptions let through say nothing about StrongBox: the key wants an
     * authentication first, or the enrolled biometrics changed. Both extend
     * [InvalidKeyException], and the caller meets them again when it uses the key.
     *
     * A key that answers with either is accepted untested, so for a store with a
     * validity duration, outside its window, this checks nothing. Nor does it see a
     * failure that shows only when the encryption finishes, or when decrypting.
     */
    private fun checkUsable(key: SecretKey) {
        try {
            getCipher().init(Cipher.ENCRYPT_MODE, key)
        } catch (e: UserNotAuthenticatedException) {
            logger.debug { "The new key requires authentication first." }
        } catch (e: KeyPermanentlyInvalidatedException) {
            logger.debug { "The new key is already invalidated." }
        }
    }

    /**
     * The spec for a new key. [strongBox] is set after [configure], so the caller's
     * spec never decides it.
     */
    private fun buildKeyGenParams(keyName: String, strongBox: Boolean): KeyGenParameterSpec {
        val paramsBuilder = KeyGenParameterSpec.Builder(
            KEY_PREFIX + keyName,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
        paramsBuilder.apply {
            setBlockModes(ENCRYPTION_BLOCK_MODE)
            setEncryptionPaddings(ENCRYPTION_PADDING)
            setKeySize(KEY_SIZE)
            setUserAuthenticationRequired(true)
            configure()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                setIsStrongBoxBacked(strongBox)
            }
        }
        return paramsBuilder.build()
    }

    /**
     * What the keystore reports about the key for [keyName], or null when there is no
     * such key. Metadata only: it needs no authentication, and never prompts.
     */
    fun keyInfo(keyName: String): KeyInfo? {
        val key = getSecretKey(keyName) ?: return null
        val factory = SecretKeyFactory.getInstance(key.algorithm, ANDROID_KEYSTORE)
        return factory.getKeySpec(key, KeyInfo::class.java) as KeyInfo
    }

    private fun generateKey(keyGenParams: KeyGenParameterSpec): SecretKey {
        val keyGenerator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            ANDROID_KEYSTORE
        )
        keyGenerator.init(keyGenParams)
        return keyGenerator.generateKey()
    }

}
