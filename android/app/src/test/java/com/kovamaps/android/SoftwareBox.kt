package com.kovamaps.android

import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.stringPreferencesKey
import com.kovamaps.android.data.secure.KeystoreBox
import com.kovamaps.android.data.secure.SecretBox
import com.kovamaps.android.data.secure.SealedValues
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** The same AES-GCM construction as [KeystoreBox], with a software key (Robolectric has no Keystore). */
internal class SoftwareBox(private val key: SecretKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()) : SecretBox {
    override fun seal(plain: ByteArray, label: String): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.ENCRYPT_MODE, key); c.updateAAD(label.toByteArray())
        return c.iv + c.doFinal(plain)
    }
    override fun open(sealed: ByteArray, label: String): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed, 0, 12)); c.updateAAD(label.toByteArray())
        return c.doFinal(sealed, 12, sealed.size - 12)
    }
}


internal val testPlacesBox = SoftwareBox()

internal fun Preferences.privateJson(key: Preferences.Key<String>): String? =
    this[key]?.let { SealedValues(testPlacesBox).open(it, "kova/datastore/${key.name}") }


internal fun Preferences.privateJsonValues(): String = asMap().keys.mapNotNull { key ->
    val value = asMap()[key] as? String ?: return@mapNotNull null
    if (SealedValues(testPlacesBox).isSealed(value)) privateJson(stringPreferencesKey(key.name)) else null
}.joinToString()
