# HayChat: a sign-in that names nobody (2026-12-30)

> **Status (2026-12-30).** Design for step 2 of #290, built in the same pull request as protocol 56
> (transport v6). Step 1 (protocol 46) sealed the server's answer. The behaviour as built is
> described in `docs/protocol.md` (Transport Encryption, The Handshake, What a Sign-in Shows); this
> note has the reasons and is not kept up to date.

Until protocol 55 `ClientHello` carries the display name and the device's public key in the clear,
and `ClientAuthRequest` the account's public key, `registering`, `renameAccount` and a signature.
The key is the same on every server, so whoever watches the network can recognise a person across
servers and networks. This moves all of it behind keys that both sides have after `ServerHello`, as
TLS 1.3 does with a client certificate.

## 1. Goals and what stays as it is

1. Somebody who only watches learns nothing that names or describes the person: not the name, not a
   key, not a signature that could be checked against a guessed key, and not from a packet's size.
2. Somebody who can also change packets learns no more than that from a client that knows the
   server's key (from an earlier visit or an invite link), and changes nothing unnoticed.
3. The server does no more work, and keeps no more memory, for a peer that has not said who it is.
4. A client and a server of different versions still tell each other so.

Not a goal: hiding that somebody signs in to this server, when, from which address, and what the
traffic after it looks like. Not a goal either: hiding the server's own key. Whoever connects to the
server gets it, so sealing it would hide nothing.

## 2. The messages

```
client                                                                 server
  ClientHello          version, X25519 key, ML-KEM key         readable  ->
                              <-  readable   ServerHello   version, session ID, server's key,
                                                           X25519 key, ML-KEM ciphertext, signature
  (checks the signature, then the key against its pin; only then goes on)
  ClientAuthRequest    the sealed identity, always 528 bytes   sealed    ->
                                             (opens it, checks the signature, derives the keys)
                              <-  sealed     the answer, padded
```

`ServerAuthChallenge` is gone (retired, value 16). It was sent right behind `ServerHello`, so there
is no round trip more or less than before, and one packet less. Its 32 random bytes proved to the
server that the client's signature is fresh. The session ID, the server's ephemeral key and the
ML-KEM ciphertext, all new for every hello and all under the client's signature, prove the same.
It was also the one part of the handshake that the server did not sign.

### Every field, and why it is where it is

| Field | Until 55 | Since 56 | Why |
| --- | --- | --- | --- |
| `ClientHello.version` | readable | readable | Another version must be refused before the two agree on any key |
| `ClientHello.clientEphemeralPublicKey`, `.clientKemPublicKey` | readable | readable | They make the keys. New for every attempt, so they connect no two sign-ins |
| `ClientHello.nickname` | readable | **sealed** | Names the person |
| `ClientHello.clientDeviceKey` | readable | **sealed** | The same on every server |
| `ClientAuthRequest.claims.accountKey` | readable | **sealed** | The same on every server and device |
| `ClientAuthRequest.claims.registering`, `.renameAccount` | readable | **sealed** | Say that somebody is new here, or changed their name |
| `ClientAuthRequest.signature` | readable | **sealed** | Whoever has a list of public keys could try which one it verifies with |
| `ClientAuthRequest.sessionID` | readable | gone | The key that opens the identity belongs to one session |
| `ServerHello` (all fields) | readable | readable | Makes the keys and proves the server, before the client says anything |
| `ServerAuthChallenge` | readable | gone | See above |
| Device lists (`ClientStoreDeviceLists`), sign-in numbers (`ServerAuthSuccess.device`, `ClientConfirmSignIn`) | sealed | sealed | Protocol 50 sends them after the sign-in's keys exist |

## 3. Transcript, signatures and keys

Integers are little-endian, `||` joins bytes, every field but the last of a hash has a fixed length.

```
helloHash       = SHA-256("haychat transport v6 hello" || version (u32) || sessionID (16)
                          || client X25519 key (32) || client ML-KEM key (1184)
                          || server identity key (32) || server X25519 key (32)
                          || ML-KEM ciphertext (1088))
serverSignature = Ed25519(server identity key, "haychat transport v6 server signature" || helloHash)

identity        = CBOR of ClientIdentityPayload{nickname, clientDeviceKey, claims}
identityHash    = SHA-256("haychat transport v6 client identity" || helloHash || serverSignature
                          || identity)
clientSignature = Ed25519(device key, "haychat transport v6 client signature" || identityHash)

secret          = HKDF-Extract(salt = helloHash, ikm = ML-KEM secret (32) || X25519 secret (32))
identityKey     = HKDF-Expand(secret, "haychat transport v6 identity key", 32)
sessionKeys     = HKDF-Expand(secret, "haychat transport v6 session keys" || identityHash, 256)

plaintext       = clientSignature (64) || length of identity (u16) || identity || zeros, 512 bytes
sealedIdentity  = XChaCha20-Poly1305(identityKey, nonce = 24 zero bytes, no AAD, plaintext) || tag
```

- `sessionKeys` are the eight keys of v5 in the same order. Every label is new: no v5 label is used
  again, and no label is the beginning of another.
- The version 5 proofs were hashes of CBOR maps, signed without a label. The labels keep a
  handshake signature apart from every other signature the same keys make (messages, logs, lists,
  bundles, all of which begin with their own label), and the fixed layout can be written down in
  one paragraph for whoever checks it.
- The client signs the bytes of `identity` that it sends, and the server checks the signature over
  the bytes that it got. A field that a later version adds is under the signature by itself.
- One extract, two expands: `identityKey` can say nothing about `sessionKeys`. The session keys also
  depend on who signed in and what they claimed.
- The zero nonce is safe because `identityKey` seals one packet, ever: it needs the client's
  ephemeral private key, which is made for one attempt and wiped with the first answer.

## 4. What each side knows, and has proof of

| After | The client | The server |
| --- | --- | --- |
| `ClientHello` | nothing | Somebody at this address speaks version 56. No proof of anything |
| `ServerHello` | The holder of the server's key answered *this* hello: the signature covers the client's new keys. With a pin: it is the server it knows. Without: whoever answered | Nothing new |
| `ClientAuthRequest` | Nothing new | Whoever sent it has the ephemeral private keys of the hello (the identity opens), has the device key (the signature), meant this server and this hello (both are under the signature), and claims this account, name, `registering` and `renameAccount`. Whether the device may speak for the account is the database's to say, as before |
| The answer | The server has the session keys, so it opened the identity and saw the same claims | |

## 5. Answers to the attacks

- **A server that cannot be trusted yet.** The client sends its identity after it has checked, in
  this order, the version, the server's signature and the pin. In the code the identity can only be
  sealed for a `VerifiedServerHello`, which only `verifyServerHello` makes. With a changed key the
  client stops before it has said who it is; until protocol 55 it had already told the wrong server
  its name and key. **At the first contact** there is no pin, so the client shows itself to whoever
  answers. That is accepted (#290), an invite link avoids it because it carries the key, and the
  user guide and `SECURITY.md` say so.
- **Replay.** A recorded sealed identity opens only with the `identityKey` of its session, which
  needs the server's ephemeral key and ML-KEM secret of that session. The same server makes new
  ones for every hello, and so does every other. Within a session the server takes one
  `ClientAuthRequest` per hello, good or bad, and wipes what could open a second.
- **Replay of a `ServerHello`** to learn an identity: its signature covers the old client's keys.
- **Identity misbinding, unknown key share.** Three ways to try it:
  - *A server M, which the client wants to talk to, passes the sign-in on to server S.* The client's
    signature covers M's identity key (in `helloHash`), so S refuses it.
  - *M signs S's ephemeral key and ciphertext as its own*, so that client and S share keys and the
    client believes in M. `helloHash` differs on the two sides, so does the salt, and S cannot open
    the identity.
  - *Somebody on the path puts their own identity in place of the client's*, so that S takes the
    client's session for theirs (the classic attack on signed Diffie-Hellman). They would have to
    seal under `identityKey`, which they do not have. This is the MAC of the SIGMA protocols, with
    the AEAD's tag as the MAC, over the identity and the signature.
- **What somebody on the path can change unnoticed: nothing.** The readable packets are in
  `helloHash` field by field: a change breaks the server's signature at the client, and if they drop
  the client's hello and send their own, they are a client themselves. `registering`,
  `renameAccount`, the name and the keys are under the client's signature and the AEAD.
  What is left is what a cut cable can do too: end the attempt.
- **Refusals before the keys.** "Unsupported protocol version" and "Too many connections from your
  network; try again later" stay readable, name nobody, and are believed no more than before
  (protocol 46). So does "Invalid key exchange key", and what the server says about a
  `ClientAuthRequest` that does not open or whose signature is wrong, which an unmodified client
  never causes. A bad length of the name is now refused sealed.
- **A server key stolen later** opens no recorded identity: it signs, and takes part in no key. A
  recording stays closed while either X25519 or ML-KEM-768 holds, as the rest of the session does.

## 6. Work and memory for a peer that nobody knows yet

Nothing before the sign-in was ever limited by identity key: a key costs nothing to make, so such a
limit would hold nobody back. What bounds a flood is the same as before:

- each `ClientHello` takes a token of its network address before it is read (#258, 120 a minute by
  default), and one hello allows one `ClientAuthRequest`;
- ENet has a fixed number of peers, and one peer has one session;
- the limits on sessions that sign up or bring device lists go by address.

| Step | v5 | v6 |
| --- | --- | --- |
| `ClientHello` | ML-KEM parse and encapsulation, X25519 key pair, Ed25519 signature | the same |
| A junk `ClientAuthRequest` | Ed25519 verification | X25519, HKDF, one tag, and no verification: not more (`docs/e2ee-measurements.md`) |
| A `ClientAuthRequest` made with fresh keys | verification, X25519, HKDF | the same, and 528 bytes of ChaCha20 |
| Kept between the two | the name, both ephemeral public keys, the ML-KEM key and ciphertext, the challenge, the secrets (a session of 4104 bytes, and the name) | one ephemeral public key, one hash, one signature, the secrets (1832 bytes) |

The X25519 step could have moved to `ClientHello`. It stays with the second packet, so an address's
token buys no more work than it did.

## 7. Sizes

- `ClientHello` has the same size for everybody: every field has a fixed length.
- `ClientAuthRequest` too: the identity is padded to 512 bytes. The largest one of today (a name of
  32 bytes) needs less than 250, so later claims fit without another size.
- **The answer.** Whatever the server sends to a session that is not signed in yet is padded:
  `ServerAuthSuccess`, `ServerRegistrationRequired`, `ServerRegisterResponse`, `ServerAuthFailure`,
  `ServerProtocolError`, `ServerDeviceRefused`, `ServerDeviceListRequired`. The plaintext is filled
  with zeros to 2048 bytes, or to the next doubling of it (4096, 8192, ...). Every ban
  fits 2048 with room to spare, and so does an ordinary `ServerAuthSuccess`. The reason of a
  declined sign-up request fits up to about 1,900 bytes, and only
  `ServerDeviceRefused` with the account's lists is larger. The rule goes by the session and not by
  the message, so a new kind of answer is padded without anybody thinking of it.
- The padding follows the CBOR of the packet, which says itself where it ends. The reader refuses
  anything but zeros there. This is allowed for every sealed control packet; only the answers use it.
- **What can still be told apart:** whether the sign-in worked, whether it waits for a sign-up, and
  whether it was refused, by what follows (lists are fetched, nothing happens, the connection ends).
  A ban, a name in use and every other refusal look the same.

Not padded: what comes after the sign-in, and `ClientRegister`, whose size grows with the text that
an applicant writes.

## 8. Other versions

CBOR carries field names, and the decoder skips those it does not know and leaves those it misses
at zero. Both sides look at `version` before anything else. So:

- An old client's hello at a new server: `nickname` and the keys of the old layout are skipped,
  the version is read, "Unsupported protocol version".
- A new client's hello at an old server: the name and the device key are missing, which the old
  server looks at only after the version: the same answer.
- Every client since protocol 6 knows the sentence, and the packet that carries it did not change.

To be safe against a later layout in which a field keeps its name and changes its type, the server
reads the version alone first and the rest after it. Tests hold both directions with the bytes of
protocol 55.

## 9. Tests

- Vectors from `dev/tools/e2ee-vectors.py` (Python, `cryptography` and the script's own ML-KEM):
  a whole handshake from fixed keys, with both hashes, both signatures, the secret, all nine keys
  and the sealed identity.
- Both halves agree; every field of both hellos and of the identity changed in turn; the three
  misbinding attempts and the replays of section 5; sizes over all names and all refusals.
- `./dev.sh live --sign-in`: real sign-ins recorded on the wire, at the first contact and later,
  searched for the name and both keys as bytes, hex and base64.
