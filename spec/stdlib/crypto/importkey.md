---
name: crypto.importkey
module: crypto
kind: function
since: 2.0.0
stability: unstable
origin: lus
params:
  - name: data
    type: string|vector|table
  - name: algorithm
    type: string
    optional: true
returns: userdata
---

Reads an RSA, EC, Ed25519, ML-DSA-87, or ML-KEM-1024 key and returns it as a `crypto.key` object.

- A string that starts with `-----BEGIN` is PEM text. The labels `PRIVATE KEY` (PKCS #8), `PUBLIC KEY` (SubjectPublicKeyInfo), `RSA PRIVATE KEY` and `RSA PUBLIC KEY` (PKCS #1), and `EC PRIVATE KEY` (SEC1) are read. A block of EC parameters before the key, which `openssl ecparam -genkey` writes, is skipped.
- A string that starts with `{` is a JSON Web Key as JSON text.
- A table is a JSON Web Key with its members as fields.
- A vector holds the DER bytes of any of the PEM layouts.
- A vector with an `algorithm` holds the raw bytes of a key of that algorithm, which `key:export("raw")` writes.

`algorithm` is `"ed25519"`, `"p-256"`, `"p-384"`, `"ml-dsa-87"`, or `"ml-kem-1024"`. The length of the raw bytes tells a private key from a public one.

| `algorithm` | Private key | Public key |
|---|---|---|
| `"ed25519"` | none | 32 bytes |
| `"p-256"` | the scalar, 32 bytes | the SEC1 point, 33 or 65 bytes |
| `"p-384"` | the scalar, 48 bytes | the SEC1 point, 49 or 97 bytes |
| `"ml-dsa-87"` | the seed, 32 bytes, or the expanded key, 4896 bytes | 2592 bytes |
| `"ml-kem-1024"` | the seed d and z, 64 bytes, or the expanded key, 3168 bytes | 1568 bytes |

A raw Ed25519 private key is the 32-byte vector that [`crypto.sign`](/manual/api#crypto.sign) takes directly, which has the length of a public key, so a raw Ed25519 key always reads as a public key.

ML-DSA-87 and ML-KEM-1024 keys in PEM and DER use the layouts of RFC 9881 and RFC 9935, with the identifiers `id-ml-dsa-87` and `id-ml-kem-1024`. `crypto.importkey` reads a PKCS #8 private key that holds the seed, the expanded key, or both. With both, the expanded key must be the one the seed derives. An expanded key must contain the hash of its own public key, the check of FIPS 203 and FIPS 204. The public key of ML-KEM-1024 must have reduced coefficients. A key read with its seed keeps the seed, so it exports in the seed form. A key read from its expanded form exports in the expanded form.

RSA keys have a modulus of 2048, 3072, or 4096 bits. EC keys use the curves P-256 and P-384. A JWK has `kty` `"RSA"`, `"EC"`, or `"OKP"` with the curve `"Ed25519"`. A private RSA key carries its primes and CRT values, as every PKCS #1 and PKCS #8 key does. Members of a JWK that hold no key material, such as `alg` and `kid`, are ignored.

A key object has four fields.

- `key.type` is `"rsa"`, `"ec"`, `"ed25519"`, `"ml-dsa-87"`, or `"ml-kem-1024"`.
- `key.private` is `true` for a private key.
- `key.bits` is the size of an RSA modulus, and `nil` for other keys.
- `key.curve` is `"p-256"`, `"p-384"`, or `"ed25519"`, and `nil` for the other keys.

It has two methods.

- `key:public()` returns the public half of the key as a new key object.
- `key:export([format])` writes the key. `"pem"`, the default, returns PEM text in PKCS #8 for a private key and in SubjectPublicKeyInfo for a public key, the layouts of `openssl pkey`. `"der"` returns the same structure as a vector. `"jwk"` returns a table of JWK members, for RSA, EC, and Ed25519 keys. `"raw"` returns the raw bytes that the table lists, the seed or expanded key of a private key and the encoded public key of a public one, for every key but RSA.

Data that is not a key raises `invalid key`. An encrypted PEM key raises `encrypted keys are not supported`. Another algorithm, curve, or PEM label raises `unsupported key type`. An RSA modulus of another size raises `RSA keys must have 2048, 3072, or 4096 bits`. A JWK whose public part does not match its private part raises `public and private parts of the key do not match`. A string that is neither PEM nor JSON raises `bad argument #1 to 'importkey' (PEM text or JWK expected)`. A JWK member that is not a string raises `bad argument #1 to 'importkey' (JWK member 'n' must be a string)`. Raw bytes of another length raise `bad argument #1 to 'importkey' (vector of 32, 2592, or 4896 bytes expected)` with the lengths of the algorithm. Raw data that is not a vector raises `bad argument #1 to 'importkey' (vector expected, got string)`. Another `algorithm` raises `bad argument #2 to 'importkey' (invalid option 'rsa')`. `key:export("raw")` on an RSA key raises `an RSA key has no raw form`. `key:export("jwk")` on an ML-DSA-87 or ML-KEM-1024 key raises `an ML-DSA-87 key has no JWK form` with its type.

The following example reads the Ed25519 key of RFC 8410 as a JWK and writes its public half as PEM and as a JWK.

```lus
local key = crypto.importkey({
    kty = "OKP",
    crv = "Ed25519",
    d = "1O5y2_kTWErVttjx92n4rTr-fCjL8dT74Jeoj0R1WEI",
    x = "Gb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE",
})
print(key.type, key.private)  --> ed25519  true
io.write(key:public():export())
--> -----BEGIN PUBLIC KEY-----
--> MCowBQYDK2VwAyEAGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE=
--> -----END PUBLIC KEY-----
print(key:public():export("jwk").x)  --> Gb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE
```

[`crypto.sign`](/manual/api#crypto.sign) and [`crypto.verify`](/manual/api#crypto.verify) take key objects.
