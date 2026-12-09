#!/bin/bash
# One-step setup for Hark: installs what it needs, downloads the speech model, builds and opens the app.
# Safe to run again; it skips anything that's already done.
set -euo pipefail
cd "$(dirname "$0")"

say() { printf '\n\033[1m%s\033[0m\n' "$1"; }

if [[ "$(uname)" != "Darwin" ]]; then echo "Hark only runs on macOS."; exit 1; fi
major=$(sw_vers -productVersion | cut -d. -f1)
if (( major < 14 )); then echo "Hark needs macOS 14 (Sonoma) or newer."; exit 1; fi

# 1. Apple's Command Line Tools (the Swift compiler).
if ! xcode-select -p >/dev/null 2>&1 || ! command -v swift >/dev/null 2>&1; then
  say "Installing Apple's Command Line Tools…"
  xcode-select --install || true
  echo "A window has opened. Click Install, wait for it to finish, then run ./install.sh again."
  exit 0
fi

# 2. Homebrew.
if ! command -v brew >/dev/null 2>&1; then
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [[ -x $b ]] && eval "$($b shellenv)"; done
fi
if ! command -v brew >/dev/null 2>&1; then
  say "Installing Homebrew (it will ask for your Mac password)…"
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [[ -x $b ]] && eval "$($b shellenv)"; done
fi

# 3. whisper.cpp (speech recognition) and ffmpeg (reading audio/video files).
say "Installing whisper.cpp and ffmpeg…"
for pkg in whisper-cpp ffmpeg; do
  brew list --formula "$pkg" >/dev/null 2>&1 || brew install "$pkg"
done

# 4. The speech model (about 1.6 GB, downloaded once).
MODELS="$HOME/Library/Application Support/Hark/models"
MODEL="$MODELS/ggml-large-v3-turbo.bin"
mkdir -p "$MODELS"
if [[ ! -s "$MODEL" ]]; then
  say "Downloading the speech model (1.6 GB)…"
  curl -fL --progress-bar -C - -o "$MODEL.part" \
    "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin"
  mv "$MODEL.part" "$MODEL"
fi

# 5. Build, install to ~/Applications and open.
say "Building Hark…"
./build.sh --run

say "Done. Hark is in your menu bar."
echo "macOS will ask for Microphone and Accessibility access. Allow both,"
echo "then hold fn (the Globe key) and talk. Ctrl+V opens your history."
