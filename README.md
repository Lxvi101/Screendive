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
- **Lets you finish.** It hears from your tone and your words whether you're done or just thinking. If it starts too early and you go on, it takes the request back.
- **Steer it while it works.** Say "stop" and it stops. Say "no, the other one" and it changes course. Talk to someone else in the room and it carries on.
- **Understands from context.** Speech recognition gets names wrong. Screendive compares what it heard with the names on your screen, so "right thanks to Cara" becomes a thank-you message to Kara.
- **Takes on longer jobs.** Ask for the best seats across six showings and it makes a plan, checks every page, notes what it finds and compares.
- **Learns your apps.** After something tricky it writes down how that app or site works. The next time it goes straight there.
- **Speech stays on your Mac.** Recognition runs on the Neural Engine, in English, German and [12 other languages](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano).

## Before you install

**The text of the window it's using goes to [Fireworks](https://fireworks.ai).** So do your words as text, the names of your open and installed apps, and a picture of the window when the model asks for one. If a window shows something private, that is sent too. Audio never leaves the Mac.

**It keeps notes.** They describe how apps and sites work and what you prefer, as text files on your Mac. The model is told to leave out private content, but check them now and then. Notes about the app in use are sent along with its window.

**It can record sessions.** This is off until you turn it on. A recording shows everything on your screen and holds everything you say. It stays on your Mac.

**It acts without asking first.** If you tell it to send or delete something, it does. It's told never to enter payment details or confirm a purchase, and it refuses to type into password fields. Language models make mistakes, so keep an eye on anything that matters.

You need:

- a Mac with Apple silicon and macOS 15 or later
- Xcode 26 to build it
- a [Fireworks API key](https://app.fireworks.ai/settings/users/api-keys), which is billed by Fireworks
- about 480 MB for the speech models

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
| Menu bar icon | Sessions, notes, language, setup, log |

Your conversation is remembered until you stop, so "now divide that by six" works. A pause in the middle of a sentence is fine, it waits for the rest.

### Sessions

Turn on **Record Sessions** in the menu to keep the voice, a film of the screen and a log of every decision and step. **Sessions** plays them back side by side. Mark a moment as too soon, misheard or wrong, and use it to [improve how it listens](docs/sessions.md).

### Notes

**Notes** in the menu opens a folder with one file per app, one per website and one about you. Change them, delete them or write your own:

```markdown
# Figma

- The export button is at the bottom of the right side, below the layer settings
- cmd+backslash hides the interface, press it again to get it back
```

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
| End of speech to first click | 0.4–1.0 s, usually about 0.65 s, longer if it opens an app first |
| End of speech to checked answer, such as `144 ÷ 6` in Calculator | 1.0–2.0 s |
| Turns cut off by a pause, 80 unseen conversations | 5 |
| Best pair of seats across six seat plans | about 20–40 s |
| Unusual app without labels, first and second visit | 12–22 s, then 2–3 s |
| Word errors, clean English / German speech | 3.6% / 3.7% |
| Word errors, difficult English recordings | 15.4% |

The seat plans and the unusual app are pages made for testing. The first two come from a computer voice played through the real listening code, six requests in Calculator, twice. The speech scores come from 60 recordings per set. [bench](bench) has the details.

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
python3 Tests/live/run.py seats odd odd   # some of them, the second time it knows the app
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
| `SCREENDIVE_EFFORT` | Reasoning effort, `low` by default. Plans and trouble get `high` |
| `SCREENDIVE_ONLY` | Apps it may use, separated by commas. For `run` and `hear` |
| `SCREENDIVE_NOTES` | Another folder for the notes |
| `SCREENDIVE_START` | App to start in instead of the front one |
| `SCREENDIVE_SESSIONS` | Another folder for sessions. `hear` records only if this is set |

Look at a recorded session, or run all recorded voices through the listening code you just changed:

```sh
.build/release/Screendive review
.build/release/Screendive replay
```

If something goes wrong, choose **Log** in the menu. It records what was heard and every step, and stays on your Mac. It can contain private text, so read it before attaching it to an issue.

## Credits

The background input, window capture and second cursor began as code from [Wink](https://github.com/Lxvi101/Wink), a fork of Peter Steinberger's [Peekaboo](https://github.com/steipete/Peekaboo). Speech runs on [FluidAudio](https://github.com/FluidInference/FluidAudio) with [Cohere Transcribe 2.0 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano). Details in [NOTICES.md](NOTICES.md).

[MIT](LICENSE)
