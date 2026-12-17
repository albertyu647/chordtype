<p align="center">
  <img src=".github/assets/logo.jpg" width="96" alt="ChordType logo">
</p>

<h1 align="center">ChordType</h1>

<p align="center">
  A Mac menu-bar app that types a whole word when you press some of its letters at the same time.
</p>

<p align="center">
  <a href="#results"><b>Results</b></a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#run-it">Run it</a>
</p>

<p align="center">
  <img src=".github/assets/banner.jpg" alt="Four keys d, r, g, n held together go through a match-and-rank step and come out as the word dragon">
</p>

## Why

Stenographers write whole words in one stroke. I wanted to try a bit of that on an ordinary laptop keyboard without learning a steno layout: hold down d, r, g, n and get "dragon", while normal typing keeps working as usual.

The hard part is not finding the word. It's telling a deliberate chord apart from fast normal typing, where the next key often goes down before the last one comes up. This repo is the app plus the practice page and replay scripts I used to tune that from my own keystrokes.

Status: an experiment, no longer in use.

## Features

- **Chords anywhere.** A keyboard event tap watches every app. Letters appear as you type. When all keys come up and the group looked like a chord, those letters are deleted and the word is typed with a space.
- **Ranked guesses.** Word frequency, how much of the word the chord covers, the previous word (bigram counts) and your own past picks decide the order. Tab swaps to the next guess, Backspace right after a chord undoes it.
- **Learns from corrections.** A Tab pick is remembered for that letter set. Undo a chord and then chord again or type the word, and that word is remembered too.
- **Forgives slipped fingers.** On chords of 4+ keys, a key next to the right one (r for e, p for o) counts as a slip instead of a stray letter.
- **Spelling fixes as you type.** When a word ends, a misspelling is swapped for the closest common word (SymSpell's symmetric-delete method). Delete the fix and retype your word in the same spot, and it goes into a personal dictionary and is never touched again.
- **Optional grammar pass.** After a 1.2 s pause, a small local model through Ollama fixes spelling, capitals and punctuation in the last sentence or two. Answers that add or drop words are thrown away, and Backspace right after reverts the edit.
- **Hands off code.** No spelling or grammar edits in terminals and code editors. Chords still work there.
- **Practice page and event log.** A local page records your normal typing and your chords, and runs a live test with a word-by-word score. The app logs every key and decision to a local JSONL file, skipping password fields.

## Results

From three live-test rounds on the practice page: 8 sentences, 16 words to chord and the rest typed normally. Before tuning, the app counted any 3-key overlap as a chord. The changes came from the replay data.

| Round | All words right | Chorded words right | Typed words left alone |
|---|---|---|---|
| 1, overlap rule | 40/61 | 7/16 | 33/41 |
| 2, timing rule + letters show at once | 51/58 | 12/16 | 39/41 |
| 3, plus learned letter sets | 55/58 | 15/16 | 40/41 |

Round 1's total has extra entries because stray chorded words showed up in the output.

## What I learned

- **Hold time, not overlap, separates chords from typing.** My chords kept 3+ keys down together for 70–140 ms. In about 500 keystrokes of my normal typing, 3 keys were never down together for 60 ms (the longest was 55 ms). Overlap alone fires constantly, because rolled typing overlaps all the time.
- **Don't hold letters back.** The first version waited 45 ms for a second key before typing a letter. I often press one letter about 150 ms before the rest of a chord, so chords got cut in half ("worworld"). Typing letters straight away and replacing them once the keys are up fixed that.
- **Press order is noise.** My chords came in any order ("eht" for the, "dan" for and), so rewarding spelling order did more harm than good.
- **The keyboard drops keys.** A keyboard check showed some letters never registered in certain chords: k in "think", o in "hello", n and s in "thanks", while 6-key "dragon" came through whole. Learning the letter set you actually produce for each word helped more than any scoring tweak.
- **Small models add words.** The grammar model turned "wow" into "WoW" and "time it" into "time it is?". Allowing only in-place fixes kept it from changing what was said.

## Architecture

```mermaid
flowchart LR
    K[Key events<br/>event tap] --> G[Group<br/>until all keys up]
    G -->|chord-shaped| E[Engine<br/>letter masks + ranking]
    G -->|typing| S[Spelling<br/>at word end]
    E --> O[Delete letters<br/>type word]
    S --> H[Grammar pass<br/>Ollama, after a pause]
    L[(learned.json<br/>ignored.json)] --> E
    K --> X[(events.jsonl)]
```

**Letters pass straight through.** Holding keys back adds lag to every keystroke and breaks chords whose first key lands early. Replacing the letters after the fact costs a brief flicker only on real chords.

**Chord shape comes from data.** A group is a chord when 3+ keys stay down together for at least 60 ms, or when every key goes down before the first comes up and all are released within 60 ms. Two keys must go down within 25 ms, stay down together for 60 ms, and not already spell a word ("on", "in"). Chords count at the start of a word, or straight after a finished word typed without a space.

**Masks instead of an index.** Each dictionary word becomes a 26-bit "which letters" mask, and every lookup scans all ~82k of them in a few milliseconds, so no index is needed. A chord has no order, which is why SymSpell's own index doesn't fit here. Its frequency lists are what make the ranking work.

**Context from the bigram file's own totals.** The SymSpell word-pair counts aren't on the same scale as the single-word counts, so context is scored as lift computed only from the pair file: how much more often a word follows the previous one than it does on average.

**Stable signing keeps permissions.** macOS ties Accessibility and Input Monitoring to the code signature. An ad-hoc signature changes on every build, so the build script signs with a local self-signed identity when it finds one.

## Run it

Needs macOS 13+ and the Xcode Command Line Tools (`swiftc`).

```sh
git clone https://github.com/albertyu647/chordtype && cd chordtype
./scripts/fetch-dictionaries.sh     # SymSpell word + word-pair lists, ~6.5 MB
./build.sh
open ChordType.app                  # grant Input Monitoring and Accessibility when asked
```

Optional:
- **Keep permissions across rebuilds:** in Keychain Access, Certificate Assistant → Create a Certificate, name it `ChordType Local Signing`, type Code Signing. `build.sh` uses it automatically.
- **Grammar pass:** install [Ollama](https://ollama.com) and run `ollama pull qwen3.5:2b`. The menu item turns on once the model is available.

Practice page and replay:

```sh
python3 trainer/server.py           # http://localhost:8765, pauses the app while a round records
python3 analysis/sim.py             # replay rounds through the chord rule
python3 analysis/seed_learned.py    # teach the app your letter sets (quit it first)
```

Engine test harness:

```sh
swiftc -O Sources/Engine.swift Sources/Spell.swift Tests/main.swift -o /tmp/chordtest
/tmp/chordtest words.txt --bigrams bigrams.txt drgn the:drgn hlo
```

Everything the app stores lives in `~/Library/Application Support/ChordType/`: learned picks, personal words, the event log and a status file.

## Project structure

```
Sources/Typer.swift     event tap, chord detection, spelling and grammar edits, event log
Sources/Engine.swift    dictionary, letter-mask lookup and ranking, bigram context
Sources/Spell.swift     symmetric-delete spelling correction
Sources/Ghost.swift     Ollama client for the grammar pass
Sources/App.swift       menu bar, permissions, suggestion strip
Tests/main.swift        command-line harness for chords and spelling
trainer/                practice page and its local server
analysis/               replay and seeding scripts for practice data
scripts/                dictionary download
build.sh                build and sign ChordType.app
```

## Tech stack

Swift, AppKit, Core Graphics event taps, Python (practice server and analysis), plain HTML/JS, Ollama.

## Notes

MIT license. Word lists come from [SymSpell](https://github.com/wolfgarbe/SymSpell) (MIT) and are downloaded, not bundled. Not affiliated with SymSpell, Ollama or Qwen.
