# Runner Keeper Privacy Policy

_Last updated: December 2026_

Runner Keeper doesn't collect, store or share any of your data with the developer or with third parties.

**Where your data lives.** Everything stays on your Mac. Runner Keeper's settings are in its own preferences, and a GitHub token, if you add one, is in your login keychain.

**What the app accesses.**
- **Runner folders and logs**, to read each runner's configuration and why it last stopped.
- **The runners' launchd services**, through `launchctl`, to see whether they're running and to start them again.
- **Running processes**, to see whether each runner's process is running.
- **Drives**, to show how much space is free where runners live, and to read and install runners on an external drive if you pick one.
- **OrbStack**, only for runners you install in OrbStack: Runner Keeper uses OrbStack's `orbctl` to create, start, check and delete those machines, and reads the runner's files and service log inside them.
- **Tart**, only for runners you install in a macOS VM: Runner Keeper uses Tart's `tart` command to download the VM image you choose, create, start, check and delete those VMs, and to read the runner's files and service log inside them. It adds a LaunchAgent for each of those VMs to keep it running.
- **Desktop widget**: after every check Runner Keeper writes each runner's name, state and current job to a file in its App Group folder on your Mac, which only its own widget reads. Nothing leaves your Mac.
- **Updates**: once a day (unless you turn it off in Settings) Runner Keeper downloads the latest release's `appcast.xml` from GitHub to see whether there's a new version, using Sparkle. It sends no information about you or your Mac beyond what any download sends.
- **Power and login settings**, read with `pmset` and `fdesetup` and from the login window's settings, to warn about settings that keep runners from coming back.
- **GitHub**, only if you add a token: Runner Keeper sends the token to GitHub's API to read your runners' status, and, when you install or remove a runner, to get the one-time token that registers or removes it. When you install a runner, it downloads the runner from GitHub's own releases. Nothing else is sent.

**No tracking.** There are no analytics, ads, tracking or third-party SDKs.

**Deleting your data.** Remove the token in Runner Keeper's Settings, then delete the app.

**Contact.** Open an issue at https://github.com/BisMan-Catholic/RunnerKeeper/issues.
