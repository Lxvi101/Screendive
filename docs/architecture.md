# Architecture

Everything runs in one Swift process. `Sources/Core` has no interface, `Sources/Screendive` is the app around it.

## Ears

`Listener` takes the microphone at 16 kHz.

1. A voice model (Silero) decides that someone started talking.
2. Loudness is measured every 20 ms. That finds the end of a sentence sooner than the voice model, which works in steps of 256 ms. In a noisy room, where it never gets quiet, the voice model decides the end as well.
3. After 0.1 s of quiet, three things start: recognition, reading the screen, and then the request to the model. That's the head start.
4. After 0.45 s of quiet the sentence counts as finished, and steps may run. If you go on talking before that, the head start is thrown away.

`Recognizer` runs Cohere Transcribe 2.0 Nano through Core ML. It takes about 0.15 s for a short sentence.

## Hands

`ScreenReader` walks the accessibility tree of one window and keeps what a person would see:

- Controls get a number. Plain text is shown without one.
- Things scrolled out of view are counted, not listed.
- A named button hides its inner parts. A row that only holds text becomes one line.
- Numbers belong to a control for as long as it exists, so the next reading only has to list what changed.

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

`Agent` is a loop around one model with two tools:

- `act` takes a list of steps. `StepStream` reads the answer as it arrives and hands over each step as soon as it's complete.
- `look` reads another window, or takes a picture.

After `act`, the model gets one line per step and the changes on screen. `Computer.settle` waits for the controls to stay the same for two readings and ignores moving text such as clocks. A loop check points out when the same thing was tried before, and stops the task if it goes on.

### Talking while it works

Steps keep running. A separate request with a four-token answer decides what the words meant:

| Meaning | Effect |
|---|---|
| `stop` | Ends the task before the next step |
| `change` | Drops the steps still waiting and plans again |
| `add` | Finishes the current steps first |
| `ignore` | Nothing |

## Permissions

macOS stores a permission together with the app's signing identity. An unsigned build has only its own checksum as an identity, so each rebuild looks like a new app and the old permission stays in the list without effect. That's why `build.sh` insists on a certificate.

A running app doesn't notice that Screen Recording was allowed. `Grant.allowedForNewProcess` starts a short helper that does, and the app then restarts itself.
