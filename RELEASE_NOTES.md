**The app now comes prebuilt.** Installing or upgrading no longer compiles anything, and nothing asks for your keychain password.

- Deleting a meeting no longer freezes the app while a long transcript is being made. It also removes the notes made from that meeting, and it finishes after a restart if you quit in between.
- `meetingteam-setup` refuses to replace the app while a meeting is being recorded.

**Upgrading from 0.2.2 or older:** macOS asks for the permissions once more, because the app's signature changed. Later upgrades keep them.

    brew update && brew upgrade meetingteam && meetingteam-setup

Homebrew is the recommended way: it also installs the local speech engine, without which there are no transcripts.
The zip below is the app alone. It is not notarized by Apple, so after a browser download macOS blocks the first start:
open System Settings › Privacy & Security and click "Open Anyway".
