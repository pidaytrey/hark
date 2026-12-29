# Hark

Private dictation for your Mac. Hold the **fn / Globe** key, talk, let go, and your words are typed into whatever app you're using. Everything runs on your Mac: no account, no cloud, no time limit.

## What it does

- **Push to talk or hands-free.** Hold fn to talk and release to finish, or tap fn once to keep recording until you tap it again. Click the X on the indicator to throw a recording away.
- **Your keys.** Use fn, Del (forward delete), any right-hand modifier (Option, Command, Control, Shift), or record your own shortcuts such as ⌃⌥Space, F5 or Del (forward delete), as many as you like (Settings → General).
- **Quieter while you talk.** Other audio is turned down while recording and back up afterwards (on by default; adjustable or off in Settings → General).
- **Pill or notch.** Show recording in a small pill you can drag anywhere, or on a MacBook with a notch, have it drop down from the notch or open out from its sides (Settings → General).
- **History.** Press **Ctrl+V** to search everything you've dictated, copy or paste an old transcript, pin favourites, and read long ones in a side pane.
- **Transcribe files.** Drop audio or video files onto the history window (or use ⌘O) to transcribe recordings, lectures and voice memos of any length.
- **Nothing gets lost.** Audio is saved to disk while you talk, so a crash or power cut doesn't lose a recording; Hark picks up unfinished ones when it reopens. Failed transcripts can be retried.
- **Small on disk.** Audio is deleted after a day by default; the text is kept.
- **Cleanup.** Removes "um"s and "uh"s, fixes words it keeps getting wrong (Settings → Words), and expands spoken shortcuts into longer snippets.
- **Bluetooth-friendly.** If your headphones are the input, Hark records from the Mac's microphone instead, so your music or call audio doesn't drop to low quality.
- **Your choice of sounds** for start and stop, and launch at login.

Speech recognition uses [whisper.cpp](https://github.com/ggerganov/whisper.cpp) with the Whisper large-v3-turbo model, running locally.

## Install

You need a Mac on macOS 14 (Sonoma) or newer. Apple silicon is recommended. You'll need about 2 GB of free space.

1. Download this repository: click **Code → Download ZIP** on GitHub and unzip it. If you use git, clone it instead.
2. Open **Terminal**, type `cd ` (with a space), drag the unzipped `hark` folder onto the Terminal window, and press Return.
3. Run:

   ```bash
   ./install.sh
   ```

The script installs Apple's Command Line Tools, Homebrew, whisper.cpp and ffmpeg if you don't have them. It then downloads the 1.6 GB speech model, builds Hark into `~/Applications`, and opens it. It's safe to run again. If it stops to install the Command Line Tools, run it once more when that finishes.

### First launch

macOS will ask for two permissions. Hark needs both:

- **Microphone**, to hear you.
- **Accessibility**, to notice the fn key and paste text. Turn on Hark in System Settings → Privacy & Security → Accessibility.

If the fn key opens the emoji picker or starts Apple's dictation, set System Settings → Keyboard → "Press 🌐 key to" → **Do Nothing**. You can also use a different key, or add your own shortcut, in Settings → General.

Hark's Settings → Setup tab shows a checklist of anything still missing.

## Updating

Download the newest version and run `./install.sh` again. Your history and settings are kept. macOS may ask for Accessibility again after an update: turn Hark off and on in that list.

## Where your data lives

Everything stays in `~/Library/Application Support/Hark/` on your Mac: the transcript database, its daily backups, any audio still being kept, the speech model, and a log. Nothing is ever uploaded. To remove Hark completely, quit it, delete `~/Applications/Hark.app`, and delete that folder.

## Building by hand

```bash
swift build -c release   # compile
./build.sh --run         # bundle, sign, install to ~/Applications and open
```

`Hark --transcribe <file>` transcribes a file from the command line.

## License

MIT. See [LICENSE](LICENSE).
