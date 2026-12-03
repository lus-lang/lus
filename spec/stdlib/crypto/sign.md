---
name: crypto.sign
module: crypto
kind: function
since: 2.0.0
stability: unstable
origin: lus
params:
  - name: key
    type: userdata|vector
  - name: message
    type: string|vector
  - name: algorithm
    type: string
    optional: true
  - name: options
    type: table
    optional: true
returns: vector
---

Returns the signature of `message` under a secret key, as a vector.

- `key` is a private [`crypto.key`](/manual/api#crypto.importkey), or an Ed25519 secret key from [`crypto.keypair`](/manual/api#crypto.keypair) as a vector of 32 bytes.
- `message` is a string or a vector of any length. A string contributes its WTF-8 bytes.
- `algorithm` is a JOSE algorithm name in lowercase, `"eddsa"`, `"es256"`, `"es384"`, `"rs256"`, `"rs384"`, `"rs512"`, `"ps256"`, `"ps384"`, or `"ps512"`, or `"ml-dsa-87"` for ML-DSA-87 of FIPS 204. A JOSE header names the algorithm in uppercase, so a program that reads one passes `header.alg:lower()`.
- `options` is a table. Its one field, `deterministic`, is a boolean that defaults to `false`. When it is `true`, ECDSA takes its nonce from the key and the message alone, by RFC 6979. ML-DSA-87 signs with the deterministic variant of FIPS 204. Either way the same key and message always give the same signature. Ed25519 and RS signatures are deterministic in every case. PS signatures always need a random salt.

An Ed25519, EC, or ML-DSA-87 key implies its algorithm, so `algorithm` may be `nil`. An RSA key signs with PKCS #1 v1.5 (`rs`) or PSS (`ps`), so it requires the algorithm. PSS uses MGF1 with the same hash and a salt as long as the digest, as JSON Web Signatures fix it.

The result is 64 bytes for Ed25519 and ES256, 96 bytes for ES384, 4627 bytes for ML-DSA-87, and as long as the modulus for RSA. ECDSA signatures are the two numbers `r` and `s` side by side, the form of JSON Web Signatures and WebCrypto. By default ECDSA, ML-DSA-87, and PS signatures mix in fresh random bytes, so two signatures of one message differ and both verify. The random bytes are mixed with values derived from the key and the message, so a weak random source alone cannot leak the key. Every RSA signature is checked against the public key before it is returned, so a fault or a key with mismatched parts raises `RSA signature failed its verification check` and never releases a signature.

A `key` of the wrong type raises `bad argument #1 to 'sign' (crypto.key or vector expected, got string)` with its type. A public key raises `bad argument #1 to 'sign' (private key expected)`. An ML-KEM-1024 key raises `bad argument #1 to 'sign' (signature key expected)`. An RSA key without an algorithm raises `bad argument #3 to 'sign' (RSA key requires an algorithm)`. An algorithm of another key type raises `bad argument #3 to 'sign' (algorithm 'es256' does not fit an RSA key)`. An `options` value that is not a table raises `bad argument #4 to 'sign' (table expected, got string)` with its type. A `deterministic` field that is not a boolean raises `bad argument #4 to 'sign' (option 'deterministic' must be a boolean)`. Deterministic signing with a PS algorithm raises `bad argument #4 to 'sign' (algorithm 'ps256' cannot sign deterministically)`. A `message` that is neither a string, a number, nor a vector raises `bad argument #2 to 'sign' (string or vector expected, got table)` with its type.

The following example signs a release manifest with Ed25519, signs a token header with a P-256 key, then signs a package index with ML-DSA-87, twice with the same deterministic result.

```lus
local secret, public = crypto.keypair()
local manifest = tojson({ name = "app", version = "1.4.0" })
local sig = crypto.sign(secret, manifest)
print(#sig, crypto.verify(public, manifest, sig))  --> 64  true

local ec = crypto.keypair("p-256")
local es = crypto.sign(ec, "eyJhbGciOiJFUzI1NiJ9.e30")
print(#es, crypto.verify(ec:public(), "eyJhbGciOiJFUzI1NiJ9.e30", es))  --> 64  true

local pq = crypto.keypair("ml-dsa-87")
local a = crypto.sign(pq, "index v42", nil, { deterministic = true })
local b = crypto.sign(pq, "index v42", nil, { deterministic = true })
print(#a, crypto.equal(a, b), crypto.verify(pq:public(), "index v42", a))  --> 4627  true  true
```
