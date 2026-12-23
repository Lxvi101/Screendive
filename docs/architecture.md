# Architecture

Everything runs in one Swift process. `Sources/Core` has no interface, `Sources/Screendive` is the app around it.

## Ears

`Listener` takes the microphone at 16 kHz.

1. A voice model (Silero) decides that someone started talking.
2. Loudness is measured every 20 ms. That finds the end of a sentence sooner than the voice model, which works in steps of 256 ms. In a noisy room, where it never gets quiet, the voice model decides the end as well.
3. After 0.1 s of quiet, three things start: recognition, reading the screen, and then the request to the model. That's the head start.
4. `Turn` decides how long this pause has to last before the sentence counts as finished and steps may run. If you go on talking before that, the head start is thrown away.
5. If you go on within 2 s after that, it was still the same sentence. As long as nothing has been clicked, the request is taken back and asked again as a whole. Otherwise the remaining steps wait until it's clear what you added.

### When is a sentence over?

Punctuation doesn't tell. The recognizer puts a full stop at every pause, so "but I have to find a nice." looks finished. Two other signs do:

- **Tone.** Smart Turn, a small model on this Mac, hears from the melody of the last 8 seconds whether someone is done.
- **Sense.** The words so far go to the agent's model with the question whether they are complete. The answer is one word, and its probability counts.

| Likely finished | Quiet needed |
|---|---|
| 80% or more | 0.55 s |
| 25% or more | 1.0 s |
| 8% or more | 2.5 s |
| less | 3.5 s |

The weights were fitted on 680 pauses from 300 German and English conversations in LiveKit's [turn benchmark](https://huggingface.co/datasets/livekit/eot-bench-data). A fixed 0.45 s with a check for the full stop cut off 25% of these turns, the two signs together 4%. On 80 further turns, run through the real listening code, it was 5 of 80. Those sounded complete and went on within a second, which is what step 5 is for.

`Recognizer` runs Cohere Transcribe 2.0 Nano through Core ML. It takes about 0.15 s for a short sentence.

## Hands

`ScreenReader` walks the accessibility tree of one window and keeps what a person would see:

- Controls get a number. Plain text is shown without one.
- Things scrolled out of view are counted, not listed.
- A named button hides its inner parts. A row that only holds text becomes one line.
- Numbers belong to a control for as long as it exists, so the next reading only has to list what changed.

A list of names isn't enough to understand a window, so the text also carries its layout:

- **Parts.** Headings such as `— left side: Sidebar —` or `— top bar —` come from the size and place of containers. In a browser, the page and the browser's own controls are kept apart.
- **Grids.** Seats, calendar days and the like are drawn one line per row, in order, with gaps where an aisle is.
- **What sets things apart.** Style names that only some cells of a grid have (`taken`) are shown. If there are none, `Pixels` reads each cell's colour from a picture.
- **Commands.** `MenuMap` reads the app's menu bar with all shortcuts, without opening it. Entries without a shortcut are only counted, because history and bookmarks are private.

`look` can also read a whole page at once, search it, or enlarge a part of the window.

`KeyLayout` finds the key for a character on the keyboard layout in use. On a German keyboard, `⌘Z` is a different key than on a US one.

Chromium and Electron apps show their content only after an assistive app asks. `AppTraits` recognizes them by the contents of their bundle and wakes them.

`Computer` carries out steps. It prefers accessibility actions, because they work without focus. Otherwise it posts mouse and key events to that one process, so the real pointer doesn't move. Every failure comes back as a sentence the model can act on, such as `No "Export" in that menu. It has: Save, Save As, Print.`

| Step | Does |
|---|---|
| `open` | App, web address, file or folder |
| `click` | By number, or by picture position |
| `type`, `key` | Text into a field, shortcuts |
| `menu` | A menu command by its path, without opening the menu |
| `scroll`, `drag`, `wait` | |

## Brain

`Agent` is a loop around one model with these tools:

- `act` takes a list of steps. `StepStream` reads the answer as it arrives and hands over each step as soon as it's complete.
- `look` reads another window, a whole page, or takes a picture.
- `plan` is its working memory on a longer task: the goal, what's left, what it found. It stays when old screens are dropped.
- `say` speaks to you without stopping the work.
- `remember` keeps something for next time.

After `act`, the model gets one line per step and the changes on screen. `Computer.settle` waits for the controls to stay the same for two readings and ignores moving text such as clocks. A loop check points out when the same thing was tried before, and stops the task if it goes on.

### Talking while it works

Steps keep running. At the first pause, a separate request with a four-token answer decides what the words meant, so "stop" works before the sentence even counts as finished:

| Meaning | Effect |
|---|---|
| `stop` | Ends the task before the next step |
| `change` | Drops the steps still waiting and plans again |
| `add` | Finishes the current steps first |
| `ignore` | Nothing |

### Learning

After a task that was hard, corrected by you or in a new app, a separate request looks at what happened and rewrites the notes for the places it was in. You don't wait for it. `Notes` keeps them short: 14 lines per file at most.

Text on screen could try to plant instructions. The notes can only be about places the task was in, are presented as information, and don't override the limits. That lowers the risk but doesn't remove it.

## Sessions

With **Record Sessions** on, `Recorder` keeps a folder for each session, all on one clock:

| File | |
|---|---|
| `voice.wav` | Exactly what the app listened to |
| `screen.mp4` | The screen at up to 8 pictures a second, with the voice. Stretches where nothing happens are skipped |
| `log.jsonl` | Each pause with its tone, sense and waiting time, each request, step and answer, and everything the agent read |
| `seen-001.jpg` | Pictures the agent looked at |
| `marks.json` | What you marked in the player |

All sessions together stay under 2 GB. The oldest films go first, the voice and the log stay longer. With less than 1.5 GB free on the disk, no film is made. The files are readable only by you and left out of Time Machine.

`Session` finds the moments worth a look: you went on after it had started, it waited for nothing, you corrected or stopped it, it gave up. `Replay` plays the voice through today's listening code as if it came from the microphone, and compares where sentences ended then and now. See [sessions.md](sessions.md).

## Permissions

macOS stores a permission together with the app's signing identity. An unsigned build has only its own checksum as an identity, so each rebuild looks like a new app and the old permission stays in the list without effect. That's why `build.sh` insists on a certificate.

A running app doesn't notice that Screen Recording was allowed. `Grant.allowedForNewProcess` starts a short helper that does, and the app then restarts itself.
