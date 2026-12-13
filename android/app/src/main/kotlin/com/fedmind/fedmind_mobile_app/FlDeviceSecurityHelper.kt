package com.fedmind.fedmind_mobile_app

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import kotlin.math.ceil

object FlDeviceSecurityHelper {
    private const val ANDROID_KEYSTORE = "AndroidKeyStore"
    private const val TOKEN_KEY_ALIAS = "fedmind_fl_client_token_aes_v1"
    private const val PHI_KEY_ALIAS = "fedmind_clinical_phi_aes_v1"
    private const val PREFS_NAME = "fedmind_fl_secure_prefs"
    private const val TOKEN_KEY = "client_token_enc"
    private const val PIN_HASH_KEY = "clinician_pin_hash_enc"
    private const val PIN_FAILED_ATTEMPTS_KEY = "clinician_pin_failed_attempts"
    private const val PIN_LOCKED_UNTIL_KEY = "clinician_pin_locked_until_ms"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val GCM_IV_LENGTH = 12
    private const val GCM_TAG_BITS = 128
    private const val ENC_PREFIX = "ENC1:"
    private const val PBKDF2_ITERATIONS = 120_000
    private const val PBKDF2_KEY_BITS = 256
    private const val MAX_PIN_ATTEMPTS = 5
    private const val PIN_LOCKOUT_MS = 30_000L

    @Synchronized
    fun saveClientToken(context: Context, token: String) {
        val clean = token.trim()
        if (clean.isEmpty()) {
            deleteClientToken(context)
            return
        }
        val encoded = encryptRawWithAlias(TOKEN_KEY_ALIAS, clean)
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(TOKEN_KEY, encoded)
            .apply()
    }

    @Synchronized
    fun readClientToken(context: Context): String? {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val encoded = prefs.getString(TOKEN_KEY, null) ?: return null
        return try {
            decryptRawWithAlias(TOKEN_KEY_ALIAS, encoded)
        } catch (_: Throwable) {
            deleteClientToken(context)
            null
        }
    }

    @Synchronized
    fun deleteClientToken(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .remove(TOKEN_KEY)
            .apply()
    }

    @Synchronized
    fun encryptPhi(context: Context, plaintext: String): String {
        if (plaintext.startsWith(ENC_PREFIX)) return plaintext
        return ENC_PREFIX + encryptRawWithAlias(PHI_KEY_ALIAS, plaintext)
    }

    @Synchronized
    fun decryptPhi(context: Context, stored: String): String {
        if (!stored.startsWith(ENC_PREFIX)) return stored
        val payload = stored.removePrefix(ENC_PREFIX)
        return decryptRawWithAlias(PHI_KEY_ALIAS, payload)
    }

    @Synchronized
    fun hasAppPin(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return !prefs.getString(PIN_HASH_KEY, null).isNullOrEmpty()
    }

    @Synchronized
    fun setAppPin(context: Context, pin: String): Boolean {
        val clean = pin.trim()
        if (!clean.matches(Regex("^\\d{4,8}$"))) {
            throw IllegalArgumentException("PIN klinisi harus terdiri dari 4 sampai 8 digit angka.")
        }
        val salt = ByteArray(16)
        SecureRandom().nextBytes(salt)
        val dk = pbkdf2Sha256(clean, salt, PBKDF2_ITERATIONS)
        val encodedHash = "pbkdf2_sha256\$$PBKDF2_ITERATIONS\$" +
            "${Base64.encodeToString(salt, Base64.NO_WRAP)}\$" +
            Base64.encodeToString(dk, Base64.NO_WRAP)
        val encrypted = encryptRawWithAlias(PHI_KEY_ALIAS, encodedHash)

        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(PIN_HASH_KEY, encrypted)
            .remove(PIN_FAILED_ATTEMPTS_KEY)
            .remove(PIN_LOCKED_UNTIL_KEY)
            .apply()
        return true
    }

    @Synchronized
    fun verifyAppPin(context: Context, pin: String): HashMap<String, Any> {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val encrypted = prefs.getString(PIN_HASH_KEY, null)
            ?: return hashMapOf(
                "ok" to false,
                "lockedSeconds" to 0,
                "remainingAttempts" to MAX_PIN_ATTEMPTS
            )

        val now = System.currentTimeMillis()
        val lockedUntil = prefs.getLong(PIN_LOCKED_UNTIL_KEY, 0L)
        if (lockedUntil > now && (lockedUntil - now) <= PIN_LOCKOUT_MS * 2) {
            val remainingSec = ceil((lockedUntil - now) / 1000.0).toInt().coerceAtLeast(1)
            return hashMapOf(
                "ok" to false,
                "lockedSeconds" to remainingSec,
                "remainingAttempts" to 0
            )
        } else if (lockedUntil > 0L) {
            prefs.edit()
                .remove(PIN_LOCKED_UNTIL_KEY)
                .remove(PIN_FAILED_ATTEMPTS_KEY)
                .apply()
        }

        val clean = pin.trim()
        val decodedHash = try {
            decryptRawWithAlias(PHI_KEY_ALIAS, encrypted)
        } catch (_: Throwable) {
            ""
        }

        val matched = verifyPbkdf2String(clean, decodedHash)
        if (matched) {
            prefs.edit()
                .remove(PIN_FAILED_ATTEMPTS_KEY)
                .remove(PIN_LOCKED_UNTIL_KEY)
                .apply()
            return hashMapOf(
                "ok" to true,
                "lockedSeconds" to 0,
                "remainingAttempts" to MAX_PIN_ATTEMPTS
            )
        }

        val failed = prefs.getInt(PIN_FAILED_ATTEMPTS_KEY, 0) + 1
        if (failed >= MAX_PIN_ATTEMPTS) {
            prefs.edit()
                .putInt(PIN_FAILED_ATTEMPTS_KEY, failed)
                .putLong(PIN_LOCKED_UNTIL_KEY, now + PIN_LOCKOUT_MS)
                .apply()
            return hashMapOf(
                "ok" to false,
                "lockedSeconds" to (PIN_LOCKOUT_MS / 1000L).toInt(),
                "remainingAttempts" to 0
            )
        }

        prefs.edit()
            .putInt(PIN_FAILED_ATTEMPTS_KEY, failed)
            .apply()
        return hashMapOf(
            "ok" to false,
            "lockedSeconds" to 0,
            "remainingAttempts" to (MAX_PIN_ATTEMPTS - failed).coerceAtLeast(0)
        )
    }

    @Synchronized
    fun clearAppPin(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .remove(PIN_HASH_KEY)
            .remove(PIN_FAILED_ATTEMPTS_KEY)
            .remove(PIN_LOCKED_UNTIL_KEY)
            .apply()
    }

    fun isDeviceSecure(context: Context): Boolean {
        return try {
            val km = context.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
            km?.isDeviceSecure == true
        } catch (_: Throwable) {
            false
        }
    }

    fun getDeviceConstraints(context: Context): HashMap<String, Any> {
        val isWifi = try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            val network = cm?.activeNetwork
            val caps = if (network != null) cm.getNetworkCapabilities(network) else null
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
        } catch (_: Throwable) {
            false
        }

        var isCharging = false
        var batteryLevelPct = -1
        try {
            val batteryIntent = context.registerReceiver(
                null,
                IntentFilter(Intent.ACTION_BATTERY_CHANGED)
            )
            if (batteryIntent != null) {
                val status = batteryIntent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
                isCharging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                    status == BatteryManager.BATTERY_STATUS_FULL
                val level = batteryIntent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
                val scale = batteryIntent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
                if (level >= 0 && scale > 0) {
                    batteryLevelPct = ((level * 100.0) / scale.toDouble())
                        .toInt()
                        .coerceIn(0, 100)
                }
            }
        } catch (_: Throwable) {
            isCharging = false
        }

        val manufacturer = (Build.MANUFACTURER ?: "").trim()
        val model = (Build.MODEL ?: "").trim()
        val deviceName = when {
            manufacturer.isEmpty() && model.isEmpty() -> "Android Device"
            manufacturer.isEmpty() -> model
            model.isEmpty() -> manufacturer
            model.lowercase().startsWith(manufacturer.lowercase()) -> model
            else -> "$manufacturer $model"
        }

        return hashMapOf(
            "isWifi" to isWifi,
            "isCharging" to isCharging,
            "batteryLevelPct" to batteryLevelPct,
            "deviceName" to deviceName,
            "platformSupported" to true
        )
    }

    private fun pbkdf2Sha256(pin: String, salt: ByteArray, iterations: Int): ByteArray {
        val spec = PBEKeySpec(pin.toCharArray(), salt, iterations, PBKDF2_KEY_BITS)
        val factory = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256")
        return factory.generateSecret(spec).encoded
    }

    private fun verifyPbkdf2String(pin: String, encoded: String): Boolean {
        val parts = encoded.split("$")
        if (parts.size != 4 || parts[0] != "pbkdf2_sha256") return false
        return try {
            val iterations = parts[1].toInt()
            val salt = Base64.decode(parts[2], Base64.NO_WRAP)
            val expected = Base64.decode(parts[3], Base64.NO_WRAP)
            val actual = pbkdf2Sha256(pin, salt, iterations)
            MessageDigest.isEqual(expected, actual)
        } catch (_: Throwable) {
            false
        }
    }

    private fun encryptRawWithAlias(alias: String, plaintext: String): String {
        val secretKey = getOrCreateSecretKey(alias)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, secretKey)
        val iv = cipher.iv
        val encrypted = cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8))
        val combined = ByteArray(iv.size + encrypted.size)
        System.arraycopy(iv, 0, combined, 0, iv.size)
        System.arraycopy(encrypted, 0, combined, iv.size, encrypted.size)
        return Base64.encodeToString(combined, Base64.NO_WRAP)
    }

    private fun decryptRawWithAlias(alias: String, encodedPayload: String): String {
        val combined = Base64.decode(encodedPayload, Base64.NO_WRAP)
        require(combined.size > GCM_IV_LENGTH) { "Invalid encrypted payload" }
        val iv = combined.copyOfRange(0, GCM_IV_LENGTH)
        val ciphertext = combined.copyOfRange(GCM_IV_LENGTH, combined.size)
        val secretKey = getExistingSecretKey(alias)
            ?: throw IllegalStateException("Keystore key '$alias' not found")
        val cipher = Cipher.getInstance(TRANSFORMATION)
        val spec = GCMParameterSpec(GCM_TAG_BITS, iv)
        cipher.init(Cipher.DECRYPT_MODE, secretKey, spec)
        val plaintext = cipher.doFinal(ciphertext)
        return String(plaintext, Charsets.UTF_8)
    }

    private fun getExistingSecretKey(alias: String): SecretKey? {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val entry = keyStore.getEntry(alias, null) as? KeyStore.SecretKeyEntry
        return entry?.secretKey
    }

    private fun getOrCreateSecretKey(alias: String): SecretKey {
        getExistingSecretKey(alias)?.let { return it }
        val keyGenerator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            ANDROID_KEYSTORE
        )
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }
}
