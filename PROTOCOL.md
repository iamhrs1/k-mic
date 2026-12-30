# How the iPhone and the PC talk

Version 1. Everything travels in single UDP packets. The phone always speaks first; the PC listens on port 8470, or on
the next free one up to 8479. Numbers are big-endian. Sound samples are 16-bit little-endian, mono, 48,000 per second.

Every packet starts with four bytes: `P`, `M`, the version (1) and the kind.

**Encryption.** "Sealed" means AES-256-GCM: the encrypted content followed by a 16-byte tag. The readable bytes in front
are authenticated as well, as given for each packet. `HKDF(secret, salt, "purpose")` is HKDF-SHA256 with 32 bytes of output.

## Pairing, once

The PC shows a QR code: `PHONEMIC1:` followed by base64url (without `=`) of the PC's IPv4 address (4), its port (2) and a
secret `S` (16). The secret is valid for five minutes and for one phone.

| Kind | From | Content |
|---|---|---|
| 1 Pair | phone | code id 8 = first 8 bytes of `HKDF(S, "", "code id")`, random 16, nonce 12, sealed with `HKDF(S, "", "pair request")`: name of the phone, UTF-8, at most 64 bytes. Authenticated: bytes 0–27 |
| 2 Paired | PC | nonce 12, sealed with `HKDF(S, "", "pair reply")`: PC random 16, PC id 8, phone id 8, name of the PC. Authenticated: bytes 0–3, then the phone's random |

Both sides now have the lasting key `K = HKDF(S, phone random + PC random, "pair key")`. The PC keeps the phone only after
the first valid Hello.

## Starting, every time

| Kind | From | Content |
|---|---|---|
| 3 Hello | phone | phone id 8, random 16, nonce 12, sealed with `HKDF(K, "", "hello")`: state 1, battery 1. Authenticated: bytes 0–27 |
| 4 Welcome | PC | session 4, nonce 12, sealed with `HKDF(K, "", "welcome")`: PC random 16. Authenticated: bytes 0–7, then the phone's random |

Keys for this session, with salt = phone random + PC random: `HKDF(K, salt, "to pc")` and `HKDF(K, salt, "to phone")`.
A repeated Hello with the same random gets the same answer. An earlier session continues until the first valid packet of
the new one arrives.

## Finding the PC again

The phone remembers the address from the last Welcome. For the time after a change of address, the PC announces the service
`_phonemic._udp` on the local network (Bonjour) with its port. The name of the service is the first 8 bytes of
`HKDF(K, "", "find")` as hexadecimal digits, so it says nothing to others. The announcement only tells where to send the
Hello; whether it is the right PC is proven by the Welcome.

## Sound

Both kinds start with session 4 and number 8, counting from 1 in each direction. The nonce is four zero bytes and the
number. Authenticated: bytes 0–15.

| Kind | From | Sealed content |
|---|---|---|
| 5 Sound | phone | position 8 of the first sample, age 4 of the newest sample when sent (µs), PC time 4 from the last kind 6 (0 = none), time 4 since that arrived (µs), state 1, battery 1 (0–100, 255 = unknown), samples (may be none) |
| 6 Received | PC | PC time 4 (µs, never 0), newest number 8, count 4 of packets with sound. About ten per second |

The phone shows the microphone as active only while that count grows. After two seconds without a kind 6 it starts over with
a new Hello.

State bits: 1 = iPhone Mic Mode is on, 2 = the microphone is interrupted, 4 = stopped by the user.
The PC drops packets that are repeated, older than the 64 newest, or not genuine.

## Hints

Kind 7, from the PC, one byte: 1 = other version, 2 = phone unknown, 3 = code invalid or used. These are not
authenticated, so the phone only shows them and never deletes a pairing because of them.
