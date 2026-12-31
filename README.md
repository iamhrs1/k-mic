# k-mic
iphone app build

## k-mic for iPhone

Uses an iPhone as the microphone of a Windows PC, over the local network or a USB cable. The sound is encrypted and goes straight to the
PC; no server is involved. The app works only together with the k-mic program for Windows, which is not part of this
repository.

- iOS 17 or later
- [PROTOCOL.md](PROTOCOL.md) describes how the app and the PC talk

### Building

GitHub builds the app after every change: **Actions › Build ›** latest run **› Artifacts › k-mic-unsigned.ipa**.
The app is **not signed**. It has to be signed before an iPhone accepts it.

On a Mac with Xcode, open `KMic.xcodeproj` and choose your own team.
