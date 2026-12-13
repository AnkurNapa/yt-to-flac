#!/bin/zsh
# Save the best audio of a YouTube link as FLAC in ~/Downloads, as Stacher does.
# Usage: yt2flac.sh [--playlist] [--mp3] <url>
#   --mp3 saves 320 kbps MP3 instead of FLAC (plays on anything; FLAC stays the default).
#   Prints each saved file path. With --playlist it saves every track into
#   ~/Downloads/<playlist title>/, skips private or removed videos and ends with "SKIPPED <n>".
# Env: YT2FLAC_DIR sets the save folder. YT2FLAC_FORMAT=mp3 is the same as --mp3. YT2FLAC_UI=1 prints @ITEM, @PROG, @POST and @DONE lines for the app.
setopt nullglob
playlist=0
fmt="${YT2FLAC_FORMAT:-flac}"
while [[ "$1" == --* ]]; do
  case "$1" in
    --playlist) playlist=1 ;;
    --mp3) fmt=mp3 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
case "$fmt" in
  flac) audio=(--audio-format flac) ;;
  mp3) audio=(--audio-format mp3 --audio-quality 320K) ;;
  *) echo "Unknown format: $fmt (use flac or mp3)" >&2; exit 2 ;;
esac
url="$1"
[[ "$url" == http*://* ]] || { echo "Not a link: $url" >&2; exit 2; }

# Stacher keeps the newest yt-dlp, ffmpeg and deno (YouTube needs a JS runtime); fall back to PATH.
S=~/.stacher
export PATH="$S:$HOME/.local/bin:$HOME/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
js=()
[[ -x $S/deno ]] && js=(--js-runtimes "deno:$S/deno")
dir="${YT2FLAC_DIR:-$HOME/Downloads}"
prog=(--print after_move:filepath)
[[ -t 2 ]] && prog+=(--progress) # progress bar only in a terminal, so the app sees clean errors
if [[ -n "$YT2FLAC_UI" ]]; then
  prog=(--newline --progress --color never
    --print $'video:@ITEM %(playlist_index)s\t%(playlist_count)s\t%(thumbnail)s\t%(playlist_title)s\t%(title)s'
    --progress-template 'download:@PROG %(progress._percent_str)s'
    --progress-template 'postprocess:@POST %(progress.postprocessor)s'
    --print 'after_move:@DONE %(filepath)s')
fi

if (( playlist )); then
  mode=(--yes-playlist --ignore-errors)
  out="%(playlist_title)s/%(playlist_index)s - %(title)s.%(ext)s"
else
  # --playlist-items 1: a channel or tab link would otherwise pull every video it lists.
  mode=(--no-playlist --playlist-items 1)
  out="%(title)s.%(ext)s"
fi

# Work in a temp folder; only finished files move into $dir, so a cancel leaves nothing half-written.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'rm -rf "$tmp"; exit 143' TERM INT

# --force-overwrites: a repeat download replaces the file; otherwise yt-dlp embeds a second cover.
# ponytail: files are named by title like Stacher, so two different videos with one title share a name.
# bestaudio takes YouTube's top stream (Opus about 160 kbps); FLAC keeps it bit for bit, no further loss.
# MP3 at 320 kbps is the top MP3 rate: the most a lossy copy of that stream can keep, not more than the source.
grab() {
  yt-dlp "${mode[@]}" -f "bestaudio/best" -x "${audio[@]}" --force-overwrites \
    --embed-metadata --embed-thumbnail --convert-thumbnails jpg \
    "${js[@]}" -P "$dir" -P "temp:$tmp" -o "$out" \
    --no-simulate --quiet --no-warnings "${prog[@]}" \
    -- "$url"
}

# The app reads every line live and counts errors itself.
(( playlist )) && [[ -z "$YT2FLAC_UI" ]] || { grab; exit; }

# Playlist: one dead video must not fail the lot. Count errors, succeed if anything saved.
errs=$(mktemp)
saved=$(grab 2> >(tee "$errs" >&2))
rc=$?
sleep 0.2 # let tee finish writing
skipped=$(grep -c '^ERROR' "$errs")
rm -f "$errs"
[[ -n "$saved" ]] || { echo "Nothing could be saved from this playlist." >&2; exit $(( rc ? rc : 1 )); }
print -r -- "$saved"
print "SKIPPED $skipped"
