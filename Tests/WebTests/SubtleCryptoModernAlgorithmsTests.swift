import Foundation
import JavaScript
import Testing

@testable import Web

@Suite("Web Crypto Modern Algorithms (ChaCha20-Poly1305 & SHA-3)")
struct SubtleCryptoModernAlgorithmsTests {
    private static let jsHelpers = """
        function toHex(buf) {
          return Array.from(new Uint8Array(buf)).map(b => b.toString(16).padStart(2, "0")).join("");
        }
        function fromHex(hex) {
          const out = new Uint8Array(hex.length / 2);
          for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
          return out;
        }
        function ascii(str) {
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
        _ = try context.performMicrotaskCheckpoint()
        let outcome = try context.evaluate("result")
        let outcomeText = try context.string(outcome)
        #expect(outcomeText == "ok", "Unexpected JS outcome: \(outcomeText)")
    }

    @Test("FIPS 202 SHA3-256, SHA3-384, and SHA3-512 digest vectors")
    func sha3DigestVectors() throws {
        try runAsync(
            """
            const subtle = crypto.subtle;

            // Empty input
            assertEq(
              toHex(await subtle.digest("SHA3-256", new Uint8Array(0))),
              "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a",
              "SHA3-256 empty"
            );
            assertEq(
              toHex(await subtle.digest("SHA3-384", new Uint8Array(0))),
              "0c63a75b845e4f7d01107d852e4c2485c51a50aaaa94fc61995e71bbee983a2ac3713831264adb47fb6bd1e058d5f004",
              "SHA3-384 empty"
            );
            assertEq(
              toHex(await subtle.digest("SHA3-512", new Uint8Array(0))),
              "a69f73cca23a9ac5c8b567dc185a756e97c982164fe25859e0d1dcc1475c80a615b2123af1f5f94c11e3e9402c3ac558f500199d95b6d3e301758586281dcd26",
              "SHA3-512 empty"
            );

            // "abc" with case-insensitive string and algorithm object forms
            assertEq(
              toHex(await subtle.digest("sha3-256", ascii("abc"))),
              "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532",
              "SHA3-256 abc"
            );
            assertEq(
              toHex(await subtle.digest({ name: "sha3-384" }, ascii("abc"))),
              "ec01498288516fc926459f58e2c6ad8df9b473cb0fc08c2596da7cf0e49be4b298d88cea927ac7f539f1edf228376d25",
              "SHA3-384 abc"
            );
            assertEq(
              toHex(await subtle.digest({ name: "SHA3-512" }, ascii("abc"))),
              "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0",
              "SHA3-512 abc"
            );

            // Exact rate boundary (136 bytes for SHA3-256) and multi-block (200 bytes)
            const a136 = ascii("a".repeat(136));
            const a200 = ascii("a".repeat(200));
            assertEq(
              toHex(await subtle.digest("SHA3-256", a136)),
              "3fc5559f14db8e453a0a3091edbd2bc25e11528d81c66fa570a4efdcc2695ee1",
              "SHA3-256 136 bytes"
            );
            assertEq(
              toHex(await subtle.digest("SHA3-256", a200)),
              "cce34485baf2bf2aca99b94833892a4f52896d3d153f7b840cc4f9fe695f1387",
              "SHA3-256 200 bytes"
            );
            assertEq(
              toHex(await subtle.digest("SHA3-384", a200)),
              "f97756776c1874724c94a8008f7f155553b4bf00fbf8fbeac246624ad59c258a3c0977d9f2543d7cbd75b9ac8fdc0d40",
              "SHA3-384 200 bytes"
            );
            assertEq(
              toHex(await subtle.digest("SHA3-512", a200)),
              "eae6c85c6904f11075de9f9d5e1064371d000510fa3d2d79d40cf9be34892fb01859d0a0234e138bcb0ad5c84f6c0dca226a414b0c9a2897cb695f5185fe36ec",
              "SHA3-512 200 bytes"
            );
            """
        )
    }

    @Test("HMAC, HKDF, and PBKDF2 with SHA3-256, SHA3-384, and SHA3-512")
    func sha3HmacHkdfAndPbkdf2() throws {
        try runAsync(
            """
            const subtle = crypto.subtle;

            // HMAC-SHA3 vectors (short key)
            const msg = ascii("what do ya want for nothing?");
            const hmacVectors = [
              ["SHA3-256", 1088, "c7d4072e788877ae3596bbb0da73b887c9171f93095b294ae857fbe2645e1ba5"],
              ["SHA3-384", 832,  "f1101f8cbf9766fd6764d2ed61903f21ca9b18f57cf3e1a23ca13508a93243ce48c045dc007f26a21b3f5e0e9df4c20a"],
              ["SHA3-512", 576,  "5a4bfeab6166427c7a3647b747292b8384537cdb89afb3bf5665e4c5e709350b287baec921fd7ca0ee7a0c31d022a95e1fc92ba9d77df883960275beb4e62024"],
            ];
            for (const [hash, expectedBlockBits, expectedHex] of hmacVectors) {
              const key = await subtle.importKey("raw", ascii("Jefe"), { name: "HMAC", hash }, true, ["sign", "verify"]);
              const sig = await subtle.sign("HMAC", key, msg);
              assertEq(toHex(sig), expectedHex, "HMAC " + hash);
              assertEq(await subtle.verify("HMAC", key, sig, msg), true, "HMAC verify " + hash);

              const jwk = await subtle.exportKey("jwk", key);
              assertEq(jwk.kty, "oct", "HMAC JWK kty");
              assertEq(jwk.alg, undefined, "HMAC-SHA3 JWK omits alg");
              const reimported = await subtle.importKey("jwk", jwk, { name: "HMAC", hash }, false, ["verify"]);
              assertEq(await subtle.verify("HMAC", reimported, sig, msg), true, "HMAC JWK reimport verify " + hash);

              const generated = await subtle.generateKey({ name: "HMAC", hash }, true, ["sign", "verify"]);
              assertEq(generated.algorithm.length, expectedBlockBits, "HMAC default length " + hash);
            }

            // HMAC-SHA3-256 with key longer than sponge rate (150 > 136 bytes)
            const longKeyBytes = new Uint8Array(150).fill(0xaa);
            const longKey = await subtle.importKey("raw", longKeyBytes, { name: "HMAC", hash: "SHA3-256" }, false, ["sign"]);
            const longSig = await subtle.sign("HMAC", longKey, ascii("Test Using Larger Than Block-Size Key"));
            assertEq(
              toHex(longSig),
              "4aa66809302c19446183cf607e2f4252acdcc5e9b1c166640aef623fea68935e",
              "HMAC-SHA3-256 long key"
            );

            // PBKDF2 with SHA3-256
            const pwKey = await subtle.importKey("raw", ascii("password"), "PBKDF2", false, ["deriveBits", "deriveKey"]);
            const pbkdfBits = await subtle.deriveBits(
              { name: "PBKDF2", hash: "SHA3-256", salt: ascii("salt"), iterations: 10 },
              pwKey,
              256
            );
            assertEq(
              toHex(pbkdfBits),
              "30a385e047f4ef78f3f9a1713b0dd4117b75f418fc1f90b0649c38b6f0dacac4",
              "PBKDF2-SHA3-256"
            );

            // HKDF with SHA3-256
            const hkdfKey = await subtle.importKey("raw", fromHex("0b".repeat(22)), "HKDF", false, ["deriveBits", "deriveKey"]);
            const hkdfBits = await subtle.deriveBits(
              {
                name: "HKDF",
                hash: "SHA3-256",
                salt: fromHex("000102030405060708090a0b0c"),
                info: fromHex("f0f1f2f3f4f5f6f7f8f9"),
              },
              hkdfKey,
              42 * 8
            );
            assertEq(
              toHex(hkdfBits),
              "0c5160501d65021deaf2c14f5abce04c5bd2635abceeba61c2edb6e8ed72674900557728f2c9f2c4c179",
              "HKDF-SHA3-256"
            );

            // deriveKey using HKDF + SHA3-256 to derive a ChaCha20-Poly1305 key
            const derivedC20P = await subtle.deriveKey(
              { name: "HKDF", hash: "SHA3-256", salt: ascii("s"), info: ascii("i") },
              hkdfKey,
              { name: "ChaCha20-Poly1305" },
              true,
              ["encrypt", "decrypt"]
            );
            assertEq(derivedC20P.algorithm.name, "ChaCha20-Poly1305", "derived C20P name");
            assertEq((await subtle.exportKey("raw", derivedC20P)).byteLength, 32, "derived C20P length");

            // SHA3 rejected on RSA and ECDSA with NotSupportedError
            await assertRejects(
              subtle.generateKey(
                { name: "RSA-OAEP", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA3-256" },
                true,
                ["encrypt", "decrypt"]
              ),
              "NotSupportedError",
              "RSA-OAEP rejects SHA3"
            );
            const ecPair = await subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
            await assertRejects(
              subtle.sign({ name: "ECDSA", hash: "SHA3-256" }, ecPair.privateKey, ascii("hi")),
              "NotSupportedError",
              "ECDSA rejects SHA3"
            );
            """
        )
    }

    @Test("ChaCha20-Poly1305 RFC 8439 vector, JWK, wrapKey/unwrapKey, deriveKey, and error parity")
    func chacha20Poly1305FullLifecycleAndErrors() throws {
        try runAsync(
            """
            const subtle = crypto.subtle;

            // 1. Official RFC 8439 Section 2.8.2 AEAD test vector
            const rfcKeyBytes = fromHex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f");
            const rfcIV = fromHex("070000004041424344454647");
            const rfcAAD = fromHex("50515253c0c1c2c3c4c5c6c7");
            const rfcPlaintext = ascii(
              "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it."
            );
            const expectedCiphertextAndTag =
              "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116" +
              "1ae10b594f09e26a7e902ecbd0600691";

            const rfcKey = await subtle.importKey(
              "raw",
              rfcKeyBytes,
              "chacha20-poly1305",
              true,
              ["encrypt", "decrypt"]
            );
            assertEq(rfcKey.type, "secret", "key type");
            assertEq(rfcKey.algorithm.name, "ChaCha20-Poly1305", "canonical name");
            assertEq("length" in rfcKey.algorithm, false, "no length property on C20P key algorithm");

            const encrypted = await subtle.encrypt(
              { name: "ChaCha20-Poly1305", iv: rfcIV, additionalData: rfcAAD },
              rfcKey,
              rfcPlaintext
            );
            assertEq(toHex(encrypted), expectedCiphertextAndTag, "RFC 8439 ciphertext+tag");

            const decrypted = await subtle.decrypt(
              { name: "ChaCha20-Poly1305", iv: rfcIV, additionalData: rfcAAD },
              rfcKey,
              encrypted
            );
            assertEq(toHex(decrypted), toHex(rfcPlaintext), "RFC 8439 decrypt round-trip");

            // Empty plaintext without additionalData produces a 16-byte tag and round-trips
            const emptyCt = await subtle.encrypt(
              { name: "ChaCha20-Poly1305", iv: rfcIV },
              rfcKey,
              new Uint8Array(0)
            );
            assertEq(emptyCt.byteLength, 16, "empty plaintext tag length");
            const emptyPt = await subtle.decrypt(
              { name: "ChaCha20-Poly1305", iv: rfcIV },
              rfcKey,
              emptyCt
            );
            assertEq(emptyPt.byteLength, 0, "empty plaintext round-trip");

            // 2. generateKey + exportKey/importKey (raw & JWK kty: "oct", alg: "C20P")
            const genKey = await subtle.generateKey(
              { name: "ChaCha20-Poly1305" },
              true,
              ["encrypt", "decrypt", "wrapKey", "unwrapKey"]
            );
            const rawExport = await subtle.exportKey("raw", genKey);
            assertEq(rawExport.byteLength, 32, "generated key byte length");

            const jwk = await subtle.exportKey("jwk", genKey);
            assertEq(jwk.kty, "oct", "JWK kty");
            assertEq(jwk.alg, "C20P", "JWK alg");
            assertEq(jwk.ext, true, "JWK ext");
            assertEq(jwk.key_ops.join(","), "encrypt,decrypt,wrapKey,unwrapKey", "JWK key_ops");

            const fromJwk = await subtle.importKey("jwk", jwk, "ChaCha20-Poly1305", true, ["encrypt", "decrypt"]);
            assertEq(toHex(await subtle.exportKey("raw", fromJwk)), toHex(rawExport), "JWK round-trip");

            // 3. wrapKey & unwrapKey (both raw and jwk formats)
            const innerKey = await subtle.generateKey({ name: "ChaCha20-Poly1305" }, true, ["encrypt", "decrypt"]);
            const innerRaw = toHex(await subtle.exportKey("raw", innerKey));
            const wrapIV = fromHex("000102030405060708090a0b");

            const wrappedRaw = await subtle.wrapKey(
              "raw",
              innerKey,
              genKey,
              { name: "ChaCha20-Poly1305", iv: wrapIV, additionalData: ascii("wrap-raw") }
            );
            const unwrappedRaw = await subtle.unwrapKey(
              "raw",
              wrappedRaw,
              genKey,
              { name: "ChaCha20-Poly1305", iv: wrapIV, additionalData: ascii("wrap-raw") },
              "ChaCha20-Poly1305",
              true,
              ["encrypt", "decrypt"]
            );
            assertEq(toHex(await subtle.exportKey("raw", unwrappedRaw)), innerRaw, "wrap/unwrap raw");

            const wrappedJwk = await subtle.wrapKey(
              "jwk",
              innerKey,
              genKey,
              { name: "ChaCha20-Poly1305", iv: wrapIV }
            );
            const unwrappedJwk = await subtle.unwrapKey(
              "jwk",
              wrappedJwk,
              genKey,
              { name: "ChaCha20-Poly1305", iv: wrapIV },
              "ChaCha20-Poly1305",
              true,
              ["encrypt", "decrypt"]
            );
            assertEq(toHex(await subtle.exportKey("raw", unwrappedJwk)), innerRaw, "wrap/unwrap jwk");

            // 4. WebIDL validation & DOMException error parity
            // Tampered ciphertext / wrong AAD / truncated ciphertext -> OperationError
            const tampered = new Uint8Array(encrypted.slice(0));
            tampered[tampered.length - 1] ^= 0x01;
            await assertRejects(
              subtle.decrypt({ name: "ChaCha20-Poly1305", iv: rfcIV, additionalData: rfcAAD }, rfcKey, tampered),
              "OperationError",
              "tampered tag"
            );
            await assertRejects(
              subtle.decrypt({ name: "ChaCha20-Poly1305", iv: rfcIV, additionalData: ascii("wrong") }, rfcKey, encrypted),
              "OperationError",
              "wrong AAD"
            );
            await assertRejects(
              subtle.decrypt({ name: "ChaCha20-Poly1305", iv: rfcIV }, rfcKey, new Uint8Array(15)),
              "OperationError",
              "truncated ciphertext"
            );

            // Wrong IV length -> OperationError; missing IV -> TypeError
            await assertRejects(
              subtle.encrypt({ name: "ChaCha20-Poly1305", iv: new Uint8Array(11) }, rfcKey, ascii("x")),
              "OperationError",
              "short IV"
            );
            await assertRejects(
              subtle.encrypt({ name: "ChaCha20-Poly1305", iv: new Uint8Array(16) }, rfcKey, ascii("x")),
              "OperationError",
              "long IV"
            );
            await assertRejects(
              subtle.encrypt({ name: "ChaCha20-Poly1305" }, rfcKey, ascii("x")),
              "TypeError",
              "missing IV"
            );

            // Invalid key lengths / JWK / formats / usages
            await assertRejects(
              subtle.importKey("raw", new Uint8Array(16), "ChaCha20-Poly1305", true, ["encrypt"]),
              "DataError",
              "16-byte key rejected"
            );
            await assertRejects(
              subtle.importKey("jwk", { ...jwk, alg: "A256GCM" }, "ChaCha20-Poly1305", true, ["encrypt"]),
              "DataError",
              "wrong JWK alg"
            );
            await assertRejects(
              subtle.importKey("jwk", { ...jwk, kty: "RSA" }, "ChaCha20-Poly1305", true, ["encrypt"]),
              "DataError",
              "wrong JWK kty"
            );
            await assertRejects(
              subtle.importKey("pkcs8", new Uint8Array(32), "ChaCha20-Poly1305", true, ["encrypt"]),
              "NotSupportedError",
              "pkcs8 format rejected"
            );
            await assertRejects(
              subtle.generateKey("ChaCha20-Poly1305", true, []),
              "SyntaxError",
              "empty usages rejected"
            );
            await assertRejects(
              subtle.generateKey("ChaCha20-Poly1305", true, ["sign"]),
              "SyntaxError",
              "invalid usage rejected"
            );

            const encryptOnly = await subtle.generateKey("ChaCha20-Poly1305", false, ["encrypt"]);
            await assertRejects(
              subtle.decrypt({ name: "ChaCha20-Poly1305", iv: rfcIV }, encryptOnly, emptyCt),
              "InvalidAccessError",
              "missing decrypt usage"
            );
            await assertRejects(
              subtle.exportKey("raw", encryptOnly),
              "InvalidAccessError",
              "non-extractable export"
            );
            """
        )
    }
}
