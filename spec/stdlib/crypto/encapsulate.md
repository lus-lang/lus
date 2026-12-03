---
name: crypto.encapsulate
module: crypto
kind: function
since: 2.0.0
stability: unstable
origin: lus
params:
  - name: key
    type: userdata
  - name: seed
    type: vector
    optional: true
returns:
  - name: ciphertext
    type: vector
  - name: secret
    type: vector
---

Draws a new shared secret for an ML-KEM-1024 key and returns the ciphertext that carries it and the secret, as two vectors.

- `key` is an ML-KEM-1024 [`crypto.key`](/manual/api#crypto.importkey). A private key encapsulates to its own public key.
- `seed` is the 32-byte message m of FIPS 203, which fixes the result. It exists for known-answer tests. Without it, m comes from the secure random source, which is the only safe source in a real exchange.

The ciphertext is 1568 bytes and the secret is 32 bytes. The holder of the private key recovers the same secret from the ciphertext with [`crypto.decapsulate`](/manual/api#crypto.decapsulate). The secret is a key for a symmetric cipher, such as the 32-byte key of `crypto.encrypt`, or input to [`crypto.hkdf`](/manual/api#crypto.hkdf) when one exchange gives several keys.

A `key` that is not a key object raises `bad argument #1 to 'encapsulate' (crypto.key expected, got vector)` with its type. A key of another type raises `bad argument #1 to 'encapsulate' (ML-KEM key expected)`. A `seed` that is not a vector of 32 bytes raises `bad argument #2 to 'encapsulate' (32-byte vector expected)`.

The following example sends a file key to the holder of an ML-KEM-1024 key, who recovers it and decrypts the file.

```lus
local secret_key, public_key = crypto.keypair("ml-kem-1024")

-- The sender encrypts with a fresh secret and sends the ciphertext along.
local ct, key = crypto.encapsulate(public_key)
local nonce = crypto.random(12)
local body, tag = crypto.encrypt("aes-256-gcm", key, nonce, "package index")

-- The receiver recovers the secret and decrypts.
local received = crypto.decapsulate(secret_key, ct)
print(vector.tostring(crypto.decrypt("aes-256-gcm", received, nonce, body, tag)))
--> package index
```
