<p align="center"><img src="docs/icon.png" width="112" alt=""></p>
<h1 align="center">Screendive</h1>
<p align="center">Say what you want done. It uses your Mac to do it, in the background, while you keep working.</p>
<p align="center"><img src="docs/pill.png" width="460" alt="The Screendive capsule while listening, thinking, acting and answering"></p>

> "Rename the draft file to final."
>
> "Rechne 128 mal 46 minus 19 im Rechner."
>
> "Open the chat with John. No, the other one below, and say danke."

Screendive listens, reads the window you're in, and clicks, types and uses menus until the job is done. Then it checks the screen and tells you the result.

There is no list of commands and no code for particular apps. A language model decides every step from what's on screen, so it works in apps it has never seen.

- **Works in the background.** Your pointer and your front window stay yours. A second cursor shows where it's working.
- **Steer it while it works.** Say "stop" and it stops. Say "no, the other one" and it changes course. Talk to someone else in the room and it carries on.
- **Understands from context.** Speech recognition gets names wrong. Screendive compares what it heard with the names on your screen, so "right thanks to Cara" becomes a thank-you message to Kara.
- **Speech stays on your Mac.** Recognition runs on the Neural Engine, in English, German and [12 other languages](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano).

## Before you install

**The text of the window it's using goes to [Fireworks](https://fireworks.ai).** So do your words as text, the names of your open and installed apps, and a picture of the window when the model asks for one. If a window shows something private, that is sent too. Audio never leaves the Mac.

**It acts without asking first.** If you tell it to send or delete something, it does. It's told never to enter payment details or confirm a purchase, and it refuses to type into password fields. Language models make mistakes, so keep an eye on anything that matters.

You need:

- a Mac with Apple silicon and macOS 15 or later
- Xcode 26 to build it
- a [Fireworks API key](https://app.fireworks.ai/settings/users/api-keys), which is billed by Fireworks
- about 460 MB for the speech model

## Install

```sh
git clone https://github.com/Lxvi101/Screendive.git
cd Screendive
./build.sh --install
```

This builds the app, signs it with a certificate from your keychain and puts it in `~/Applications`. A free Apple ID is enough: add it in Xcode under Settings → Accounts → Manage Certificates.

The signature matters. macOS ties permissions to it, so an app signed the same way each time keeps them after a rebuild.

## Set up

<img src="docs/setup.png" width="300" align="right" alt="The setup window">

Setup lists what's missing. Click through it once:

1. **Microphone:** allow it when macOS asks.
2. **Accessibility:** lets it read windows and click. Drag the card into the list in System Settings.
3. **Screen Recording:** lets it take a picture when text isn't enough. Same card. Screendive restarts itself afterwards.
4. **Voice:** downloads the speech model.
5. **Fireworks key:** stored in `~/.config/screendive/fireworks.key`, readable only by you.

<img src="docs/guide.png" width="300" alt="The card you drag into System Settings">

<br clear="right">

## Use

| | |
|---|---|
| `⌃⌥Space` | Start or stop listening |
| Just talk | No wake word while it's listening |
| "Stop" | Ends the current task |
| Point at the capsule, then × | Ends the session |
| Menu bar icon | Language, setup, log |

Your conversation is remembered until you stop, so "now divide that by six" works.

## How it works

```mermaid
flowchart LR
  mic([You speak]) --> ears[Ears<br/>speech to text<br/>on this Mac]
  ears --> brain[Brain<br/>DeepSeek<br/>on Fireworks]
  hands[Hands<br/>read, click, type<br/>on this Mac] -- numbered controls --> brain
  brain -- steps --> hands
  brain --> reply([Answer])
```

The model gets the window as a numbered list, such as `[40] button "Add"`, and answers with a batch of steps. The first step runs while the rest of the answer is still arriving. After each batch it sees what changed and what failed, and decides what to do next.

More in [docs/architecture.md](docs/architecture.md).

## How fast and how accurate

Measured in December 2026 on an M1 Pro, about 180 ms from Fireworks.

| | |
|---|---|
| End of speech to first click | 0.4–0.5 s, about 1.1 s if it opens the app first |
| End of speech to checked answer, `144 ÷ 6` in Calculator | 1.2–2.5 s |
| Word errors, clean English / German speech | 3.6% / 3.7% |
| Word errors, difficult English recordings | 15.4% |

The first two come from a computer voice played through the real listening code, six requests in Calculator. The speech scores come from 60 recordings per set. [bench](bench) has the details.

## Limits

- Apps that draw their own interface, such as games and some design tools, expose few controls. There it depends on pictures and is less reliable.
- Background input relies on private macOS functions. A macOS update can break it, and it can't go on the App Store.
- It hears whatever the microphone hears. It ignores speech that isn't meant for it, but not perfectly.
- There's no signed download yet, only the source.

## Development

```sh
swift build -c release
swift test                                # parser and key tests
python3 Tests/live/run.py                 # real tasks in real apps
python3 Tests/live/run.py chat rename     # some of them
```

The live tests open Calculator, TextEdit, Finder, Safari, Dictionary and System Settings, use your Fireworks key, and check the result from outside: a file on disk, a request to a local page, the app's display. Each test can only see and touch its own app.

Try a request without the microphone:

```sh
SCREENDIVE_ONLY=Calculator SCREENDIVE_START=Calculator \
  .build/release/Screendive run "calculate 12 times 12"
```

| Variable | |
|---|---|
| `SCREENDIVE_MODEL` | Another Fireworks model. It needs tool calling, and vision for pictures |
| `SCREENDIVE_EFFORT` | Reasoning effort, `none` by default |
| `SCREENDIVE_ONLY` | Apps it may use, separated by commas. For `run` and `hear` |
| `SCREENDIVE_START` | App to start in instead of the front one |

If something goes wrong, choose **Log** in the menu. It records what was heard and every step, and stays on your Mac. It can contain private text, so read it before attaching it to an issue.

## Credits

The background input, window capture and second cursor began as code from [Wink](https://github.com/Lxvi101/Wink), a fork of Peter Steinberger's [Peekaboo](https://github.com/steipete/Peekaboo). Speech runs on [FluidAudio](https://github.com/FluidInference/FluidAudio) with [Cohere Transcribe 2.0 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano). Details in [NOTICES.md](NOTICES.md).

[MIT](LICENSE)
