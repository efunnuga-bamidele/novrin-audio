# Novrin Audio

Record, clean and edit sound on several tracks, on the Mac. For voice, podcasts and simple music work.

- **Several tracks**: move, split, trim, copy, repeat and fade clips. Clips that overlap cross over by themselves. The sound itself is never changed.
- **Record** onto a new take while the other tracks play, with level meter and count-in. The old take stays.
- **Clean a voice**: noise, hum, rumble, gate, even loudness, equaliser, compressor. Before and After with one click.
- **Remove long silences**, with a preview first.
- **Volume, left and right, mute, solo**, volume lines over time, markers.
- **Loudness meter** in LUFS (ITU-R BS.1770) with true peak, and a limiter.
- **Bring in** what macOS can read: WAV, AIFF, CAF, MP3, M4A, FLAC, at any sample rate, one or two channels.
- **Export** as WAV, AIFF, M4A or FLAC: the whole, the selected time, or each track, with a loudness target if you like.

**MP3 can be read but not written:** macOS has no encoder for it. M4A plays nearly everywhere and is smaller at the same quality.

## Your sound

- Sounds that you bring in are copied into the project. Your own files are only read.
- A recording is on the disk while it is made. After a crash at most about a second of it is missing, and the app offers what is there.
- When the disk is nearly full or the microphone goes away, recording ends, the app says why, and what is there is kept.
- What you export is what you heard: both use the same code.
- A project that is damaged, or from a newer version, is not opened and not touched.
- When a sound is missing, the project says which one. Its clips stay, silent.
- Nothing is replaced without asking. Exports never write over a sound that you brought in.

A project is one thing in the Finder, ending in `.naudio`, with all its sounds in it. An hour of voice takes about 690 MB. The format is in [docs/design.md](docs/design.md).

## Microphone

It is asked for only when you press Record, and is off as soon as the recording ends. Use headphones when other tracks play, or the microphone hears them too. The app does not play your own voice back while you record.

## Keys

| Key | Does |
|---|---|
| Space | play, stop |
| R | record, stop |
| S | split |
| [ ] | trim the start, the end to the play position |
| ⌥[ ⌥] | fade in, fade out |
| ⌫, ⇧⌫ | delete; delete and close the gap |
| T | use this take |
| ← →, with ⇧ | move the play position, select time |
| ↑ ↓ | choose a track |
| Tab | next clip |
| M , . | marker; previous, next |
| ⇧M ⇧S | mute, solo |
| B | hear without cleaning |
| L | repeat while playing |
| V | volume lines |
| ⌘D ⌘R | duplicate, repeat the clip |
| ⌘I ⌘E | bring in sounds, export |
| ⌘+ ⌘− ⌘0 | zoom in, zoom out, whole project |
| ⌘Z ⇧⌘Z | undo, redo |

Hold ⌃ while dragging, and nothing catches.

## Limits

- No plug-ins, no MIDI, no stretching of time or pitch, no more than two channels.
- Each project holds its own copy of the sounds, so it needs room.
- Undo is forgotten when you close the project.
- A changed setting is heard after about half a second while playing.
- It has been tried on one Mac with invented sound. **Not tried yet:** a real microphone, listening by a person, Intel and other Macs. The download is for Apple silicon only.

## Privacy

It never uses the internet and gives up the right to at its start. Projects without a place yet, and safety copies, stay in `~/Library/Application Support/Novrin Audio`. An export holds information about you only if you typed it in and switched it on.

## Install

Needs macOS 14 or later and Apple silicon. The app is not signed with a paid Apple account, so macOS blocks it the first time. Try to open it once, then choose **Open Anyway** in System Settings, Privacy & Security.

## Build

- `macos/Sources/AudioCore`: projects, sounds, effects, playing, recording and export, without the window.
- `macos/Sources/NovrinAudio`: the app. It uses `novrin-kit`, which must be in the folder next to this one.

```bash
cd macos && swift test
```

```bash
macos/package.sh
```

The app and the disk image are then in `macos/dist`. The tests use invented sound and temporary folders; never the microphone or the speakers.

For trying things out, in a debug build only:

| Setting | Does |
|---|---|
| `NOVRIN_DATA=<folder>` | keeps projects without a place and safety copies there |
| `NOVRIN_DEMO=1` | invented sound, microphone and speakers, in a temporary folder |
| `NOVRIN_SNAPSHOT=<file.png>` | draws the window into a file and quits; the scenes are in `Demo.swift`, `NOVRIN_SIZE` is `1400x900` or `smallest`, `NOVRIN_LOOK` is `light` or `dark` |
| `NOVRIN_SELFTEST=<empty folder>` | drives the app with invented sound through its canvas, keys, menu, fields and buttons, kills a second one while it records, and ends with code 0 when all was right |
