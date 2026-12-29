# meetingteam

A macOS menu-bar app that detects a meeting, records mic and system audio and the shared screen,
transcribes on your Mac (Whisper) and writes a summary with Claude. Data: `~/Library/Application Support/meetingteam`, notes in
`~/Documents/MeetingTeam`, log `~/Library/Logs/meetingteam.log`.

Needs an Apple Silicon Mac, macOS 15 or later, [Homebrew](https://brew.sh) and the Command Line Tools
(`xcode-select --install`). Recording people may need their consent where you live: ask first.

## Install
    brew tap tbelbek/meetingteam
    brew trust --formula tbelbek/meetingteam/meetingteam
    brew install meetingteam                # prebuilt, nothing is compiled
    meetingteam-setup                       # puts the app in ~/Applications, starts it
    brew services start meetingteam         # local speech engine (first start downloads ~0.5 GB)

A window opens with what is still missing: permissions (Microphone, Screen & System Audio, Accessibility, Calendar,
Notifications), the speech engine and the meeting language. Afterwards the app lives in the menu bar; if you can't see
its icon (a full menu bar hides it), open the app again and the window comes back.

`meetingteam-setup` also installs Claude Code if it is missing, signs you in, and marks your home folder as
trusted in Claude Code (`~/.claude.json`), so background sessions don't stop on the trust question.

Upgrade: `brew update && brew upgrade meetingteam && meetingteam-setup`
Coming from 0.2.2 or older, macOS asks for the permissions once more (the app's signature changed); after that they stay.

The app alone is also on the [releases page](https://github.com/tbelbek/homebrew-meetingteam/releases). It is not notarized by
Apple: after a browser download, allow its first start in System Settings › Privacy & Security › Open Anyway. Without the
Homebrew install there is no speech engine, so no transcripts.

## Meeting language
Menu › Meeting language: English (default) or Türkçe. Recordings and transcripts then run in that language
only, and the summary is written in it. Every meeting keeps the language it was recorded in; changing it
during a meeting changes that meeting too. The first time you pick Türkçe its speech model is downloaded
(~1.6 GB); until it is ready, meetings stay in the old language. The app itself, live cards and ledger items are in English.

## Names and technical terms
Add words the transcript gets wrong in the app's window ("Words it should know"). They help recognition, they don't
guarantee it. Common SAP terms are built in for Turkish meetings.

## Screenshots
The live panel asks macOS to stay out of screenshots and screen shares. Turn that off in the app's window.

## What leaves your Mac
- Audio: nothing, unless you turn on ElevenLabs (below).
- The transcript, the text read from the shared screen, the meeting title and attendee names go to Claude, on your own account, for the summary and the background work (ledger, prep,
  topics; menu: "Background Claude work"). Live assistant cards are off by default (menu: "Live assistant cards").
- Audio is deleted after 7 days; transcripts, notes and shared-screen images stay.

## Optional: ElevenLabs transcription
Both steps are needed; audio is then sent to ElevenLabs:

    echo 'ELEVENLABS_API_KEY=...' >> ~/Library/Application\ Support/meetingteam/secrets.env
    chmod 600 ~/Library/Application\ Support/meetingteam/secrets.env
    defaults write com.eliq.meetingteam scribeUpload -bool true

## Development
`scripts/install.sh` installs from a checkout; `swift build && .build/debug/meetingteam --selftest` runs the checks.
Hotkeys: ⌃⌥⌘ + M (ask), B (bookmark), P (pause), H (past meetings), Y (in-person meeting).

Release (needs the release key): version in `Resources/Info.plist` and `RELEASE_NOTES.md`, commit, `git tag vX.Y.Z`, push only the tag,
`scripts/release.sh vX.Y.Z`, wait for the smoke workflow, then `tag:`, `version`, the app's `url` and `sha256` in
`Formula/meetingteam.rb`, commit, push main. Never replace a published zip: its checksum is in the formula.
