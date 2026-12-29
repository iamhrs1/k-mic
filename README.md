# k-mic
iphone app build

## PhoneMic for iPhone

Uses an iPhone as the microphone of a Windows PC over the local network. The sound is encrypted and goes straight to the
PC; no server is involved. The app works only together with the PhoneMic program for Windows, which is not part of this
repository.

- iOS 17 or later
- [PROTOCOL.md](PROTOCOL.md) describes how the app and the PC talk

### Building

GitHub builds the app after every change: **Actions › Build ›** latest run **› Artifacts › PhoneMic-unsigned.ipa**.
The app is **not signed**. It has to be signed before an iPhone accepts it.

On a Mac with Xcode, open `PhoneMic.xcodeproj` and choose your own team.
