#!/usr/bin/env bash
# Install / upgrade host-side dependencies for the toscanini service.
# Idempotent — safe to re-run. Runs as the unprivileged service user
# (no sudo); installs to $HOME.
#
# Run again whenever yt-dlp breaks (YouTube format changes are frequent).
set -euo pipefail

YTDLP_BIN="${YTDLP_BIN:-$HOME/.local/bin/yt-dlp}"
DENO_BIN="${DENO_BIN:-$HOME/.deno/bin/deno}"

say() { printf '[setup-host] %s\n' "$*"; }

# --- yt-dlp: always install the latest release, YouTube extraction breaks often.
# Standalone binary (PyInstaller bundle with its own Python), not pip: yt-dlp
# deprecated Python 3.10 (the host's python3), and once releases stop
# installing on it, `pip install --upgrade` would silently pin an old yt-dlp.
case "$(uname -m)" in
  x86_64)  YTDLP_ASSET="yt-dlp_linux" ;;
  aarch64) YTDLP_ASSET="yt-dlp_linux_aarch64" ;;
  *) say "ERROR: no yt-dlp standalone build for $(uname -m)" >&2; exit 1 ;;
esac

# Drop the old pip install first, so a later `pip uninstall` can't delete the
# binary that now lives at the same path.
if pip3 show yt-dlp >/dev/null 2>&1; then
  say "Removing pip-installed yt-dlp..."
  pip3 uninstall --yes --quiet yt-dlp
fi

say "Downloading yt-dlp ($YTDLP_ASSET, latest release)..."
mkdir -p "$(dirname "$YTDLP_BIN")"
YTDLP_TMP="$(mktemp "$(dirname "$YTDLP_BIN")/.yt-dlp.XXXXXX")"
trap 'rm -f "$YTDLP_TMP"' EXIT
curl -fsSL -o "$YTDLP_TMP" "https://github.com/yt-dlp/yt-dlp/releases/latest/download/$YTDLP_ASSET"
chmod +x "$YTDLP_TMP"

# Only replace the working binary with one that runs.
if ! "$YTDLP_TMP" --version >/dev/null 2>&1; then
  say "ERROR: downloaded yt-dlp does not run; keeping the current one" >&2
  exit 1
fi
mv -f "$YTDLP_TMP" "$YTDLP_BIN"
trap - EXIT

# --- deno: required JS runtime for yt-dlp 2026.06+ YouTube extraction
if [[ -x "$DENO_BIN" ]]; then
  say "deno already installed at $DENO_BIN, upgrading..."
  "$DENO_BIN" upgrade --quiet || say "WARNING: deno upgrade failed (keeping current)" >&2
else
  say "Installing deno..."
  curl -fsSL https://deno.land/install.sh | sh
fi

# --- ffmpeg: yt-dlp uses it for audio extraction / format conversion
if ! command -v ffmpeg >/dev/null 2>&1; then
  say "WARNING: ffmpeg not on PATH — yt-dlp may fail on some formats" >&2
fi

say "---"
say "yt-dlp: $("$YTDLP_BIN" --version)"
say "deno:   $("$DENO_BIN" --version | head -1)"
say "ffmpeg: $(command -v ffmpeg || echo 'NOT FOUND')"
say "Done."
