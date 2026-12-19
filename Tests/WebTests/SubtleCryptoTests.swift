import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Web Crypto SubtleCrypto")
struct SubtleCryptoTests {
    private static let jsHelpers = """
        function toHex(buf) {
          return Array.from(new Uint8Array(buf)).map(b => b.toString(16).padStart(2, "0")).join("");
        }
        function fromHex(hex) {
          const out = new Uint8Array(hex.length / 2);
          for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
          return out;
        }
        function bytes(str) {
          const out = new Uint8Array(str.length);
          for (let i = 0; i < str.length; i++) out[i] = str.charCodeAt(i);
          return out;
        }
        function assert(cond, msg) {
          if (!cond) throw new Error("Assertion failed: " + msg);
        }
        function assertEq(actual, expected, msg) {
          if (actual !== expected) throw new Error(msg + ": expected " + expected + ", got " + actual);
        }
        async function assertRejects(promise, expectedName, msg) {
          let rejected = false;
          let actualName = "";
          try {
            await promise;
          } catch (e) {
            rejected = true;
            actualName = e && e.name ? e.name : String(e);
          }
          if (!rejected) throw new Error(msg + ": expected rejection with " + expectedName);
          if (actualName !== expectedName) {
            throw new Error(msg + ": expected " + expectedName + ", got " + actualName);
          }
        }
        """

    private func runAsync(_ program: String) throws {
        let context = JSContext()
        defer { context.invalidate() }
        DOMException.install(in: context)
        WebGlobals.install(in: context, isSecureContext: true)
        try context.evaluate(
            """
            let result = "pending";
            \(Self.jsHelpers)
            (async () => {
              \(program)
            })().then(() => { result = "ok"; }, e => { result = "err:" + (e && e.stack ? e.stack : String(e)); });
            """
        )
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors.isEmpty)
        let result = try context.evaluate("result").description
        #expect(result == "ok", Comment(rawValue: result))
    }

    // MARK: - Exposure & Brand Checks

    @Test(arguments: [
        ("https://example.test/", true),
        ("http://example.test/", false),
    ])
    func windowExposureMatchesSecureContext(address: String, secure: Bool) async throws {
        let page = Page(
            html: """
                <script>
                  const hasSubtle = "subtle" in crypto;
                  const hasSubtleIface = typeof SubtleCrypto === "function";
                  const hasKeyIface = typeof CryptoKey === "function";
                  if (\(secure ? "true" : "false")) {
                    const s = crypto.subtle;
                    if (s === crypto.subtle && s instanceof SubtleCrypto && hasSubtleIface && hasKeyIface) {
                      document.title = "secure";
                    } else {
                      document.title = "bad-secure";
                    }
                  } else {
                    if (!hasSubtle && !hasSubtleIface && !hasKeyIface) {
                      document.title = "insecure";
                    } else {
                      document.title = "bad-insecure";
                    }
                  }
                </script>
                """,
            url: try #require(URL(string: address))
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == (secure ? "secure" : "insecure"))
    }

    @Test func workerExposureMatchesSecureContext() async {
        let secure = DedicatedWorkerRuntime(isSecureContext: true)
        defer { secure.terminate() }
        let secureResult = await secure.run(
            """
            (crypto.subtle instanceof SubtleCrypto) &&
              (crypto.subtle === crypto.subtle) &&
              (typeof CryptoKey === "function") &&
              (typeof SubtleCrypto === "function")
            """
        )
        #expect(secureResult == .value("true"))

        let insecure = DedicatedWorkerRuntime(isSecureContext: false)
        defer { insecure.terminate() }
        let insecureResult = await insecure.run(
            """
            !("subtle" in crypto) &&
              (typeof SubtleCrypto === "undefined") &&
              (typeof CryptoKey === "undefined")
            """
        )
        #expect(insecureResult == .value("true"))
    }

    @Test func brandChecksAndIllegalConstructors() throws {
        try runAsync(
            """
            function throwsType(fn, msg) {
              let ok = false;
              try { fn(); } catch (e) { ok = e instanceof TypeError; }
              assert(ok, msg);
            }
            throwsType(() => new SubtleCrypto(), "new SubtleCrypto()");
            throwsType(() => new CryptoKey(), "new CryptoKey()");
            throwsType(() => Object.getOwnPropertyDescriptor(Crypto.prototype, "subtle").get.call({}), "subtle bad receiver");
            throwsType(() => Object.getOwnPropertyDescriptor(CryptoKey.prototype, "type").get.call({}), "key.type bad receiver");
            throwsType(() => Object.getOwnPropertyDescriptor(CryptoKey.prototype, "extractable").get.call({}), "key.extractable bad receiver");
            throwsType(() => Object.getOwnPropertyDescriptor(CryptoKey.prototype, "algorithm").get.call({}), "key.algorithm bad receiver");
            throwsType(() => Object.getOwnPropertyDescriptor(CryptoKey.prototype, "usages").get.call({}), "key.usages bad receiver");

            await assertRejects(crypto.subtle.digest.call({}, "SHA-256", new Uint8Array(0)), "TypeError", "digest bad receiver");
            await assertRejects(crypto.subtle.generateKey.call({}, { name: "AES-GCM", length: 128 }, true, ["encrypt"]), "TypeError", "generateKey bad receiver");
            await assertRejects(crypto.subtle.importKey.call({}, "raw", new Uint8Array(16), "AES-GCM", true, ["encrypt"]), "TypeError", "importKey bad receiver");
            await assertRejects(crypto.subtle.exportKey.call({}, "raw", {}), "TypeError", "exportKey bad receiver");
            await assertRejects(crypto.subtle.sign.call({}, "HMAC", {}, new Uint8Array(0)), "TypeError", "sign bad receiver");
            await assertRejects(crypto.subtle.verify.call({}, "HMAC", {}, new Uint8Array(0), new Uint8Array(0)), "TypeError", "verify bad receiver");
            await assertRejects(crypto.subtle.encrypt.call({}, { name: "AES-GCM", iv: new Uint8Array(12) }, {}, new Uint8Array(0)), "TypeError", "encrypt bad receiver");
            await assertRejects(crypto.subtle.decrypt.call({}, { name: "AES-GCM", iv: new Uint8Array(12) }, {}, new Uint8Array(0)), "TypeError", "decrypt bad receiver");
            await assertRejects(crypto.subtle.deriveBits.call({}, { name: "HKDF" }, {}, 128), "TypeError", "deriveBits bad receiver");
            await assertRejects(crypto.subtle.deriveKey.call({}, { name: "HKDF" }, {}, { name: "AES-GCM", length: 128 }, true, ["encrypt"]), "TypeError", "deriveKey bad receiver");
            await assertRejects(crypto.subtle.wrapKey.call({}, "raw", {}, {}, "AES-KW"), "TypeError", "wrapKey bad receiver");
            await assertRejects(crypto.subtle.unwrapKey.call({}, "raw", new Uint8Array(24), {}, "AES-KW", "AES-GCM", true, ["encrypt"]), "TypeError", "unwrapKey bad receiver");
            """
        )
    }

    // MARK: - Digest

    @Test func digestKnownVectorsAndCaseInsensitivity() throws {
        try runAsync(
            """
            const msg = bytes("abc");
            const sha1 = await crypto.subtle.digest("SHA-1", msg);
            assertEq(toHex(sha1), "a9993e364706816aba3e25717850c26c9cd0d89d", "SHA-1 abc");

            const sha256 = await crypto.subtle.digest("sha-256", msg);
            assertEq(toHex(sha256), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 abc");

            const sha384 = await crypto.subtle.digest({ name: "ShA-384" }, msg);
            assertEq(toHex(sha384), "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7", "SHA-384 abc");

            const sha512 = await crypto.subtle.digest({ name: "sha-512" }, msg);
            assertEq(toHex(sha512), "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f", "SHA-512 abc");

            // Subarray view with non-zero byteOffset
            const backing = bytes("xxabcxx");
            const slice = new Uint8Array(backing.buffer, 2, 3);
            assertEq(toHex(await crypto.subtle.digest("SHA-256", slice)), toHex(sha256), "view offset");

            await assertRejects(crypto.subtle.digest("MD5", msg), "NotSupportedError", "MD5 rejected");
            """
        )
    }

    // MARK: - HMAC

    @Test func hmacSignVerifyAndImportExport() throws {
        try runAsync(
            """
            // RFC 4231 Test Case 2
            const keyBytes = bytes("Jefe");
            const data = bytes("what do ya want for nothing?");
            const imported = await crypto.subtle.importKey("raw", keyBytes, { name: "hmac", hash: "sha-256" }, true, ["sign", "verify"]);
            assertEq(imported.type, "secret", "type");
            assertEq(imported.extractable, true, "extractable");
            assertEq(imported.algorithm.name, "HMAC", "alg name");
            assertEq(imported.algorithm.hash.name, "SHA-256", "alg hash");
            assertEq(imported.algorithm.length, 32, "alg length");

            const sig = await crypto.subtle.sign("HMAC", imported, data);
            assertEq(toHex(sig), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", "RFC 4231 TC2");
            assertEq(await crypto.subtle.verify("HMAC", imported, sig, data), true, "verify valid");
            const tampered = new Uint8Array(sig.slice(0));
            tampered[0] ^= 1;
            assertEq(await crypto.subtle.verify("HMAC", imported, tampered, data), false, "verify tampered");

            // Export/import raw & JWK
            const raw = await crypto.subtle.exportKey("raw", imported);
            assertEq(toHex(raw), toHex(keyBytes), "export raw");
            const jwk = await crypto.subtle.exportKey("jwk", imported);
            assertEq(jwk.kty, "oct", "jwk kty");
            assertEq(jwk.alg, "HS256", "jwk alg");
            const reimported = await crypto.subtle.importKey("jwk", jwk, { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
            assertEq(await crypto.subtle.verify("HMAC", reimported, sig, data), true, "verify after jwk roundtrip");
            await assertRejects(crypto.subtle.exportKey("raw", reimported), "InvalidAccessError", "non-extractable");
            await assertRejects(crypto.subtle.sign("HMAC", reimported, data), "InvalidAccessError", "missing sign usage");

            // Generate with default length
            const gen = await crypto.subtle.generateKey({ name: "HMAC", hash: "SHA-512" }, true, ["sign", "verify"]);
            assertEq(gen.algorithm.length, 1024, "default SHA-512 length");
            const genSig = await crypto.subtle.sign("HMAC", gen, data);
            assertEq(genSig.byteLength, 64, "SHA-512 sig len");
            assertEq(await crypto.subtle.verify("HMAC", gen, genSig, data), true, "gen verify");

            // Mutating key.algorithm or key.usages does not mutate internal state
            gen.algorithm.name = "OTHER";
            gen.usages.push("encrypt");
            assertEq(gen.algorithm.name, "HMAC", "algorithm cloned");
            assertEq(gen.usages.length, 2, "usages cloned");
            """
        )
    }

    // MARK: - AES (GCM, CBC, CTR, KW)

    @Test func aesGcmCbcCtrEncryptDecryptAndFailures() throws {
        try runAsync(
            """
            const plaintext = bytes("hello web crypto world!");

            // AES-GCM (12-byte IV, 128-bit tag, AAD)
            const gcmKey = await crypto.subtle.generateKey({ name: "aes-gcm", length: 256 }, true, ["encrypt", "decrypt"]);
            const iv12 = fromHex("0102030405060708090a0b0c");
            const aad = bytes("header");
            const ct = await crypto.subtle.encrypt({ name: "AES-GCM", iv: iv12, additionalData: aad }, gcmKey, plaintext);
            assertEq(ct.byteLength, plaintext.length + 16, "GCM ct len");
            const pt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: iv12, additionalData: aad }, gcmKey, ct);
            assertEq(toHex(pt), toHex(plaintext), "GCM roundtrip");

            // Wrong tag fails
            const badCt = new Uint8Array(ct.slice(0));
            badCt[badCt.length - 1] ^= 0xff;
            await assertRejects(crypto.subtle.decrypt({ name: "AES-GCM", iv: iv12, additionalData: aad }, gcmKey, badCt), "OperationError", "GCM bad tag");

            // Wrong AAD fails
            await assertRejects(crypto.subtle.decrypt({ name: "AES-GCM", iv: iv12, additionalData: bytes("other") }, gcmKey, ct), "OperationError", "GCM bad aad");

            // Wrong key fails
            const otherGcmKey = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["decrypt"]);
            await assertRejects(crypto.subtle.decrypt({ name: "AES-GCM", iv: iv12, additionalData: aad }, otherGcmKey, ct), "OperationError", "GCM wrong key");

            // Non-12-byte IV + 96-bit tag (generic GHASH path)
            const iv16 = fromHex("00112233445566778899aabbccddeeff");
            const ct96 = await crypto.subtle.encrypt({ name: "AES-GCM", iv: iv16, additionalData: aad, tagLength: 96 }, gcmKey, plaintext);
            assertEq(ct96.byteLength, plaintext.length + 12, "GCM 96-bit tag len");
            const pt96 = await crypto.subtle.decrypt({ name: "AES-GCM", iv: iv16, additionalData: aad, tagLength: 96 }, gcmKey, ct96);
            assertEq(toHex(pt96), toHex(plaintext), "GCM generic roundtrip");

            // AES-GCM JWK roundtrip
            const gcmJwk = await crypto.subtle.exportKey("jwk", gcmKey);
            assertEq(gcmJwk.alg, "A256GCM", "GCM jwk alg");
            const gcmReimported = await crypto.subtle.importKey("jwk", gcmJwk, "AES-GCM", false, ["decrypt"]);
            const pt2 = await crypto.subtle.decrypt({ name: "AES-GCM", iv: iv12, additionalData: aad }, gcmReimported, ct);
            assertEq(toHex(pt2), toHex(plaintext), "GCM jwk roundtrip");

            // AES-CBC
            const cbcKey = await crypto.subtle.generateKey({ name: "AES-CBC", length: 128 }, true, ["encrypt", "decrypt"]);
            const cbcCt = await crypto.subtle.encrypt({ name: "AES-CBC", iv: iv16 }, cbcKey, plaintext);
            assertEq(cbcCt.byteLength % 16, 0, "CBC block aligned");
            const cbcPt = await crypto.subtle.decrypt({ name: "AES-CBC", iv: iv16 }, cbcKey, cbcCt);
            assertEq(toHex(cbcPt), toHex(plaintext), "CBC roundtrip");
            await assertRejects(crypto.subtle.encrypt({ name: "AES-CBC", iv: iv12 }, cbcKey, plaintext), "OperationError", "CBC bad iv len");

            // AES-CTR
            const ctrKey = await crypto.subtle.generateKey({ name: "AES-CTR", length: 192 }, true, ["encrypt", "decrypt"]);
            const counter = new Uint8Array(16);
            counter[15] = 0xfe;
            const ctrCt = await crypto.subtle.encrypt({ name: "AES-CTR", counter, length: 64 }, ctrKey, plaintext);
            assertEq(ctrCt.byteLength, plaintext.length, "CTR preserves length");
            const ctrPt = await crypto.subtle.decrypt({ name: "AES-CTR", counter, length: 64 }, ctrKey, ctrCt);
            assertEq(toHex(ctrPt), toHex(plaintext), "CTR roundtrip");
            // Overflow with length=1 (max 2 blocks = 32 bytes) on 33 bytes
            await assertRejects(crypto.subtle.encrypt({ name: "AES-CTR", counter, length: 1 }, ctrKey, new Uint8Array(33)), "OperationError", "CTR overflow");
            """
        )
    }

    @Test func aesKwWrapAndUnwrap() throws {
        try runAsync(
            """
            // RFC 3394 Test Vector (128-bit KEK, 128-bit key data)
            const kekBytes = fromHex("000102030405060708090a0b0c0d0e0f");
            const keyData = fromHex("00112233445566778899aabbccddeeff");
            const kek = await crypto.subtle.importKey("raw", kekBytes, "AES-KW", true, ["wrapKey", "unwrapKey"]);
            const target = await crypto.subtle.importKey("raw", keyData, "AES-GCM", true, ["encrypt", "decrypt"]);

            const wrapped = await crypto.subtle.wrapKey("raw", target, kek, "AES-KW");
            assertEq(toHex(wrapped), "1fa68b0a8112b447aef34bd8fb5a7b829d3e862371d2cfe5", "RFC 3394 wrap");

            const unwrapped = await crypto.subtle.unwrapKey("raw", wrapped, kek, "AES-KW", "AES-GCM", true, ["encrypt"]);
            assertEq(toHex(await crypto.subtle.exportKey("raw", unwrapped)), toHex(keyData), "unwrap raw match");

            // JWK wrap/unwrap via AES-GCM
            const wrapGcm = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["wrapKey", "unwrapKey"]);
            const iv = fromHex("000102030405060708090a0b");
            const wrappedJwk = await crypto.subtle.wrapKey("jwk", target, wrapGcm, { name: "AES-GCM", iv });
            const unwrappedJwk = await crypto.subtle.unwrapKey("jwk", wrappedJwk, wrapGcm, { name: "AES-GCM", iv }, "AES-GCM", true, ["encrypt"]);
            assertEq(toHex(await crypto.subtle.exportKey("raw", unwrappedJwk)), toHex(keyData), "unwrap jwk match");

            // Wrong unwrap key fails
            const wrongKek = await crypto.subtle.generateKey({ name: "AES-KW", length: 128 }, false, ["unwrapKey"]);
            await assertRejects(crypto.subtle.unwrapKey("raw", wrapped, wrongKek, "AES-KW", "AES-GCM", true, ["encrypt"]), "OperationError", "wrong KEK");

            // Non-extractable key cannot be wrapped
            const locked = await crypto.subtle.generateKey({ name: "AES-GCM", length: 128 }, false, ["encrypt"]);
            await assertRejects(crypto.subtle.wrapKey("raw", locked, kek, "AES-KW"), "InvalidAccessError", "wrap non-extractable");
            """
        )
    }

    // MARK: - KDF (PBKDF2, HKDF)

    @Test func pbkdf2AndHkdfKnownVectors() throws {
        try runAsync(
            """
            // PBKDF2-HMAC-SHA1 RFC 6070 test vector (c=1, dkLen=20)
            const pw = await crypto.subtle.importKey("raw", bytes("password"), "PBKDF2", false, ["deriveBits", "deriveKey"]);
            const pbkdfBits = await crypto.subtle.deriveBits({
              name: "PBKDF2",
              salt: bytes("salt"),
              iterations: 1,
              hash: "SHA-1"
            }, pw, 160);
            assertEq(toHex(pbkdfBits), "0c60c80f961f0e71f3a9b524af6012062fe037a6", "RFC 6070 c=1");

            const pbkdfKey = await crypto.subtle.deriveKey({
              name: "PBKDF2",
              salt: bytes("salt"),
              iterations: 1000,
              hash: "SHA-256"
            }, pw, { name: "AES-GCM", length: 256 }, true, ["encrypt"]);
            assertEq(pbkdfKey.algorithm.name, "AES-GCM", "derived AES-GCM");
            assertEq(pbkdfKey.algorithm.length, 256, "derived 256");

            // PBKDF2 extractable=true rejected
            await assertRejects(crypto.subtle.importKey("raw", bytes("pw"), "PBKDF2", true, ["deriveBits"]), "SyntaxError", "PBKDF2 extractable");

            // HKDF-SHA256 RFC 5869 Test Case 1
            const ikm = fromHex("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b");
            const salt = fromHex("000102030405060708090a0b0c");
            const info = fromHex("f0f1f2f3f4f5f6f7f8f9");
            const hkdfKey = await crypto.subtle.importKey("raw", ikm, "HKDF", false, ["deriveBits", "deriveKey"]);
            const okm = await crypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt, info }, hkdfKey, 42 * 8);
            assertEq(
              toHex(okm),
              "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865",
              "RFC 5869 TC1"
            );
            """
        )
    }

    // MARK: - ECDSA, ECDH, Ed25519, X25519

    @Test func ecdsaEcdhAndOkpRoundTrips() throws {
        try runAsync(
            """
            const msg = bytes("elliptic test payload");

            // ECDSA P-256 (with SHA-256 and cross-hash SHA-512)
            const ecPair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
            const ecSig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, ecPair.privateKey, msg);
            assertEq(ecSig.byteLength, 64, "P-256 raw IEEE P1363 sig");
            assertEq(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, ecPair.publicKey, ecSig, msg), true, "ECDSA verify");
            assertEq(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, ecPair.publicKey, ecSig, bytes("other")), false, "ECDSA bad msg");

            const ecSig512 = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-512" }, ecPair.privateKey, msg);
            assertEq(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-512" }, ecPair.publicKey, ecSig512, msg), true, "ECDSA P-256 SHA-512");

            // SPKI / PKCS#8 / JWK roundtrip
            const spki = await crypto.subtle.exportKey("spki", ecPair.publicKey);
            const pkcs8 = await crypto.subtle.exportKey("pkcs8", ecPair.privateKey);
            const pub2 = await crypto.subtle.importKey("spki", spki, { name: "ECDSA", namedCurve: "P-256" }, true, ["verify"]);
            const priv2 = await crypto.subtle.importKey("pkcs8", pkcs8, { name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]);
            const ecSig2 = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, priv2, msg);
            assertEq(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, pub2, ecSig2, msg), true, "ECDSA spki/pkcs8");

            const ecJwk = await crypto.subtle.exportKey("jwk", ecPair.privateKey);
            assertEq(ecJwk.kty, "EC", "EC jwk kty");
            assertEq(ecJwk.crv, "P-256", "EC jwk crv");
            const privJwk = await crypto.subtle.importKey("jwk", ecJwk, { name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]);
            const ecSig3 = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, privJwk, msg);
            assertEq(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, pub2, ecSig3, msg), true, "ECDSA jwk");

            // ECDH P-256 key agreement
            const alice = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits", "deriveKey"]);
            const bob = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits", "deriveKey"]);
            const secretA = await crypto.subtle.deriveBits({ name: "ECDH", public: bob.publicKey }, alice.privateKey, 256);
            const secretB = await crypto.subtle.deriveBits({ name: "ECDH", public: alice.publicKey }, bob.privateKey, 256);
            assertEq(toHex(secretA), toHex(secretB), "ECDH shared secret matches");
            assertEq(secretA.byteLength, 32, "ECDH 256 bits");

            // Ed25519
            const ed = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
            const edSig = await crypto.subtle.sign("Ed25519", ed.privateKey, msg);
            assertEq(edSig.byteLength, 64, "Ed25519 sig len");
            assertEq(await crypto.subtle.verify("Ed25519", ed.publicKey, edSig, msg), true, "Ed25519 verify");
            const edSpki = await crypto.subtle.exportKey("spki", ed.publicKey);
            const edPkcs8 = await crypto.subtle.exportKey("pkcs8", ed.privateKey);
            const edPub2 = await crypto.subtle.importKey("spki", edSpki, "Ed25519", true, ["verify"]);
            const edPriv2 = await crypto.subtle.importKey("pkcs8", edPkcs8, "Ed25519", true, ["sign"]);
            const edJwk = await crypto.subtle.exportKey("jwk", edPriv2);
            assertEq(edJwk.kty, "OKP", "Ed25519 jwk kty");
            assertEq(edJwk.crv, "Ed25519", "Ed25519 jwk crv");
            assertEq(await crypto.subtle.verify("Ed25519", edPub2, await crypto.subtle.sign("Ed25519", edPriv2, msg), msg), true, "Ed25519 roundtrip");

            // X25519
            const xA = await crypto.subtle.generateKey("X25519", true, ["deriveBits"]);
            const xB = await crypto.subtle.generateKey("X25519", true, ["deriveBits"]);
            const xSecA = await crypto.subtle.deriveBits({ name: "X25519", public: xB.publicKey }, xA.privateKey, null);
            const xSecB = await crypto.subtle.deriveBits({ name: "X25519", public: xA.publicKey }, xB.privateKey, 256);
            assertEq(toHex(xSecA), toHex(xSecB), "X25519 shared secret matches");
            """
        )
    }

    // MARK: - RSA (OAEP, PKCS1-v1_5, PSS)

    @Test func rsaOaepAndSignatures() throws {
        try runAsync(
            """
            const msg = bytes("rsa test payload");
            const pubExp = new Uint8Array([1, 0, 1]);

            // RSA-OAEP (default empty label + custom label)
            const oaep = await crypto.subtle.generateKey({
              name: "RSA-OAEP",
              modulusLength: 2048,
              publicExponent: pubExp,
              hash: "SHA-256"
            }, true, ["encrypt", "decrypt"]);
            const ct = await crypto.subtle.encrypt("RSA-OAEP", oaep.publicKey, msg);
            const pt = await crypto.subtle.decrypt("RSA-OAEP", oaep.privateKey, ct);
            assertEq(toHex(pt), toHex(msg), "RSA-OAEP roundtrip");

            const label = bytes("context-label");
            const ctL = await crypto.subtle.encrypt({ name: "RSA-OAEP", label }, oaep.publicKey, msg);
            const ptL = await crypto.subtle.decrypt({ name: "RSA-OAEP", label }, oaep.privateKey, ctL);
            assertEq(toHex(ptL), toHex(msg), "RSA-OAEP label roundtrip");
            await assertRejects(crypto.subtle.decrypt({ name: "RSA-OAEP", label: bytes("wrong") }, oaep.privateKey, ctL), "OperationError", "RSA-OAEP wrong label");

            // Export/import spki, pkcs8, jwk
            const spki = await crypto.subtle.exportKey("spki", oaep.publicKey);
            const pkcs8 = await crypto.subtle.exportKey("pkcs8", oaep.privateKey);
            const jwk = await crypto.subtle.exportKey("jwk", oaep.privateKey);
            assertEq(jwk.kty, "RSA", "RSA jwk kty");
            assertEq(jwk.alg, "RSA-OAEP-256", "RSA jwk alg");
            const pub2 = await crypto.subtle.importKey("spki", spki, { name: "RSA-OAEP", hash: "SHA-256" }, true, ["encrypt"]);
            const priv2 = await crypto.subtle.importKey("pkcs8", pkcs8, { name: "RSA-OAEP", hash: "SHA-256" }, true, ["decrypt"]);
            assertEq(toHex(await crypto.subtle.decrypt("RSA-OAEP", priv2, await crypto.subtle.encrypt("RSA-OAEP", pub2, msg))), toHex(msg), "RSA spki/pkcs8");
            const privJwk = await crypto.subtle.importKey("jwk", jwk, { name: "RSA-OAEP", hash: "SHA-256" }, false, ["decrypt"]);
            assertEq(toHex(await crypto.subtle.decrypt("RSA-OAEP", privJwk, ct)), toHex(msg), "RSA jwk");

            // RSASSA-PKCS1-v1_5
            const pkcs1 = await crypto.subtle.generateKey({
              name: "RSASSA-PKCS1-v1_5",
              modulusLength: 2048,
              publicExponent: pubExp,
              hash: "SHA-256"
            }, true, ["sign", "verify"]);
            const sig1 = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", pkcs1.privateKey, msg);
            assertEq(await crypto.subtle.verify("RSASSA-PKCS1-v1_5", pkcs1.publicKey, sig1, msg), true, "PKCS1 verify");
            assertEq(await crypto.subtle.verify("RSASSA-PKCS1-v1_5", pkcs1.publicKey, sig1, bytes("bad")), false, "PKCS1 bad msg");

            // RSA-PSS (default saltLength=32 + custom saltLength=20)
            const pss = await crypto.subtle.generateKey({
              name: "RSA-PSS",
              modulusLength: 2048,
              publicExponent: pubExp,
              hash: "SHA-256"
            }, true, ["sign", "verify"]);
            const sigPss = await crypto.subtle.sign({ name: "RSA-PSS", saltLength: 32 }, pss.privateKey, msg);
            assertEq(await crypto.subtle.verify({ name: "RSA-PSS", saltLength: 32 }, pss.publicKey, sigPss, msg), true, "PSS default salt");
            const sigPss20 = await crypto.subtle.sign({ name: "RSA-PSS", saltLength: 20 }, pss.privateKey, msg);
            assertEq(await crypto.subtle.verify({ name: "RSA-PSS", saltLength: 20 }, pss.publicKey, sigPss20, msg), true, "PSS custom salt");
            assertEq(await crypto.subtle.verify({ name: "RSA-PSS", saltLength: 32 }, pss.publicKey, sigPss20, msg), false, "PSS wrong salt");
            """
        )
    }

    // MARK: - Usage & Validation Errors

    @Test func extractabilityUsageAndValidationRejections() throws {
        try runAsync(
            """
            // Empty usages for secret key
            await assertRejects(crypto.subtle.generateKey({ name: "AES-GCM", length: 128 }, true, []), "SyntaxError", "empty AES usages");
            // Invalid usage for AES-KW
            await assertRejects(crypto.subtle.generateKey({ name: "AES-KW", length: 128 }, true, ["encrypt"]), "SyntaxError", "invalid AES-KW usage");
            // Wrong algorithm usage
            const aes = await crypto.subtle.generateKey({ name: "AES-GCM", length: 128 }, false, ["encrypt"]);
            await assertRejects(crypto.subtle.decrypt({ name: "AES-GCM", iv: new Uint8Array(12) }, aes, new Uint8Array(16)), "InvalidAccessError", "missing decrypt");
            await assertRejects(crypto.subtle.exportKey("raw", aes), "InvalidAccessError", "export non-extractable");
            await assertRejects(crypto.subtle.sign("HMAC", aes, new Uint8Array(1)), "InvalidAccessError", "alg mismatch");
            // Unsupported algorithm
            await assertRejects(crypto.subtle.generateKey({ name: "NOPE" }, true, ["encrypt"]), "NotSupportedError", "unknown alg");
            // JWK validation errors
            await assertRejects(crypto.subtle.importKey("jwk", { kty: "RSA", k: "AA" }, { name: "AES-GCM" }, true, ["encrypt"]), "DataError", "wrong jwk kty");
            await assertRejects(crypto.subtle.importKey("jwk", { kty: "oct", k: "AAAAAAAAAAAAAAAAAAAAAA", ext: false }, { name: "AES-GCM" }, true, ["encrypt"]), "DataError", "jwk ext false");
            await assertRejects(crypto.subtle.importKey("jwk", { kty: "oct", k: "AAAAAAAAAAAAAAAAAAAAAA", use: "other" }, { name: "AES-GCM" }, true, ["encrypt"]), "DataError", "jwk unknown use");
            assertEq(SubtleCrypto.prototype.deriveBits.length, 2, "deriveBits length");
            // Intrinsic JSON in wrapKey/unwrapKey("jwk") and DataError on malformed unwrapped JSON
            const wrapper = await crypto.subtle.generateKey({ name: "AES-GCM", length: 128 }, true, ["encrypt", "wrapKey", "unwrapKey"]);
            const target = await crypto.subtle.generateKey({ name: "HMAC", hash: "SHA-256" }, true, ["sign"]);
            const iv = new Uint8Array(12);
            const savedJSON = globalThis.JSON;
            globalThis.JSON = null;
            try {
              const wrapped = await crypto.subtle.wrapKey("jwk", target, wrapper, { name: "AES-GCM", iv });
              const unwrapped = await crypto.subtle.unwrapKey("jwk", wrapped, wrapper, { name: "AES-GCM", iv }, { name: "HMAC", hash: "SHA-256" }, true, ["sign"]);
              assertEq(unwrapped.algorithm.name, "HMAC", "intrinsic JSON unwrap");
              const badCipher = await crypto.subtle.encrypt({ name: "AES-GCM", iv }, wrapper, bytes("not json"));
              await assertRejects(crypto.subtle.unwrapKey("jwk", badCipher, wrapper, { name: "AES-GCM", iv }, { name: "HMAC", hash: "SHA-256" }, true, ["sign"]), "DataError", "malformed unwrapped JWK JSON");
            } finally {
              globalThis.JSON = savedJSON;
            }
            """
        )
    }
}
