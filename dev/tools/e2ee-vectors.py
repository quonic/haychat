#!/usr/bin/env python3
"""Known-answer vectors for common/e2ee.odin, from an independent implementation.

This rebuilds every layout of docs/plan/e2ee-design.md that common/e2ee_test.odin pins (the
encryption key bundle, version 1 and 2, a direct message envelope and its wrap key, the sender
chain, a sealed room message, a member log Create entry, the plaintext fallback signature, a
signed plaintext room message, the safety number, a RoomKeyForward envelope, and, for encrypted
voice, a VoiceKey envelope and a sealed voice payload; for attachments (protocol 27) the v2
plaintext signatures, the sealed plaintext with an "attachments" array, Padme and the encrypted
file format; for protocol 30 the signed edits and deletes and the sealed plaintext of an edit,
with "replaces"; for video (protocol 36) the video key derivation and a sealed video frame; for
protocol 52 the v3 plaintext signatures and the sealed plaintext of a picture with its size; for
protocol 40 a version 2 direct message envelope with hybrid ML-KEM-768 + X25519 wraps; for
protocol 43 the digest of a version 2 bundle; for protocol 49 the name of an encryption key, the
hash tree over an envelope's wraps, the commitment to a message key, a version 3 direct message
envelope and a version 2 room message; for protocol 54 a direct message for several devices,
signed by one, with what the server hands another; for protocol 59 a message between the devices of
one account, with an item of every kind), and the key backup file of
client/key_backup.odin (#84), with argon2id checked against RFC 9106, with Python's `cryptography` package (OpenSSL), not with
the Odin code. ML-KEM-768 is written out below from FIPS 203 and checked against NIST ACVP vectors
(dev/tools/acvp-ml-kem-768.json). The Odin tests (common/e2ee_test.odin,
common/voice_e2ee_test.odin, common/video_e2ee_test.odin, common/attachment_e2ee_test.odin and
client/key_backup_test.odin) compare their own output byte for byte with the values printed here.

`cryptography` has no XChaCha20-Poly1305, so HChaCha20 (draft-irtf-cfrg-xchacha-03,
section 2.2) is written out below and checked against the draft's test vector; the AEAD is
then the IETF ChaCha20-Poly1305 of `cryptography`. argon2id is OpenSSL's, which needs
`cryptography` 44 or later with OpenSSL 3.2 or later.

Usage (once; the output is pasted into common/e2ee_test.odin):

    python3 -m venv /tmp/e2ee-venv && /tmp/e2ee-venv/bin/pip install cryptography
    /tmp/e2ee-venv/bin/python -I dev/tools/e2ee-vectors.py

Every input is derived from a label with SHA-256, so the vectors need no randomness.

For several devices per account (#86) it also makes a device list, its hash and tag, device
signatures, the version 3 key bundle, the account's key digest, the additional data of the key
envelopes that name the log's hash, and a member log of format 2. common/device_list_test.odin,
common/device_signature_test.odin and common/room_log_devices_test.odin compare them,
common/message_signer_test.odin the direct message for several devices, and
common/own_device_messages_test.odin the message between devices.

For the client's message cache (#85) it makes a storage.key file and a cache file with a message,
its edit, a direct message and a removal, and the bodies of two records that a device signed.
client/message_cache_format_test.odin compares them.

For the transport handshake of protocol 56 (#290) it makes one whole sign-in: the hash over both
hellos, both signatures, the sealed identity and the eight session keys.
common/handshake_test.odin compares both halves with them.
"""

import hashlib
import json
import os
import struct

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.argon2 import Argon2id
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

RAW = serialization.Encoding.Raw
RAW_PUBLIC = serialization.PublicFormat.Raw


def label_bytes(label, size=32):
    return hashlib.sha256(label.encode()).digest()[:size]


def i64(value):
    return struct.pack("<q", value)


def u64(value):
    return struct.pack("<Q", value)


def u32(value):
    return struct.pack("<I", value)


def u16(value):
    return struct.pack("<H", value)


# HChaCha20 and XChaCha20-Poly1305 -----------------------------------------------------------


def rotl32(value, count):
    return ((value << count) & 0xFFFFFFFF) | (value >> (32 - count))


def quarter_round(state, a, b, c, d):
    state[a] = (state[a] + state[b]) & 0xFFFFFFFF
    state[d] = rotl32(state[d] ^ state[a], 16)
    state[c] = (state[c] + state[d]) & 0xFFFFFFFF
    state[b] = rotl32(state[b] ^ state[c], 12)
    state[a] = (state[a] + state[b]) & 0xFFFFFFFF
    state[d] = rotl32(state[d] ^ state[a], 8)
    state[c] = (state[c] + state[d]) & 0xFFFFFFFF
    state[b] = rotl32(state[b] ^ state[c], 7)


def hchacha20(key, nonce16):
    state = [0x61707865, 0x3320646E, 0x79622D32, 0x6B206574]
    state += list(struct.unpack("<8I", key))
    state += list(struct.unpack("<4I", nonce16))
    for _ in range(10):
        quarter_round(state, 0, 4, 8, 12)
        quarter_round(state, 1, 5, 9, 13)
        quarter_round(state, 2, 6, 10, 14)
        quarter_round(state, 3, 7, 11, 15)
        quarter_round(state, 0, 5, 10, 15)
        quarter_round(state, 1, 6, 11, 12)
        quarter_round(state, 2, 7, 8, 13)
        quarter_round(state, 3, 4, 9, 14)
    return struct.pack("<8I", *(state[0:4] + state[12:16]))


def xchacha_seal(key, nonce24, plaintext, aad):
    subkey = hchacha20(key, nonce24[:16])
    return ChaCha20Poly1305(subkey).encrypt(b"\0" * 4 + nonce24[16:], plaintext, aad or None)


def check_hchacha20():
    # draft-irtf-cfrg-xchacha-03, section 2.2.1
    key = bytes(range(32))
    nonce = bytes.fromhex("000000090000004a0000000031415927")
    expected = bytes.fromhex(
        "82413b4227b27bfed30e42508a877d73a0f9e4d58a74a853c12ec41326d3ecdc"
    )
    assert hchacha20(key, nonce) == expected, "HChaCha20 test vector failed"


# ML-KEM-768 (FIPS 203) ---------------------------------------------------------------------
#
# Protocol 40's envelope version 2 wraps every message key with ML-KEM-768 and X25519. Neither
# OpenSSL through `cryptography` nor Python's standard library has ML-KEM, so it is written out
# here from FIPS 203 (August 2024), with only hashlib's SHA-3 and SHAKE, and checked against
# NIST ACVP vectors kept in dev/tools/acvp-ml-kem-768.json (check_mlkem) before any envelope
# vector is printed. It is slow and not constant time: a test tool only.

MLKEM_Q = 3329
MLKEM_N = 256
MLKEM_K = 3
MLKEM_ETA1 = 2
MLKEM_ETA2 = 2
MLKEM_DU = 10
MLKEM_DV = 4


def bitrev7(value):
    return int(f"{value:07b}"[::-1], 2)


MLKEM_ZETAS = [pow(17, bitrev7(i), MLKEM_Q) for i in range(128)]
MLKEM_GAMMAS = [pow(17, 2 * bitrev7(i) + 1, MLKEM_Q) for i in range(128)]


def mlkem_h(data):
    return hashlib.sha3_256(data).digest()


def mlkem_g(data):
    digest = hashlib.sha3_512(data).digest()
    return digest[:32], digest[32:]


def mlkem_j(data):
    return hashlib.shake_256(data).digest(32)


def mlkem_prf(eta, seed, counter):
    return hashlib.shake_256(seed + bytes([counter])).digest(64 * eta)


def bytes_to_bits(data):
    return [(byte >> bit) & 1 for byte in data for bit in range(8)]


def bits_to_bytes(bits):
    return bytes(
        sum(bits[8 * i + bit] << bit for bit in range(8)) for i in range(len(bits) // 8)
    )


def byte_encode(d, coefficients):
    bits = []
    for value in coefficients:
        bits.extend((value >> bit) & 1 for bit in range(d))
    return bits_to_bytes(bits)


def byte_decode(d, data):
    bits = bytes_to_bits(data)
    modulus = MLKEM_Q if d == 12 else 1 << d
    return [
        sum(bits[i * d + bit] << bit for bit in range(d)) % modulus for i in range(MLKEM_N)
    ]


def compress(d, value):
    return ((value << d) + MLKEM_Q // 2) // MLKEM_Q % (1 << d)


def decompress(d, value):
    return (value * MLKEM_Q + (1 << (d - 1))) >> d


def sample_ntt(seed34):
    # Algorithm 7: rejection sampling from SHAKE128; 840 bytes suffice with overwhelming
    # probability, and the stream is extended (it is a prefix of any longer one) if not.
    length = 840
    while True:
        stream = hashlib.shake_128(seed34).digest(length)
        coefficients = []
        for offset in range(0, length - 2, 3):
            c0, c1, c2 = stream[offset], stream[offset + 1], stream[offset + 2]
            d1 = c0 + 256 * (c1 % 16)
            d2 = c1 // 16 + 16 * c2
            if d1 < MLKEM_Q:
                coefficients.append(d1)
            if d2 < MLKEM_Q and len(coefficients) < MLKEM_N:
                coefficients.append(d2)
            if len(coefficients) == MLKEM_N:
                return coefficients
        length *= 2


def sample_poly_cbd(eta, data):
    bits = bytes_to_bits(data)
    coefficients = []
    for i in range(MLKEM_N):
        x = sum(bits[2 * i * eta + j] for j in range(eta))
        y = sum(bits[2 * i * eta + eta + j] for j in range(eta))
        coefficients.append((x - y) % MLKEM_Q)
    return coefficients


def ntt(polynomial):
    f = list(polynomial)
    i = 1
    length = 128
    while length >= 2:
        for start in range(0, MLKEM_N, 2 * length):
            zeta = MLKEM_ZETAS[i]
            i += 1
            for j in range(start, start + length):
                t = zeta * f[j + length] % MLKEM_Q
                f[j + length] = (f[j] - t) % MLKEM_Q
                f[j] = (f[j] + t) % MLKEM_Q
        length //= 2
    return f


def ntt_inverse(polynomial):
    f = list(polynomial)
    i = 127
    length = 2
    while length <= 128:
        for start in range(0, MLKEM_N, 2 * length):
            zeta = MLKEM_ZETAS[i]
            i -= 1
            for j in range(start, start + length):
                t = f[j]
                f[j] = (t + f[j + length]) % MLKEM_Q
                f[j + length] = zeta * (f[j + length] - t) % MLKEM_Q
        length *= 2
    return [value * 3303 % MLKEM_Q for value in f]


def multiply_ntts(f, g):
    h = [0] * MLKEM_N
    for i in range(128):
        a0, a1, b0, b1 = f[2 * i], f[2 * i + 1], g[2 * i], g[2 * i + 1]
        h[2 * i] = (a0 * b0 + a1 * b1 * MLKEM_GAMMAS[i]) % MLKEM_Q
        h[2 * i + 1] = (a0 * b1 + a1 * b0) % MLKEM_Q
    return h


def poly_add(f, g):
    return [(a + b) % MLKEM_Q for a, b in zip(f, g)]


def mlkem_matrix(rho):
    # A_hat[i][j] = SampleNTT(rho || j || i) (Algorithm 13).
    return [[sample_ntt(rho + bytes([j, i])) for j in range(MLKEM_K)] for i in range(MLKEM_K)]


def kpke_keygen(d):
    rho, sigma = mlkem_g(d + bytes([MLKEM_K]))
    a_hat = mlkem_matrix(rho)
    counter = 0
    s = []
    for _ in range(MLKEM_K):
        s.append(sample_poly_cbd(MLKEM_ETA1, mlkem_prf(MLKEM_ETA1, sigma, counter)))
        counter += 1
    e = []
    for _ in range(MLKEM_K):
        e.append(sample_poly_cbd(MLKEM_ETA1, mlkem_prf(MLKEM_ETA1, sigma, counter)))
        counter += 1
    s_hat = [ntt(p) for p in s]
    e_hat = [ntt(p) for p in e]
    t_hat = []
    for i in range(MLKEM_K):
        row = e_hat[i]
        for j in range(MLKEM_K):
            row = poly_add(row, multiply_ntts(a_hat[i][j], s_hat[j]))
        t_hat.append(row)
    ek = b"".join(byte_encode(12, p) for p in t_hat) + rho
    dk = b"".join(byte_encode(12, p) for p in s_hat)
    return ek, dk


def kpke_encrypt(ek, m, r):
    t_hat = [byte_decode(12, ek[384 * i : 384 * (i + 1)]) for i in range(MLKEM_K)]
    rho = ek[384 * MLKEM_K :]
    a_hat = mlkem_matrix(rho)
    counter = 0
    y = []
    for _ in range(MLKEM_K):
        y.append(sample_poly_cbd(MLKEM_ETA1, mlkem_prf(MLKEM_ETA1, r, counter)))
        counter += 1
    e1 = []
    for _ in range(MLKEM_K):
        e1.append(sample_poly_cbd(MLKEM_ETA2, mlkem_prf(MLKEM_ETA2, r, counter)))
        counter += 1
    e2 = sample_poly_cbd(MLKEM_ETA2, mlkem_prf(MLKEM_ETA2, r, counter))
    y_hat = [ntt(p) for p in y]
    u = []
    for i in range(MLKEM_K):
        accumulator = [0] * MLKEM_N
        for j in range(MLKEM_K):
            accumulator = poly_add(accumulator, multiply_ntts(a_hat[j][i], y_hat[j]))
        u.append(poly_add(ntt_inverse(accumulator), e1[i]))
    mu = [decompress(1, bit) for bit in byte_decode(1, m)]
    accumulator = [0] * MLKEM_N
    for i in range(MLKEM_K):
        accumulator = poly_add(accumulator, multiply_ntts(t_hat[i], y_hat[i]))
    v = poly_add(poly_add(ntt_inverse(accumulator), e2), mu)
    c1 = b"".join(byte_encode(MLKEM_DU, [compress(MLKEM_DU, x) for x in p]) for p in u)
    c2 = byte_encode(MLKEM_DV, [compress(MLKEM_DV, x) for x in v])
    return c1 + c2


def kpke_decrypt(dk, c):
    u_bytes = 32 * MLKEM_DU
    u = [
        [decompress(MLKEM_DU, x) for x in byte_decode(MLKEM_DU, c[u_bytes * i : u_bytes * (i + 1)])]
        for i in range(MLKEM_K)
    ]
    v = [decompress(MLKEM_DV, x) for x in byte_decode(MLKEM_DV, c[u_bytes * MLKEM_K :])]
    s_hat = [byte_decode(12, dk[384 * i : 384 * (i + 1)]) for i in range(MLKEM_K)]
    accumulator = [0] * MLKEM_N
    for i in range(MLKEM_K):
        accumulator = poly_add(accumulator, multiply_ntts(s_hat[i], ntt(u[i])))
    w = [(a - b) % MLKEM_Q for a, b in zip(v, ntt_inverse(accumulator))]
    return byte_encode(1, [compress(1, x) for x in w])


def mlkem_keygen(d, z):
    """ML-KEM.KeyGen_internal(d, z): (ek, dk), 1184 and 2400 bytes."""
    ek, dk_pke = kpke_keygen(d)
    return ek, dk_pke + ek + mlkem_h(ek) + z


def mlkem_encaps(ek, m):
    """ML-KEM.Encaps_internal(ek, m): (shared secret, ciphertext of 1088 bytes)."""
    key, r = mlkem_g(m + mlkem_h(ek))
    return key, kpke_encrypt(ek, m, r)


def mlkem_decaps(dk, c):
    """ML-KEM.Decaps_internal(dk, c), with implicit rejection."""
    dk_pke = dk[: 384 * MLKEM_K]
    ek = dk[384 * MLKEM_K : 768 * MLKEM_K + 32]
    h = dk[768 * MLKEM_K + 32 : 768 * MLKEM_K + 64]
    z = dk[768 * MLKEM_K + 64 :]
    m = kpke_decrypt(dk_pke, c)
    key, r = mlkem_g(m + h)
    rejected = mlkem_j(z + c)
    return key if kpke_encrypt(ek, m, r) == c else rejected


def check_mlkem():
    """Checks the implementation against the NIST ACVP ML-KEM-768 vectors kept in the repo."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "acvp-ml-kem-768.json")
    with open(path, encoding="utf-8") as file:
        vectors = json.load(file)
    for case in vectors["keyGen"]:
        ek, dk = mlkem_keygen(bytes.fromhex(case["d"]), bytes.fromhex(case["z"]))
        assert ek.hex().upper() == case["ek"].upper(), f"keyGen {case['tcId']}: ek"
        assert dk.hex().upper() == case["dk"].upper(), f"keyGen {case['tcId']}: dk"
    for case in vectors["encapsulation"]:
        key, c = mlkem_encaps(bytes.fromhex(case["ek"]), bytes.fromhex(case["m"]))
        assert c.hex().upper() == case["c"].upper(), f"encapsulation {case['tcId']}: c"
        assert key.hex().upper() == case["k"].upper(), f"encapsulation {case['tcId']}: k"
        assert mlkem_decaps(bytes.fromhex(case["dk"]), c) == key, "decapsulation of it"
    for case in vectors["decapsulation"]:
        key = mlkem_decaps(bytes.fromhex(case["dk"]), bytes.fromhex(case["c"]))
        assert key.hex().upper() == case["k"].upper(), f"decapsulation {case['tcId']}: k"


# Building blocks ------------------------------------------------------------------------------


def hkdf_sha256(ikm, salt, info, length=32):
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=salt, info=info).derive(ikm)


def ed25519_key(seed):
    private = Ed25519PrivateKey.from_private_bytes(seed)
    return private, private.public_key().public_bytes(RAW, RAW_PUBLIC)


def x25519_public(private_bytes):
    private = X25519PrivateKey.from_private_bytes(private_bytes)
    return private.public_key().public_bytes(RAW, RAW_PUBLIC)


def x25519(private_bytes, public_bytes):
    private = X25519PrivateKey.from_private_bytes(private_bytes)
    return private.exchange(X25519PublicKey.from_public_bytes(public_bytes))


def pad(plaintext):
    total = (len(plaintext) // 256 + 1) * 256
    return plaintext + b"\x80" + b"\0" * (total - len(plaintext) - 1)


def cbor_content(content):
    data = content.encode()
    if len(data) < 24:
        header = bytes([0x60 | len(data)])
    elif len(data) < 256:
        header = bytes([0x78, len(data)])
    else:
        header = bytes([0x79]) + struct.pack(">H", len(data))
    return b"\xa1\x67content" + header + data


# Fixtures shared with common/e2ee_test.odin ----------------------------------------------------

SERVER_SEED = label_bytes("haychat-e2ee-test-server-identity")
ALICE_SEED = label_bytes("haychat-e2ee-test-alice-identity")
BOB_SEED = label_bytes("haychat-e2ee-test-bob-identity")
CAROL_SEED = label_bytes("haychat-e2ee-test-carol-identity")
ALICE_ENCRYPTION = label_bytes("haychat-e2ee-test-alice-encryption")
BOB_ENCRYPTION = label_bytes("haychat-e2ee-test-bob-encryption")
CAROL_ENCRYPTION = label_bytes("haychat-e2ee-test-carol-encryption")
ALICE_ID, BOB_ID, CAROL_ID = 7, 9, 11
ROOM_ID = 42
CREATED_AT = 1_763_078_400  # 2025-11-14 00:00:00 UTC

_, SERVER_PUBLIC = ed25519_key(SERVER_SEED)
ALICE_PRIVATE, ALICE_PUBLIC = ed25519_key(ALICE_SEED)
BOB_PRIVATE, BOB_PUBLIC = ed25519_key(BOB_SEED)
CAROL_PRIVATE, CAROL_PUBLIC = ed25519_key(CAROL_SEED)
ALICE_ENCRYPTION_PUBLIC = x25519_public(ALICE_ENCRYPTION)
BOB_ENCRYPTION_PUBLIC = x25519_public(BOB_ENCRYPTION)
CAROL_ENCRYPTION_PUBLIC = x25519_public(CAROL_ENCRYPTION)


def show(name, value):
    """Prints an Odin string constant, split into 80-character pieces joined with +."""
    text = value.hex() if isinstance(value, bytes) else value
    if len(name) + len(text) + 10 <= 100:
        print(f'{name} :: "{text}"')
        return
    pieces = [text[i : i + 80] for i in range(0, len(text), 80)]
    print(f"{name} ::")
    for index, piece in enumerate(pieces):
        print(f'\t"{piece}"' + (" +" if index < len(pieces) - 1 else ""))


def bundle_vector():
    signed = (
        b"haychat-e2ee-encryption-key-v1" + ALICE_PUBLIC + ALICE_ENCRYPTION_PUBLIC + u64(CREATED_AT)
    )
    show("KAT_BUNDLE_SIGNATURE", ALICE_PRIVATE.sign(signed))


# Protocol 39 (post-quantum design 4.2): the bundle with an ML-KEM-768 key. The key is a fixed
# pattern that passes FIPS 203's encoding check (every 12-bit coefficient below 3329) followed
# by a 32-byte rho, so the vector needs no ML-KEM implementation: only its bytes are signed.
def test_kem_public_key():
    return bytes(i % 13 for i in range(1152)) + label_bytes("haychat-e2ee-test-kem-rho")


def bundle_v2_vector():
    signed = (
        b"haychat-e2ee-encryption-key-v2"
        + ALICE_PUBLIC
        + ALICE_ENCRYPTION_PUBLIC
        + bytes([1])
        + test_kem_public_key()
        + u64(CREATED_AT)
    )
    assert len(signed) == 1287
    show("KAT_BUNDLE_V2_SIGNATURE", ALICE_PRIVATE.sign(signed))


# Protocol 43 (#259): the digest a client compares with its pin. It names the ML-KEM key by its
# SHA-256, which is all a pin keeps of it.
def bundle_digest_vector():
    data = (
        b"haychat-e2ee-key-digest-v1"
        + ALICE_PUBLIC
        + ALICE_ENCRYPTION_PUBLIC
        + bytes([1])
        + hashlib.sha256(test_kem_public_key()).digest()
        + u64(CREATED_AT)
    )
    assert len(data) == 131
    show("KAT_BUNDLE_DIGEST", hashlib.sha256(data).digest())


def direct_message_vector():
    client_message_id = label_bytes("haychat-e2ee-test-dm-client-message-id", 16)
    aad = (
        b"haychat-dm-v1"
        + SERVER_PUBLIC
        + i64(ALICE_ID)
        + i64(BOB_ID)
        + ALICE_PUBLIC
        + BOB_PUBLIC
        + client_message_id
    )
    message_key = label_bytes("haychat-e2ee-test-dm-message-key")
    ephemeral_private = label_bytes("haychat-e2ee-test-dm-ephemeral")
    nonce = label_bytes("haychat-e2ee-test-dm-nonce", 24)
    ephemeral_public = x25519_public(ephemeral_private)
    kind = 1

    envelope = bytes([1, kind]) + ephemeral_public + u16(2)
    wrap_keys = {}
    for user_id, encryption_public in (
        (ALICE_ID, ALICE_ENCRYPTION_PUBLIC),
        (BOB_ID, BOB_ENCRYPTION_PUBLIC),
    ):
        shared = x25519(ephemeral_private, encryption_public)
        wrap_key = hkdf_sha256(
            shared,
            ephemeral_public + encryption_public,
            b"haychat-e2ee-wrap-v1" + bytes([kind]) + aad,
        )
        wrap_keys[user_id] = wrap_key
        envelope += i64(user_id) + xchacha_seal(wrap_key, b"\0" * 24, message_key, b"")
    body = xchacha_seal(message_key, nonce, pad(cbor_content("hello, bob")), aad)
    envelope += nonce + u32(len(body)) + body
    envelope += ALICE_PRIVATE.sign(b"haychat-e2ee-envelope-v1" + aad + envelope)

    # The recipient's side of the wrap key, from bob's private key.
    assert x25519(BOB_ENCRYPTION, ephemeral_public) == x25519(
        ephemeral_private, BOB_ENCRYPTION_PUBLIC
    )
    show("KAT_DM_WRAP_KEY_BOB", wrap_keys[BOB_ID])
    show("KAT_DM_ENVELOPE", envelope)


# Protocol 40 (post-quantum design 2, 5.1): envelope version 2. Every recipient's ML-KEM-768
# key comes from its test seed (d = SHA-256("haychat-e2ee-test-NAME-kem-d"), z = ... "-kem-z"),
# as testKEMSeed in common/e2ee_test.odin, and every encapsulation from a label through
# ML-KEM.Encaps_internal, as sealEnvelopeV2WithRandomness takes it.
def kem_key(name):
    d = label_bytes(f"haychat-e2ee-test-{name}-kem-d")
    z = label_bytes(f"haychat-e2ee-test-{name}-kem-z")
    return mlkem_keygen(d, z)


def direct_message_v2_vector():
    client_message_id = label_bytes("haychat-e2ee-test-dm-client-message-id", 16)
    aad = (
        b"haychat-dm-v1"
        + SERVER_PUBLIC
        + i64(ALICE_ID)
        + i64(BOB_ID)
        + ALICE_PUBLIC
        + BOB_PUBLIC
        + client_message_id
    )
    message_key = label_bytes("haychat-e2ee-test-dm-v2-message-key")
    ephemeral_private = label_bytes("haychat-e2ee-test-dm-v2-ephemeral")
    nonce = label_bytes("haychat-e2ee-test-dm-v2-nonce", 24)
    ephemeral_public = x25519_public(ephemeral_private)
    kind = 1
    kem_algorithm = 1

    directory = b""
    wraps = b""
    for index, (user_id, encryption_public, name) in enumerate(
        ((ALICE_ID, ALICE_ENCRYPTION_PUBLIC, "alice"), (BOB_ID, BOB_ENCRYPTION_PUBLIC, "bob"))
    ):
        kem_public, kem_private = kem_key(name)
        kem_secret, kem_ciphertext = mlkem_encaps(
            kem_public, label_bytes(f"haychat-e2ee-test-dm-v2-kem-{index}")
        )
        assert mlkem_decaps(kem_private, kem_ciphertext) == kem_secret
        x25519_secret = x25519(ephemeral_private, encryption_public)
        wrap_key = hkdf_sha256(
            kem_secret + x25519_secret,
            ephemeral_public + encryption_public,
            b"haychat-e2ee-wrap-v2"
            + bytes([kind, kem_algorithm])
            + hashlib.sha256(kem_ciphertext).digest()
            + hashlib.sha256(kem_public).digest()
            + aad,
        )
        wrap = i64(user_id) + kem_ciphertext + xchacha_seal(wrap_key, b"\0" * 24, message_key, b"")
        assert len(wrap) == 1144
        directory += i64(user_id) + hashlib.sha256(wrap).digest()
        wraps += wrap
        if name == "bob":
            show("KAT_KEM_PUBLIC_BOB_SHA256", hashlib.sha256(kem_public).digest())
            show("KAT_DM_V2_WRAP_KEY_BOB", wrap_key)
    body = xchacha_seal(message_key, nonce, pad(cbor_content("hello, bob")), aad)
    core = bytes([2, kind, kem_algorithm]) + ephemeral_public + u16(2) + directory
    core += nonce + u32(len(body)) + body
    core += ALICE_PRIVATE.sign(b"haychat-e2ee-envelope-v2" + aad + core)
    show("KAT_DM_V2_ENVELOPE", core + wraps)


# Protocol 49 (forward secrecy design 7.1): the name of an encryption key, from the X25519 key and
# the SHA-256 of the ML-KEM key.
def key_id(encryption_public, kem_public):
    return hashlib.sha256(
        b"haychat-e2ee-key-id-v1" + encryption_public + hashlib.sha256(kem_public).digest()
    ).digest()[:8]


# Protocol 49 (forward secrecy design D39): what the signed bytes say about the message key.
def key_commitment(message_key):
    return hkdf_sha256(message_key, None, b"haychat-e2ee-key-commitment-v1")


def key_id_vectors():
    show("KAT_KEY_ID_ALICE", key_id(ALICE_ENCRYPTION_PUBLIC, kem_key("alice")[0]))
    show("KAT_KEY_ID_BOB", key_id(BOB_ENCRYPTION_PUBLIC, kem_key("bob")[0]))


# The hash tree over the wraps, straight from RFC 9162: MTH of section 2.1.1 and PATH of section
# 2.1.3.1, both recursive. common/e2ee.odin builds the same tree level by level.
def tree_split(count):
    """The largest power of two smaller than count."""
    k = 1
    while 2 * k < count:
        k *= 2
    return k


def tree_root(entries):
    if len(entries) == 1:
        return hashlib.sha256(b"\x00" + entries[0]).digest()
    k = tree_split(len(entries))
    return hashlib.sha256(b"\x01" + tree_root(entries[:k]) + tree_root(entries[k:])).digest()


def tree_path(position, entries):
    if len(entries) == 1:
        return []
    k = tree_split(len(entries))
    if position < k:
        return tree_path(position, entries[:k]) + [tree_root(entries[k:])]
    return tree_path(position - k, entries[k:]) + [tree_root(entries[:k])]


def tree_vectors():
    # 500 entries of a wrap's size, 1152 bytes: a label's hash 36 times.
    entries = [label_bytes(f"haychat-e2ee-test-tree-{index}") * 36 for index in range(500)]
    for count in (1, 2, 3, 100, 500):
        show(f"KAT_TREE_ROOT_{count}", tree_root(entries[:count]))
    show("KAT_TREE_PATH_100_68", b"".join(tree_path(68, entries[:100])))
    show("KAT_TREE_PATH_500_257", b"".join(tree_path(257, entries)))
    # Every root and every path of the trees over the first 1 to 100 entries, in one hash: for
    # each count the root, then each position's path.
    everything = hashlib.sha256()
    for count in range(1, 101):
        everything.update(tree_root(entries[:count]))
        for position in range(count):
            everything.update(b"".join(tree_path(position, entries[:count])))
    show("KAT_TREE_ALL_SHA256", everything.digest())


# Envelope version 3: version 2 with a wrap that names its recipient's key and the tree's root in
# place of the directory. The wrap key's derivation is version 2's.
def envelope_v3_wraps(test, kind, aad, message_key, ephemeral_private, recipients):
    """The wraps for recipients (user ID, X25519 key, name of the ML-KEM key), in their order."""
    kem_algorithm = 1
    ephemeral_public = x25519_public(ephemeral_private)
    named = []
    for user_id, encryption_public, name in recipients:
        kem_public, _ = kem_key(name)
        key_name = key_id(encryption_public, kem_public)
        named.append((user_id, key_name, encryption_public, kem_public))
    named.sort(key=lambda recipient: recipient[:2])
    wraps = []
    for index, (user_id, name, encryption_public, kem_public) in enumerate(named):
        kem_secret, kem_ciphertext = mlkem_encaps(
            kem_public, label_bytes(f"haychat-e2ee-test-{test}-kem-{index}")
        )
        wrap_key = hkdf_sha256(
            kem_secret + x25519(ephemeral_private, encryption_public),
            ephemeral_public + encryption_public,
            b"haychat-e2ee-wrap-v2"
            + bytes([kind, kem_algorithm])
            + hashlib.sha256(kem_ciphertext).digest()
            + hashlib.sha256(kem_public).digest()
            + aad,
        )
        wrap = i64(user_id) + name + kem_ciphertext
        wrap += xchacha_seal(wrap_key, b"\0" * 24, message_key, b"")
        assert len(wrap) == 1152
        wraps.append(wrap)
    return wraps


def direct_message_v3(test, recipients, sign):
    """The core and the wraps of "hello, bob" from alice, for recipients (user ID, X25519 key, name
    of the ML-KEM key), signed with sign(bytes). test names its random inputs."""
    client_message_id = label_bytes("haychat-e2ee-test-dm-client-message-id", 16)
    aad = (
        b"haychat-dm-v1"
        + SERVER_PUBLIC
        + i64(ALICE_ID)
        + i64(BOB_ID)
        + ALICE_PUBLIC
        + BOB_PUBLIC
        + client_message_id
    )
    message_key = label_bytes(f"haychat-e2ee-test-{test}-message-key")
    ephemeral_private = label_bytes(f"haychat-e2ee-test-{test}-ephemeral")
    nonce = label_bytes(f"haychat-e2ee-test-{test}-nonce", 24)
    ephemeral_public = x25519_public(ephemeral_private)
    kind = 1
    kem_algorithm = 1

    wraps = envelope_v3_wraps(test, kind, aad, message_key, ephemeral_private, recipients)
    body = xchacha_seal(message_key, nonce, pad(cbor_content("hello, bob")), aad)
    core = bytes([3, kind, kem_algorithm]) + ephemeral_public + u16(len(wraps)) + tree_root(wraps)
    core += key_commitment(message_key) + nonce + u32(len(body)) + body
    core += sign(b"haychat-e2ee-envelope-v3" + aad + core)
    assert len(core) == 465
    return core, wraps, key_commitment(message_key)


def direct_message_v3_vector():
    recipients = [
        (BOB_ID, BOB_ENCRYPTION_PUBLIC, "bob"),
        (ALICE_ID, ALICE_ENCRYPTION_PUBLIC, "alice"),
    ]
    core, wraps, commitment = direct_message_v3("dm-v3", recipients, ALICE_PRIVATE.sign)
    show("KAT_DM_V3_KEY_COMMITMENT", commitment)
    show("KAT_DM_V3_ENVELOPE", core + b"".join(wraps))


def chain_vector():
    chain_key = label_bytes("haychat-e2ee-test-chain-key-0")
    message_keys = []
    for _ in range(1000):
        message_keys.append(hkdf_sha256(chain_key, None, b"haychat-room-msg-v1"))
        chain_key = hkdf_sha256(chain_key, None, b"haychat-room-chain-v1")
        if len(message_keys) == 1:
            show("KAT_CHAIN_KEY_1", chain_key)
    show("KAT_CHAIN_MESSAGE_KEY_0", message_keys[0])
    show("KAT_CHAIN_MESSAGE_KEY_1", message_keys[1])
    show("KAT_CHAIN_MESSAGE_KEY_5", message_keys[5])
    show("KAT_CHAIN_MESSAGE_KEY_999", message_keys[999])
    return message_keys


def room_message_vector(message_keys):
    chain_id = label_bytes("haychat-e2ee-test-chain-id", 16)
    client_message_id = label_bytes("haychat-e2ee-test-room-client-message-id", 16)
    nonce = label_bytes("haychat-e2ee-test-room-nonce", 24)
    epoch, index = 3, 5
    aad = (
        b"haychat-room-v1"
        + SERVER_PUBLIC
        + i64(ROOM_ID)
        + i64(ALICE_ID)
        + i64(epoch)
        + chain_id
        + u32(index)
        + client_message_id
    )
    body = xchacha_seal(message_keys[index], nonce, pad(cbor_content("hi room")), aad)
    stored = bytes([1]) + i64(epoch) + chain_id + u32(index) + nonce + u32(len(body)) + body
    stored += ALICE_PRIVATE.sign(b"haychat-room-message-v1" + aad + stored)
    show("KAT_ROOM_MESSAGE", stored)
    # Version 2 (protocol 49): the same message with the commitment to its key.
    message = bytes([2]) + i64(epoch) + chain_id + u32(index)
    message += key_commitment(message_keys[index]) + nonce + u32(len(body)) + body
    message += ALICE_PRIVATE.sign(b"haychat-room-message-v1" + aad + message)
    show("KAT_ROOM_MESSAGE_V2", message)
    return stored


def room_log_vector():
    entry = bytes([1]) + i64(ROOM_ID) + i64(1) + b"\0" * 32 + bytes([1])
    entry += i64(ALICE_ID) + ALICE_PUBLIC + i64(ALICE_ID) + ALICE_PUBLIC + u64(CREATED_AT)
    entry += bytes([1, 3, 2, 1]) + u16(2)
    entry += i64(ALICE_ID) + ALICE_PUBLIC + i64(CAROL_ID) + CAROL_PUBLIC
    entry += ALICE_PRIVATE.sign(b"haychat-room-log-v1" + SERVER_PUBLIC + entry)
    show("KAT_ROOM_LOG_CREATE", entry)
    show("KAT_ROOM_LOG_CREATE_HASH", hashlib.sha256(entry).digest())


def fallback_vector():
    client_message_id = label_bytes("haychat-e2ee-test-plain-client-message-id", 16)
    signed = (
        b"haychat-dm-plain-v1"
        + SERVER_PUBLIC
        + i64(ALICE_ID)
        + i64(BOB_ID)
        + client_message_id
        + "plain hello".encode()
    )
    show("KAT_PLAIN_SIGNATURE", ALICE_PRIVATE.sign(signed))


def room_plain_vector():
    """alice's signed plaintext room message (protocol 22, #90)."""
    client_message_id = label_bytes("haychat-e2ee-test-room-plain-client-message-id", 16)
    signed = (
        b"haychat-room-plain-v1"
        + SERVER_PUBLIC
        + i64(ROOM_ID)
        + i64(ALICE_ID)
        + client_message_id
        + "room hello".encode()
    )
    show("KAT_ROOM_PLAIN_SIGNATURE", ALICE_PRIVATE.sign(signed))


def safety_number_vector():
    first, second = sorted([ALICE_PUBLIC, BOB_PUBLIC])
    digest = hashlib.sha512(b"haychat-safety-number-v1" + first + second).digest()
    groups = [int.from_bytes(digest[i * 5 : i * 5 + 5], "big") % 100000 for i in range(12)]
    show("KAT_SAFETY_NUMBER", " ".join(f"{group:05d}" for group in groups))


def room_key_forward_vector():
    """bob forwards alice's chain (epoch 3, from index 0) to carol (design 6.6, protocol 20)."""
    chain_id = label_bytes("haychat-e2ee-test-chain-id", 16)
    chain_key = label_bytes("haychat-e2ee-test-chain-key-0")
    epoch, start_index = 3, 0
    aad = (
        b"haychat-room-key-forward-v1"
        + SERVER_PUBLIC
        + i64(ROOM_ID)
        + i64(epoch)
        + i64(ALICE_ID)
        + chain_id
        + i64(BOB_ID)
        + i64(CAROL_ID)
    )
    assert len(aad) == 115
    plaintext = bytes([1]) + i64(ROOM_ID) + i64(epoch) + chain_id + u32(start_index) + chain_key
    message_key = label_bytes("haychat-e2ee-test-forward-message-key")
    ephemeral_private = label_bytes("haychat-e2ee-test-forward-ephemeral")
    nonce = label_bytes("haychat-e2ee-test-forward-nonce", 24)
    ephemeral_public = x25519_public(ephemeral_private)
    kind = 3
    envelope = bytes([1, kind]) + ephemeral_public + u16(1)
    shared = x25519(ephemeral_private, CAROL_ENCRYPTION_PUBLIC)
    wrap_key = hkdf_sha256(
        shared,
        ephemeral_public + CAROL_ENCRYPTION_PUBLIC,
        b"haychat-e2ee-wrap-v1" + bytes([kind]) + aad,
    )
    envelope += i64(CAROL_ID) + xchacha_seal(wrap_key, b"\0" * 24, message_key, b"")
    body = xchacha_seal(message_key, nonce, pad(plaintext), aad)
    envelope += nonce + u32(len(body)) + body
    envelope += BOB_PRIVATE.sign(b"haychat-e2ee-envelope-v1" + aad + envelope)
    show("KAT_ROOM_KEY_FORWARD", envelope)


VOICE_EPOCH, VOICE_GENERATION = 3, 7


def voice_key_vector():
    """alice's voice key (epoch 3, generation 7) sealed to bob and carol (protocol 21)."""
    session = label_bytes("haychat-e2ee-test-voice-session", 16)
    voice_key = label_bytes("haychat-e2ee-test-voice-key")
    aad = (
        b"haychat-voice-key-v1"
        + SERVER_PUBLIC
        + i64(ROOM_ID)
        + i64(VOICE_EPOCH)
        + i64(ALICE_ID)
        + session
        + u32(VOICE_GENERATION)
        + i64(CREATED_AT)
    )
    assert len(aad) == 104
    plaintext = (
        bytes([1])
        + i64(ROOM_ID)
        + i64(VOICE_EPOCH)
        + session
        + u32(VOICE_GENERATION)
        + i64(CREATED_AT)
        + voice_key
    )
    assert len(plaintext) == 77
    message_key = label_bytes("haychat-e2ee-test-voice-message-key")
    ephemeral_private = label_bytes("haychat-e2ee-test-voice-ephemeral")
    nonce = label_bytes("haychat-e2ee-test-voice-nonce", 24)
    ephemeral_public = x25519_public(ephemeral_private)
    kind = 4
    envelope = bytes([1, kind]) + ephemeral_public + u16(2)
    for user_id, encryption_public in (
        (BOB_ID, BOB_ENCRYPTION_PUBLIC),
        (CAROL_ID, CAROL_ENCRYPTION_PUBLIC),
    ):
        shared = x25519(ephemeral_private, encryption_public)
        wrap_key = hkdf_sha256(
            shared,
            ephemeral_public + encryption_public,
            b"haychat-e2ee-wrap-v1" + bytes([kind]) + aad,
        )
        envelope += i64(user_id) + xchacha_seal(wrap_key, b"\0" * 24, message_key, b"")
    body = xchacha_seal(message_key, nonce, pad(plaintext), aad)
    envelope += nonce + u32(len(body)) + body
    envelope += ALICE_PRIVATE.sign(b"haychat-e2ee-envelope-v1" + aad + envelope)
    show("KAT_VOICE_KEY_ENVELOPE", envelope)


def voice_payload_vector():
    """One 60-byte Opus packet of alice's, sealed under the voice key above (protocol 21)."""
    session = label_bytes("haychat-e2ee-test-voice-session", 16)
    voice_key = label_bytes("haychat-e2ee-test-voice-key")
    opus = label_bytes("haychat-e2ee-test-voice-opus") + label_bytes(
        "haychat-e2ee-test-voice-opus-2", 28
    )
    frame_sequence, flags, key_id = 1234, 0x02, VOICE_GENERATION & 0xFF
    aad = (
        b"haychat-voice-frame-v1"
        + SERVER_PUBLIC
        + i64(ROOM_ID)
        + i64(ALICE_ID)
        + i64(VOICE_EPOCH)
        + session
        + u32(VOICE_GENERATION)
        + u32(frame_sequence)
        + bytes([flags, 1, key_id])
    )
    assert len(aad) == 105
    nonce = u32(frame_sequence) + b"\0" * 20
    payload = bytes([1, key_id]) + xchacha_seal(voice_key, nonce, opus, aad)
    assert len(payload) == len(opus) + 18
    show("KAT_VOICE_PAYLOAD", payload)


# Video (protocol 36, docs/plan/2026-11-29-video-and-screen-sharing.md 6, V16) -------------

VIDEO_STREAM_SESSION = label_bytes("haychat-e2ee-test-video-stream-session", 16)
VIDEO_KIND_CAMERA, VIDEO_KIND_SCREEN, VIDEO_KIND_SOUND = 0, 1, 2
VIDEO_CODEC_VP9 = 1
VIDEO_FLAG_SEALED = 0x08


def video_key(voice_key, stream_session, kind):
    return hkdf_sha256(voice_key, stream_session, b"haychat-video-key-v1" + bytes([kind]))


def video_key_vectors():
    """alice's keys of each kind for one stream run, from the voice key above."""
    voice_key = label_bytes("haychat-e2ee-test-voice-key")
    show("KAT_VIDEO_KEY_CAMERA", video_key(voice_key, VIDEO_STREAM_SESSION, VIDEO_KIND_CAMERA))
    show("KAT_VIDEO_KEY_SCREEN", video_key(voice_key, VIDEO_STREAM_SESSION, VIDEO_KIND_SCREEN))
    # The sound of a shared screen (protocol 61, #226) is kind 2.
    show("KAT_VIDEO_KEY_SOUND", video_key(voice_key, VIDEO_STREAM_SESSION, VIDEO_KIND_SOUND))


def video_frame_vector():
    """One 100-byte VP9 frame of alice's camera, sealed under the camera key above."""
    voice_session = label_bytes("haychat-e2ee-test-voice-session", 16)
    key = video_key(label_bytes("haychat-e2ee-test-voice-key"), VIDEO_STREAM_SESSION, 0)
    frame = (
        label_bytes("haychat-e2ee-test-video-frame")
        + label_bytes("haychat-e2ee-test-video-frame-2")
        + label_bytes("haychat-e2ee-test-video-frame-3")
        + label_bytes("haychat-e2ee-test-video-frame-4", 4)
    )
    assert len(frame) == 100
    frame_number, timestamp, layer = 4321, 270000, 0x01
    # KEYFRAME | LAYER_SYNC, and SEALED, which the AAD leaves out.
    flags = 0x01 | 0x02 | VIDEO_FLAG_SEALED
    key_id = VOICE_GENERATION & 0xFF
    aad = (
        b"haychat-video-frame-v1"
        + SERVER_PUBLIC
        + i64(ROOM_ID)
        + i64(ALICE_ID)
        + i64(VOICE_EPOCH)
        + voice_session
        + u32(VOICE_GENERATION)
        + VIDEO_STREAM_SESSION
        + bytes([VIDEO_KIND_CAMERA, VIDEO_CODEC_VP9])
        + u32(frame_number)
        + u32(timestamp)
        + bytes([flags & ~VIDEO_FLAG_SEALED, layer, 1, key_id])
    )
    assert len(aad) == 128
    nonce = u32(frame_number) + b"\0" * 20
    sealed = bytes([1, key_id]) + xchacha_seal(key, nonce, frame, aad)
    assert len(sealed) == len(frame) + 18
    show("KAT_VIDEO_FRAME_AAD", aad)
    show("KAT_VIDEO_FRAME", sealed)


# Attachments (protocol 27, docs/plan/2026-11-19-file-attachments.md D12-D16) ---------------

ATTACHMENTS = [
    {
        "blob": label_bytes("haychat-e2ee-test-attachment-blob-1", 16),
        "sha": label_bytes("haychat-e2ee-test-attachment-sha-1"),
        "key": label_bytes("haychat-e2ee-test-attachment-key-1"),
        "size": 1234,
        "name": "report.pdf",
        "type": "application/pdf",
    },
    {
        "blob": label_bytes("haychat-e2ee-test-attachment-blob-2", 16),
        "sha": label_bytes("haychat-e2ee-test-attachment-sha-2"),
        "key": label_bytes("haychat-e2ee-test-attachment-key-2"),
        "size": 70000,
        "name": "photo of the caf\u00e9.jpg",
        "type": "image/jpeg",
    },
]


def plain_v2_body(content, attachments):
    body = u32(len(content.encode())) + content.encode() + bytes([len(attachments)])
    for a in attachments:
        name, kind = a["name"].encode(), a["type"].encode()
        body += a["blob"] + a["sha"] + u64(a["size"])
        body += u16(len(name)) + name + u16(len(kind)) + kind
    return body


def plain_v2_vectors():
    """alice's signed plaintext room message and DM fallback with two attachments (D14)."""
    room_id = label_bytes("haychat-e2ee-test-room-plain-client-message-id", 16)
    signed = b"haychat-room-plain-v2" + SERVER_PUBLIC + i64(ROOM_ID) + i64(ALICE_ID) + room_id
    signed += plain_v2_body("two files", ATTACHMENTS)
    show("KAT_ROOM_PLAIN_V2_SIGNATURE", ALICE_PRIVATE.sign(signed))
    dm_id = label_bytes("haychat-e2ee-test-plain-client-message-id", 16)
    signed = b"haychat-dm-plain-v2" + SERVER_PUBLIC + i64(ALICE_ID) + i64(BOB_ID) + dm_id
    signed += plain_v2_body("", ATTACHMENTS[:1])
    show("KAT_PLAIN_V2_SIGNATURE", ALICE_PRIVATE.sign(signed))


PICTURE_SIZES = [(0, 0), (3024, 4032)]
"""The picture size as shown of each of ATTACHMENTS: a PDF has none."""


def largest_attachments():
    """Four attachments with every field at its largest."""
    kind = "t" * 50 + "/" + "t" * 49
    return [dict(a, size=2**64 - 1, name="n" * 255, type=kind)
            for a in (dict(ATTACHMENTS[0], blob=bytes([i + 1]) + ATTACHMENTS[0]["blob"][1:])
                      for i in range(4))]


def plain_v3_body(content, attachments, sizes):
    body = u32(len(content.encode())) + content.encode() + bytes([len(attachments)])
    for a, (width, height) in zip(attachments, sizes, strict=True):
        # What v2 writes for one file, after its content length and count (5 bytes).
        body += plain_v2_body("", [a])[5:] + u16(width) + u16(height)
    return body


def plain_v3_vectors():
    """alice's signed plaintext messages whose files state a picture's size (protocol 52, #142):
    one picture in a DM, and in a room a file without a size next to a picture, and four files
    with every field at its largest."""
    dm_id = label_bytes("haychat-e2ee-test-plain-client-message-id", 16)
    signed = b"haychat-dm-plain-v3" + SERVER_PUBLIC + i64(ALICE_ID) + i64(BOB_ID) + dm_id
    signed += plain_v3_body("", ATTACHMENTS[1:], PICTURE_SIZES[1:])
    show("KAT_PLAIN_V3_SIGNATURE", ALICE_PRIVATE.sign(signed))
    room_id = label_bytes("haychat-e2ee-test-room-plain-client-message-id", 16)
    prefix = b"haychat-room-plain-v3" + SERVER_PUBLIC + i64(ROOM_ID) + i64(ALICE_ID) + room_id
    signed = prefix + plain_v3_body("two files", ATTACHMENTS, PICTURE_SIZES)
    show("KAT_ROOM_PLAIN_V3_SIGNATURE", ALICE_PRIVATE.sign(signed))
    signed = prefix + plain_v3_body("y" * 4000, largest_attachments(), [(65535, 65535)] * 4)
    show("KAT_ROOM_PLAIN_V3_LARGEST_SIGNATURE", ALICE_PRIVATE.sign(signed))


def edit_delete_vectors():
    """alice's signed edits and deletes (protocol 30, #76): a room edit, a DM edit, and the two
    deletes, of the messages room_plain_vector and fallback_vector sign."""
    room_original = label_bytes("haychat-e2ee-test-room-plain-client-message-id", 16)
    dm_original = label_bytes("haychat-e2ee-test-plain-client-message-id", 16)
    edit_id = label_bytes("haychat-e2ee-test-edit-client-message-id", 16)
    content = "room hello, edited".encode()
    signed = b"haychat-room-edit-v1" + SERVER_PUBLIC + i64(ROOM_ID) + i64(ALICE_ID)
    signed += room_original + edit_id + u32(len(content)) + content
    show("KAT_ROOM_EDIT_SIGNATURE", ALICE_PRIVATE.sign(signed))
    content = "plain hello, edited".encode()
    signed = b"haychat-dm-edit-v1" + SERVER_PUBLIC + i64(ALICE_ID) + i64(BOB_ID)
    signed += dm_original + edit_id + u32(len(content)) + content
    show("KAT_DM_EDIT_SIGNATURE", ALICE_PRIVATE.sign(signed))
    signed = b"haychat-room-delete-v1" + SERVER_PUBLIC + i64(ROOM_ID) + i64(ALICE_ID)
    signed += room_original
    show("KAT_ROOM_DELETE_SIGNATURE", ALICE_PRIVATE.sign(signed))
    signed = b"haychat-dm-delete-v1" + SERVER_PUBLIC + i64(ALICE_ID) + i64(BOB_ID) + dm_original
    show("KAT_DM_DELETE_SIGNATURE", ALICE_PRIVATE.sign(signed))


def cbor_head(major, value):
    if value < 24:
        return bytes([major << 5 | value])
    if value < 0x100:
        return bytes([major << 5 | 24, value])
    if value < 0x10000:
        return bytes([major << 5 | 25]) + struct.pack(">H", value)
    if value < 0x100000000:
        return bytes([major << 5 | 26]) + struct.pack(">I", value)
    return bytes([major << 5 | 27]) + struct.pack(">Q", value)


def cbor_text(text):
    data = text.encode()
    return cbor_head(3, len(data)) + data


def cbor_bytes(data):
    return cbor_head(2, len(data)) + data


def sealed_attachments_plaintext(sizes):
    out = b"\xa2" + cbor_text("content") + cbor_text("two files") + cbor_text("attachments")
    out += cbor_head(4, len(ATTACHMENTS))
    for a, (width, height) in zip(ATTACHMENTS, sizes, strict=True):
        out += b"\xa8" if width else b"\xa6"
        out += cbor_text("blobId") + cbor_bytes(a["blob"])
        out += cbor_text("key") + cbor_bytes(a["key"])
        out += cbor_text("sha256") + cbor_bytes(a["sha"])
        out += cbor_text("size") + cbor_head(0, a["size"])
        out += cbor_text("name") + cbor_text(a["name"])
        out += cbor_text("type") + cbor_text(a["type"])
        if width:
            out += cbor_text("width") + cbor_head(0, width)
            out += cbor_text("height") + cbor_head(0, height)
    return out


def sealed_attachments_vectors():
    """The canonical sealed plaintext with an "attachments" array (D15), and with the size of its
    second file, a picture (protocol 52, #142)."""
    show("KAT_SEALED_ATTACHMENTS_PLAINTEXT", sealed_attachments_plaintext([(0, 0)] * 2))
    show("KAT_SEALED_PICTURE_PLAINTEXT", sealed_attachments_plaintext(PICTURE_SIZES))


def sealed_edit_vector():
    """The canonical sealed plaintext of an edit (protocol 30, #76 M2): "content" then
    "replaces", the edited message's clientMessageId, and no "attachments"."""
    original = label_bytes("haychat-e2ee-test-room-plain-client-message-id", 16)
    out = b"\xa2" + cbor_text("content") + cbor_text("hi room, edited")
    out += cbor_text("replaces") + cbor_bytes(original)
    show("KAT_SEALED_EDIT_PLAINTEXT", out)


def padme(length):
    if length < 2:
        return length
    e = length.bit_length() - 1
    s = e.bit_length()
    mask = (1 << (e - s)) - 1
    return (length + mask) & ~mask


CHUNK = 65536


def encrypt_attachment(key, data):
    padded = data + b"\0" * (padme(len(data)) - len(data))
    count = max(1, -(-len(padded) // CHUNK))
    out = bytes([1]) + u32(CHUNK)
    for index in range(count):
        chunk = padded[index * CHUNK : (index + 1) * CHUNK]
        last = 1 if index == count - 1 else 0
        aad = b"haychat-attachment-v1" + bytes([1]) + u32(CHUNK) + u64(index) + bytes([last])
        out += xchacha_seal(key, u64(index) + b"\0" * 16, chunk, aad)
    assert len(out) == 5 + len(padded) + 16 * count
    return out


def attachment_vectors():
    """Padme and the encrypted file format (D12, D13)."""
    print("// padme: " + ", ".join(f"{n} -> {padme(n)}" for n in (0, 1, 2, 9, 100, 1000, 65536, 70000, 1234567, 26214400)))
    key = label_bytes("haychat-e2ee-test-attachment-key-1")
    small = encrypt_attachment(key, b"hello, file")
    show("KAT_ATTACHMENT_SMALL_BLOB", small)
    # 150000 deterministic bytes: three chunks, the last one shorter, with padding.
    data = b"".join(label_bytes(f"haychat-e2ee-test-attachment-data-{i}") for i in range(4688))[:150000]
    large = encrypt_attachment(key, data)
    print(f"// KAT_ATTACHMENT_LARGE_STORED_SIZE :: {len(large)}")
    show("KAT_ATTACHMENT_LARGE_DATA_SHA256", hashlib.sha256(data).digest())
    show("KAT_ATTACHMENT_LARGE_BLOB_SHA256", hashlib.sha256(large).digest())


# The key backup file (#84, client/key_backup.odin) -------------------------------------------


def argon2id(password, salt, memory_kib, passes, lanes, length=32, ad=None, secret=None):
    return Argon2id(
        salt=salt,
        length=length,
        iterations=passes,
        lanes=lanes,
        memory_cost=memory_kib,
        ad=ad,
        secret=secret,
    ).derive(password)


def check_argon2id():
    # RFC 9106, section 5.3
    tag = argon2id(b"\x01" * 32, b"\x02" * 16, 32, 3, 4, ad=b"\x04" * 12, secret=b"\x03" * 8)
    assert tag.hex() == (
        "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659"
    ), "argon2id test vector failed"


KEY_BACKUP_PASSPHRASE = "correct horse b\u00e4ttery staple".encode()


def string16(text):
    data = text.encode()
    return u16(len(data)) + data


def key_backup_plaintext(stores):
    """The plaintext of client/key_backup.odin: keys, names, two servers, key stores."""
    plaintext = label_bytes("haychat-key-backup-test-identity")
    plaintext += label_bytes("haychat-key-backup-test-encryption")
    plaintext += label_bytes("haychat-key-backup-test-kem-d") + label_bytes("haychat-key-backup-test-kem-z")
    plaintext += u64(CREATED_AT) + i64(1766534400)
    plaintext += string16("Alice \u00c5")
    plaintext += u32(2)
    plaintext += string16("Home") + string16("Ho") + string16("chat.example.org") + u32(12345)
    plaintext += string16("Alice at home") + b"\x01" + SERVER_PUBLIC
    plaintext += string16("Never joined") + string16("NJ") + string16("192.0.2.7") + u32(4000)
    plaintext += string16("") + b"\x00"
    plaintext += u32(len(stores))
    for server_key, data in stores:
        plaintext += server_key + u32(len(data)) + data
    return plaintext


def key_backup_devices(version):
    """The phone wrote the file. It had one older key, and the user has named the first computer.
    From version 4 on the file says which computers have the account key only locked: the phone."""
    private, public = ed25519_key(label_bytes("haychat-key-backup-test-identity"))
    _, phone = ed25519_key(label_bytes("haychat-key-backup-test-phone"))
    entries = [(public, CREATED_AT, 0), (phone, CREATED_AT + DAY, 0)]
    account_list = device_list(private, public, CREATED_AT + DAY, entries)
    data = phone
    data += u32(1) + label_bytes("haychat-key-backup-test-older-encryption")
    data += label_bytes("haychat-key-backup-test-older-kem-d")
    data += label_bytes("haychat-key-backup-test-older-kem-z") + u64(CREATED_AT - DAY)
    data += b"\x01" + u16(len(account_list)) + account_list
    first, second = (u64(0), u64(CREATED_AT + DAY + 1)) if version >= 4 else (b"", b"")
    data += u16(2) + public + string16("Desktop \u00c5") + first + phone + string16("") + second
    return data


def key_backup_file(label, plaintext, memory_kib, passes, lanes, version=1, pieces=None):
    """Version 1 is the header and one sealed block. Version 2 also says how long the block is,
    and has the messages' pieces behind it, in sealed chunks of 64 KiB. Version 3 has the account's
    computers in the block (key_backup_devices). Version 4 has the account key only locked, with
    the same passphrase, in the place of its seed."""
    salt = label_bytes(label + "-salt", 16)
    nonce = label_bytes(label + "-nonce", 24)
    header = b"HCKEYBAK" + u32(version) + u32(memory_kib) + u32(passes) + u32(lanes) + salt + nonce
    assert len(header) == 64
    key = argon2id(KEY_BACKUP_PASSPHRASE, salt, memory_kib, passes, lanes)
    if version == 1:
        return header + xchacha_seal(key, nonce, plaintext, header)
    if version >= 4:
        seed = plaintext[:32]
        _, public = ed25519_key(seed)
        locked = locked_account_key(
            "haychat-key-backup-test-lock", seed, KEY_BACKUP_PASSPHRASE, memory_kib, passes, lanes
        )
        plaintext = public + locked + plaintext[32:]
    if version >= 3:
        plaintext += key_backup_devices(version)
    plaintext += b"\x00" if pieces is None else b"\x01"
    header += u32(len(plaintext) + 16)
    file = header + xchacha_seal(key, nonce, plaintext, header)
    if pieces is None:
        return file
    chunks = [b""]
    for fields, file_key, offset, data in pieces:
        while data:
            room = 65536 - len(chunks[-1]) - len(fields) - 32 - 8 - 4
            if room <= 0:
                chunks[-1] = chunks[-1].ljust(65536, b"\0")
                chunks.append(b"")
                continue
            part, data = data[:room], data[room:]
            chunks[-1] += fields + file_key + i64(offset) + u32(len(part)) + part
            offset += len(part)
    messages_key = hkdf_sha256(key, None, b"haychat-key-backup-cache-v1")
    for number, chunk in enumerate(chunks):
        is_last = number == len(chunks) - 1
        assert is_last or len(chunk) == 65536
        chunk_nonce = u64(number) + bytes([is_last]) + b"\0" * 15
        file += xchacha_seal(messages_key, chunk_nonce, chunk, header)
    return file


def cache_header_fields(kind, conversation_id, label):
    """The clear part of a cache file's header (message_cache_vectors has a whole file)."""
    fields = b"HCMSGLOG" + bytes([1, 1, kind]) + b"\0" * 5 + i64(BOB_ID) + i64(conversation_id)
    fields += SERVER_PUBLIC + label_bytes(label + "-file-id", 16) + b"\0" * 16 + u64(0)
    assert len(fields) == 104
    return fields


def key_backup_vectors():
    # The parameters new files use, on the first file's salt.
    salt = label_bytes("haychat-key-backup-test-1-salt", 16)
    show("KAT_KEY_BACKUP_KEY", argon2id(KEY_BACKUP_PASSPHRASE, salt, 64 * 1024, 3, 1))
    # Whole files use cheap parameters, and more than one lane once.
    sealed = key_backup_file("haychat-key-backup-test-1", key_backup_plaintext([]), 64, 2, 2)
    show("KAT_KEY_BACKUP_NO_STORES", sealed)
    store = json.dumps(
        {
            "format": 5,
            "server_public_key": SERVER_PUBLIC.hex(),
            "users": [
                {
                    "user_id": 2,
                    "identity_public_key": BOB_PUBLIC.hex(),
                    "encryption_public_key": BOB_ENCRYPTION_PUBLIC.hex(),
                    "encryption_key_created_at": CREATED_AT,
                    "verified": True,
                    "first_seen": CREATED_AT,
                }
            ],
            "rooms": [
                {
                    "room_id": 5,
                    "log_version": 3,
                    "log_head_hash": label_bytes("haychat-key-backup-test-head").hex(),
                }
            ],
            "direct_conversations": [{"peer_user_id": 2, "encrypted": True}],
        },
        separators=(",", ":"),
    ).encode()
    with_store = key_backup_plaintext([(SERVER_PUBLIC, store)])
    sealed = key_backup_file("haychat-key-backup-test-2", with_store, 32, 1, 1)
    show("KAT_KEY_BACKUP_WITH_STORE", sealed)

    # Version 2: without messages, and with two conversations in one chunk.
    nothing = key_backup_plaintext([])
    sealed = key_backup_file("haychat-key-backup-test-3", nothing, 32, 1, 1, version=2)
    show("KAT_KEY_BACKUP_2", sealed)
    room = cache_header_fields(1, ROOM_ID, "haychat-key-backup-test-room")
    direct = cache_header_fields(2, ALICE_ID, "haychat-key-backup-test-direct")
    room_key = label_bytes("haychat-key-backup-test-room-key")
    direct_key = label_bytes("haychat-key-backup-test-direct-key")
    small = [(room, room_key, 176, b"the room's records"), (direct, direct_key, 176, b"direct")]
    sealed = key_backup_file("haychat-key-backup-test-4", nothing, 32, 1, 1, version=2, pieces=small)
    show("KAT_KEY_BACKUP_2_MESSAGES", sealed)

    # Version 3 has the account's computers.
    sealed = key_backup_file("haychat-key-backup-test-6", nothing, 32, 1, 1, version=3)
    show("KAT_KEY_BACKUP_3", sealed)

    # Version 4, the one that HayChat writes, has the account key locked. Of the ones with messages
    # only the digest is kept. The last has a conversation over several chunks.
    sealed = key_backup_file("haychat-key-backup-test-9", nothing, 32, 1, 1, version=4)
    show("KAT_KEY_BACKUP_4", sealed)
    sealed = key_backup_file("haychat-key-backup-test-10", nothing, 32, 1, 1, version=4, pieces=small)
    show("KAT_KEY_BACKUP_4_MESSAGES_SHA256", hashlib.sha256(sealed).digest())
    data = b"".join(label_bytes(f"haychat-key-backup-test-data-{i}") for i in range(4688))[:150000]
    # The first conversation leaves no room for another piece in the first chunk.
    pieces = [(direct, direct_key, 176, data[: 65536 - 200]), (room, room_key, 176, data)]
    sealed = key_backup_file(
        "haychat-key-backup-test-11", nothing, 32, 1, 1, version=4, pieces=pieces
    )
    show("KAT_KEY_BACKUP_4_LARGE_SHA256", hashlib.sha256(sealed).digest())


# Several devices per account (#86, docs/plan/2026-12-24-multi-device.md, sections 5 and 18) ------
#
# Compared by common/device_list_test.odin, device_signature_test.odin and
# room_log_devices_test.odin. alice has three devices: her account key, a phone and a laptop that
# was removed later. bob has two. carol has no list, so her account key is her only device.

ALICE_PHONE_PRIVATE, ALICE_PHONE_PUBLIC = ed25519_key(
    label_bytes("haychat-e2ee-test-alice-phone-identity")
)
_, ALICE_LAPTOP_PUBLIC = ed25519_key(label_bytes("haychat-e2ee-test-alice-laptop-identity"))
_, BOB_PHONE_PUBLIC = ed25519_key(label_bytes("haychat-e2ee-test-bob-phone-identity"))
DAY = 86_400


def device_entries(entries):
    """entries: (device key, addedAt, removedAt or 0)."""
    return b"".join(key + u64(added) + u64(removed) for key, added, removed in sorted(entries))


def device_list(account_private, account_public, created_at, entries):
    data = bytes([1]) + account_public + u64(created_at) + u16(len(entries))
    data += device_entries(entries)
    data += account_private.sign(b"haychat-device-list-v1" + data)
    assert len(data) == 107 + 48 * len(entries)
    return data


def device_list_hash(data):
    return hashlib.sha256(b"haychat-device-list-hash-v1" + data).digest()


ALICE_DEVICES = [
    (ALICE_PUBLIC, CREATED_AT, 0),
    (ALICE_PHONE_PUBLIC, CREATED_AT + DAY, 0),
    (ALICE_LAPTOP_PUBLIC, CREATED_AT + 2 * DAY, CREATED_AT + 3 * DAY),
]
ALICE_LIST = device_list(ALICE_PRIVATE, ALICE_PUBLIC, CREATED_AT + 3 * DAY, ALICE_DEVICES)
# The same devices before the laptop was removed.
ALICE_OLD_LIST = device_list(
    ALICE_PRIVATE,
    ALICE_PUBLIC,
    CREATED_AT + 2 * DAY,
    ALICE_DEVICES[:2] + [(ALICE_LAPTOP_PUBLIC, CREATED_AT + 2 * DAY, 0)],
)
BOB_LIST = device_list(
    BOB_PRIVATE,
    BOB_PUBLIC,
    CREATED_AT + DAY,
    [(BOB_PUBLIC, CREATED_AT, 0), (BOB_PHONE_PUBLIC, CREATED_AT + DAY, 0)],
)


def device_list_vectors():
    show("KAT_DEVICE_LIST", ALICE_LIST)
    show("KAT_DEVICE_LIST_HASH", device_list_hash(ALICE_LIST))
    show("KAT_DEVICE_TAG", hashlib.sha256(ALICE_PHONE_PUBLIC).digest()[:8])


def device_sign(device_private, account_public, names, body):
    """What a device signs: the bytes signed without devices, behind the account and its lists."""
    prefix = b"haychat-device-sig-v1" + account_public + bytes([len(names)])
    return device_private.sign(prefix + b"".join(sorted(names)) + body)


def device_signature_vectors():
    body = (
        b"haychat-room-plain-v1"
        + SERVER_PUBLIC
        + i64(ROOM_ID)
        + i64(ALICE_ID)
        + label_bytes("haychat-e2ee-test-room-plain-client-message-id", 16)
        + "room hello".encode()
    )
    name = device_list_hash(ALICE_LIST)[:16]
    four = [label_bytes(f"haychat-e2ee-test-device-list-{i}", 16) for i in range(4)]
    show("KAT_DEVICE_SIGNATURE_0", device_sign(ALICE_PRIVATE, ALICE_PUBLIC, [], body))
    show("KAT_DEVICE_SIGNATURE_1", device_sign(ALICE_PHONE_PRIVATE, ALICE_PUBLIC, [name], body))
    show("KAT_DEVICE_SIGNATURE_4", device_sign(ALICE_PHONE_PRIVATE, ALICE_PUBLIC, four, body))

    # The phone's encryption key bundle, version 3.
    kem_hash = hashlib.sha256(test_kem_public_key()).digest()
    body = b"haychat-e2ee-encryption-key-v3" + SERVER_PUBLIC + ALICE_ENCRYPTION_PUBLIC
    body += bytes([1]) + kem_hash + u64(CREATED_AT)
    assert len(body) == 135
    show("KAT_DEVICE_BUNDLE", device_sign(ALICE_PHONE_PRIVATE, ALICE_PUBLIC, [name], body))

    # alice's key digest, version 2: the laptop is among the devices, but not among the bundles.
    digests = [
        hashlib.sha256(
            b"haychat-e2ee-key-digest-v1"
            + device_key
            + encryption_public
            + bytes([1])
            + kem_hash
            + u64(CREATED_AT)
        ).digest()
        for device_key, encryption_public in sorted(
            [(ALICE_PUBLIC, BOB_ENCRYPTION_PUBLIC), (ALICE_PHONE_PUBLIC, ALICE_ENCRYPTION_PUBLIC)]
        )
    ]
    data = b"haychat-e2ee-key-digest-v2" + ALICE_PUBLIC
    data += u16(3) + device_entries(ALICE_DEVICES) + bytes([2]) + b"".join(digests)
    show("KAT_DEVICE_KEY_DIGEST", hashlib.sha256(data).digest())


def direct_message_devices_vector():
    """alice's phone writes to bob (protocol 54): a wrap for two devices on each side, and what the
    server hands bob's phone, which is the wrap's position, the wrap and its path to the root."""

    def phone(name):
        return x25519_public(label_bytes(f"haychat-e2ee-test-{name}-encryption"))

    recipients = [
        (ALICE_ID, ALICE_ENCRYPTION_PUBLIC, "alice"),
        (ALICE_ID, phone("alice-phone"), "alice-phone"),
        (BOB_ID, BOB_ENCRYPTION_PUBLIC, "bob"),
        (BOB_ID, phone("bob-phone"), "bob-phone"),
    ]
    name = device_list_hash(ALICE_LIST)[:16]
    core, wraps, _ = direct_message_v3(
        "dm-devices",
        recipients,
        lambda body: device_sign(ALICE_PHONE_PRIVATE, ALICE_PUBLIC, [name], body),
    )
    bobs = key_id(phone("bob-phone"), kem_key("bob-phone")[0])
    position = [wrap[:16] for wrap in wraps].index(i64(BOB_ID) + bobs)
    own = u16(position) + wraps[position] + b"".join(tree_path(position, wraps))
    assert len(own) == 2 + 1152 + 2 * 32
    show("KAT_DEVICE_MESSAGE_SIGNER", hashlib.sha256(ALICE_PHONE_PUBLIC).digest()[:8] + name)
    show("KAT_DEVICE_MESSAGE_CORE", core)
    show("KAT_DEVICE_MESSAGE_ENVELOPE_HASH", hashlib.sha256(core + b"".join(wraps)).digest())
    show("KAT_DEVICE_MESSAGE_OWN_WRAP_HASH", hashlib.sha256(own).digest())


def own_device_item(kind, content):
    return bytes([kind]) + u16(len(content)) + content


def own_device_vector():
    """alice's phone tells her other two devices what it knows (protocol 59): the additional data,
    the plaintext with an item of every kind and one of a kind to come, and the sealed message."""
    contact = bytes([1 | 4]) + SERVER_PUBLIC + i64(BOB_ID) + BOB_PUBLIC
    contact += bytes([1]) + ALICE_LAPTOP_PUBLIC + bytes([1]) + u16(len(BOB_LIST)) + BOB_LIST
    head = SERVER_PUBLIC + i64(ROOM_ID) + i64(3) + label_bytes("haychat-e2ee-test-log-hash")
    items = [
        (1, u64(0x1122334455667788) + u16(2) + bytes([1])),
        (2, u64(CREATED_AT * 1000 + 4)),
        (3, contact),
        (4, head),
        (5, ALICE_PUBLIC + u64(CREATED_AT * 1000) + "K\u00fcche".encode()),
        (200, b"to come"),
    ]
    plaintext = bytes([1]) + u64(CREATED_AT * 1000 + 5)
    plaintext += b"".join(own_device_item(kind, content) for kind, content in items)
    aad = b"haychat-own-device-v1" + SERVER_PUBLIC + ALICE_PUBLIC + ALICE_PHONE_PUBLIC
    assert len(aad) == 117
    show("KAT_OWN_DEVICE_AAD", aad)
    show("KAT_OWN_DEVICE_PLAINTEXT", plaintext)
    message_key = label_bytes("haychat-e2ee-test-own-device-message-key")
    ephemeral_private = label_bytes("haychat-e2ee-test-own-device-ephemeral")
    recipients = [
        (ALICE_ID, ALICE_ENCRYPTION_PUBLIC, "alice"),
        (ALICE_ID, BOB_ENCRYPTION_PUBLIC, "bob"),
    ]
    wraps = envelope_v3_wraps("own-device", 5, aad, message_key, ephemeral_private, recipients)
    nonce = label_bytes("haychat-e2ee-test-own-device-nonce", 24)
    body = xchacha_seal(message_key, nonce, pad(plaintext), aad)
    core = bytes([3, 5, 1]) + x25519_public(ephemeral_private) + u16(2) + tree_root(wraps)
    core += key_commitment(message_key) + nonce + u32(len(body)) + body
    name = device_list_hash(ALICE_LIST)[:16]
    signed = b"haychat-e2ee-envelope-v3" + aad + core
    core += device_sign(ALICE_PHONE_PRIVATE, ALICE_PUBLIC, [name], signed)
    show("KAT_OWN_DEVICE_ENVELOPE_HASH", hashlib.sha256(core + b"".join(wraps)).digest())


def lost_device_vectors():
    """The user's word that the laptop was lost, and an item with answers about two rooms."""
    since = CREATED_AT + 2 * DAY
    word = ALICE_LAPTOP_PUBLIC + u64(since) + u64((CREATED_AT + 3 * DAY) * 1000 + 7)
    word += ALICE_PRIVATE.sign(b"haychat-lost-device-v1" + ALICE_PUBLIC + word)
    assert len(word) == 112
    show("KAT_LOST_DEVICE", word)
    answered = (CREATED_AT + 4 * DAY) * 1000
    answers = [
        # room, account, deeds (1 let in, 2 made a manager, 4 took out, 8 took away the management,
        # 16 changed who may invite), 1 if it stays, when
        (ROOM_ID, 0, 16, 0, answered),
        (ROOM_ID, BOB_ID, 1, 1, answered + 1),
        (ROOM_ID, CAROL_ID, 3, 0, answered + 2),
        (ROOM_ID + 1, BOB_ID, 12, 0, answered + 3),
    ]
    item = word + SERVER_PUBLIC
    for room, user, deeds, stays, at in answers:
        item += i64(room) + i64(user) + bytes([deeds, stays]) + u64(at)
    assert len(item) == 144 + 26 * len(answers)
    show("KAT_LOST_ANSWERS", item)


def key_aad_v2_vectors():
    """The additional data of the key envelopes, which name the hash of the room's log and, for a
    chain, the device whose chain it is."""
    log_hash = label_bytes("haychat-e2ee-test-log-hash")
    chain_id = label_bytes("haychat-e2ee-test-chain-id", 16)
    room = SERVER_PUBLIC + i64(ROOM_ID) + i64(3) + i64(ALICE_ID)
    aad = b"haychat-room-key-v2" + room + chain_id + log_hash + ALICE_PHONE_PUBLIC
    assert len(aad) == 155
    show("KAT_ROOM_KEY_V2_AAD", aad)
    aad = b"haychat-room-key-forward-v2" + room + chain_id + i64(BOB_ID) + i64(CAROL_ID)
    aad += log_hash + ALICE_PHONE_PUBLIC
    assert len(aad) == 179
    show("KAT_ROOM_KEY_FORWARD_V2_AAD", aad)
    session = label_bytes("haychat-e2ee-test-voice-session", 16)
    aad = b"haychat-voice-key-v2" + room + session + u32(VOICE_GENERATION) + i64(CREATED_AT)
    aad += log_hash
    assert len(aad) == 136
    show("KAT_VOICE_KEY_V2_AAD", aad)


def room_log_devices_vectors():
    """A member log of format 2 with every action, signed by alice's phone or carol."""
    nobody = (0, b"\0" * 32)
    alice, bob, carol = (ALICE_ID, ALICE_PUBLIC), (BOB_ID, BOB_PUBLIC), (CAROL_ID, CAROL_PUBLIC)
    old_name, new_name = device_list_hash(ALICE_OLD_LIST), device_list_hash(ALICE_LIST)
    by_phone = (alice, ALICE_PHONE_PRIVATE, ALICE_PHONE_PUBLIC)
    by_carol = (carol, CAROL_PRIVATE, CAROL_PUBLIC)
    managers = i64(ALICE_ID) + ALICE_PUBLIC + old_name + i64(CAROL_ID) + CAROL_PUBLIC + b"\0" * 32
    steps = [
        # action, target, actor (None: the server), the actor's list, the target's list, settings.
        # Create, Add, SetDevices, AddManager, RemoveManager, SetAccess, Remove, Leave.
        (1, alice, by_phone, old_name, old_name, bytes([3, 2, 1]) + u16(2) + managers),
        (2, bob, by_phone, old_name, device_list_hash(BOB_LIST), None),
        (8, alice, None, None, new_name, None),
        (4, bob, by_carol, None, device_list_hash(BOB_LIST), None),
        (5, carol, by_phone, new_name, None, None),
        (7, nobody, by_phone, new_name, None, bytes([2, 2, 0]) + u16(0)),
        (3, bob, None, None, None, None),
        (6, alice, by_phone, new_name, None, None),
    ]
    log, previous = [], b"\0" * 32
    for index, (action, target, by, own_list, target_list, settings) in enumerate(steps):
        actor, device_private, device_public = by or (nobody, None, b"\0" * 32)
        names = [own_list[:16]] if own_list else []
        entry = bytes([2]) + i64(ROOM_ID) + i64(index + 1) + previous + bytes([action])
        entry += i64(target[0]) + target[1] + i64(actor[0]) + actor[1] + u64(CREATED_AT + index)
        entry += device_public + bytes([len(names)]) + b"".join(names)
        entry += target_list or b"\0" * 32
        entry += bytes([1]) + settings if settings else b"\0"
        if by:
            body = b"haychat-room-log-v2" + SERVER_PUBLIC + entry
            entry += device_sign(device_private, actor[1], names, body)
        else:
            entry += b"\0" * 64
        previous = hashlib.sha256(entry).digest()
        log.append(entry)
    show("KAT_ROOM_LOG_V2_CREATE", log[0])
    show("KAT_ROOM_LOG_V2_SET_DEVICES", log[2])
    # Each entry holds the hash of the one before it, so these cover every byte of the log.
    print("KAT_ROOM_LOG_V2_HASHES := [?]string {")
    for entry in log:
        print(f'\t"{hashlib.sha256(entry).hexdigest()}",')
    print("}")


# The message cache's files (#85, client/message_cache_format.odin) ----------------------------


def cache_record(file_key, file_id, sequence, kind, body):
    nonce = label_bytes(f"haychat-cache-test-nonce-{sequence}", 24)
    length = len(body) + 16
    aad = b"haychat-message-cache-record-v1" + file_id + u64(sequence) + bytes([kind]) + u32(length)
    record = b"HCR1" + u32(length) + bytes([kind]) + b"\0" * 3 + u64(sequence) + nonce
    return record + xchacha_seal(file_key, nonce, body, aad)


def cache_message_body(number, evidence_kind, evidence, original=None):
    """The body of message number, or of an edit of message original."""
    body = i64(1000 + number) + i64(ALICE_ID) + i64(1766534400_000000 + number)
    body += label_bytes(f"haychat-cache-test-message-{number}", 16) + ALICE_PUBLIC
    body += bytes([evidence_kind]) + label_bytes(f"haychat-cache-test-key-{number}")
    if original is not None:
        body += i64(1000 + original) + label_bytes(f"haychat-cache-test-message-{original}", 16)
    return body + u32(len(evidence)) + evidence


def message_cache_device_vectors():
    """The bodies of two records signed by a device (kinds 4 and 5, protocol 54): a room message
    that this computer first saw after the device was removed, and an edit of a direct message."""
    name = device_list_hash(ALICE_LIST)[:16]
    marked = ALICE_LAPTOP_PUBLIC + bytes([0x80 | 1]) + name + b"the sealed message"
    show("KAT_MESSAGE_CACHE_ROOM_DEVICE_BODY", cache_message_body(4, 4, marked))
    direct = ALICE_PHONE_PUBLIC + bytes([0]) + BOB_PUBLIC + b"the signed core"
    show("KAT_MESSAGE_CACHE_DIRECT_DEVICE_BODY", cache_message_body(5, 5, direct, original=4))


def message_cache_vectors(room_message):
    """A whole room file: a message, its edit, a direct message's record (which no room file has,
    for its layout) and the erasure of the first two, before anything is overwritten."""
    storage_key = label_bytes("haychat-cache-test-storage-key")
    show("KAT_STORAGE_KEY_FILE", b"HCSTORKY" + b"\x01" + b"\0" * 7 + storage_key)
    wrap_key = hkdf_sha256(storage_key, None, b"haychat-message-cache-key-v1" + SERVER_PUBLIC)
    show("KAT_MESSAGE_CACHE_WRAP_KEY", wrap_key)
    file_key = label_bytes("haychat-cache-test-file-key")
    file_id = label_bytes("haychat-cache-test-file-id", 16)
    header = b"HCMSGLOG" + bytes([1, 1, 1]) + b"\0" * 5 + i64(BOB_ID) + i64(ROOM_ID)
    header += SERVER_PUBLIC + file_id + label_bytes("haychat-cache-test-replaced", 16) + u64(811)
    assert len(header) == 104
    nonce = label_bytes("haychat-cache-test-header-nonce", 24)
    sealed = xchacha_seal(wrap_key, nonce, file_key, b"haychat-message-cache-v1" + header)
    file = header + nonce + sealed
    assert len(file) == 176
    file += cache_record(file_key, file_id, 0, 1, cache_message_body(1, 1, room_message))
    edit = cache_message_body(2, 1, room_message, original=1)
    file += cache_record(file_key, file_id, 1, 2, edit)
    direct = cache_message_body(3, 3, BOB_PUBLIC + b"the signed core")
    file += cache_record(file_key, file_id, 2, 1, direct)
    removed = i64(1001) + i64(ALICE_ID) + label_bytes("haychat-cache-test-message-1", 16)
    removed += bytes([1]) + i64(1766534400_999999) + b"\x5a" * 64 + u16(1) + u16(2)
    removed += label_bytes("haychat-cache-test-message-2", 16) + u64(0) + u64(1)
    file += cache_record(file_key, file_id, 3, 3, removed)
    show("KAT_MESSAGE_CACHE_FILE", file)
    # How far the file is complete, with a chain left behind and the entry for all others.
    cursor = label_bytes("haychat-cache-test-history", 16) + file_id
    cursor += u64(40210) + u32(2) + u32(0)
    cursor += i64(ALICE_ID) + i64(3) + label_bytes("haychat-cache-test-chain", 16)
    cursor += u64(40199) + u32(5)
    cursor += b"\0" * 32 + u64(40205) + u32(2)
    show("KAT_MESSAGE_CACHE_CURSOR", cache_record(file_key, file_id, 4, 4, cursor))


# Protocol 56 (#290, docs/protocol.md "The Handshake"): one sign-in, with every fresh value of both
# sides from a label. bob's device signs in for alice's account, so no key stands for another.
def handshake_vectors():
    version = 56
    device_private, device_public = BOB_PRIVATE, BOB_PUBLIC
    server_private, server_public = ed25519_key(SERVER_SEED)
    client_x25519 = label_bytes("haychat-handshake-test-client-x25519")
    server_x25519 = label_bytes("haychat-handshake-test-server-x25519")
    kem_public, kem_private = mlkem_keygen(
        label_bytes("haychat-handshake-test-client-kem-d"),
        label_bytes("haychat-handshake-test-client-kem-z"),
    )
    kem_secret, kem_ciphertext = mlkem_encaps(
        kem_public, label_bytes("haychat-handshake-test-kem-m")
    )
    assert mlkem_decaps(kem_private, kem_ciphertext) == kem_secret
    session_id = label_bytes("haychat-handshake-test-session-id", 16)
    hello_hash = hashlib.sha256(
        b"haychat transport v6 hello"
        + u32(version)
        + session_id
        + x25519_public(client_x25519)
        + kem_public
        + server_public
        + x25519_public(server_x25519)
        + kem_ciphertext
    ).digest()
    show("KAT_HANDSHAKE_HELLO_HASH", hello_hash)
    server_signature = server_private.sign(b"haychat transport v6 server signature" + hello_hash)
    show("KAT_HANDSHAKE_SERVER_SIGNATURE", server_signature)

    identity = b"\xa3" + cbor_text("nickname") + cbor_text("hayseed")
    identity += cbor_text("clientDeviceKey") + cbor_bytes(device_public)
    identity += cbor_text("claims") + b"\xa3" + cbor_text("accountKey") + cbor_bytes(ALICE_PUBLIC)
    identity += cbor_text("registering") + b"\xf4" + cbor_text("renameAccount") + b"\xf5"
    show("KAT_HANDSHAKE_IDENTITY", identity)
    identity_hash = hashlib.sha256(
        b"haychat transport v6 client identity" + hello_hash + server_signature + identity
    ).digest()
    client_signature = device_private.sign(
        b"haychat transport v6 client signature" + identity_hash
    )
    show("KAT_HANDSHAKE_CLIENT_SIGNATURE", client_signature)

    shared = x25519(client_x25519, x25519_public(server_x25519))
    assert shared == x25519(server_x25519, x25519_public(client_x25519))
    ikm = kem_secret + shared
    identity_key = hkdf_sha256(ikm, hello_hash, b"haychat transport v6 identity key")
    show("KAT_HANDSHAKE_IDENTITY_KEY", identity_key)
    plaintext = client_signature + u16(len(identity)) + identity
    plaintext += b"\0" * (512 - len(plaintext))
    show("KAT_HANDSHAKE_SEALED_IDENTITY", xchacha_seal(identity_key, b"\0" * 24, plaintext, b""))
    keys = hkdf_sha256(
        ikm, hello_hash, b"haychat transport v6 session keys" + identity_hash, length=256
    )
    show("KAT_HANDSHAKE_SESSION_KEYS", keys)


def locked_account_key(label, seed, passphrase, memory_kib, passes, lanes):
    """client/account_lock.odin: the account key locked with a passphrase, 176 bytes."""
    private, public = ed25519_key(seed)
    salt = label_bytes(label + "-salt", 16)
    nonce = label_bytes(label + "-nonce", 24)
    data = bytes([1, 1, 0, 0]) + u32(memory_kib) + u32(passes) + u32(lanes)
    data += u64(CREATED_AT) + salt + nonce
    assert len(data) == 64
    key = argon2id(passphrase, salt, memory_kib, passes, lanes)
    data += xchacha_seal(key, nonce, seed, b"haychat-account-lock-v1" + public + data)
    data += private.sign(b"haychat-account-lock-sig-v1" + public + data)
    assert len(data) == 176
    return data


def account_lock_vectors():
    seed = label_bytes("haychat-account-lock-test-identity")
    label = "haychat-account-lock-test"
    passphrase = "copper lantern orbit velvet mang\u00f6".encode()
    normal = locked_account_key(label, seed, passphrase, 64 * 1024, 3, 1)
    show("KAT_LOCKED_ACCOUNT_KEY", normal)
    show("KAT_LOCKED_ACCOUNT_KEY_SMALL", locked_account_key(label, seed, passphrase, 64, 2, 2))
    show("KAT_LOCKED_ACCOUNT_PUBLIC", ed25519_key(seed)[1])


def main():
    check_hchacha20()
    check_argon2id()
    check_mlkem()
    print("// Generated by dev/tools/e2ee-vectors.py")
    show("KAT_SERVER_PUBLIC", SERVER_PUBLIC)
    show("KAT_ALICE_PUBLIC", ALICE_PUBLIC)
    show("KAT_ALICE_ENCRYPTION_PUBLIC", ALICE_ENCRYPTION_PUBLIC)
    bundle_vector()
    bundle_v2_vector()
    bundle_digest_vector()
    direct_message_vector()
    direct_message_v2_vector()
    key_id_vectors()
    tree_vectors()
    direct_message_v3_vector()
    message_keys = chain_vector()
    room_message = room_message_vector(message_keys)
    room_log_vector()
    fallback_vector()
    room_plain_vector()
    safety_number_vector()
    room_key_forward_vector()
    voice_key_vector()
    voice_payload_vector()
    video_key_vectors()
    video_frame_vector()
    plain_v2_vectors()
    plain_v3_vectors()
    sealed_attachments_vectors()
    attachment_vectors()
    edit_delete_vectors()
    sealed_edit_vector()
    key_backup_vectors()
    device_list_vectors()
    device_signature_vectors()
    key_aad_v2_vectors()
    room_log_devices_vectors()
    message_cache_vectors(room_message)
    direct_message_devices_vector()
    own_device_vector()
    lost_device_vectors()
    message_cache_device_vectors()
    handshake_vectors()
    account_lock_vectors()


if __name__ == "__main__":
    main()
