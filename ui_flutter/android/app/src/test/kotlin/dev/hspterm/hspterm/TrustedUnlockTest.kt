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
import javax.crypto.AEADBadTagException

/**
 * JVM unit tests for the "信任本机" store: file format, token validation and
 * the lifecycle of a record (protect / unprotect / self-disable / remove).
 * The Android Keystore itself is behind [UnlockKeys] and replaced by an
 * in-memory fake here; the real provider is exercised on the emulator only.
 */
class TrustedUnlockTest {
    private class FakeKeys : UnlockKeys {
        val sealed = mutableMapOf<String, MutableMap<Pair<ByteArray, ByteArray>, ByteArray>>()
        val sentinels = mutableSetOf<String>()
        val deleted = mutableListOf<String>()
        var secure = true
        var rejectOpen = false

        override fun seal(alias: String, plain: ByteArray): Sealed {
            val iv = ByteArray(UnlockRecord.IV_BYTES) { (it * 7).toByte() }
            val cipher = ByteArray(UnlockRecord.TAG_BYTES + plain.size) { ((it + plain.size) * 13).toByte() }
            sealed.getOrPut(alias) { mutableMapOf() }[iv.copyOf() to cipher.copyOf()] = plain.copyOf()
            return Sealed(iv, cipher)
        }

        override fun open(alias: String, sealed: Sealed): ByteArray {
            if (rejectOpen) throw AEADBadTagException("synthetic tag mismatch")
            val entry = this.sealed[alias]?.entries?.firstOrNull {
                it.key.first.contentEquals(sealed.iv) && it.key.second.contentEquals(sealed.sealed)
            } ?: throw InvalidKeyException("sealing key is gone")
            return entry.value.copyOf()
        }

        override fun ensureSentinel(alias: String) {
            if (!secure) throw UnlockFailure("no_lock_screen", "synthetic: no lock screen")
            sentinels += alias
        }

        override fun sentinelIntact(alias: String): Boolean = alias in sentinels

        override fun delete(alias: String) {
            deleted += alias
            sentinels -= alias
            sealed -= alias
        }

        override fun deviceSecure(): Boolean = secure
    }

    private lateinit var directory: File
    private lateinit var keys: FakeKeys
    private lateinit var store: TrustedUnlockStore

    @Before
    fun setUp() {
        directory = Files.createTempDirectory("hspterm-unlock-").toFile()
        keys = FakeKeys()
        store = TrustedUnlockStore(directory, keys)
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
    fun recordRoundTripsAndRejectsAnythingElse() {
        val iv = ByteArray(UnlockRecord.IV_BYTES) { 1 }
        val sealed = ByteArray(UnlockRecord.TAG_BYTES + 5) { 2 }
        val bytes = UnlockRecord.encode(Sealed(iv, sealed))
        assertEquals("HSPKS001".length + UnlockRecord.IV_BYTES + sealed.size, bytes.size)
        val decoded = UnlockRecord.decode(bytes)
        assertNotNull(decoded)
        assertArrayEquals(iv, decoded!!.iv)
        assertArrayEquals(sealed, decoded.sealed)
        // Below the smallest possible record (magic + IV + GCM tag).
        assertNull(UnlockRecord.decode(bytes.copyOfRange(0, 8 + UnlockRecord.IV_BYTES + UnlockRecord.TAG_BYTES - 1)))
        assertNull(UnlockRecord.decode("XSPKS001".toByteArray() + bytes.copyOfRange(8, bytes.size)))
        assertNull(UnlockRecord.decode(bytes + ByteArray(UnlockRecord.MAX_SECRET) { 7 }))
    }

    @Test
    fun protectSealsWithoutPlaintextAndAsksForALockScreenFirst() {
        val password = "synthetic-master-主密码".toByteArray()
        store.protect(TOKEN, password)
        val bytes = record(TOKEN).readBytes()
        assertTrue(bytes.size >= "HSPKS001".length + UnlockRecord.IV_BYTES + UnlockRecord.TAG_BYTES)
        assertFalse(String(bytes, Charsets.ISO_8859_1).contains("synthetic-master"))
        assertTrue(keys.sentinels.contains(TrustedUnlockStore.sentinelAlias(TOKEN)))
        assertTrue(keys.sealed.containsKey(TrustedUnlockStore.sealAlias(TOKEN)))
        // No lock screen: nothing is generated and nothing is written.
        val other = "b".repeat(64)
        keys.secure = false
        expectFailure("no_lock_screen") { store.protect(other, password) }
        assertFalse(record(other).exists())
        assertFalse(keys.sealed.containsKey(TrustedUnlockStore.sealAlias(other)))
    }

    @Test
    fun unprotectReturnsThePasswordAndASentinelThatVanishedTurnsTheSwitchOff() {
        val password = "synthetic-master".toByteArray()
        store.protect(TOKEN, password)
        assertTrue(store.available(TOKEN))
        assertArrayEquals(password, store.unprotect(TOKEN))
        assertTrue(record(TOKEN).exists())
        // The device credential changed: Keystore dropped the sentinel.
        keys.sentinels.clear()
        expectFailure("credential_changed") { store.unprotect(TOKEN) }
        assertFalse(record(TOKEN).exists())
        assertEquals(2, keys.deleted.size)
        assertTrue(keys.deleted.containsAll(listOf(TrustedUnlockStore.sealAlias(TOKEN), TrustedUnlockStore.sentinelAlias(TOKEN))))
        assertFalse(store.available(TOKEN))
    }

    @Test
    fun aKeyThatCannotDecryptAnyMoreTurnsTheSwitchOff() {
        store.protect(TOKEN, "synthetic-master".toByteArray())
        keys.rejectOpen = true
        expectFailure("invalidated") { store.unprotect(TOKEN) }
        assertFalse(record(TOKEN).exists())
        assertTrue(keys.deleted.contains(TrustedUnlockStore.sealAlias(TOKEN)))
        expectFailure("not_enabled") { store.unprotect(TOKEN) }
    }

    @Test
    fun removeDeletesTheRecordAndBothKeys() {
        store.protect(TOKEN, "synthetic-master".toByteArray())
        store.remove(TOKEN)
        assertFalse(record(TOKEN).exists())
        assertEquals(listOf(TrustedUnlockStore.sealAlias(TOKEN), TrustedUnlockStore.sentinelAlias(TOKEN)), keys.deleted)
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
        // A record whose sentinel vanished: same.
        store.protect(TOKEN, "synthetic-master".toByteArray())
        keys.sentinels.clear()
        assertFalse(store.available(TOKEN))
        assertFalse(record(TOKEN).exists())
        assertTrue(keys.deleted.contains(TrustedUnlockStore.sealAlias(TOKEN)))
    }

    @Test
    fun tokensAreValidatedBeforeAnyPathIsTouched() {
        for (bad in listOf("", "../escape", "A".repeat(64), "a".repeat(63), "a".repeat(65), "g".repeat(64))) {
            expectFailure("bad_token") { store.available(bad) }
            expectFailure("bad_token") { store.unprotect(bad) }
            expectFailure("bad_token") { store.remove(bad) }
        }
        assertEquals(0, directory.listFiles()!!.size)
    }

    @Test
    fun passwordBoundsAreEnforcedBeforeTheKeystoreIsTouched() {
        expectFailure("bad_password") { store.protect(TOKEN, ByteArray(0)) }
        expectFailure("bad_password") { store.protect(TOKEN, ByteArray(UnlockRecord.MAX_SECRET + 1)) }
        assertFalse(record(TOKEN).exists())
        assertTrue(keys.sentinels.isEmpty())
        val largest = ByteArray(UnlockRecord.MAX_SECRET)
        store.protect(TOKEN, largest)
        assertArrayEquals(largest, store.unprotect(TOKEN))
    }

    @Test
    fun deviceSecurityIsReportedFromTheKeys() {
        assertTrue(store.deviceSecure())
        keys.secure = false
        assertFalse(store.deviceSecure())
    }

    private companion object {
        val TOKEN = "0123456789abcdef".repeat(4)
    }
}
