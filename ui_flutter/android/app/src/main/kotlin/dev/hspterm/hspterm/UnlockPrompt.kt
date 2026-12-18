package dev.hspterm.hspterm

import android.app.Activity
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.util.Log
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher

/**
 * [CipherAuthorizer] through the platform system prompt
 * (`android.hardware.biometrics.BiometricPrompt`, Android 11+): the cipher of
 * a per-use authentication-bound key travels in the prompt's `CryptoObject`,
 * and the system lets it finish only after it verified the user with a strong
 * biometric (fingerprint / face) or the lock-screen credential (PIN, pattern,
 * password). The prompt is the system's own window; nothing about the secret
 * passes through it.
 *
 * [authorize] blocks the calling (channel worker) thread until the prompt is
 * answered. The activity must be in the foreground when the prompt goes up:
 * the start-up attempt is issued while the first frame is still being drawn,
 * so the call waits for the activity's window focus first.
 *
 * [UNVERIFIED device]: exercised on an x86_64 emulator (API 35) with a PIN
 * and an enrolled fingerprint only.
 */
internal class UnlockPrompt(private val activity: Activity) : CipherAuthorizer {
    private class Outcome(val cipher: Cipher?, val reason: String)

    /** The prompt in flight, for [cancel]; written on the main thread only. */
    @Volatile
    private var signal: CancellationSignal? = null

    override fun authorize(cipher: Cipher, purpose: String): Cipher {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            throw UnlockFailure("prompt_unavailable", "此设备系统版本不支持系统验证")
        }
        awaitForeground()
        val done = CountDownLatch(1)
        var outcome: Outcome? = null
        activity.runOnUiThread {
            if (activity.isFinishing || activity.isDestroyed) {
                Log.i(TAG, "prompt purpose=$purpose result=activity_gone")
                outcome = Outcome(null, ACTIVITY_GONE)
                done.countDown()
                return@runOnUiThread
            }
            val callback = object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                    val authorized = result.cryptoObject?.cipher
                    // The system verified the user and authorized this operation;
                    // the cipher it hands back is the one that was handed in.
                    Log.i(TAG, "prompt purpose=$purpose result=${if (authorized != null) "ok" else "no_crypto"}")
                    outcome = Outcome(authorized, if (authorized != null) "ok" else AUTH_FAILED)
                    done.countDown()
                }

                override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
                    val reason = reasonFor(errorCode)
                    Log.i(TAG, "prompt purpose=$purpose result=$reason code=$errorCode")
                    outcome = Outcome(null, reason)
                    done.countDown()
                }

                override fun onAuthenticationFailed() {
                    // A biometric was not recognized; the prompt stays up.
                    Log.i(TAG, "prompt purpose=$purpose result=retry")
                }
            }
            val cancel = CancellationSignal()
            try {
                val prompt = BiometricPrompt.Builder(activity)
                    .setTitle("HSPTerm")
                    .setSubtitle(if (purpose == AndroidUnlockKeys.ENABLE) "开启信任本机" else "解锁 HSPTerm")
                    // Exactly the authenticators the key is bound to (the prompt's
                    // bit flags: BIOMETRIC_STRONG 0x0F, DEVICE_CREDENTIAL 1<<15 —
                    // not the keymaster values of the same names in KeyProperties);
                    // with the credential allowed the system offers "use PIN"
                    // instead of a negative button, and the user backs out with
                    // Cancel / Back.
                    .setAllowedAuthenticators(
                        BiometricManager.Authenticators.BIOMETRIC_STRONG or
                            BiometricManager.Authenticators.DEVICE_CREDENTIAL,
                    )
                    .build()
                signal = cancel
                prompt.authenticate(BiometricPrompt.CryptoObject(cipher), cancel, activity.mainExecutor, callback)
                Log.i(TAG, "prompt purpose=$purpose result=shown")
            } catch (error: Exception) {
                // Refused before anything was shown (activity state, service
                // missing); only the class name and the framework's own fixed
                // message (letters, digits, spaces) are logged.
                val detail = error.message?.replace(Regex("[^A-Za-z0-9 ]"), "")?.take(80)
                Log.w(TAG, "prompt purpose=$purpose result=error class=${error.javaClass.simpleName} detail=$detail")
                signal = null
                outcome = Outcome(null, PROMPT_UNAVAILABLE)
                done.countDown()
            }
        }
        try {
            done.await()
        } finally {
            // Only this thread's prompt; a later one owns the field by then.
            signal = null
        }
        val result = outcome ?: throw UnlockFailure(PROMPT_UNAVAILABLE, "系统验证没有返回结果")
        return result.cipher ?: throw UnlockFailure(result.reason, TrustedUnlockStore.messageFor(result.reason))
    }

    /** Ends a prompt in flight (the activity is going away); API 30+. */
    fun cancel() {
        signal?.cancel()
    }

    /** The system refuses a prompt for an app that is not in the foreground. */
    private fun awaitForeground() {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(FOREGROUND_WAIT_SECONDS)
        while (!activity.hasWindowFocus()) {
            if (activity.isFinishing || activity.isDestroyed) {
                Log.i(TAG, "foreground result=activity_gone")
                throw UnlockFailure(ACTIVITY_GONE, "应用正在退出，未进行系统验证")
            }
            if (System.nanoTime() >= deadline) {
                Log.i(TAG, "foreground result=timeout")
                throw UnlockFailure(PROMPT_UNAVAILABLE, "应用尚未进入前台，未进行系统验证")
            }
            Thread.sleep(50)
        }
    }

    companion object {
        const val TAG = "HSPTermUnlock"
        private const val FOREGROUND_WAIT_SECONDS = 10L

        /** Fixed reasons; the messages are the store's (no payload). */
        const val CANCELLED = "cancelled"
        const val AUTH_FAILED = "auth_failed"
        const val PROMPT_UNAVAILABLE = "prompt_unavailable"
        const val ACTIVITY_GONE = "activity_gone"

        /** `cancelled`: the user backed out; `prompt_unavailable`: nothing could be shown. */
        fun reasonFor(errorCode: Int): String = when (errorCode) {
            BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED,
            BiometricPrompt.BIOMETRIC_ERROR_CANCELED,
            -> CANCELLED

            BiometricPrompt.BIOMETRIC_ERROR_NO_DEVICE_CREDENTIAL,
            BiometricPrompt.BIOMETRIC_ERROR_NO_BIOMETRICS,
            BiometricPrompt.BIOMETRIC_ERROR_HW_NOT_PRESENT,
            BiometricPrompt.BIOMETRIC_ERROR_HW_UNAVAILABLE,
            BiometricPrompt.BIOMETRIC_ERROR_NOT_ENABLED_FOR_APPS,
            BiometricPrompt.BIOMETRIC_ERROR_SECURITY_UPDATE_REQUIRED,
            BiometricPrompt.BIOMETRIC_ERROR_NO_SPACE,
            -> PROMPT_UNAVAILABLE

            // Lockout (too many attempts), timeout, processing and vendor errors.
            else -> AUTH_FAILED
        }
    }
}
