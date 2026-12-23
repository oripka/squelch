# Squelch

A free Mac menu-bar app that keeps two things out of your video calls: the sound of your typing and the pulse in your face.

A recording of a call can give away more than your words. Keys sound different from each other, so software can guess what was typed. Skin changes colour a little with every heartbeat, so software can read a pulse from an ordinary camera picture. Squelch filters both on your Mac before Zoom, Teams or Meet receive them. It sends nothing to the internet.

- **Squelch Mic**, a virtual microphone: silences key clicks, cuts sound above 7.5 kHz and closes completely while a password field is active.
- **Squelch Camera**, a virtual camera: takes the pulse out of the skin tones and covers what is left.

**Download and guide with pictures: https://ripka.tech/en/squelch** (Apple silicon, macOS 15 or later, notarized by Apple)

## How well it works

Squelch attacks its own output. These are the results for version 1.0.1:

- **Typing:** over 1,120 clicks on one keyboard, our attack named 61.7% of the keys without Squelch and 8.9% with it. Always guessing the commonest key gets 19.6%. The test assumes that key events arrive on time.
- **Pulse:** in 136 simulated recordings, our six attacks read the pulse every time without Squelch, and 5 to 15 times with it. Guessing gets about 7.

**Known limits:** the pulse results are simulations. We have not measured a real pulse through 1.0.1 in a real call yet. Squelch lowers the risk and is no guarantee. Better attacks are welcome as issues or pull requests.

## Threat model

The attacker is **someone on the other end of a call** (Zoom, Teams, Meet) who records the video and audio they receive and analyses the recording afterwards, with any tool or model they like.

- **What they have:** only the picture and sound that leave this Mac through the meeting app. Nothing else.
- **What they do not have:** access to this Mac, the keyboard events, key timestamps, the raw camera or microphone, or anything Squelch stores locally.
- **What they try to recover:** the heartbeat from tiny skin-colour changes in the video (rPPG), and when and what is typed from the sound of the keys.
- **What Squelch must guarantee:** the signal that reaches the meeting app no longer carries those two things.

Rules that follow for the code:

- Every attack Squelch runs against itself (keystroke onset detection, text decoding, pulse estimation) reads **only the recorded clip**, as the attacker would. It never sees logged key events.
- Logged key times (`key-timings.json`, timing only, no characters) and the typed text are the **answer key**: used only to score how well an attack did, and to tune our own detector so that it is at least as good as a real attacker's.
- A defense counts as working only when the attack on the protected clip fails, not when Squelch's own counters say it acted.

**Password fields:** macOS hides key events from other apps while a password field (or an app's secure keyboard entry) is active, so keystroke ducking cannot work there. Squelch Mic is completely silent for as long as that lasts, plus 250 ms. Without the Input Monitoring permission no keystroke is silenced at all; the menu-bar icon turns red then.

Out of scope: malware or a person with access to this Mac, the meeting provider itself, and what is visible or said in plain sight.

## Structure

- `Sources/SquelchCore/`: the filters, the virtual microphone host, and the attacks used for testing.
- `Sources/SquelchMicDriver/`: the virtual microphone, a CoreAudio HAL driver in C.
- `Sources/SquelchCameraExtension/`: the virtual camera, a CoreMediaIO system extension.
- `Sources/Squelch/`: the menu-bar app.
- `Tests/SquelchTests/`: tests for the pulse filter, the noise gate and the silencing of keys.

"Podium" in the code is another app by the same author that shares these filters. The word list in `KeystrokeLanguageData.swift` is a generated table of word frequencies; the scripts that made it are not included.

## Build and test

```zsh
swift test
scripts/build-app.sh --install-system
```

Without an Apple developer certificate the app is signed only for your own Mac, without Squelch Camera.

Squelch Camera is a system extension and needs a paid Apple developer account. Replace the team ID `6CZJ34HW62` and the `tech.ripka.squelch` identifiers with your own, and put the provisioning profiles into `signing/Squelch.provisionprofile` and `signing/SquelchCameraExtension.provisionprofile`. To notarize, set `SQUELCH_NOTARY_PROFILE` to your notarytool keychain profile.

## Support the project

Squelch is free, with no paid extras. If it helps you, you can support it with a one-time payment: https://ripka.tech/en/squelch#support

## License

MIT, see `LICENSE`. Questions: contact@ripka.tech
