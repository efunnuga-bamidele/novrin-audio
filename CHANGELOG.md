# Changelog

## 0.1.0

First version, for Macs with Apple silicon and macOS 14 or later.

- Several tracks with clips to move, split, trim, copy, repeat and fade; crossfades by themselves; markers; 200 steps of undo.
- Recording onto a new take while other tracks play, with count-in; on the disk while it runs, offered again after a crash.
- Cleaning for each track: noise, hum, low cut, gate, even loudness, equaliser, compressor. Before and After.
- Removing long silences with a preview.
- Volume, pan, mute, solo, volume lines, limiter, loudness in LUFS and true peak.
- Reads WAV, AIFF, CAF, MP3, M4A, FLAC. Writes WAV, AIFF, M4A, FLAC, with a loudness target if wanted. MP3 cannot be written by macOS.
- Not signed, so macOS blocks it the first time; see the README.
- Not tried with a real microphone, by ear, or on other Macs yet.
