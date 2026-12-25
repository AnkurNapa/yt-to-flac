# YT to FLAC

A small Mac app. Paste a YouTube link, get a FLAC file for your portable music player, or a 320 kbps MP3 when a player needs one.

![The YT to FLAC window](docs/screenshot.png)

I was using [Stacher](https://stacher.io), a general video downloader, for exactly one job: turning a YouTube link into a FLAC I could copy onto my portable player. This app does that job and nothing else.

## What it does

- Paste a link and press Download. When you switch to the app, it picks up a YouTube link from the clipboard, so usually you only need to press Return.
- It takes the best audio stream YouTube offers and saves it as FLAC, tagged with title, artist and date, with the thumbnail as cover art.
- A FLAC | MP3 320 switch beside the save folder picks the format. The app remembers it. MP3 is saved at 320 kbps, the top MP3 rate, with the same tags and cover.
- Files go to `~/Downloads` unless you pick another folder with Change in the window. The app remembers your choice.
- Playlists save into their own folder, numbered so they play in order. For a video that sits inside a playlist, you choose: this video or the whole list. YouTube Mixes never end, so for those only the current video is saved.
- Downloads run one at a time from a queue. Each row shows live progress and lets you cancel or try again.
- A cancelled download leaves nothing behind. The work happens in a temp folder and only finished files move into yours.
- Files are named by video title. Downloading the same video again replaces its file. Two different videos with the same title also share a name, so the newer one replaces the older.

## Snowsky Echo Mini

The app also looks after a Snowsky Echo Mini music player, a little like iTunes did for an iPod. Click Manage Player... to open its window. A sidebar lists the songs by folder, artist and album, then the playlists and the firmware page. Songs sit in a table you can sort and search, with a now playing bar below.

- **Copy new downloads to the player.** With the music card plugged in, pick a folder on the Echo Mini row ("Also copy to 05 Pop", say). Each finished download is copied there and put at the top of a playlist named Recently Added, if the card has one in its Playlists folder. Playlist downloads keep their own subfolder.
- **Drag songs in.** Drop music files or folders on a folder in the sidebar. An album folder keeps its name and its disc folders. Drop songs on All Songs, Artists, Albums or a playlist and the app asks which folder to use. A bar shows the song being copied, its folder and the percentage done, with a button to stop. Each song joins the list as soon as it is on the card. Songs copied in Finder show up by themselves too. A different song with the same name is kept beside the first as "Song 2".
- **Browse.** Songs are listed by folder, artist or album, with length, date added, kind and size. All Songs also shows a storage bar (music, other files, free). Songs lying outside any folder are under Loose Songs. Click a column header to sort.
- **Play on the Mac.** Double-click a song. The now playing bar has the cover, shuffle, repeat, Up Next and volume. The keyboard's media keys and Control Centre work too.
- **Organise.** Make folders with the + next to Folders. Right-click songs to play them next, add them to a playlist, move them to another folder, rename them, show them in Finder or delete them. Playlists follow a song that is moved or renamed. Deleting a song takes it out of every playlist.
- **Playlists.** The Playlists section lists the M3U files in the card's Playlists folder. The + makes a new one. Drag songs onto a playlist to add them, drag rows inside it to change the order, or right-click its name to rename or delete it. Songs a playlist names but the card no longer holds are marked "Not on the card".
- **Clean and Eject.** macOS leaves hidden ._ files on the card. The player shows them as broken songs. They can also block a firmware update. This button removes them, then ejects the card.
- **Install firmware.** Take the SD card out and connect the player. On the Firmware tab, Download Newest reads FiiO's firmware page, downloads the latest zip into `~/Downloads` and unzips it. You can also choose an IMG file you already have. The app checks the file matches the player (HIFIECxx.IMG for 8 GB, MINIVxx.IMG for 512 MB), copies it, cleans and ejects. Then switch the player off and on and it updates itself.

The card is found at `/Volumes/Untitled`, the name the Echo Mini card gets by default. If yours has another name, choose it in the Echo Mini window. Battery charge and battery health are not shown: the player does not report them over USB, so check them on the player's screen.

## A word on quality

YouTube's best audio is Opus at about 160 kbps. FLAC stores that exactly, with no second round of loss, but it cannot put back what YouTube already threw away. The file reports 24-bit because that is what the decoder writes out. There is no extra detail in those bits.

MP3 at 320 kbps is a second lossy copy of that same stream. It plays on anything, but it cannot sound better than the source. Pick FLAC unless your player needs MP3.

If you want true lossless, buy the track as a FLAC download from Bandcamp or Qobuz. Every tool that turns YouTube into FLAC hits the same ceiling, Stacher included.

## Install

You need macOS 14 or later, plus three command line tools: yt-dlp does the download, ffmpeg does the conversion and deno is the JavaScript runtime yt-dlp needs for YouTube.

If Stacher is installed, the app uses Stacher's own copies of these tools from `~/.stacher` and you can skip this step. Otherwise:

```
brew install yt-dlp ffmpeg deno
```

### Download a release

Releases carry a zipped app for Apple silicon Macs. On an Intel Mac, build from source instead.

Unzip it and move it to Applications. It is signed ad hoc, not notarised, so macOS blocks it on first launch. Clear the quarantine flag once:

```
xattr -dr com.apple.quarantine "/Applications/YT to FLAC.app"
```

### Or build from source

This needs Apple's Command Line Tools (`xcode-select --install`). Full Xcode is not required.

```
git clone https://github.com/AnkurNapa/yt-to-flac.git
cd yt-to-flac
./build.sh
```

That puts `YT to FLAC.app` in `/Applications`. Run `APP_DIR=~/Applications ./build.sh` to install it somewhere else.

## Command line

The app is a window over one script. From the cloned folder you can run it on its own:

```
./yt2flac.sh "https://www.youtube.com/watch?v=..."
./yt2flac.sh --playlist "https://www.youtube.com/playlist?list=..."
./yt2flac.sh --mp3 "https://www.youtube.com/watch?v=..."
```

With a release install, the script is at `/Applications/YT to FLAC.app/Contents/Resources/yt2flac.sh`. Set `YT2FLAC_DIR` to save somewhere other than `~/Downloads`, or `YT2FLAC_FORMAT=mp3` in place of `--mp3`.

## When downloads start failing

YouTube changes things now and then. Update yt-dlp before anything else. With Homebrew that is `brew upgrade yt-dlp`. If Stacher is installed, the app runs Stacher's copy, so update it from inside Stacher.

## How it is put together

| File | Job |
|---|---|
| `yt2flac.sh` | The actual work: yt-dlp with `-x --audio-format flac` (or `mp3 --audio-quality 320K`) `--embed-metadata --embed-thumbnail` |
| `main.swift` | The SwiftUI window and queue. It runs the script and reads its progress lines |
| `player.swift` | The Echo Mini card: copying to it, playlist files, delete, firmware, clean and eject |
| `playlists.swift` | Playlist changes and the Mac player for songs on the card |
| `playerview.swift` | The Echo Mini window: sidebar, song table, playlists, firmware, now playing bar |
| `icon.swift` | Draws the app icon at build time |
| `build.sh` | Compiles, runs a self test, signs the app ad hoc and swaps it in only if every step worked |

## Use it fairly

Only download what you have the right to keep. Your own uploads count. So does Creative Commons or public domain work, along with anything the rights holder lets you save. YouTube's terms restrict downloading. This tool does not break DRM and does not touch paid streaming services.

## Licence

MIT, see [LICENSE](LICENSE). The tools it calls carry their own licences.
