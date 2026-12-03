---
name: crypto.decapsulate
module: crypto
kind: function
since: 2.0.0
stability: unstable
origin: lus
params:
  - name: key
    type: userdata
  - name: ciphertext
    type: vector
returns: vector
---

Returns the shared secret that an ML-KEM-1024 ciphertext carries, as a vector of 32 bytes.

- `key` is a private ML-KEM-1024 [`crypto.key`](/manual/api#crypto.importkey).
- `ciphertext` is a vector of 1568 bytes from [`crypto.encapsulate`](/manual/api#crypto.encapsulate).

Decapsulation never fails on a ciphertext of the right length. A ciphertext that was made for another key or changed on the way gives a secret derived from the key and the ciphertext, the implicit rejection of FIPS 203, so the two sides end up with different secrets. A program detects the mismatch when a message encrypted under the sender's secret fails to decrypt, which `crypto.decrypt` reports by returning `nil`.

A `key` that is not a key object raises `bad argument #1 to 'decapsulate' (crypto.key expected, got vector)` with its type. A key of another type raises `bad argument #1 to 'decapsulate' (ML-KEM key expected)`. A public key raises `bad argument #1 to 'decapsulate' (private key expected)`. A `ciphertext` of another length raises `bad argument #2 to 'decapsulate' (1568-byte vector expected)`.

The following example shows a tampered ciphertext giving a secret that differs from the sender's.

```lus
local secret_key, public_key = crypto.keypair("ml-kem-1024")
local ct, sent = crypto.encapsulate(public_key)
print(crypto.equal(crypto.decapsulate(secret_key, ct), sent))  --> true

vector.set(ct, 1, vector.get(ct, 1) ~ 1)
print(crypto.equal(crypto.decapsulate(secret_key, ct), sent))  --> false
```
