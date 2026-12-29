# Novrin Audio for Mac: first version

Records, cleans and edits sound on several tracks: voice, podcasts, simple music work. For somebody who is not an expert.

Not in this version: plug-ins, MIDI, tempo that changes, stretching time or pitch, surround, more than two channels, video, writing MP3 (macOS has no encoder for it), Windows and Linux.

## Rules

When a rule and a feature disagree, the feature goes.

1. **The user's own sound files are only read.** Importing makes a copy in the project. An export refuses to replace a file that was imported since the app was opened, and never writes into a project.
2. **Sounds in a project never change** once they are finished. Every edit and every effect is only a note in the project, worked out while playing.
3. **A recording is on the disk while it is made**, at most a second behind, in a form that can be read at any moment. After a crash the app finds it and offers it.
4. **The microphone is opened only by Record** and is off when the recording ends. The permission is asked for then, not before.
5. **What is exported is what was heard.** Playback and export use the same code (`Mixer`). Only a loudness target, another sample rate, fewer bits, or a format that throws something away changes it, and only when chosen.
6. **A damaged or newer project is not opened and not touched.** Nor is one with things in it that this version does not know.
7. **Missing sounds are named.** Their clips stay where they are and are silent; an export asks first.
8. **Nothing is replaced without asking**, and nothing that could be wanted is deleted: it goes to the Trash.
9. **No network.** The app gives it up at its start (`sandbox_init`, "deny network").
10. **Files come from strangers.** Everything has a limit, in size and in work, and no file is read on the window's own thread.

## Time

Everything is counted in **samples of the project**, as whole numbers. A project has one rate, chosen when it is made: 44,100, 48,000 (usual), 88,200 or 96,000 a second. Seconds are only shown. So nothing can drift, however long a project is.

**Imported sounds are brought to the rate of the project once, while importing.** Sample `n` of the copy is the source at `n × source rate ÷ project rate`; the copy has `ceil(length × project rate ÷ source rate)` samples. The way is a windowed sinc (Kaiser, 96 dB or better) with the exact phase for each sample when the two rates have a short common measure, and a phase that is worked out from whole numbers otherwise. Nothing is delayed. A sound that has the project's rate already is copied bit for bit (as 32-bit float).

## Project file

A project is a folder that the Finder shows as one thing, `Name.naudio`:

```
project.json
Sounds/<16 hex digits>.caf      a sound, never changed
Sounds/<16 hex digits>.peaks    its picture; can be made again at any time
Sounds/rec-<…>.caf              a recording
```

Sounds are CAF: 32-bit float, one or two channels, always with the same 68-byte head. The length in it is "until the end of the file" while recording. An hour in one channel at 48,000 takes about 690 MB.

`project.json`, UTF-8:

- `format` "novrin-audio", `version` 1, `rate`.
- `sounds`: `id`, `file` (name in `Sounds`), `name`, `channels`, `length`, `isRecording`.
- `tracks`: `id`, `name`, `colour`, `volume` (dB), `pan` (−1 to 1), `isMuted`, `isSolo`, `line` (points `at`, `db`), `effects`, `clips`.
- `clips`: `id`, `sound`, `name`, `start` (in the project), `offset` (in the sound), `length`, `gain` (dB), `fadeIn`, `fadeOut`, `fadeInDone` and `fadeOutRest` (how much of a fade lies outside of the clip, after a cut through it), `loop` (0, or the length of the piece that repeats), `phase` (where in that piece it begins), `isOff`.
- `markers`: `id`, `at`, `name`. `master`: `volume`, `limits`, `ceiling`. `beat`: `tempo`, `beats`. `info`: `title`, `artist`, `album`, `year`, `comment`.

**Reading is strict**: a higher version, an unknown key, a missing key, a wrong number, a reference to nothing, a file name that is not of the form above: refused, with the reason.

| Limit | |
|---|---|
| `project.json` | 64 MB |
| Tracks, markers, sounds | 64, 2,000, 5,000 |
| Clips, points of a volume line, on one track | 5,000 each |
| Clips that sound at the same moment on one track | 16 |
| Time | 24 hours; a sound too |
| Repeated piece | at least 10 ms |
| Names, comment | 300, 2,000 characters |

## Order of processing

For each track, in stereo; a sound with one channel goes to both sides:

1. **Clips**: sample × volume of the clip × fades. Clips that overlap are added.
2. **Low cut**, 24 dB for each octave (Butterworth).
3. **Hum**: narrow notches at 50 or 60 Hz and its multiples, 3 Hz wide.
4. **Noise reduction** with a noise that the user has picked.
5. **Gate**.
6. **Even loudness**.
7. **Equaliser**: low shelf, two bells, high shelf.
8. **Compressor**.
9. **Volume** × volume line × pan × mute and solo.

Then all tracks are added → volume of the master → **limiter** (on in a new project, at −1 dBTP).

A track with nothing switched on is passed on **bit for bit**: every factor that is 1 is exactly 1, and the limiter gives exactly the same samples as long as nothing comes near its ceiling.

**"Before"** plays the tracks without steps 2 to 8. It is a switch for listening only; an export always has everything, and says so when the switch is on.

### Clips, cuts, fades

- Fades follow a quarter of a sine. Two clips that overlap in part cross over by themselves for as long as they overlap: equal power, or, when both play the same place of the same sound, in a straight line, so that nothing gets louder.
- **No clicks.** An edge in the middle of a sound gets a fade of 2 ms, also when the user has set none. Not when the next clip goes on with exactly the next sample: a split alone changes nothing, also in the middle of a fade or where clips cross over: each piece keeps its part of the fade. Where clips cross over, all of them are split. Not at the true start or end of a sound: that is as its maker wanted it.
- Repeats: over the last 2 ms of each round the sound changes over to what comes before the start of the piece, so the seam is smooth.
- `isOff` is for takes: such a clip is kept and seen, not heard.

- Deleting clips and closing the gap takes out only time in which nothing else lies on that track; other clips and takes stay whole.
- Cutting time out never empties a volume line, and silence that is put in holds the volume of its place.

### Volume

The line goes straight in dB between its points and level outside them. It is worked out at each multiple of 64 samples of project time and straight in between, so it does not depend on how the sound is cut into pieces. −60 dB and below is silence. Pan leaves the nearer side as it is and lowers the other one with a quarter of a cosine; in the middle both are exactly 1.

### Effects

Steps that look ahead give back sound late. The mixer reads that much further ahead for the track, so everything stays in line.

- **Noise reduction**: pieces of 2,048 samples (4,096 from 88,200 on), four on each other, root of Hann twice. The picked noise is its mean power in each band, measured after steps 1 to 3. A band whose power, smoothed over neighbours and time, is near that noise is turned down by the chosen amount and never more; one well above is left alone. Both channels are treated the same.
- **Gate**: lets through what is louder than the threshold, with 150 ms of rest before it closes in 100 ms. It opens 5 ms early. It lowers, by the chosen amount, instead of cutting off.
- **Even loudness**: for each tenth of a second, the loudness (as in BS.1770) of the speech within 3 seconds before and after; pauses do not count. The volume goes to the target, by at most the chosen amount.
- **Compressor**: soft knee of 6 dB, both channels together, chosen threshold, ratio, attack, release (at most 500 ms) and make-up.
- **Limiter**: looks at the true peak (4 × oversampling), 5 ms ahead. What leaves it stays under the ceiling.

Every effect forgets: what lies more than a few seconds back has no influence. There is no setting whose result depends on a state from long ago. So playing from the middle begins that many seconds earlier in silence and then gives what an export of the whole gives, to within −80 dB.

## Loudness

ITU-R BS.1770: K-weighting (coefficients worked out for each rate; at 48,000 those of the paper), blocks of 400 ms every 100 ms, gates at −70 LUFS and 10 LU below the mean. True peak with the filter of its Annex 2. Checked against the signals of EBU Tech 3341, made in code.

The meter shows the loudness of the last 3 seconds, of all since Play, and the highest true peak. "Measure" works out the whole project.

**Loudness target for an export**: the mix is measured, turned up or down **before** the limiter, and measured again, at most four times, until it is within 0.1 LU. If the limiter stands in the way, the export says what was reached.

## Playing

A thread of its own works out sound ahead of time into a store of about 0.15 s, from which the sound system takes it. A change while playing makes a new, warmed-up copy of only what changed, on another thread, which takes over within 10 ms of crossfade. Volume, pan, mute and solo go at once, also to a copy that is still waiting. It begins when the store is full. Stop never waits for a disk: each Play has its own store and thread, and an old one ends by itself. When a disk is too slow the sound stops for a moment and goes on where it was; nothing is skipped.

## Recording

- **Where**: from the play position on the chosen track. What is heard on that track there is split and switched off (`isOff`), so the new take is heard and the old one is kept. "Use This Take" swaps them, also for a piece after a split.
- **Meanwhile** the other tracks play. A count-in of one or two bars comes first when chosen. The own voice is not played back, because that would howl or lag.
- **In time**: the first sample from the microphone and the sound from the speakers both carry the clock time of the Mac; both, and the delays macOS reports, give the place of the recording. Until the other tracks are heard the place is a guess, which their first sound puts right. If they stood still for a moment meanwhile, the app says so. A setting shifts it by hand. Two devices never run equally fast. When the clocks show more than 5 ms of difference at the end while other tracks played, the recording is brought to length in a second copy; the first stays in the project.
- **On the disk**: written with every piece that comes (about a tenth of a second) and sent to the disk each second.
- **A disk that does not answer** for 10 seconds ends the recording. What had not surely reached it is put into a project of its own in the app's own folder; the rest is offered when the disk answers.
- **It ends** with Stop, Space, 12 hours, less than 1 GB of free disk, a disk error, a disk that does not answer, a microphone that is gone or silent for 5 seconds, sleep, a locked screen, or another user. What was recorded is kept every time, and the app says why.
- **After a crash** the sound is in the folder but not in the project. On opening, the app offers to put it on a new track, at its place.
- The microphone's sound is kept as it comes, in 32-bit float. Another rate is brought to the project's while writing.

## Removing silences

Works on the whole project, so that all tracks stay together. Quiet means: on every track that is heard, the sound of the clips stays below the threshold. The preview marks what would go and says how much time that saves. Pieces that stay keep some silence at both ends. Clips, volume lines and markers move up.

## Export

WAV (16, 24, 32-bit float), AIFF (16, 24), M4A (AAC, 128 to 256 kbit/s), FLAC (16, 24). At 44,100, 48,000 or the project's rate. The whole, the selected time, or each track in a file of its own (each with its effects, volume and pan and through the master's volume, without its limiter, so that together they give the mix before the limiter). 16 bit gets triangular dither, always the same.

Information (title, artist, album, year, comment) only when the switch for it is on; nothing about the user or the Mac. WAV and AIFF carry it as an ID3 chunk, because their own old fields know no letters beyond ASCII; WAV has the old fields too.

A new hidden file is written, sent to the disk, opened again and checked for its length, and then takes its name in one step. An existing file is replaced only after the user agreed. WAV over 4 GB becomes RF64. MP3 cannot be written by macOS; the app says so.

## Keeping work safe

1. New projects live in the app's own folder until they are saved, so recording works at once.
2. Two seconds after a change, at the latest five, the notes of the project go first into a copy in the app's own folder, then into the project. Two queues: a server that does not answer cannot hold up the copy.
3. Saving writes a new file, sends it to the disk, reads it back, and swaps the two in one step. When something else changed the old one, nothing is saved over it until the user chooses.
4. "Save As" copies the sounds beside the new place under a hidden name, checks them, and gives the project its name only when all is there. A sound that cannot be copied ends it, unless the user knows already that it is missing. Recordings that are in the folder but not yet in the project go along. The old place is given up only then. A project that is replaced goes to the Trash.
5. A project that is moved in the Finder while it is open is followed.
6. Undo for every change, 200 steps. Sounds are not taken out by undo.
7. When the disk of a project is away at the start, its changes are kept until it is there again.
8. When the app is quit, nothing goes to the Trash before every window has agreed.
9. Sounds that no clip uses stay until "Clean Up", which moves them to the Trash after asking.

## Parts

`AudioCore` (no window, tested) and `NovrinAudio` (the app, on NovrinKit and NovrinUI).

| In Core | Does |
|---|---|
| `Model`, `Validity`, `FileFormat` | plain values, the one test that must hold, strict JSON |
| `SoundFile`, `Peaks` | sounds on the disk and their pictures |
| `Resampler`, `Importer` | other rates; reading what macOS reads |
| `Edits`, `Silence` | every change to a project |
| `Filters`, `Spectral`, `Dynamics` | the effects |
| `Mixer` | clips to tracks to the mix |
| `Loudness` | BS.1770 and true peak |
| `Transport`, `Speaker` | playing |
| `Recorder`, `Microphone` | recording |
| `Exporter`, `Writers` | files |
| `Store` | projects on the disk, safe saving, recovery |

## Known limits

Each project holds its own copy of the sounds. Undo is forgotten when the project closes. Turning a knob while playing is heard after about half a second. AAC can go a little over the ceiling when it is played.

## Later

Comparing takes side by side, tempo grid from the sound, tracks in groups, effects on single clips, chapters from markers in M4A, FLAC inside the project to save space, finding hum by itself, Windows and Linux.
