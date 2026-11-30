# MuScriptor for REAPER

A [ReaScript](https://www.reaper.fm/sdk/reascript/reascript.php) bridge for
[**MuScriptor**](https://github.com/muscriptor/muscriptor) — the local,
multi-instrument audio-to-MIDI transcription model by Kyutai and Mirelo — plus
optional stem separation with Demucs.

* **Transcribe** — select an audio item, get MIDI tracks under it, aligned in
  time (muscriptor's bar-offset marker is honoured).
* **Separate** — split an item into 6 stems (drums, bass, guitar, piano, other,
  vocals) with Demucs and drop them on tracks.
* **Velocity** — the model has no dynamics (every note is written at 100), so
  velocities can be measured from the audio instead: per instrument, in the
  frequency band that instrument lives in.
* **Instruments** — conditioning: tell the model which instruments are in the
  track and it is forbidden to decode anything else.

Russian documentation: [README.md](README.md).

## Requirements

| | |
| --- | --- |
| REAPER 6.0+ | Windows / macOS / Linux (tested on Windows 11, REAPER 7.80) |
| [uv](https://docs.astral.sh/uv/) | runs muscriptor; also pulls a working Python |
| Hugging Face account | accept the license of the model you use ([small/medium/large](https://huggingface.co/MuScriptor)); then `uvx hf auth login` |
| NVIDIA GPU | optional, but `--model large` really wants one |

One-time setup:

```bat
winget install --id=astral-sh.uv -e
uvx hf auth login
```

## Install

1. Copy the folder into `<REAPER resource>/Scripts/MuScriptor/`
   (*Options → Show REAPER resource path in explorer*).
2. **Actions → Show action list → New action → Load ReaScript…** and add:
   * `MuScriptor Transcribe.lua`
   * `MuScriptor Settings.lua`
   * `MuScriptor Instruments.lua`
   * `MuScriptor Separate.lua`
3. Assign a shortcut to the first one.

## Actions

| Action | What it does |
| --- | --- |
| `MuScriptor Transcribe` | renders the selected item(s) to WAV, runs muscriptor in the background, imports the MIDI as new tracks aligned with the audio |
| `MuScriptor Settings` | timing mode, quantize/grid, gap filling, render source, instruments, velocity, separator command, command template |
| `MuScriptor Instruments` | runs `muscriptor list-instruments` and shows the valid conditioning names |
| `MuScriptor Separate` | splits the item into stems with Demucs and imports them |

Default command template:

```
uvx --python 3.12 muscriptor transcribe "{audio}" -o "{midi}"
```

On Windows with an NVIDIA card add `--torch-backend=cu128` (and `--model large
--dtype float16` if you only have 8 GB of VRAM). `--python 3.12` matters: `uvx`
would otherwise pick the system interpreter, which is often too new for PyTorch.

## Notes

* **Tempo** — `timing = project` keeps the project tempo and puts the notes on
  its grid; `timing = detect` also writes muscriptor's tempo map into the
  project (bar lines follow the recording, project tempo changes).
* **Velocity** — `velocity = audio` measures the level right after each onset,
  band-limited per instrument, and spreads it over 40…127 per track. It leaves
  notes at 100 where there is nothing to measure (< 4 dB of spread). On stems
  it is the real dynamics of the performance.
* **Stems** — saved next to the project (`MuScriptor stems/<item>/`), or in the
  job folder when the project is unsaved. Transcribing a stem is both more
  accurate and gives honest dynamics.
* **Gating** — the weights are gated: accept the license for the exact model
  you pass to `--model`, otherwise you get 401/403 from Hugging Face.
* Logs, intermediate WAV and the exact command line: `%ProgramData%\REAPER-MuScriptor\job-…\`.

## License

The bridge is MIT (see [LICENSE](LICENSE)). The MuScriptor weights are a
separate work under CC BY-NC 4.0 (non-commercial use).
