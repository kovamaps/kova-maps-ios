package com.kovamaps.android.data.secure

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Seals and opens small values. [seal] binds the result to [label] (as AES-GCM associated
 * data), so a value copied from one key to another does not open there.
 */
interface SecretBox {
    fun seal(plain: ByteArray, label: String): ByteArray
    fun open(sealed: ByteArray, label: String): ByteArray
}

/**
 * AES-256-GCM with a key that lives in the Android Keystore and never leaves it: the key
 * material is not in the app's files, so a copy of those files (a backup, a rooted read of
 * `shared_prefs`) holds only ciphertext. Each value gets its own random 12-byte IV, stored in
 * front of the ciphertext.
 */
class KeystoreBox(private val alias: String = DEFAULT_ALIAS) : SecretBox {
    private val key: SecretKey by lazy { loadOrCreate() }

    private fun loadOrCreate(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        (keyStore.getEntry(alias, null) as? KeyStore.SecretKeyEntry)?.let { return it.secretKey }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .build(),
        )
        return generator.generateKey()
    }

    override fun seal(plain: ByteArray, label: String): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.updateAAD(label.toByteArray(Charsets.UTF_8))
        val iv = cipher.iv
        require(iv.size == IV_BYTES) { "unexpected IV size" }
        return iv + cipher.doFinal(plain)
    }

    override fun open(sealed: ByteArray, label: String): ByteArray {
        require(sealed.size > IV_BYTES) { "too short" }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed, 0, IV_BYTES))
        cipher.updateAAD(label.toByteArray(Charsets.UTF_8))
        return cipher.doFinal(sealed, IV_BYTES, sealed.size - IV_BYTES)
    }

    companion object {
        const val DEFAULT_ALIAS = "kova.secure.v1"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val IV_BYTES = 12
    }
}

/** A versioned ciphertext envelope for private values that used to be stored as plaintext. */
internal class SealedValues(private val box: SecretBox) {
    fun isSealed(value: String) = value.startsWith(PREFIX)

    fun seal(value: String, label: String): String =
        PREFIX + Base64.getEncoder().encodeToString(box.seal(value.toByteArray(Charsets.UTF_8), label))

    fun open(value: String, label: String): String {
        require(isSealed(value)) { "Unrecognized private storage format" }
        return String(box.open(Base64.getDecoder().decode(value.removePrefix(PREFIX)), label), Charsets.UTF_8)
    }

    companion object {
        const val PLACES_KEY = "kova.private-places.v1"
        private const val PREFIX = "aesgcm:v1:"
    }
}

/**
 * String values kept encrypted at rest: the sign-in session, the PKCE verifier between leaving
 * for the browser and coming back, and the app's install id and Tower state.
 *
 * The values sit in their own SharedPreferences file, sealed by [box]. A value that does not
 * open (the Keystore key was lost, the file was copied from another device) reads as missing
 * and is removed. If the Keystore cannot be used at all, nothing is stored: a sign-in then lasts
 * until the app closes rather than being written down in the clear.
 */
class SecureStore(private val prefs: SharedPreferences, private val box: SecretBox) {
    /**
     * What this process wrote, so a value that could not be sealed still holds until the app
     * closes (an install id must not change from one read to the next). A missing entry means
     * "read the file"; [REMOVED] means it was removed.
     */
    private val memory = java.util.concurrent.ConcurrentHashMap<String, String>()

    fun isStored(key: String): Boolean = prefs.contains(key)

    @Synchronized
    fun get(key: String): String? {
        memory[key]?.let { return it.takeUnless { v -> v === REMOVED } }
        val stored = prefs.getString(key, null) ?: return null
        return runCatching { String(box.open(Base64.getDecoder().decode(stored), key), Charsets.UTF_8) }
            .onSuccess { memory[key] = it }
            .getOrElse { e ->
                // Removed only when it can never open: the key is gone or changed, or the bytes
                // are not ours. A passing Keystore error (busy, not yet unlocked) leaves the value
                // for the next read instead of signing the person out for good.
                if (isPermanent(e)) prefs.edit().remove(key).apply()
                null
            }
    }

    /**
     * Null removes the key. Returns false when the value could not be sealed (it then lasts only
     * until the app closes) or, with [durable], could not be written to disk before returning.
     */
    @Synchronized
    fun put(key: String, value: String?, durable: Boolean = false): Boolean {
        fun SharedPreferences.Editor.save(): Boolean = if (durable) commit() else { apply(); true }
        if (value == null) {
            memory[key] = REMOVED
            return prefs.edit().remove(key).save()
        }
        memory[key] = value
        val sealed = runCatching { box.seal(value.toByteArray(Charsets.UTF_8), key) }.getOrNull()
        if (sealed == null) {
            // Never leave an older value on disk for a key whose new value could not be kept.
            prefs.edit().remove(key).save()
            return false
        }
        return prefs.edit().putString(key, Base64.getEncoder().encodeToString(sealed)).save()
    }

    /** Whether values can be sealed at all here (false: no usable Keystore). */
    fun canSeal(): Boolean = runCatching { box.seal(byteArrayOf(0), "probe") }.isSuccess

    companion object {
        /** Whether [e], from opening a value, means it will never open. */
        fun isPermanent(e: Throwable): Boolean = when (e) {
            is javax.crypto.AEADBadTagException,
            is android.security.keystore.KeyPermanentlyInvalidatedException,
            is java.security.UnrecoverableKeyException,
            is IllegalArgumentException -> true // not Base64, or too short to hold an IV
            else -> false
        }

        /** The SharedPreferences file the sealed values live in; excluded from backups. */
        const val FILE = "kova_secure"

        // Compared by identity: no stored value is this instance.
        @Suppress("StringOperationCanBeSimplified")
        private val REMOVED = String(charArrayOf('\u0000'))

        @Volatile private var shared: SecureStore? = null

        /** The app's one store. */
        fun of(context: Context): SecureStore = shared ?: synchronized(this) {
            shared ?: SecureStore(
                context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE),
                KeystoreBox(),
            ).also { shared = it }
        }
    }
}
