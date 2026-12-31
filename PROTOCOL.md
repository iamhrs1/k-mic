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

### With six digits instead

The QR code can be replaced by six digits that the PC shows next to it. The two sides agree on a strong secret first; the
digits only prove that nobody sits in between. They are compared in 20 rounds, bit by bit, as in the passkey entry of
Bluetooth. Points are on the curve P-256, X and Y with 32 bytes each. `P` is the phone's point followed by the PC's.

| Kind | From | Content |
|---|---|---|
| 8 Open | phone | a new point 64 |
| 9 Opened | PC | a new point 64 |
| 10 Step | phone | attempt 8 = first 8 bytes of `SHA256(P)`, round `r` 1, nonce of round `r` 16, proof for round `r+1` 32 |
| 11 Stepped | PC | the same with the PC's own nonce and proof |

`r` runs from 0 to 20. In round 0 the nonce is zero, in round 20 the proof. For each round both sides take a new random nonce.

    proof for round r = HMAC-SHA256(nonce of round r, P + side + r + bit)

`side` is 1 for the phone and 2 for the PC, `r` one byte, `bit` the bit `r-1` of the digits read as a number, counted from
the lowest. Each side checks the nonce it gets against the proof from the step before. The PC does so before it answers, so
it shows its own bit only to someone who knew it. The first mismatch ends the attempt.

After round 20 both have the secret `S = HKDF(SHA256(x), P, "code secret")` with 16 bytes, where `x` is the X coordinate of
the shared point. The phone goes on with kind 1 as if it had scanned `S`.

- The digits are valid for five minutes, only while they are shown, and for one attempt. After a mismatch, or 4 seconds
  without the next step once the first bit was shown, the PC shows others. After three such attempts it shows none for 30
  seconds, and longer each time.
- The phone never uses digits again of which it has shown a bit.
- The PC accepts one attempt at a time, all from the same address and port. A repeated packet gets the same answer.
- While the digits are shown, the PC announces the service `_k-mic-pair._udp` with its name and port (Bonjour).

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
`_k-mic._udp` on the local network (Bonjour) with its port. The name of the service is the first 8 bytes of
`HKDF(K, "", "find")` as hexadecimal digits, so it says nothing to others. The announcement only tells where to send the
Hello; whether it is the right PC is proven by the Welcome.

## Sound

Both kinds start with session 4 and number 8, counting from 1 in each direction. The nonce is four zero bytes and the
number. Authenticated: bytes 0–15.

| Kind | From | Sealed content |
|---|---|---|
| 5 Sound | phone | position 8 of the first sample, age 4 of the newest sample when sent (µs), PC time 4 from the last kind 6 (0 = none), time 4 since that arrived (µs), state 1, battery 1 (0–100, 255 = unknown), samples (may be none) |
| 6 Received | PC | PC time 4 (µs, never 0), newest number 8, count 4 of packets with sound. About ten per second |
| 12 Missing | PC | newest number 8, bits 4: bit 0 = the packet before the newest is missing, bit 1 = the one before that, up to bit 7 |

The phone shows the microphone as active only while that count grows. After two seconds without a kind 6 it starts over with
a new Hello.

State bits: 1 = iPhone Mic Mode is on, 2 = the microphone is interrupted, 4 = stopped by the user.
On kind 12 the phone sends the missing packets again, byte for byte as before, as long as it still has them (the last 32).
The PC asks as soon as a later packet is there, at most three times for each, at least 8 ms apart. Programs that don't know
kind 12 ignore it; the PC then plays over the gap.

The PC drops packets that are repeated, older than the 64 newest, or not genuine.

## Hints

Kind 7, from the PC, one byte: 1 = other version, 2 = phone unknown, 3 = code invalid or used, or none
shown, 4 = wrong digits. These are not
authenticated, so the phone only shows them and never deletes a pairing because of them.

## Over the USB cable (test)

Apple's service for iPhones on the PC connects to TCP port 8480 of the app, which listens on 127.0.0.1 only and only while it is started. The same packets travel there in both directions, each with its length in front (2 bytes, highest first, 5 to 4096). Nothing else differs: the app starts with a new request (3), and the PC changes over with the first genuine sound of the new session. Without an answer there, the app stays on the network.
