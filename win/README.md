# MicText: On-Device Push-to-Talk for Windows

Hold Right Ctrl anywhere, speak, then release — your words appear typed at the cursor. Fully on-device: ffmpeg records, whisper.cpp transcribes, nothing leaves your PC.

## Installation

### Portable Windows app

The portable package runs on **Windows 10/11 x64** without installing
AutoHotkey, ffmpeg, a Microsoft runtime, or a model:

1. [Download MicText-Windows-x64.zip](https://github.com/dieterstemmet/mictext/releases/latest/download/MicText-Windows-x64.zip) and extract the entire ZIP to a permanent folder.
2. Double-click **MicText.exe**, keeping its `bin`, `models`, and `icons` folders beside it.
3. On first launch, select a microphone, use **Test mic**, then **Save**.
4. Hold **Right Ctrl** in a text field, speak, and release to type.

The English base model is included; running the app needs no internet or
administrator access. Settings and learned vocabulary stay in
`%USERPROFILE%\.mictext`, shared with script installs. Additional models in
that folder's `models` directory remain available. Exit an older MicText
instance before starting the EXE. This build is unsigned.

The portable app starts when you launch it. To start it at login, add a
shortcut to `MicText.exe` to your Windows Startup folder (`shell:startup`).
When replacing a script install, update its existing Startup shortcut
instead of adding a second one.

#### Build the ZIP

From a source checkout on Windows, using Windows PowerShell 5.1 or newer:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File win\build.ps1
```

The builder downloads pinned inputs from their official upstream hosts,
checks every download and cached input against `package-manifest.json`,
then compiles and packages the EXE. It does not use an installed MicText
or copy user configuration, vocabulary, recordings, or credentials.
Build-time internet is required on the first run; subsequent builds reuse
verified downloads from `.build/windows`. No tools are installed system-wide.

Outputs: `dist/windows/MicText-Windows-x64.zip` and its `.zip.sha256` file.
The ZIP also includes source, dependency versions, license notices and
payload checksums. Inputs are pinned; ZIP timestamps are not normalized.
Use `-OutputDirectory` or `-CacheDirectory` to choose other locations.

Validate the build and the actual package:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File win\test\build.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File win\test\package.ps1
```

The package test uses a temporary profile, a folder with spaces, and a
PATH containing only Windows directories. It checks payload hashes,
first-run setup, settings save, incomplete extraction, and synthetic
speech through capture, release, Whisper and textbox insertion. It uses
the packaged interpreter, ffmpeg, model, and DLLs, without recording a mic
or changing your installed app.

Capture recovery checks can also run from source:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File win\test\capture.ps1
```

These cover release during startup, missed key-up callbacks (including
Right Ctrl/Right Alt), capture crashes, stalled input, Escape cancellation,
and overlapping or failed transcription.

For a manual startup measurement with your microphone (levels only; no
audio saved), run `win\test\latency.ps1 -MicName "Your microphone name"`.
It compares the device's default capture buffer with MicText's 50 ms buffer.

### Script installation

One line, no clone needed — open **PowerShell** and run:

```powershell
irm https://raw.githubusercontent.com/dieterstemmet/mictext/master/win/install.ps1 | iex
```

Or from a clone of the repo: `powershell -ExecutionPolicy Bypass -File win\install.ps1`.

This will:
- Install AutoHotkey v2 and ffmpeg via winget
- Download whisper.cpp release binaries (`whisper-server.exe`, `whisper-cli.exe` and their DLLs)
- Download the base English whisper model (~141 MB)
- Auto-detect your microphone (only if none is configured yet) into `config.ini`
- Create a shortcut in the Startup folder so MicText runs at login

Double-click `%USERPROFILE%\.mictext\mictext.ahk` to start it now (it also auto-starts at your next login via the Startup shortcut)

## Configuration

Settings live in `%USERPROFILE%\.mictext\config.ini`:

```ini
[MicText]
mic=Microphone Array (Realtek(R) Audio)
hotkey=RCtrl
model=ggml-base.en.bin
min_ms=300
```

### Tray UI (recommended)

With MicText running, look for the **MicText mic logo** in the system tray (not the green AutoHotkey “H”). **Right-click → Settings...**:

- Pick a **microphone** from DirectShow devices (Refresh mics re-scans)
- Click **Test mic**, then speak to see live input levels and dBFS before saving. This listens locally without saving audio or transcribing. Stop the test with **Stop test**; changing the selection, refreshing, saving, or closing settings also releases the mic. Dictation is paused while Settings is open.
- Change the **hold-to-talk hotkey** (RCtrl, F8, XButton1, …)
- Choose a **whisper model** from files in `~\.mictext\models\`
- Adjust the **minimum hold** (ms) used to ignore accidental taps

While you hold the hotkey, the tray icon switches to a **red recording** variant and a bottom-center **rounded waveform pill** (iOS-style dark capsule, white bars) shows live levels.

**Reload config** re-reads `config.ini` without restarting. **Open config folder** opens `~\.mictext\`.

Saving or reloading re-enables the hold-to-talk hotkey immediately, including when the key has not changed.

Windows settings regression checks (requires AutoHotkey v2 and ffmpeg): `powershell -ExecutionPolicy Bypass -File win\test\settings.ps1`. These use synthetic levels and an isolated config, without accessing a microphone.

Full dictation check (requires an installed model and ffmpeg): `powershell -ExecutionPolicy Bypass -File win\test\transcription.ps1`. It uses locally synthesized speech to check short recordings, release, the speech gate, Whisper, and insertion into a temporary test textbox. It also checks that the server stays loaded between utterances, answers on loopback only and only under its random path, is replaced by `whisper-cli` when it dies mid-hold, restarts on the next hold, and stops with the app. Run it with the desktop unlocked: it activates a window and types into it.

### CLI

```powershell
# Interactive mic picker
powershell -ExecutionPolicy Bypass -File win\config.ps1

# List devices / show current / set options
powershell -ExecutionPolicy Bypass -File win\config.ps1 -ListMics
powershell -ExecutionPolicy Bypass -File win\config.ps1 -Show
powershell -ExecutionPolicy Bypass -File win\config.ps1 -SetMic "AI Noise-cancelling Input (ASUS Utility)"
powershell -ExecutionPolicy Bypass -File win\config.ps1 -SetHotkey F8
powershell -ExecutionPolicy Bypass -File win\config.ps1 -SetModel ggml-base.en.bin
powershell -ExecutionPolicy Bypass -File win\config.ps1 -SetMinMs 300
```

After CLI changes, use tray **Reload config** (or restart MicText) so the running script picks them up. Saving via the Settings GUI applies immediately.

Re-running `install.ps1` **keeps** your existing mic / config; it only auto-detects when no mic is set yet.

## First-Run Permissions

After installation, Windows will prompt for microphone access the first time you record:

- **Microphone**: allow it when prompted. If you miss the prompt, grant it manually from Settings > Privacy & security > Microphone.

Unlike macOS, no accessibility permission is needed — AutoHotkey can send keystrokes without it.

## Hotkey

**Default: hold Right Ctrl** anywhere on your PC (changeable in Settings / `config.ini`):
- A small waveform pill appears bottom-center. On the first press of a session the mic takes up to a second to open — the pill starts **grey with a "warming up" tray tooltip**; wait until it darkens and the bars move before speaking, so your first words aren't lost
- Speak clearly into your microphone
- Release the hotkey
- Your speech is transcribed on-device and typed into the focused app

Right Ctrl is passed through while held, so it still works as a normal modifier key too (e.g. Ctrl+C still works during a hold). Avoid **RAlt** on international layouts (it is AltGr).

**Escape cancels** a recording, even while the talk modifier is held. The
cancelled hold stays cancelled until the talk key is released. The
tray also has **Cancel recording**. MicText independently checks whether
the key is still held, whether capture is alive, and whether level samples
are arriving, so a missed release or stalled device cannot keep it recording.
Wait for the previous text to appear before starting another dictation.

Capture requests a **50 ms DirectShow buffer** for lower startup latency in
both dictation and **Test mic**. Device initialization still takes time;
the microphone opens for each hold and closes on release.

**Quick tap** (shorter than `min_ms`, default 300 ms) is ignored — no text will be typed.

**Silence is silence.** If you hold the key and say nothing, nothing is typed — no blank text to clean up. Whisper's silence hallucinations (`[BLANK_AUDIO]`, `Thank you.`) are dropped too.

## Fixing what it mishears

Press **Alt+Shift+F** right after a dictation to correct it. A box shows what it heard; type the correction and OK. The wrong text is replaced in place — but only if you haven't typed anything since and are still in the same window; otherwise the correction lands on your clipboard (MicText never guesses at your document). The pair is remembered in `%USERPROFILE%\.mictext\terms.json`.

Remembered corrections do two things: they're fed to Whisper as decoding context so the word is more likely to come out right first time, and short ones (six words or fewer) are also applied as literal replacements. The file is plain JSON — edit or delete it freely, and it never leaves your PC. It shares its format with the macOS client, so the same file works on both.

## Manual Verification Checklist

These tests confirm the setup works end-to-end. Perform them on a Windows 10/11 PC.

- [ ] **Test 0: One-line install**
  - On a Windows box without the repo cloned, run the one-liner above in PowerShell
  - It reaches "Mic: ..." (or the no-device warning) and "Done. ..."; `%USERPROFILE%\.mictext\mictext.ahk` exists
  - Tray shows the MicText mic logo (not the green AutoHotkey “H”)

- [ ] **Test 1: Installer**
  - Run `powershell -ExecutionPolicy Bypass -File win\install.ps1` on a stock Windows 10/11 box (non-elevated is fine)
  - It completes with a `Mic: <device>` or `Mic (kept): <device>` line (or a "No dshow audio device found" warning if none is present) followed by `Done.` — not an error after the model download

- [ ] **Test 2: Notepad**
  - Open Notepad or any text app
  - Hold Right Ctrl, say "testing one two three", release — a small waveform strip appears bottom-center while recording
  - "testing one two three" appears typed in the editor

- [ ] **Test 3: Web form in a browser**
  - Open a browser and navigate to any page with a text input (e.g. a search engine)
  - Click into a text input field
  - Hold Right Ctrl, say "hello from MicText", release
  - Text appears in the input field

- [ ] **Test 4: Quick tap rejection**
  - Click into any text field
  - Quickly tap Right Ctrl (< 300 ms)
  - Nothing is typed (the hold-and-speak pattern is required)

- [ ] **Test 5: Wi-Fi off**
  - Turn off Wi-Fi on the PC
  - Open a text app and hold Right Ctrl, say a few words, release
  - Transcription works (proving it's fully on-device, no network call)
  - Turn Wi-Fi back on when done

- [ ] **Test 6: Error handling**
  - Rename or delete `%USERPROFILE%\.mictext\models\ggml-base.en.bin`
  - Try to dictate by holding Right Ctrl and speaking
  - A Windows notification appears, titled **MicText** with the message **transcription failed**
  - Nothing is typed
  - (Restore the model by running `win\install.ps1` again)

## Troubleshooting

- **No waveform / hotkey does nothing**: the script isn't running — check the system tray for the **MicText mic logo** (double-click `%USERPROFILE%\.mictext\mictext.ahk` to start it). If you still see a green “H”, re-run `win\install.ps1` so `icons\` is installed.
- **Wrong or no microphone**: tray → **Settings...**, or `powershell -File win\config.ps1 -ListMics` then `-SetMic "..."`. Devices: `ffmpeg -list_devices true -f dshow -i dummy`
- **"No mic configured" tray notification**: open Settings and pick a mic, or run `win\config.ps1`
- **Model download failed**: re-run `win\install.ps1`
- **CLI change not applied**: tray → **Reload config**, or restart MicText
- **Ran the installer non-elevated**: that's fine — AutoHotkey may install per-user instead of machine-wide; the installer checks both locations

## Known Limitations

- **Right Ctrl passes through**: since the hotkey is pass-through, apps with their own Ctrl-hold behaviors may see brief side effects while a recording is active.
- **Cancel window under load**: the <300ms cancel window is measured at the moment the release event's callback runs, not at physical key-up. Under heavy system load, a genuine quick tap could occasionally be misjudged as a real recording (or vice versa).
- **Tray + pill, not emoji**: Windows uses branded `.ico` files (idle / recording) plus a GDI+ rounded waveform pill; macOS still uses menubar emoji + canvas HUD. Proportions match across both.

## Architecture

- **ffmpeg** captures audio from the PC's microphone (DirectShow/dshow)
- **whisper.cpp** (offline binary) transcribes the audio using a local model. `whisper-server.exe` starts on your first hold and keeps the model in memory (about 270 MB for the base model) until you exit MicText, so each release pays for transcription only. It listens on `127.0.0.1` at a port it picks and a random path, and other machines cannot reach it. If it is missing or fails, `whisper-cli.exe` transcribes that utterance instead
- **AutoHotkey** handles the hotkey, types the result, draws the waveform pill (GDI+), and swaps tray icons
- Tray icons live in `win/icons/` (regenerate with `win\icons\generate-icons.ps1`)
- All processing happens locally; no data leaves your PC
