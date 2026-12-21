# scream-choke

A 2.6 MB slab of black marble for your Mac menu bar. It collects the word "um".

Hold Right Option and talk. The marble keeps the "um"s. The rest of the sentence is runoff, and it gets pasted into whatever app has focus.

![Animated demo: someone holds Right Option and dictates into X, Slack, a terminal, Reminders and Mail while windows pile up. The Slack message says: Stop opening the milk fridge, the sink is pitching our lead investor.](docs/demo.gif)

> **Unofficial.** Not affiliated with, endorsed by or maintained by T3 Tools, Inc. If something breaks here, please don't bother them about it.

| | Standard dictation app | scream-choke |
| --- | --- | --- |
| Size | Bundled runtime | 2.6 MB, native Swift |
| Speech model | Included | None. `dlopen`s the libraries in your copy of T3 Code |
| Entitlements | Normal | `disable-library-validation` |
| Release to paste | Under a second | 55–145 ms on my Mac |
| Filler words | Regex, or nothing | A full BPE tokenizer in Swift |
| Code | Reviewed | Heavily vibecoded |
| Where the "um"s go | Discarded | Onto the marble |
| Marble saturation | n/a | 400 "um"s per square inch |
| Room lighting | Any | Fluorescent or none |
| Posture after release | Seated | Standing over the sink for 55–145 ms with your mouth open |
| When T3 Code updates | Keeps working | T3 Code keeps the larynx. You keep the slab |

## Install

You need macOS 14 or later, the Xcode Command Line Tools (`xcode-select --install`), and T3 Code with a speech model downloaded under **Settings → Speech**. I've only tested on Apple Silicon.

```bash
./scripts/install.sh
```

That builds the app, signs it, puts it in `/Applications` and opens it. There is no prebuilt download.

macOS will ask for **Microphone** and **Accessibility**, which is how it sees the key and does the paste. Some Macs want **Input Monitoring** too. If the key does nothing after that, relaunch the app.

| Do this | To |
| --- | --- |
| Hold Right Option, talk, let go | Paste what you said |
| Double-tap Right Option | Record hands-free; tap again to finish |
| Esc | Cancel |

You can switch the key to Fn, Right Command, Right Control or Option-Space in the menu. The key prefers Option-Space because it wants a desk.

## Handling protocol (Bulletin 19-B, Rev. 4)

**1. The 55–145 ms window.** Do not look at your cursor between release and paste. Watching the cursor lets the borrowed throat realize it is in the wrong building. On November 4, two staff engineers watched millisecond 90 and spent forty-five minutes pronouncing the letter "R" like a radiator.

**2. Disposal of "um"s.** Stripped "um"s condense behind the icon as dry baby-blue chalk. Limit yourself to eleven per shift. Collection is Fridays at 4:00 PM in 1-gallon Ziploc bags. Do not use the sink. On October 9, an intern washed three sprints' worth down the third-floor sink. By 2:15 PM the copper P-trap had grown a small uvula, and it now clears its throat whenever someone opens the milk fridge.

**3. T3 Code updates.** If the icon drops to 4 °C, your most recent noun is stuck in `dyld`. Do not try to retrieve the noun with `lsof`. Lay a damp paper towel over Right Option and wait in Stairwell B.

**4. Extension 4108.** If your own voice pages you, hang up.

## How it works

The marble has no ears, so when it starts it finds your copy of T3 Code, checks that every speech library in there is signed by T3 Code's developer, `dlopen`s them, and uses the model you already downloaded.

When a transcript comes back, a small neural net lays the sentence flat and separates out the "um"s. That part is ported from T3 Code's clean-up, which builds on [Hex](https://github.com/anomalyco/hex). If you don't use T3 Code, use Hex. It's a complete dictation app and it owns its own throat.

The "um"s are pressed edge-on into the waveform. The blue line in the icon is not live audio. It's thirty-one thousand dried "um"s that have stopped smelling like wet plaster. Your actual sentence is slag. Please don't file issues praising the speed of the slag.

**Why keep the "um"s?** They're the only part of a sentence made of cartilage.

**Why is it called that?** One scream to shake the seam loose and one choke to pack it shut.

## What it reads and stores

Everything in this section is true.

- **From T3 Code:** `settings.json` and `client-settings.json` in `~/.t3/userdata`, plus the `speech` folder there. It reads them and never writes to them.
- **From Handy:** if you have [Handy](https://github.com/cjpais/Handy), it can use the models you downloaded there too.
- **Your last 15 dictations** are kept so you can copy them again. They're stored unencrypted in the app's preferences. You can clear them from the menu.
- **Your clipboard:** pasting borrows the clipboard for under a second, then puts back what was there, up to 4 MB per item and 8 MB in total. A copied password is put back too, still marked as private, but your password manager may then not clear it on schedule. You can turn restoring off.
- **Network:** the app contains no networking code.

The libraries come from another app, so before loading them scream-choke checks that they're signed by T3 Code's developer. A T3 Code you built yourself won't pass.

## When it breaks

- **It stopped working after T3 Code updated:** quit and reopen scream-choke. If that doesn't help, the libraries have probably changed and this needs an update. The marble will hold your remaining "um"s as a deposit.
- **T3 Code not found:** it looks in `/Applications` and `~/Applications`. For anywhere else, set `SCREAM_CHOKE_T3CODE_APP` to the app's path.
- **The key stopped working after a rebuild:** without a signing certificate, macOS treats each build as a new app. Remove scream-choke under **Privacy & Security → Accessibility** and add it again. `SCREAM_CHOKE_SIGN_IDENTITY` picks a specific certificate.

## Development

```bash
swift test               # needs T3 Code and a downloaded model
./scripts/build-app.sh   # builds dist/scream-choke.app
```

## Credits and licence

MIT, see [LICENSE](LICENSE). Code adapted from T3 Code, Hex, transcribe.cpp and ONNX Runtime is listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

The models aren't included and have their own licences. Check the one you download: Parakeet Unified, for example, is under the NVIDIA Open Model License.

T3 Code is a product of T3 Tools, Inc. The name is used here only to say what this app works with.
