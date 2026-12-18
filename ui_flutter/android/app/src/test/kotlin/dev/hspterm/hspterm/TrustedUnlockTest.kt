package dev.hspterm.hspterm

import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.security.InvalidKeyException
import javax.crypto.Cipher
import javax.crypto.AEADBadTagException

/**
 * JVM unit tests for the "信任本机" store: file format, token validation and
 * the lifecycle of a record (protect / unprotect / self-disable / remove) in
 * both protection modes. The Android Keystore itself is behind [UnlockKeys]
 * and the system prompt behind [CipherAuthorizer]; both are replaced by
 * in-memory fakes here, the real providers are exercised on the emulator only.
 */
class TrustedUnlockTest {
    private class FakeKeys : UnlockKeys {
        val keys = mutableMapOf<String, UnlockMode>()
        val sealed = mutableMapOf<String, MutableMap<Pair<ByteArray, ByteArray>, ByteArray>>()
        val deleted = mutableListOf<String>()
        var secure = true
        var apiLevel = 30
        var rejectOpen = false

        override fun deviceSecure(): Boolean = secure

        override fun systemAuthBlocker(): String? = when {
            apiLevel < 30 -> "api_level"
            !secure -> "no_lock_screen"
            else -> null
        }

        override fun generate(alias: String, mode: UnlockMode) {
            keys[alias] = mode
        }

        override fun exists(alias: String): Boolean = keys.containsKey(alias)

        override fun seal(alias: String, plain: ByteArray, mode: UnlockMode, authorize: CipherAuthorizer): Sealed {
            assertEquals(keys[alias], mode)
            if (mode == UnlockMode.SYSTEM) {
                assertNotNull(authorize.authorize(Cipher.getInstance("AES/GCM/NoPadding"), AndroidUnlockKeys.ENABLE))
            }
            val iv = ByteArray(UnlockRecord.IV_BYTES) { (it * 7).toByte() }
            val cipher = ByteArray(UnlockRecord.TAG_BYTES + plain.size) { ((it + plain.size) * 13).toByte() }
            sealed.getOrPut(alias) { mutableMapOf() }[iv.copyOf() to cipher.copyOf()] = plain.copyOf()
            return Sealed(mode, iv, cipher)
        }

        override fun open(alias: String, sealed: Sealed, authorize: CipherAuthorizer): ByteArray {
            if (rejectOpen) throw UnlockFailure("invalidated", "synthetic: key refuses")
            if (!keys.containsKey(alias)) throw UnlockFailure("credential_changed", "synthetic: key gone")
            // The real provider runs the cipher through the authorizer for
            // SYSTEM keys only; a fake cipher instance stands in for it.
            if (sealed.mode == UnlockMode.SYSTEM) {
                assertNotNull(authorize.authorize(Cipher.getInstance("AES/GCM/NoPadding"), AndroidUnlockKeys.UNLOCK))
            }
            val entry = this.sealed[alias]?.entries?.firstOrNull {
                it.key.first.contentEquals(sealed.iv) && it.key.second.contentEquals(sealed.sealed)
            } ?: throw InvalidKeyException("sealing key is gone")
            return entry.value.copyOf()
        }

        override fun delete(alias: String) {
            deleted += alias
            sealed -= alias
            keys -= alias
        }
    }

    private lateinit var directory: File
    private lateinit var keys: FakeKeys
    private lateinit var lines: MutableList<String>
    private lateinit var store: TrustedUnlockStore
    private var authorizations = 0

    /** The user passes the system prompt every time. */
    private val passing: CipherAuthorizer = CipherAuthorizer { cipher, _ ->
        authorizations++
        cipher
    }

    /** The user backs out of the system prompt. */
    private val cancelling: CipherAuthorizer = CipherAuthorizer { _, _ ->
        authorizations++
        throw UnlockFailure("cancelled", "synthetic: cancelled")
    }

    @Before
    fun setUp() {
        directory = Files.createTempDirectory("hspterm-unlock-").toFile()
        keys = FakeKeys()
        lines = mutableListOf()
        store = TrustedUnlockStore(directory, keys) { lines += it }
        authorizations = 0
    }

    @After
    fun tearDown() {
        directory.deleteRecursively()
    }

    private fun record(token: String) = File(directory, "$token.bin")

    private fun expectFailure(code: String, action: () -> Unit) {
        try {
            action()
        } catch (e: UnlockFailure) {
            assertEquals(code, e.code)
            return
        }
        fail("expected UnlockFailure($code)")
    }

    @Test
    fun recordRoundTripsWithItsModeAndRejectsAnythingElse() {
        for (mode in UnlockMode.entries) {
            val iv = ByteArray(UnlockRecord.IV_BYTES) { 1 }
            val sealed = ByteArray(UnlockRecord.TAG_BYTES + 5) { 2 }
            val bytes = UnlockRecord.encode(Sealed(mode, iv, sealed))
            assertEquals("HSPKS002".length + 1 + UnlockRecord.IV_BYTES + sealed.size, bytes.size)
            val decoded = UnlockRecord.decode(bytes)
            assertNotNull(decoded)
            assertEquals(mode, decoded!!.mode)
            assertArrayEquals(iv, decoded.iv)
            assertArrayEquals(sealed, decoded.sealed)
            assertFalse(UnlockRecord.legacy(bytes))
            // Below the smallest possible record (magic + mode + IV + GCM tag).
            assertNull(UnlockRecord.decode(bytes.copyOfRange(0, 8 + 1 + UnlockRecord.IV_BYTES + UnlockRecord.TAG_BYTES - 1)))
            assertNull(UnlockRecord.decode("XSPKS002".toByteArray() + bytes.copyOfRange(8, bytes.size)))
            assertNull(UnlockRecord.decode(bytes + ByteArray(UnlockRecord.MAX_SECRET) { 7 }))
        }
    }

    @Test
    fun thePreviousBuildsRecordIsRecognisedAsLegacy() {
        val legacy = "HSPKS001".toByteArray() + ByteArray(UnlockRecord.IV_BYTES + UnlockRecord.TAG_BYTES + 3)
        assertTrue(UnlockRecord.legacy(legacy))
        assertNull(UnlockRecord.decode(legacy))
        // Retired with its own reason, key aliases included; nothing prompts.
        record(TOKEN).writeBytes(legacy)
        expectFailure("legacy_record") { store.unprotect(TOKEN, passing) }
        assertFalse(record(TOKEN).exists())
        assertTrue(keys.deleted.contains(TrustedUnlockStore.sealAlias(TOKEN)))
        assertTrue(keys.deleted.contains(TrustedUnlockStore.legacySentinelAlias(TOKEN)))
        assertEquals(0, authorizations)
    }

    @Test
    fun systemModeSealsWithoutPlaintextAndOnlyWithALockScreen() {
        val password = "synthetic-master-主密码".toByteArray()
        store.protect(TOKEN, password, UnlockMode.SYSTEM, passing)
        val bytes = record(TOKEN).readBytes()
        assertTrue(bytes.size >= "HSPKS002".length + 1 + UnlockRecord.IV_BYTES + UnlockRecord.TAG_BYTES)
        assertFalse(String(bytes, Charsets.ISO_8859_1).contains("synthetic-master"))
        assertEquals(UnlockMode.SYSTEM, keys.keys[TrustedUnlockStore.sealAlias(TOKEN)])
        assertEquals(1, authorizations)
        assertEquals(UnlockMode.SYSTEM, store.mode(TOKEN))
        // No lock screen: nothing is generated, nothing is written, nothing prompts.
        val other = "b".repeat(64)
        keys.secure = false
        authorizations = 0
        expectFailure("no_lock_screen") { store.protect(other, password, UnlockMode.SYSTEM, passing) }
        assertFalse(record(other).exists())
        assertFalse(keys.exists(TrustedUnlockStore.sealAlias(other)))
        assertEquals(0, authorizations)
        // Android without the platform prompt: same, whatever the lock screen.
        keys.secure = true
        keys.apiLevel = 29
        expectFailure("unsupported_device") { store.protect(other, password, UnlockMode.SYSTEM, passing) }
        assertFalse(record(other).exists())
    }

    @Test
    fun plainModeIsOnlyForDevicesWithoutALockScreenAndNeverPrompts() {
        val password = "synthetic-master".toByteArray()
        keys.secure = false
        store.protect(TOKEN, password, UnlockMode.PLAIN, passing)
        assertEquals(0, authorizations)
        assertEquals(UnlockMode.PLAIN, store.mode(TOKEN))
        // A device with a lock screen must use the system verification.
        keys.secure = true
        val other = "b".repeat(64)
        expectFailure("lock_screen_set") { store.protect(other, password, UnlockMode.PLAIN, passing) }
        assertFalse(record(other).exists())
        assertFalse(keys.exists(TrustedUnlockStore.sealAlias(other)))
    }

    @Test
    fun unprotectReturnsThePasswordAfterTheSystemPromptAndASentinelThatVanishedTurnsTheSwitchOff() {
        val password = "synthetic-master".toByteArray()
        store.protect(TOKEN, password, UnlockMode.SYSTEM, passing)
        assertTrue(store.available(TOKEN))
        assertArrayEquals(password, store.unprotect(TOKEN, passing))
        assertEquals(2, authorizations)
        assertTrue(record(TOKEN).exists())
        // The device credential changed: Keystore dropped the key.
        keys.keys.clear()
        expectFailure("credential_changed") { store.unprotect(TOKEN, passing) }
        assertFalse(record(TOKEN).exists())
        // The record's own removal deleted both aliases (after protect's own clean-up).
        assertEquals(
            listOf(TrustedUnlockStore.sealAlias(TOKEN), TrustedUnlockStore.legacySentinelAlias(TOKEN)),
            keys.deleted.takeLast(2),
        )
        assertFalse(store.available(TOKEN))
        assertNull(store.mode(TOKEN))
    }

    @Test
    fun aCancelledPromptLeavesTheRecordAndTheSwitchAlone() {
        val password = "synthetic-master".toByteArray()
        store.protect(TOKEN, password, UnlockMode.SYSTEM, passing)
        expectFailure("cancelled") { store.unprotect(TOKEN, cancelling) }
        assertTrue(record(TOKEN).exists())
        assertTrue(keys.exists(TrustedUnlockStore.sealAlias(TOKEN)))
        assertTrue(store.available(TOKEN))
        // The next launch asks again and opens with the password.
        assertArrayEquals(password, store.unprotect(TOKEN, passing))
        // Cancelling while enabling stores nothing.
        val other = "b".repeat(64)
        expectFailure("cancelled") { store.protect(other, password, UnlockMode.SYSTEM, cancelling) }
        assertFalse(record(other).exists())
        assertFalse(keys.exists(TrustedUnlockStore.sealAlias(other)))
    }

    @Test
    fun aKeyThatCannotDecryptAnyMoreTurnsTheSwitchOff() {
        store.protect(TOKEN, "synthetic-master".toByteArray(), UnlockMode.SYSTEM, passing)
        keys.rejectOpen = true
        expectFailure("invalidated") { store.unprotect(TOKEN, passing) }
        assertFalse(record(TOKEN).exists())
        assertTrue(keys.deleted.contains(TrustedUnlockStore.sealAlias(TOKEN)))
        expectFailure("not_enabled") { store.unprotect(TOKEN, passing) }
    }

    @Test
    fun aLockScreenSetAfterTheFactRetiresTheUnpromptedRecord() {
        keys.secure = false
        store.protect(TOKEN, "synthetic-master".toByteArray(), UnlockMode.PLAIN, passing)
        assertEquals(0, authorizations)
        assertTrue(store.available(TOKEN))
        keys.secure = true
        assertFalse(store.available(TOKEN))
        assertFalse(record(TOKEN).exists())
        assertTrue(lines.any { it.contains("reason=lock_screen_added") })
    }

    @Test
    fun removeDeletesTheRecordAndBothAliases() {
        store.protect(TOKEN, "synthetic-master".toByteArray(), UnlockMode.SYSTEM, passing)
        store.remove(TOKEN)
        assertFalse(record(TOKEN).exists())
        assertEquals(
            listOf(TrustedUnlockStore.sealAlias(TOKEN), TrustedUnlockStore.legacySentinelAlias(TOKEN)),
            keys.deleted.takeLast(2),
        )
        assertFalse(store.available(TOKEN))
        // Removing a record that is already gone is fine.
        store.remove(TOKEN)
    }

    @Test
    fun availableIsFalseForMissingRecordsAndDeletesUnusableOnes() {
        assertFalse(store.available(TOKEN))
        assertTrue(keys.deleted.isEmpty())
        // A record that no longer parses is unusable material: gone on read.
        record(TOKEN).writeBytes("garbage".toByteArray())
        assertFalse(store.available(TOKEN))
        assertFalse(record(TOKEN).exists())
        // A record whose key vanished: same.
        store.protect(TOKEN, "synthetic-master".toByteArray(), UnlockMode.SYSTEM, passing)
        keys.keys.clear()
        assertFalse(store.available(TOKEN))
        assertFalse(record(TOKEN).exists())
        assertTrue(keys.deleted.contains(TrustedUnlockStore.sealAlias(TOKEN)))
    }

    @Test
    fun tokensAreValidatedBeforeAnyPathIsTouched() {
        for (bad in listOf("", "../escape", "A".repeat(64), "a".repeat(63), "a".repeat(65), "g".repeat(64))) {
            expectFailure("bad_token") { store.available(bad) }
            expectFailure("bad_token") { store.unprotect(bad, passing) }
            expectFailure("bad_token") { store.remove(bad) }
            expectFailure("bad_token") { store.protect(bad, ByteArray(1), UnlockMode.SYSTEM, passing) }
        }
        assertEquals(0, directory.listFiles()!!.size)
        assertEquals(0, authorizations)
    }

    @Test
    fun passwordBoundsAreEnforcedBeforeTheKeystoreIsTouched() {
        expectFailure("bad_password") { store.protect(TOKEN, ByteArray(0), UnlockMode.SYSTEM, passing) }
        expectFailure("bad_password") { store.protect(TOKEN, ByteArray(UnlockRecord.MAX_SECRET + 1), UnlockMode.SYSTEM, passing) }
        assertFalse(record(TOKEN).exists())
        assertTrue(keys.keys.isEmpty())
        assertEquals(0, authorizations)
        val largest = ByteArray(UnlockRecord.MAX_SECRET)
        keys.secure = false
        store.protect(TOKEN, largest, UnlockMode.PLAIN, passing)
        assertArrayEquals(largest, store.unprotect(TOKEN, passing))
    }

    @Test
    fun capabilitiesFollowTheDeviceAndThePlatform() {
        // Lock screen on a current Android: system verification, no direct mode.
        val secure = store.capabilities()
        assertTrue(secure.lockScreen)
        assertTrue(secure.systemAuth)
        assertFalse(secure.plainAllowed)
        assertNull(secure.blocker)
        assertEquals(mapOf("lockScreen" to true, "systemAuth" to true, "plainAllowed" to false, "blocker" to null), secure.toMap())
        // No lock screen (a car head unit): the direct mode only.
        keys.secure = false
        val plain = store.capabilities()
        assertFalse(plain.lockScreen)
        assertFalse(plain.systemAuth)
        assertTrue(plain.plainAllowed)
        assertNull(plain.blocker)
        // A lock screen on an Android without the platform prompt: neither.
        keys.secure = true
        keys.apiLevel = 29
        val none = store.capabilities()
        assertTrue(none.lockScreen)
        assertFalse(none.systemAuth)
        assertFalse(none.plainAllowed)
        assertEquals("api_level", none.blocker)
        // Without a lock screen even an old Android offers the direct mode.
        keys.secure = false
        assertNull(store.capabilities().blocker)
    }

    @Test
    fun fixedMessagesExistForEveryReasonCode() {
        for (code in TrustedUnlockStore.PERMANENT + UnlockPrompt.CANCELLED + UnlockPrompt.AUTH_FAILED +
            UnlockPrompt.PROMPT_UNAVAILABLE + UnlockPrompt.ACTIVITY_GONE + "not_enabled") {
            assertTrue(TrustedUnlockStore.messageFor(code).isNotBlank())
        }
        assertEquals("cancelled", UnlockPrompt.reasonFor(android.hardware.biometrics.BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED))
        assertEquals("cancelled", UnlockPrompt.reasonFor(android.hardware.biometrics.BiometricPrompt.BIOMETRIC_ERROR_CANCELED))
        assertEquals("prompt_unavailable", UnlockPrompt.reasonFor(android.hardware.biometrics.BiometricPrompt.BIOMETRIC_ERROR_NO_DEVICE_CREDENTIAL))
        assertEquals("auth_failed", UnlockPrompt.reasonFor(android.hardware.biometrics.BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT))
        assertEquals(UnlockMode.SYSTEM, UnlockMode.fromWire("system"))
        assertEquals(UnlockMode.PLAIN, UnlockMode.fromWire("plain"))
        assertNull(UnlockMode.fromWire("other"))
        assertNull(UnlockMode.fromWire(null))
    }

    private companion object {
        val TOKEN = "0123456789abcdef".repeat(4)
    }
}
