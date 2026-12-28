package app.tether.core

import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

fun randomBytes(n: Int) = ByteArray(n).also { SecureRandom().nextBytes(it) }
fun ByteArray.hex() = joinToString("") { "%02x".format(it) }
fun String.unhex() = chunked(2).map { it.toInt(16).toByte() }.toByteArray()
fun sha256(vararg parts: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").run { parts.forEach(::update); digest() }

private fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray =
    Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); parts.forEach(::update); doFinal() }

/** One direction of an encrypted channel (Noise CipherState with AES-256-GCM). */
class CipherState(key: ByteArray) {
    private val key = SecretKeySpec(key, "AES")
    private val cipher = Cipher.getInstance("AES/GCM/NoPadding")
    private var counter = 0L

    private fun run(mode: Int, data: ByteArray, aad: ByteArray): ByteArray {
        check(counter >= 0) { "Channel exhausted" }
        val nonce = ByteBuffer.allocate(12).putInt(0).putLong(counter++).array()
        cipher.init(mode, key, GCMParameterSpec(128, nonce))
        if (aad.isNotEmpty()) cipher.updateAAD(aad)
        return cipher.doFinal(data)
    }
    fun seal(plain: ByteArray, aad: ByteArray = ByteArray(0)) = run(Cipher.ENCRYPT_MODE, plain, aad)
    fun open(data: ByteArray, aad: ByteArray = ByteArray(0)) = run(Cipher.DECRYPT_MODE, data, aad)
}

/** Initiator side of Noise_IKpsk2_25519_AESGCM_SHA256. The phone always dials, so it never needs the other side. */
class NoiseInitiator(prologue: ByteArray, staticKey: ByteArray, private val remoteStatic: ByteArray, ephemeral: ByteArray = randomBytes(32)) {
    private val s = X25519PrivateKeyParameters(staticKey, 0)
    private val e = X25519PrivateKeyParameters(ephemeral, 0)
    private var h = "Noise_IKpsk2_25519_AESGCM_SHA256".toByteArray()
    private var ck = h
    private var cipher: CipherState? = null

    init { mixHash(prologue); mixHash(remoteStatic) }

    fun writeMessage1(): ByteArray {
        val ePub = e.generatePublicKey().encoded
        mixHash(ePub); mixKey(ePub)
        mixKey(dh(e, remoteStatic))
        val encS = encryptAndHash(s.generatePublicKey().encoded)
        mixKey(dh(s, remoteStatic))
        return ePub + encS + encryptAndHash(ByteArray(0))
    }

    fun readMessage2(m: ByteArray, psk: ByteArray) {
        require(m.size == 48) { "Bad handshake" }
        val re = m.copyOfRange(0, 32)
        mixHash(re); mixKey(re)
        mixKey(dh(e, re))
        mixKey(dh(s, re))
        val k = hkdf(psk, 3)
        ck = k[0]; mixHash(k[1]); cipher = CipherState(k[2])
        val c = m.copyOfRange(32, 48)
        cipher!!.open(c, h); mixHash(c)
    }

    /** (send, receive) */
    fun split(): Pair<CipherState, CipherState> = hkdf(ByteArray(0), 2).let { CipherState(it[0]) to CipherState(it[1]) }

    /** Six digits both people compare while pairing. */
    val shortCode: String get() {
        val n = ByteBuffer.wrap(hmac(h, "tether pairing code".toByteArray())).int.toLong() and 0xffffffffL
        return "%06d".format(n % 1_000_000)
    }

    private fun dh(a: X25519PrivateKeyParameters, b: ByteArray) = ByteArray(32).also { a.generateSecret(X25519PublicKeyParameters(b, 0), it, 0) }
    private fun hkdf(ikm: ByteArray, n: Int): List<ByteArray> {
        val temp = hmac(ck, ikm)
        val out = mutableListOf<ByteArray>()
        for (i in 1..n) out += hmac(temp, out.lastOrNull() ?: ByteArray(0), byteArrayOf(i.toByte()))
        return out
    }
    private fun mixHash(d: ByteArray) { h = sha256(h, d) }
    private fun mixKey(ikm: ByteArray) { val k = hkdf(ikm, 2); ck = k[0]; cipher = CipherState(k[1]) }
    private fun encryptAndHash(d: ByteArray) = cipher!!.seal(d, h).also { mixHash(it) }

    companion object {
        fun publicKey(private: ByteArray): ByteArray = X25519PrivateKeyParameters(private, 0).generatePublicKey().encoded
    }
}
