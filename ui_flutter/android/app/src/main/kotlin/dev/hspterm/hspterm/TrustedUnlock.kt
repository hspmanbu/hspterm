package dev.hspterm.hspterm

import android.app.KeyguardManager
import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.InvalidKeyException
import java.security.KeyStore
import java.security.UnrecoverableKeyException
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
 * Two protection modes, chosen by the device and stored in the record:
 *
 * - [UnlockMode.SYSTEM] (devices with a lock screen, the default): the sealing
 *   key is bound to the user's authentication *per use*. Nothing can decrypt
 *   the record unless the system itself verified the user first — fingerprint,
 *   face or the lock-screen PIN/pattern/password — through the platform
 *   `BiometricPrompt` carrying the cipher as a `CryptoObject`
 *   ([UnlockPrompt]). Keystore invalidates the key irreversibly when the lock
 *   screen credential changes or is removed (`KeyPermanentlyInvalidatedException`).
 * - [UnlockMode.PLAIN] ("无锁屏设备直接解锁", car head units and similar): the
 *   sealing key carries no authentication binding; it is still generated and
 *   kept inside the Keystore, but anyone who holds the unlocked device opens
 *   the vault without any prompt. Offered only while the device has no secure
 *   lock screen; once a lock screen is set the record is retired.
 *
 * Every stage reports to [log] with fixed words and reason codes only (never
 * a key, password, token or address); the shell forwards them to logcat under
 * `HSPTermUnlock` and the Dart side mirrors the outcome into the run log.
 *
 * [UNVERIFIED device]: the Keystore/prompt path is exercised on an x86_64
 * emulator (API 35); the platform prompt requires Android 11 (API 30).
 */

/** Fixed [code] for the Dart side (never a secret); [message] explains, without payload. */
class UnlockFailure(val code: String, message: String) : IOException(message)

/** How a record's sealing key is protected; [wire] is the Dart-facing name. */
internal enum class UnlockMode(val wire: String) {
    /** Per-use authentication-bound key; the system prompt authorizes every use. */
    SYSTEM("system"),

    /** No authentication binding: the device has no lock screen to bind to. */
    PLAIN("plain"),
    ;

    companion object {
        fun fromWire(value: String?): UnlockMode? = entries.firstOrNull { it.wire == value }
    }
}

/** IV and ciphertext of one sealed record, with the mode its key is protected by. */
internal class Sealed(val mode: UnlockMode, val iv: ByteArray, val sealed: ByteArray)

/**
 * On-disk form of one sealed record: `HSPKS002` + mode byte + 12-byte IV +
 * ciphertext. Anything this build does not accept decodes to null; the previous
 * format (`HSPKS001`, sealed by a key that never went through the system
 * prompt) is recognised as [legacy] so the caller retires it with its own reason.
 */
internal object UnlockRecord {
    private val MAGIC = "HSPKS002".toByteArray(Charsets.US_ASCII)
    private val LEGACY_MAGIC = "HSPKS001".toByteArray(Charsets.US_ASCII)
    private const val MAGIC_BYTES = 8
    private const val MODE_BYTES = 1
    const val IV_BYTES = 12
    const val TAG_BYTES = 16

    /** UTF-8 bytes of a master password; the same bound as the Windows cache. */
    const val MAX_SECRET = 4096
    private const val MAX_BYTES = MAGIC_BYTES + MODE_BYTES + IV_BYTES + MAX_SECRET + TAG_BYTES

    fun encode(sealed: Sealed): ByteArray {
        require(sealed.iv.size == IV_BYTES) { "unlock record IV must be $IV_BYTES bytes" }
        require(sealed.sealed.size in TAG_BYTES..(MAX_SECRET + TAG_BYTES)) { "unlock record out of bounds" }
        return MAGIC + byteArrayOf(sealed.mode.ordinal.toByte()) + sealed.iv + sealed.sealed
    }

    /** True for a record of the previous build (`HSPKS001`). */
    fun legacy(bytes: ByteArray): Boolean =
        bytes.size >= MAGIC_BYTES && bytes.copyOfRange(0, MAGIC_BYTES).contentEquals(LEGACY_MAGIC)

    /** Null for a truncated, legacy, foreign or oversized record. */
    fun decode(bytes: ByteArray): Sealed? {
        if (bytes.size < MAGIC_BYTES + MODE_BYTES + IV_BYTES + TAG_BYTES || bytes.size > MAX_BYTES) return null
        if (!bytes.copyOfRange(0, MAGIC_BYTES).contentEquals(MAGIC)) return null
        val mode = UnlockMode.entries.getOrNull(bytes[MAGIC_BYTES].toInt()) ?: return null
        return Sealed(
            mode,
            bytes.copyOfRange(MAGIC_BYTES + MODE_BYTES, MAGIC_BYTES + MODE_BYTES + IV_BYTES),
            bytes.copyOfRange(MAGIC_BYTES + MODE_BYTES + IV_BYTES, bytes.size),
        )
    }
}

/**
 * Runs an initialized cipher through the system verification and returns the
 * authorized instance. [SYSTEM] keys cannot finish without it. Throws
 * [UnlockFailure] (`cancelled`, `auth_failed`, `prompt_unavailable`) when the
 * user did not pass; the record then stays as it is.
 */
internal fun interface CipherAuthorizer {
    /** [purpose] is `enable` or `unlock`: a fixed word for logs and the prompt subtitle. */
    fun authorize(cipher: Cipher, purpose: String): Cipher
}

/**
 * The Keystore operations behind a record. The Android implementation is
 * [AndroidUnlockKeys]; JVM unit tests substitute an in-memory fake.
 */
internal interface UnlockKeys {
    /** Whether a PIN, pattern or password protects this device. */
    fun deviceSecure(): Boolean

    /**
     * Why the system prompt cannot guard a key here (`api_level` when the
     * platform prompt is absent, `no_lock_screen`), or null when it can.
     */
    fun systemAuthBlocker(): String?

    /** Creates a fresh key under [alias] (an older one is replaced). */
    fun generate(alias: String, mode: UnlockMode)

    fun exists(alias: String): Boolean

    /** Seals [plain] under [alias]; a [SYSTEM] key passes [authorize] first. */
    fun seal(alias: String, plain: ByteArray, mode: UnlockMode, authorize: CipherAuthorizer): Sealed

    /**
     * Opens [sealed]; a [SYSTEM] key passes [authorize] first. Throws
     * `credential_changed` when the key is gone or permanently invalidated,
     * `invalidated` when it cannot decrypt, otherwise the authorizer's code.
     */
    fun open(alias: String, sealed: Sealed, authorize: CipherAuthorizer): ByteArray

    fun delete(alias: String)
}

/** [UnlockKeys] on the Android Keystore provider. */
internal class AndroidUnlockKeys(private val context: Context) : UnlockKeys {
    // Opened on first use inside a channel call: a Keystore outage then
    // surfaces as the channel's `keystore` error (the master password still
    // works) instead of failing the engine's configuration at start-up.
    private val store: KeyStore by lazy {
        KeyStore.getInstance(PROVIDER).apply { load(null) }
    }

    private val keyguard: KeyguardManager
        get() = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager

    /** Null when the alias is absent or the key can no longer be recovered. */
    private fun key(alias: String): SecretKey? = try {
        store.getKey(alias, null) as? SecretKey
    } catch (e: UnrecoverableKeyException) {
        null
    }

    private fun generate(alias: String, builder: KeyGenParameterSpec.Builder): SecretKey =
        KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER)
            .apply { init(builder.build()) }
            .generateKey()

    private fun base(alias: String): KeyGenParameterSpec.Builder =
        KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)

    override fun deviceSecure(): Boolean = keyguard.isDeviceSecure

    override fun systemAuthBlocker(): String? {
        // The platform prompt with a CryptoObject and the lock-screen credential
        // (android.hardware.biometrics.BiometricPrompt.Builder) exists from API 30;
        // the older PromptInfo API is no longer part of the public SDK.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return "api_level"
        if (!deviceSecure()) return "no_lock_screen"
        return null
    }

    override fun generate(alias: String, mode: UnlockMode) {
        if (store.containsAlias(alias)) store.deleteEntry(alias)
        val builder = base(alias)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            // The app itself runs only after the first unlock; this keeps the
            // key unavailable before it all the same.
            builder.setUnlockedDeviceRequired(true)
        }
        if (mode == UnlockMode.SYSTEM) {
            // Authentication for every single use, by the lock-screen credential
            // or a strong biometric: the cipher can only finish after the system
            // prompt authorized this very operation (see UnlockPrompt).
            builder.setUserAuthenticationRequired(true)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                builder.setUserAuthenticationParameters(
                    0,
                    KeyProperties.AUTH_DEVICE_CREDENTIAL or KeyProperties.AUTH_BIOMETRIC_STRONG,
                )
            }
        }
        generate(alias, builder)
    }

    override fun exists(alias: String): Boolean = store.containsAlias(alias)

    override fun seal(alias: String, plain: ByteArray, mode: UnlockMode, authorize: CipherAuthorizer): Sealed {
        val key = key(alias) ?: throw UnlockFailure("invalidated", "本机解锁密钥缺失")
        val cipher = Cipher.getInstance(TRANSFORMATION)
        try {
            // Beginning an encryption is allowed before authentication; finishing
            // it is what the system prompt authorizes.
            cipher.init(Cipher.ENCRYPT_MODE, key)
        } catch (e: GeneralSecurityException) {
            throw UnlockFailure("prompt_unavailable", "此设备无法初始化系统验证用的本机解锁密钥")
        }
        val authorized = if (mode == UnlockMode.SYSTEM) authorize.authorize(cipher, ENABLE) else cipher
        val sealed = try {
            authorized.doFinal(plain)
        } catch (e: GeneralSecurityException) {
            throw UnlockFailure("auth_failed", "系统验证没有授权本机解锁密钥")
        }
        return Sealed(mode, authorized.iv, sealed)
    }

    override fun open(alias: String, sealed: Sealed, authorize: CipherAuthorizer): ByteArray {
        val key = key(alias) ?: throw UnlockFailure("credential_changed", "设备锁屏凭据已变更或本机解锁密钥已失效")
        val cipher = Cipher.getInstance(TRANSFORMATION)
        try {
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed.iv))
        } catch (e: KeyPermanentlyInvalidatedException) {
            // The lock screen credential was changed or removed (or a new
            // biometric enrolled): Keystore will never honor this key again.
            throw UnlockFailure("credential_changed", "设备锁屏凭据已变更或本机解锁密钥已失效")
        } catch (e: UserNotAuthenticatedException) {
            throw UnlockFailure("prompt_unavailable", "此设备要求先完成系统验证才能使用本机解锁密钥")
        } catch (e: InvalidKeyException) {
            throw UnlockFailure("invalidated", "本机解锁密钥不可用")
        }
        val authorized = if (sealed.mode == UnlockMode.SYSTEM) authorize.authorize(cipher, UNLOCK) else cipher
        return try {
            authorized.doFinal(sealed.sealed)
        } catch (e: UserNotAuthenticatedException) {
            throw UnlockFailure("auth_failed", "系统验证没有授权本机解锁密钥")
        } catch (e: GeneralSecurityException) {
            throw UnlockFailure("invalidated", "本机解锁缓存无法解开")
        }
    }

    override fun delete(alias: String) {
        if (store.containsAlias(alias)) store.deleteEntry(alias)
    }

    companion object {
        private const val PROVIDER = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"

        /** Fixed purposes handed to [CipherAuthorizer.authorize]. */
        const val ENABLE = "enable"
        const val UNLOCK = "unlock"
    }
}

/** What the device allows the switch to offer; mirrored to Dart as a map. */
internal class UnlockCapabilities(
    /** A PIN, pattern or password protects the device. */
    val lockScreen: Boolean,
    /** The system prompt can guard a key: the default mode. */
    val systemAuth: Boolean,
    /** The device has no lock screen: the direct (unprompted) mode is offered. */
    val plainAllowed: Boolean,
    /** Why neither mode is available (`api_level`), or null. */
    val blocker: String?,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "lockScreen" to lockScreen,
        "systemAuth" to systemAuth,
        "plainAllowed" to plainAllowed,
        "blocker" to blocker,
    )
}

/**
 * The sealed records on disk: one file per vault token under
 * `files/hspterm/unlock/`, plus one Keystore alias per token (and the legacy
 * sentinel alias of the previous build, deleted with it). Plain JVM logic —
 * the Keystore itself is behind [UnlockKeys]; the system prompt behind
 * [CipherAuthorizer]. Every method validates the token first: only the 64
 * lowercase hex characters Rust derives from the vault salt are accepted,
 * never an arbitrary path.
 */
internal class TrustedUnlockStore(
    private val directory: File,
    private val keys: UnlockKeys,
    private val log: (String) -> Unit = {},
) {
    fun capabilities(): UnlockCapabilities {
        val secure = keys.deviceSecure()
        val blocker = keys.systemAuthBlocker()
        return UnlockCapabilities(
            lockScreen = secure,
            systemAuth = blocker == null,
            plainAllowed = !secure,
            // The direct mode needs no platform prompt: only a device that
            // cannot offer either mode has a blocker worth showing.
            blocker = if (!secure) null else blocker,
        )
    }

    /**
     * Whether a usable record exists. A record that no longer parses, that
     * belongs to another device state (a lock screen was set or removed) or
     * whose key is gone is deleted here — the switch is off for real, not just
     * displayed as off. The key's validity itself is only known when the system
     * prompt authorizes a use: that is checked by [unprotect].
     */
    fun available(token: String): Boolean {
        val bytes = read(record(token)) ?: return false
        val reason = inspect(token, bytes)
        if (reason != null) {
            log("available reason=$reason")
            remove(token)
            return false
        }
        return true
    }

    /** The mode the record of [token] is protected by, or null when there is none. */
    fun mode(token: String): UnlockMode? {
        val bytes = read(record(token)) ?: return null
        return UnlockRecord.decode(bytes)?.mode
    }

    /**
     * Seals [password] for this device under [mode]; the caller's copy is wiped
     * afterwards. Whatever was stored before is removed first, so a refusal or
     * a cancelled prompt leaves the switch off and nothing behind.
     */
    fun protect(token: String, password: ByteArray, mode: UnlockMode, authorize: CipherAuthorizer) {
        record(token)
        if (password.isEmpty() || password.size > UnlockRecord.MAX_SECRET) {
            throw UnlockFailure("bad_password", "信任本机支持1至${UnlockRecord.MAX_SECRET}个UTF-8字节的主密码")
        }
        when (mode) {
            UnlockMode.SYSTEM -> {
                if (!keys.deviceSecure()) {
                    throw UnlockFailure("no_lock_screen", "此设备未设置锁屏，无法进行系统验证")
                }
                keys.systemAuthBlocker()?.let {
                    throw UnlockFailure("unsupported_device", "此设备系统版本不支持系统验证")
                }
            }
            UnlockMode.PLAIN -> {
                if (keys.deviceSecure()) {
                    throw UnlockFailure("lock_screen_set", "设备已设置锁屏，只能使用系统验证")
                }
            }
        }
        remove(token)
        val alias = sealAlias(token)
        keys.generate(alias, mode)
        val sealed = try {
            keys.seal(alias, password, mode, authorize)
        } catch (error: UnlockFailure) {
            keys.delete(alias)
            log("protect mode=${mode.wire} reason=${error.code}")
            throw error
        }
        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) {
            keys.delete(alias)
            throw UnlockFailure("io", "无法创建本机解锁缓存目录")
        }
        val target = record(token)
        val staging = File(directory, "${target.name}.${System.nanoTime() and 0xffffffffL}.tmp")
        try {
            FileOutputStream(staging).use { out ->
                out.write(UnlockRecord.encode(sealed))
                out.fd.sync()
            }
            if (!staging.renameTo(target)) throw UnlockFailure("io", "无法发布本机解锁缓存")
        } finally {
            staging.delete()
        }
        log("protect mode=${mode.wire} reason=ok")
    }

    /**
     * Opens the record. A changed device credential or device state, a key that
     * cannot decrypt any more, a damaged or legacy record each delete the
     * record before failing — the switch is off and the master password is asked
     * for again. A prompt the user cancelled or did not pass leaves the record
     * untouched.
     */
    fun unprotect(token: String, authorize: CipherAuthorizer): ByteArray {
        val bytes = read(record(token))
            ?: throw UnlockFailure("not_enabled", "当前库没有可用的本机解锁缓存，请手动输入主密码")
        val refused = inspect(token, bytes)
        if (refused != null) {
            log("unprotect reason=$refused")
            remove(token)
            throw UnlockFailure(refused, messageFor(refused))
        }
        val sealed = UnlockRecord.decode(bytes) ?: throw UnlockFailure("corrupt", messageFor("corrupt"))
        return try {
            keys.open(sealAlias(token), sealed, authorize).also { log("unprotect mode=${sealed.mode.wire} reason=ok") }
        } catch (error: UnlockFailure) {
            log("unprotect mode=${sealed.mode.wire} reason=${error.code}")
            if (error.code in PERMANENT) remove(token)
            throw error
        }
    }

    /** Deletes the record, its key and the legacy sentinel; a missing record is fine. */
    fun remove(token: String) {
        val file = record(token)
        if (file.exists() && !file.delete()) throw UnlockFailure("io", "无法删除当前库的本机解锁缓存")
        keys.delete(sealAlias(token))
        keys.delete(legacySentinelAlias(token))
    }

    /** Null when the record can be used, else the fixed reason it must be retired for. */
    private fun inspect(token: String, bytes: ByteArray): String? {
        if (UnlockRecord.legacy(bytes)) return "legacy_record"
        val sealed = UnlockRecord.decode(bytes) ?: return "corrupt"
        val secure = keys.deviceSecure()
        return when (sealed.mode) {
            // A lock screen that was removed since: Keystore invalidated the key.
            UnlockMode.SYSTEM -> if (secure) null else "credential_changed"
            // A lock screen that was set since: the unprompted mode must not
            // quietly outlive the protection the user just added to the device.
            UnlockMode.PLAIN -> if (secure) "lock_screen_added" else null
        } ?: if (keys.exists(sealAlias(token))) null else "credential_changed"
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

        /** Records that can never work again: the switch turns itself off. */
        val PERMANENT = setOf("credential_changed", "lock_screen_added", "invalidated", "corrupt", "legacy_record")

        /** Fixed sentences for the codes the shell reports; no payload. */
        fun messageFor(code: String): String = when (code) {
            "credential_changed" -> "锁屏凭据已变更，信任本机已自动关闭；请重新开启"
            "lock_screen_added" -> "设备已设置锁屏，信任本机已自动关闭；请重新开启"
            "invalidated" -> "本机解锁缓存无法解开，信任本机已自动关闭；请手动输入主密码"
            "corrupt" -> "本机解锁缓存损坏，信任本机已自动关闭；请手动输入主密码"
            "legacy_record" -> "本机解锁缓存来自旧版本，信任本机已自动关闭；请手动输入主密码后重新开启"
            "not_enabled" -> "当前库没有可用的本机解锁缓存，请手动输入主密码"
            else -> "本机解锁失败，请手动输入主密码"
        }

        fun sealAlias(token: String): String = "$ALIAS_PREFIX${validate(token)}"

        /** The authentication-bound sentinel of the previous build; only ever deleted. */
        fun legacySentinelAlias(token: String): String = "$ALIAS_PREFIX${validate(token)}.sentinel"

        private fun validate(token: String): String {
            if (!TOKEN.matches(token)) throw UnlockFailure("bad_token", "配置库解锁标识无效")
            return token
        }
    }

    private fun record(token: String): File = File(directory, "${Companion.validate(token)}.bin")
}
