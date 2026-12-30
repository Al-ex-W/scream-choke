# scream-choke

Hold Right Option, talk, let go. What you said gets pasted into whatever app you're in.

It's 2.8 MB of Swift in your menu bar with no speech engine of its own. It `dlopen`s the one inside T3 Code. If you don't have T3 Code, this is a Game Boy with no cartridge.

![Demo of dictating into X, Slack, a terminal, Reminders and Mail. Someone on X asks if 100 milliseconds really matters, and the dictated reply is: The first marathon runner had a very serious latency problem.](docs/demo.gif)

> **Unofficial.** Not affiliated with, endorsed by or maintained by T3 Tools, Inc. If something breaks here, please don't bother them about it.

Release to paste is usually around 100 ms on my Mac, and close to 300 on a bad day, which I'd brag about if Dan Luu hadn't clocked an Apple IIe at 30 from keypress to screen.

Most of the code is vibecoded. Karpathy's original post allowed that for throwaway weekend projects, and this one wants Accessibility permission, so read it first.

| | scream-choke | Large Hadron Collider | U 137 | The monolith from *2001* | *SMiLE* |
| --- | --- | --- | --- | --- | --- |
| **First out** | 2026 | 2008 | Ran aground in Sweden in 1981 | 4 million years ago | Due in 1967, out in 2004 |
| **Black slab** | The icon and the panel | A 27 km ring | Black, not a slab | Yes | No |
| **Is it listening** | While you hold the key | To about a billion collisions a second, and it bins nearly all of them | It said it was lost | Hard to say | In one ear |
| **Useless without** | T3 Code | Electricity, which a weasel got into in 2016 | Knowing where Sweden is | Apes | An ending |
| **Phones home** | When you ask it something | The web was invented there | Yes, and Moscow was not pleased | Once, to Jupiter, very loudly | No |
| **What it cost** | Free | Billions of Swiss francs | Ten days on a rock | Nothing up front | One sandbox, installed under a piano |
| **After release** | A T3 Code update can break it | The world didn't end, which people had sued about | Towed back out to sea. It was a Whiskey-class, on the rocks | Everyone had to go to Jupiter | Finished 37 years late, and it was good |
| **Vibecoded** | Heavily | No, but the Higgs was announced in Comic Sans | The navigation, allegedly | Can't rule it out | In the "Good Vibrations" sense |

## Compared with Brian Wilson

Brian Wilson had perfect pitch, one working ear, and full arrangements playing in his head before anyone in the studio had touched an instrument. *Pet Sounds* came out in mono. scream-choke also records in mono, and that is where the similarities end.

| | scream-choke | Brian Wilson |
| --- | --- | --- |
| **Input** | One channel | One ear |
| **Pitch** | Not checked. You can dictate flat | Perfect |
| **Hears in its head** | Nothing. There's a silence filter for that | The whole arrangement |
| **Backing band** | T3 Code | The Wrecking Crew |
| **Effect on Paul McCartney** | None reported | Manic episode |

When *Pet Sounds* came out, Paul McCartney had what I can only describe as a manic episode. He played it until he cried, more than once. He gave each of his children a copy, said nobody was musically educated until they'd heard it, and then made an album where the Beatles are a different band with matching satin uniforms. If scream-choke does this to you, press Esc.

## Install

You need:

- A Mac with Apple Silicon, on macOS 14 or later.
- T3 Code, with a speech model downloaded under **Settings → Speech**.

**[Download scream-choke.dmg](https://github.com/Al-ex-W/scream-choke/releases/latest/download/scream-choke.dmg)**, open it and drag the app to Applications.

macOS will block it the first time, because it isn't signed with a paid Apple certificate or checked by Apple. To allow it:

1. Open scream-choke once and close the warning.
2. Go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.

If you'd rather not click past a security warning for a stranger's app that wants Accessibility, good, build it yourself. That needs Swift 6, from Xcode or the Command Line Tools (`xcode-select --install`):

```bash
git clone https://github.com/Al-ex-W/scream-choke.git
cd scream-choke
./scripts/install.sh
```

That builds the app, signs it, puts it in `/Applications` and opens it. It's like Gentoo, except this finishes while you still remember why you started.

Either way, click the waveform icon and allow **Microphone** and **Accessibility**. Accessibility is how it sees the key and does the paste. Some Macs want **Input Monitoring** too. Windows Vista got an entire Apple ad made about it for asking permission this often.

## Use

| Do this | To |
| --- | --- |
| Hold Right Option, talk, let go | Paste what you said |
| Double-tap Right Option | Record hands-free; tap again to finish |
| Double-tap and keep holding | Ask T3 Code something; let go to send |
| ← or → while asking | Switch model |
| Esc | Cancel, or close the answer |

You can switch the key to Fn, Right Command, Right Control or Option-Space in the menu. Option-Space works differently: press it to start and press it again to finish, and it can't ask questions. A recording stops at five minutes and pastes what it has.

About that Esc. vi moves with HJKL because the ADM-3A terminal had arrows printed on those keys, and it had Escape where Tab is now, so decades of people have been remapping Caps Lock to recover a desk they never sat at. Apple once replaced Escape with a strip of glass and then put it back. Here it cancels.

### Asking

The answer shows up in a small panel over whatever you're doing, for about as long as it takes to read. Point at it to keep it there. Every question goes to the same T3 Code thread, so it remembers the last one, and switching model keeps the conversation. After 25 questions or so it compacts the thread while you're not using it. T3 Code has to be running, with the model's provider set up in it.

The first time, it creates the thread and then holds your question if the thread is in **Full access**, T3 Code's usual default. Open the thread, set it to **Supervised**, and the question goes out by itself. Speech recognition mishears things, and "remove the last line" shouldn't be able to find out what else it can remove. When the model wants to run something, you approve it in T3 Code.

## How it works

1. It finds your copy of T3 Code and checks that the speech libraries are signed by T3 Code's developer. Ken Thompson's Turing lecture is about how you can't fully trust code you didn't write, including the compiler, and the reasonable response to that lecture is to lie down. The smaller response is to verify the signature.
2. It `dlopen`s them. Apple added the hardened runtime in Mojave to stop apps loading strangers' code, then made the opt-out a plist key, `disable-library-validation`, which this needs.
3. It runs the model you already downloaded, with your T3 Code speech settings.
4. A small neural net takes out the filler words, which means there's a whole BPE tokenizer in here, in Swift. Byte pair encoding was published in 1994 in *The C Users Journal* as a compression trick, and then language models picked it up, which is how we got tokens like SolidGoldMagikarp, a Reddit username that made chatbots behave like they'd seen a ghost. This one only has to notice you said "uh".
5. It pastes, then puts your old clipboard back. Larry Tesler, who gave us cut, copy and paste, hated modes so much he had NO MODES on his license plate. There is one mode here and it's a checkbox for turning step 5's second half off.

The clean-up is ported from T3 Code's, which builds on [Hex](https://github.com/anomalyco/hex).

## What it reads and stores

- **From T3 Code:** `settings.json` and `client-settings.json` in `~/.t3/userdata`, plus the `speech` folder there, and the model lists in `~/.t3/caches`. It reads them and never writes to them.
- **From Handy:** if you have [Handy](https://github.com/cjpais/Handy), it can use the models you downloaded there too.
- **Your last 15 dictations** are kept so you can copy them again. They're stored unencrypted in the app's preferences. You can clear them from the menu.
- **Your clipboard:** pasting borrows the clipboard for under a second, then puts back what was there, up to 64 MB. Anything bigger is lost, and so are files an app has only promised to deliver. A copied password is put back too, still marked as private, but your password manager may then not clear it on schedule. You can turn restoring off, and then the clipboard keeps the dictation instead.
- **Questions you ask:** the text goes to T3 Code, which sends it to whoever makes the model you picked. The conversation is kept in T3 Code as a normal thread, in a project called scream-choke that runs in an empty folder in `~/Library/Application Support/scream-choke`. Plain dictation isn't sent anywhere.

## Questions

**Is this a Whisper wrapper?**
It's a wrapper around T3 Code's copy of transcribe.cpp, which can run Whisper. We have reached the thin wrapper around someone else's wrapper stage of the industry and I'm trying to be at peace with it.

**Does it work without T3 Code?**
No. Use [Hex](https://github.com/anomalyco/hex), which is a complete dictation app.

**Should `disable-library-validation` worry me?**
Think about it for more than zero seconds, yes. It means macOS no longer checks who signed the libraries this app loads, so the app checks instead. That's [`LibrarySignature.swift`](Sources/ScreamChokeCore/Discovery/LibrarySignature.swift), and it's short.

**Does my audio go anywhere?**
No. It's transcribed on your Mac and never written to disk. The text of your last 15 dictations is, so that matters if you've been dictating things you wouldn't put in `.zsh_history`, which, check your `.zsh_history`.

**Is there a Homebrew cask?**
No, but there's [a DMG](https://github.com/Al-ex-W/scream-choke/releases/latest).

**Linux, Windows, Intel?**
Linux and Windows, no. Intel Macs are untested.

**Can I use Caps Lock?**
Not directly. If yours is already something else because you read one dotfiles repo in 2019, Karabiner can make it Right Option.

## When it breaks

- **Asking says T3 Code isn't running:** open it. Dictation works without it running, asking doesn't.
- **The key does nothing:** hold it for at least a quarter of a second. Then check Accessibility and Input Monitoring in **System Settings → Privacy & Security** and relaunch the app. If it still does nothing, quit it, run `tccutil reset All dev.scream-choke.app` to start the permissions over, and open it again.
- **It transcribes but doesn't paste:** Accessibility is off. The text is on your clipboard, so Cmd+V works.
- **It pastes your old clipboard:** the app you're in read the clipboard late. Turn off **Restore Clipboard After Pasting**.
- **No speech model:** download one in T3 Code, then click **Check Again**.
- **T3 Code not found:** it looks in `/Applications` and `~/Applications`. For anywhere else, run this and then the installer. It lasts until you log out.
  ```bash
  export SCREAM_CHOKE_T3CODE_APP="/path/to/T3 Code.app"
  launchctl setenv SCREAM_CHOKE_T3CODE_APP "$SCREAM_CHOKE_T3CODE_APP"
  ```
- **A library "isn't signed by T3 Code's developer":** you probably built T3 Code yourself. Only official builds load.
- **It stopped working after T3 Code updated:** quit and reopen it, then get the newest version: download it again, or `git pull` and `./scripts/install.sh`. "We do not break userspace" is Linus talking about the kernel. Nobody promised it about the inside of T3 Code.
- **The key stopped working after an update or a rebuild:** without a signing certificate, macOS plays Ship of Theseus and treats each build as a new app. Remove scream-choke under **Privacy & Security → Accessibility** and add it again. If you build it yourself, `SCREAM_CHOKE_SIGN_IDENTITY` picks a specific certificate.
- **The first dictation in a while is slow:** the model was unloaded to free memory and is loading again. T3 Code's speech settings decide how long it stays.

## Development

```bash
swift test               # see below
./scripts/build-app.sh   # builds dist/scream-choke.app
./scripts/build-dmg.sh   # builds dist/scream-choke.dmg, needs uv
```

The tests run the real engine, so they need full Xcode, T3 Code, and the Parakeet Unified, silence filter and clean-up models downloaded in it.

## Credits and licence

MIT, see [LICENSE](LICENSE). Code adapted from T3 Code, Hex, transcribe.cpp and ONNX Runtime is listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

The models aren't included and have their own licences. Check the one you download: Parakeet Unified, for example, is under the NVIDIA Open Model License.

T3 Code is a product of T3 Tools, Inc. The name is used here only to say what this app works with.
