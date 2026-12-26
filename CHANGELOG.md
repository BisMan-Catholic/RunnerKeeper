# Changelog

All notable changes to Runner Keeper are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [0.3.0] - 2026-12-26

### Added
- A desktop widget, in small, medium and large sizes, showing each runner's
  state and, for a runner that's running a job, the job's name and how long
  it has been running. It works for runners on the Mac, in VMs and in
  OrbStack, with no GitHub token. Runner Keeper has to be running to keep it
  up to date.
- Each runner's menu shows the job it's running and when it started.

## [0.2.0] - 2026-12-25

### Added
- Settings shows the version you're running.
- Automatic updates with Sparkle: Runner Keeper checks GitHub once a day for a
  new version and offers to install it. Check for Updates is in the menu and
  Settings, and Settings can turn the daily check off. Version 0.1.x can't
  update itself, so install 0.2.0 by hand once.

## [0.1.1] - 2026-12-24

### Fixed
- Install Runner checks whether the name is taken before it downloads or
  registers anything: by another runner on this Mac, by a runner on GitHub,
  or by an earlier install whose service didn't finish. It then offers to
  replace the other runner, or to finish that install, instead of stopping
  halfway.
- A runner Runner Keeper registered whose service didn't install now shows
  in the menu, with Install as Service.

## [0.1.0] - 2026-12-24

First release.

### Added
- A menu bar app that finds the Mac's GitHub Actions runner services and
  checks them every 30 seconds.
- Loads, starts or restarts a runner whose service stopped, or whose runner
  process isn't running, waiting longer between tries and pausing after six
  restarts in an hour.
- With a GitHub token, restarts a runner that's running but has shown as
  offline on GitHub for three minutes. Never restarts a runner during a job.
- Keep Mac Awake, and warnings about automatic login, FileVault and starting
  up after a power failure.
- Notifications when a runner goes offline, is restarted, comes back or needs
  attention.
- Install Runner, which downloads the official runner for the Mac's chip,
  checks its SHA-256, registers it and installs its service, and Remove
  Runner for runners it installed.
- Install a Linux runner in a new OrbStack machine, keep it running (starting
  OrbStack, the machine or the runner's service when one stops), and remove it
  with its machine.
- Install a macOS runner in a new Tart VM on Apple silicon, with the VM on the
  runners' drive, keep the VM and the runner's service running, and remove it
  with its VM.
- Choose where new runners go, such as an external drive. Each runner keeps
  its temporary files in its own folder, and the menu warns when a drive is
  nearly full or a runner's drive isn't connected.
- Runner folders added by hand, with Install as Service.
- Launch at Login.
- Runs on Macs with Apple silicon or an Intel processor, on macOS 26 or later.

[0.3.0]: https://github.com/BisMan-Catholic/RunnerKeeper/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/BisMan-Catholic/RunnerKeeper/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/BisMan-Catholic/RunnerKeeper/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/BisMan-Catholic/RunnerKeeper/releases/tag/v0.1.0
