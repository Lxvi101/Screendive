# Speech benchmark

`fetch.py` downloads recordings from [FLEURS](https://huggingface.co/datasets/google/fleurs), the app transcribes them with the code it ships, and `score.py` counts wrong words.

```sh
uv run --no-project --with pyarrow --with huggingface_hub python fetch.py en_us en 60
uv run --no-project --with pyarrow --with huggingface_hub python fetch.py de_de de 60
../.build/release/Screendive bench $PWD/data/fl_en.json $PWD/data/fl_de.json > results.jsonl
uv run --no-project --with num2words python score.py results.jsonl
```

The app needs its speech model first, so run Setup once.

## Results, December 2026, M1 Pro

| Recordings | Cohere Nano | Phonon 2.5 | Qwen3-ASR 0.6B |
|---|---|---|---|
| FLEURS English, clean | 3.6% | – | – |
| FLEURS German, clean | 3.7% | – | – |
| SLURP English, difficult | 15.4% | 22.8% | 14.4% |
| Speech-MASSIVE German, commands | 2.9% | 5.3% | 4.5% |

57 to 60 recordings each, so differences of a point or two mean little.

**Why SLURP is so much worse.** Its recordings are short, many speakers have strong accents, and some written references don't match what was said. All three models heard "at five and nine a.m." where the reference only says "at nine am". It shows how models compare on hard audio, not how often they get you wrong.

**What the score forgives.** Numbers as digits or words, abbreviations, and words written together or apart (`Zugticket`, `Zug Ticket`). Counted naively, the same SLURP output scores 19%.
