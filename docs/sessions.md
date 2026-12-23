# Improving it with recorded sessions

Turn on **Record Sessions** in the menu bar, use Screendive as usual, and mark what went wrong in **Sessions**. The folders are in `~/Library/Application Support/Screendive/Sessions`. They show your screen and hold your voice, so don't attach them to an issue.

## Find out what happened

```sh
Screendive review            # the latest session as text
Screendive review all        # every session in one line, with what looks wrong
Screendive review "2026-12-23 12.12.05"
```

`Screendive` is the program inside the app: `.build/release/Screendive` after a build.

```
0:01.6–0:03.9  YOU    Can you work out how much?   (waited 1.02 s, finished 35 %)
0:05.0  ↩︎      went on after 1.1 s, request taken back
0:05.0–0:08.6  YOU    Can you work out how much 15% of 240 is?   (waited 1.04 s, finished 58 %)
0:08.9  did    Clicked [38] button "2".
```

The complete record is in `log.jsonl`, one event per line. `t` is the time in seconds since the start, the same as in the film and the voice.

| Event | |
|---|---|
| `speaking` | Someone starts to talk |
| `turn` | A sentence counted as over: `text`, `waited`, `tone` and `sense` from 0 to 1 |
| `resumed` | They went on after all: `after` seconds, `takenBack` or not |
| `meanwhile` | Words during a task, and what they `meant` |
| `saw` | Everything the agent read, as it was sent to the model |
| `model`, `plan`, `step`, `say`, `answer` | What it thought, planned, did and said |

## Change something and check it

```sh
Screendive replay                        # everything recorded so far
Screendive replay "2026-12-23 12.12.05"  # one session
Screendive replay ./recording.wav        # any recording
```

This plays the recorded voices through the listening code as it is now, several times faster than real time. Nothing is clicked. It prints where each sentence ended then and now, and adds it up, for example:

```
then  42 sentences, 9 cut off, 0.61 s wait on average
now   35 sentences, 1 cut off, 0.74 s wait on average
```

Fewer cut off is only better if the wait stays short. The rule is in [Turn.swift](../Sources/Core/Ears/Turn.swift). Don't fit it to a handful of sessions: try it on recordings it hasn't seen.
