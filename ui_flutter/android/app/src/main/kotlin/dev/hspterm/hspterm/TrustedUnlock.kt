package dev.hspterm.hspterm

import android.app.KeyguardManager
import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.InvalidKeyException
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * "信任本机" unlock material for one configuration vault — the Android
 * counterpart of the Windows DPAPI cache (`windows/runner/secure_unlock.cpp`,
 * `lib/workbench/trusted_unlock.dart` on the Dart side).
 *
 * The master password is never written in plaintext. It is sealed with an
 * AES-256-GCM key that Android Keystore generates for this app
 * (`KeyGenParameterSpec`; the key is non-exportable, its material never leaves
 * Keystore), and the sealed record lives in the app's private files directory
 * under the vault's public salt token — the same 64-hex token Windows derives —
 * so a record can never be replayed onto another vault.
 *
 * Device credentials: a second, authentication-bound key (the "sentinel") is
 * created next to the sealing key. It encrypts nothing; Keystore irreversibly
 * invalidates it when the lock screen is changed or removed. Once it is gone
 * the record counts as unusable: it is deleted, which is what turns the switch
 * off, and the master password is asked for again.
 *
 * [UNVERIFIED device]: written on Linux, exercised on an x86_64 emulator
 * (API 35) only.
 */

/** Fixed [code] for the Dart side (never a secret); [message] explains, without payload. */
class UnlockFailure(val code: String, message: String) : IOException(message)

/** IV and ciphertext of one sealed record. */
internal class Sealed(val iv: ByteArray, val sealed: ByteArray)

/**
 * On-disk form of one sealed record: `HSPKS001` + 12-byte IV + ciphertext.
 * Anything this build does not accept decodes to null.
 */
internal object UnlockRecord {
    private val MAGIC = "HSPKS001".toByteArray(Charsets.US_ASCII)
    private const val MAGIC_BYTES = 8
    const val IV_BYTES = 12
    const val TAG_BYTES = 16

    /** UTF-8 bytes of a master password; the same bound as the Windows cache. */
    const val MAX_SECRET = 4096
    private const val MAX_BYTES = MAGIC_BYTES + IV_BYTES + MAX_SECRET + TAG_BYTES

    fun encode(sealed: Sealed): ByteArray {
        require(sealed.iv.size == IV_BYTES) { "unlock record IV must be $IV_BYTES bytes" }
        require(sealed.sealed.size in TAG_BYTES..(MAX_SECRET + TAG_BYTES)) { "unlock record out of bounds" }
        return MAGIC + sealed.iv + sealed.sealed
    }

    /** Null for a truncated, foreign or oversized record. */
    fun decode(bytes: ByteArray): Sealed? {
        if (bytes.size < MAGIC.size + IV_BYTES + TAG_BYTES || bytes.size > MAX_BYTES) return null
        if (!bytes.copyOfRange(0, MAGIC.size).contentEquals(MAGIC)) return null
        return Sealed(
            bytes.copyOfRange(MAGIC.size, MAGIC.size + IV_BYTES),
            bytes.copyOfRange(MAGIC.size + IV_BYTES, bytes.size),
        )
    }
}

/**
 * The Keystore operations behind a record. The Android implementation is
 * [AndroidUnlockKeys]; JVM unit tests substitute an in-memory fake.
 */
internal interface UnlockKeys {
    /** Seals [plain] under [alias], creating the key on first use. */
    fun seal(alias: String, plain: ByteArray): Sealed

    /** Opens [sealed]; throws when the key is gone, unusable, or the tag does not match. */
    fun open(alias: String, sealed: Sealed): ByteArray

    /** Creates the sentinel key; `no_lock_screen` when the device has no secure lock screen. */
    fun ensureSentinel(alias: String)

    /**
     * False once Keystore invalidated the sentinel (the device credential
     * changed). A Keystore outage throws instead of answering.
     */
    fun sentinelIntact(alias: String): Boolean

    fun delete(alias: String)

    /** Whether a PIN, pattern or password (hence biometrics) protects this device. */
    fun deviceSecure(): Boolean
}

/** [UnlockKeys] on the Android Keystore provider. */
internal class AndroidUnlockKeys(private val context: Context) : UnlockKeys {
    // Opened on first use inside a channel call: a Keystore outage then
    // surfaces as the channel's `keystore` error (the master password still
    // works) instead of failing the engine's configuration at start-up.
    private val store: KeyStore by lazy {
        KeyStore.getInstance(PROVIDER).apply { load(null) }
    }

    private fun key(alias: String): SecretKey? = store.getKey(alias, null) as? SecretKey

    private fun generate(alias: String, builder: KeyGenParameterSpec.Builder): SecretKey =
        KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER)
            .apply { init(builder.build()) }
            .generateKey()

    private fun baseAlias(alias: String): KeyGenParameterSpec.Builder =
        KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)

    override fun seal(alias: String, plain: ByteArray): Sealed {
        var key = key(alias)
        if (key == null) {
            val builder = baseAlias(alias).setRandomizedEncryptionRequired(true)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                // The app itself runs only after the first unlock; this keeps the
                // key unavailable before it all the same.
                builder.setUnlockedDeviceRequired(true)
            }
            key = generate(alias, builder)
        }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key)
        return Sealed(cipher.iv, cipher.doFinal(plain))
    }

    override fun open(alias: String, sealed: Sealed): ByteArray {
        val key = key(alias) ?: throw InvalidKeyException("sealing key is gone")
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed.iv))
        return cipher.doFinal(sealed.sealed)
    }

    override fun ensureSentinel(alias: String) {
        if (!deviceSecure()) throw UnlockFailure("no_lock_screen", "此设备未设置锁屏，无法信任本机")
        if (key(alias) != null) return
        val builder = baseAlias(alias).setUserAuthenticationRequired(true)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            builder.setUserAuthenticationParameters(
                0,
                KeyProperties.AUTH_DEVICE_CREDENTIAL or KeyProperties.AUTH_BIOMETRIC_STRONG,
            )
        }
        // Before API 30 the default (-1) already means "authentication for every use",
        // which is what binds the key to the current lock screen credential.
        generate(alias, builder)
    }

    override fun sentinelIntact(alias: String): Boolean {
        val sentinel = key(alias) ?: return false
        return try {
            // An intact sentinel refuses to work before user authentication; an
            // invalidated one is rejected outright (KeyPermanentlyInvalidatedException
            // is an InvalidKeyException).
            Cipher.getInstance(TRANSFORMATION).init(Cipher.ENCRYPT_MODE, sentinel)
            true
        } catch (e: UserNotAuthenticatedException) {
            true
        } catch (e: InvalidKeyException) {
            false
        }
    }

    override fun delete(alias: String) {
        if (store.containsAlias(alias)) store.deleteEntry(alias)
    }

    override fun deviceSecure(): Boolean =
        (context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isDeviceSecure

    companion object {
        private const val PROVIDER = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
    }
}

/**
 * The sealed records on disk: one file per vault token under
 * `files/hspterm/unlock/`, plus two Keystore aliases per token. Plain JVM
 * logic — the Keystore itself is behind [UnlockKeys]. Every method validates
 * the token first: only the 64 lowercase hex characters Rust derives from the
 * vault salt are accepted, never an arbitrary path.
 */
internal class TrustedUnlockStore(
    private val directory: File,
    private val keys: UnlockKeys,
) {
    fun deviceSecure(): Boolean = keys.deviceSecure()

    /**
     * Whether a usable record exists. A record whose sentinel is gone or that
     * no longer parses is deleted here — the switch is off for real, not just
     * displayed as off.
     */
    fun available(token: String): Boolean {
        val file = record(token)
        val bytes = read(file) ?: return false
        val sealed = UnlockRecord.decode(bytes)
        if (sealed == null || !keys.sentinelIntact(sentinelAlias(token))) {
            remove(token)
            return false
        }
        return true
    }

    /** Seals [password] for this device; the caller's copy is wiped afterwards. */
    fun protect(token: String, password: ByteArray) {
        record(token)
        if (password.isEmpty() || password.size > UnlockRecord.MAX_SECRET) {
            throw UnlockFailure("bad_password", "信任本机支持1至${UnlockRecord.MAX_SECRET}个UTF-8字节的主密码")
        }
        // Refused before anything is written or generated: nothing is left behind.
        keys.ensureSentinel(sentinelAlias(token))
        val sealed = keys.seal(sealAlias(token), password)
        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) {
            throw UnlockFailure("io", "无法创建本机解锁缓存目录")
        }
        val target = record(token)
        val staging = File(directory, "${target.name}.${System.nanoTime() and 0xffffffffL}.tmp")
        try {
            FileOutputStream(staging).use { out ->
                out.write(UnlockRecord.encode(sealed))
                out.fd.sync()
            }
            if (!staging.renameTo(target)) throw UnlockFailure("io", "无法发布本机解锁缓存；原缓存保留")
        } finally {
            staging.delete()
        }
    }

    /**
     * Opens the record. A changed device credential, a key that cannot decrypt
     * any more or a damaged record each delete the record before failing —
     * the switch is off and the master password is asked for again.
     */
    fun unprotect(token: String): ByteArray {
        val file = record(token)
        val bytes = read(file)
            ?: throw UnlockFailure("not_enabled", "当前库没有可用的本机解锁缓存，请手动输入主密码")
        val sealed = UnlockRecord.decode(bytes)
        if (sealed == null) {
            remove(token)
            throw UnlockFailure("corrupt", "本机解锁缓存损坏，信任本机已关闭；请手动输入主密码")
        }
        if (!keys.sentinelIntact(sentinelAlias(token))) {
            remove(token)
            throw UnlockFailure("credential_changed", "设备锁屏已更改，信任本机已关闭；请手动输入主密码")
        }
        return try {
            keys.open(sealAlias(token), sealed)
        } catch (e: GeneralSecurityException) {
            remove(token)
            throw UnlockFailure("invalidated", "本机解锁缓存无法解开，信任本机已关闭；请手动输入主密码")
        }
    }

    /** Deletes the record and both keys; a missing record is fine. */
    fun remove(token: String) {
        val file = record(token)
        if (file.exists() && !file.delete()) throw UnlockFailure("io", "无法删除当前库的本机解锁缓存")
        keys.delete(sealAlias(token))
        keys.delete(sentinelAlias(token))
    }

    /** Bounded read; null when there is no record, `io` when it cannot be read. */
    private fun read(file: File): ByteArray? {
        if (!file.exists()) return null
        if (!file.isFile) throw UnlockFailure("io", "本机解锁缓存不是普通文件")
        val length = file.length()
        if (length > MAX_FILE_BYTES) throw UnlockFailure("io", "本机解锁缓存超过容量")
        return try {
            FileInputStream(file).use { it.readBytes() }
        } catch (e: IOException) {
            throw UnlockFailure("io", "无法读取本机解锁缓存")
        }
    }

    companion object {
        private val TOKEN = Regex("^[a-f0-9]{64}$")
        private const val ALIAS_PREFIX = "hspterm.unlock."
        private const val MAX_FILE_BYTES = UnlockRecord.MAX_SECRET + UnlockRecord.TAG_BYTES + UnlockRecord.IV_BYTES + 16L

        fun sealAlias(token: String): String = "$ALIAS_PREFIX${validate(token)}"

        fun sentinelAlias(token: String): String = "$ALIAS_PREFIX${validate(token)}.sentinel"

        private fun validate(token: String): String {
            if (!TOKEN.matches(token)) throw UnlockFailure("bad_token", "配置库解锁标识无效")
            return token
        }
    }

    private fun record(token: String): File = File(directory, "${Companion.validate(token)}.bin")
}
