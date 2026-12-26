<p align="center">
  <img src="Design/AppIcon.png" width="128" alt="Runner Keeper icon">
</p>

<h1 align="center">Runner Keeper</h1>

<p align="center"><b>Keeps your Mac's GitHub Actions self-hosted runners online.</b></p>

<p align="center">
  <a href="https://github.com/BisMan-Catholic/RunnerKeeper/actions/workflows/build.yml"><img src="https://github.com/BisMan-Catholic/RunnerKeeper/actions/workflows/build.yml/badge.svg" alt="Build"></a>
  <a href="https://github.com/BisMan-Catholic/RunnerKeeper/actions/workflows/validate.yml"><img src="https://github.com/BisMan-Catholic/RunnerKeeper/actions/workflows/validate.yml/badge.svg" alt="Validate"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-blue" alt="macOS 26+">
  <img src="https://img.shields.io/badge/price-free-brightgreen" alt="Free">
  <img src="https://img.shields.io/badge/data%20collected-none-brightgreen" alt="Data Not Collected">
</p>

---

A menu bar app for a Mac that runs GitHub Actions jobs. It finds the runners
installed as a service on the Mac, checks on them every 30 seconds, and starts
again any that stopped, so queued jobs don't sit waiting for someone to notice.
It's free, with no accounts, ads or tracking.

## Features

### Finds every runner on the Mac
Runners installed with the runner's own `./svc.sh install` show up by
themselves, as many as the Mac has. A runner folder that isn't a service yet
can be added by hand, and installed as a service from the menu.

### Starts runners that stop
The runner's service gives up for good in some cases: after ten connection
failures in a row (a long network outage, or the Mac asleep), when another
copy of the runner was connected, or after some errors. macOS doesn't start it
again until the next login. Runner Keeper loads, starts or restarts the
runner's service, and says why it stopped. It waits longer between each try,
and pauses after six restarts in an hour so a broken runner doesn't restart
forever.

### Installs runners
**Install Runner…** downloads the latest official runner for the Mac's chip,
checks it against the SHA-256 in GitHub's release notes, registers it with your
organization or repository, and installs it as a service, in its own folder.
Pick its name, extra labels and runner group. If another runner already has
that name, on this Mac or on GitHub, it asks before replacing it, and it can
finish an earlier install whose service didn't go in. **Remove Runner…** undoes it: it
removes the service and the registration on GitHub, and moves the folder to the
Trash.

### Keeps runners off the startup disk
In **Settings…**, choose where new runners go, such as a folder on an external
drive (`~/Library/RunnerKeeper/Runners` until you do). A runner's work folder
holds its checkouts and, with the organization's build workflows, Xcode's build
files and archives. Runner Keeper also sends each runner's temporary files to a
folder inside it, through the runner's `.env` file, and offers the same for
runners you installed yourself. Simulators and Xcode itself stay on the startup
disk. The menu warns when the startup disk or a runners' drive has less than
15 GB free, and when a runner's drive isn't connected.

### Runs Linux runners in OrbStack
If OrbStack is installed, **Install Runner…** can also make a new Ubuntu
machine in OrbStack for a runner and install the Linux runner in it as a
service, so its jobs stay out of the Mac and away from other runners. Runner
Keeper watches it like any other runner: it starts OrbStack, the machine or the
runner's service when one stops. **Remove Runner and Its Machine…** removes the
registration and deletes the machine. OrbStack is free for personal use; check
its license for other use.

### Runs macOS runners in VMs
On a Mac with Apple silicon and [Tart](https://tart.run) installed, **Install
Runner…** can also make a new macOS VM for a runner, from a Cirrus Labs image
with Xcode, and install the runner in it as a service. Its jobs then keep
nothing on the Mac itself, and each VM starts clean of other runners' files.
The VM goes in a `.tart` folder inside the runners folder, so it's on the same
drive as your runners; an image with Xcode needs about 60 GB or more. Runner
Keeper keeps each VM running with a LaunchAgent of its own, starts the runner's
service inside it when it stops, and **Remove Runner and Its VM…** removes the
registration and deletes the VM. macOS runs at most two VMs at a time, and
each takes 8 GB of memory. Tart is a separate download with its own license;
check that its terms fit your use.

### Checks with GitHub
With a GitHub token, it also asks GitHub whether each runner is online, and
restarts one that's running on the Mac but has shown as offline on GitHub for
three minutes, such as a runner stuck after the Mac woke. It never restarts a
runner while it's running a job.

### Keeps the Mac ready
- **Keep Mac Awake** stops the Mac from sleeping when idle (the display can
  still sleep).
- The menu warns when automatic login is off or FileVault is on (runner
  services only run while someone is logged in), and when the Mac won't start
  up by itself after a power failure, and opens the right System Settings.
- After the Mac wakes or its network comes back, it gives runners two minutes
  to reconnect before judging them.

### Says what happened
Notifications when a runner goes offline, is restarted, comes back, or needs
you (for example when GitHub deleted its registration and it has to be
configured again). Each runner's menu shows its state, where it's registered,
the last restart and any error, with its service log and diagnostics a click
away.

### Shows what's running on your desktop
A desktop widget lists each runner with its state, and for a runner that's
running a job, the job's name and how long it has been running. The job comes
from the runner's own log, so it needs no GitHub token and works for runners
on the Mac, in VMs and in OrbStack. The small size shows two runners, medium
three and large seven, with the ones running a job first. To add it, Control-click
the desktop, choose **Edit Widgets…** and search for Runner Keeper. Runner
Keeper writes the widget's status after every check, so keep it running.

### Updates itself
Runner Keeper checks GitHub once a day for a new version and offers to install
it, using [Sparkle](https://sparkle-project.org). **Settings…** shows the
version you're running, with **Check for Updates…** and a switch for the daily
check. Versions before 0.2.0 can't update themselves, so download 0.2.0 once
by hand.

## Getting started

1. Open Runner Keeper and turn on **Launch at Login** in its menu.
2. In **Settings…**, add a GitHub token. Use a fine-grained token with the
   organization permission **Self-hosted runners**: **Read** lets Runner
   Keeper check GitHub, and **Read and write** also lets it install and remove
   runners. For a repository's runners, use **Administration** instead.
3. Choose **Install Runner…**, on this Mac, in a new OrbStack Linux
   machine or in a new macOS VM, or keep runners you installed yourself with
   `./svc.sh install && ./svc.sh start`: Runner Keeper finds those too.
4. Fix anything the menu warns about, such as turning on automatic login.

To stop a runner yourself, use **Stop and Leave Stopped** in its menu, or turn
off **Keep Running**. If you stop it with `./svc.sh stop`, Runner Keeper starts
it again.

## Privacy

Runner Keeper doesn't collect anything. It reads the runners' files and logs
on your Mac and controls their services there. If you add a GitHub token, it's
kept in your keychain and only sent to GitHub, to read your runners' status.
To check for updates it reads the latest release's `appcast.xml` from GitHub.
There are no analytics, ads or tracking SDKs. Read the full
[privacy policy](PRIVACY.md).

## Requirements

- A Mac with Apple silicon or an Intel processor, and macOS 26 or later
- GitHub Actions runners installed as services with `svc.sh`

## Support

Found a bug or have an idea? [Open an issue](https://github.com/BisMan-Catholic/RunnerKeeper/issues).

---

## Development

Runner Keeper is a SwiftUI menu bar app. The Xcode project is generated by
[XcodeGen](https://github.com/yonaskolb/XcodeGen) from `project.yml`.

```sh
brew install xcodegen
cp Config/Local.xcconfig.example Config/Local.xcconfig   # then add your Team ID
xcodegen
open RunnerKeeper.xcodeproj
```

The logic that doesn't need AppKit (reading runner files, parsing `launchctl`
and log output, deciding when to restart) is in the `RunnerKeeperCore` Swift
package, which tests on Linux and macOS:

```sh
swift test --package-path Packages/RunnerKeeperCore
```

| Folder | What's in it |
|---|---|
| `App/` | The menu bar app: the monitor, launchctl and process helpers, menu and Settings |
| `Packages/RunnerKeeperCore/` | Parsing and the restart rules, with their tests |
| `Resources/` | The asset catalog and the privacy manifest |
| `Config/` | `Base.xcconfig` and the example `Local.xcconfig` |
| `Design/` | The app icon and the script that draws it |

### Releases

Runner Keeper isn't sandboxed, since it runs `launchctl`, so it can't be on
the Mac App Store. It ships as a signed, notarized zip attached to the GitHub
release.

1. Push the release commit (with `MARKETING_VERSION` and its CHANGELOG
   section) to main. **Draft release** makes or refreshes the draft.
2. Run **Developer ID release** from the Actions tab. It builds main, signs
   and notarizes the app, and attaches `Runner-Keeper-<version>.zip` and
   Sparkle's `appcast.xml` to the draft. It stops before building if a secret
   is missing.
3. Check the draft has both, then publish it. Publishing is what offers the
   update to installed copies, since they read `appcast.xml` from the latest
   release. If a release is published without them, the workflow runs again
   and attaches them.

It needs the organization's `APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID`
and `ASC_KEY_P8` secrets, and a Developer ID Application certificate with its
private key, from either of these pairs:

- `DEVELOPER_ID_CERTIFICATE_P12` and `DEVELOPER_ID_CERTIFICATE_PASSWORD`, if
  set (the base64 of the exported .p12, and its password).
- Otherwise the organization's `SIGNING_CERTIFICATES_P12` and
  `SIGNING_CERTIFICATES_PASSWORD`. To use these, export one .p12 with both
  the Apple Development and the Developer ID Application certificates, so the
  App Store builds keep working.

The workflow stops before building if the .p12 has no Developer ID
Application certificate for the team.

It also needs `SPARKLE_PRIVATE_KEY`, the private half of the update signing
key whose public half is `SUPublicEDKey` in `Config/App-Info.plist`. Back that
key up: if it's lost, installed copies can't verify new versions, and everyone
has to download the next one by hand.

## License

© 2026 BisMan Catholic. All rights reserved.
