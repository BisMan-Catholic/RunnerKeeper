# Runner Keeper: notes for Claude and other coding agents

A macOS menu bar app that keeps a Mac's GitHub Actions self-hosted runners
online: it finds their launchd services, checks them on a timer and after
wake, and loads, starts or restarts the ones that stopped. It ships as a
Developer ID app attached to GitHub Releases, not through the App Store.
Built with XcodeGen. Read this before changing anything.

## Layout

- `project.yml`: the XcodeGen spec. One scheme, `RunnerKeeper`. The
  `.xcodeproj` is generated and not committed.
- `App/`: the app. `RunnerMonitor` runs the checks and acts on them;
  `System.swift` wraps `launchctl`, `libproc`, `pmset`/`fdesetup` and the
  runner's files; `GitHub.swift` has the API client and the keychain token;
  `RunnerInstaller` and `InstallRunnerView` install and remove runners, on the
  Mac, in OrbStack or in a Tart VM; `OrbStackControl.swift` runs `orbctl` and
  `TartControl.swift` runs `tart` and each VM's LaunchAgent; `WidgetStatus`
  writes each check's results for the widget.
- `Widget/`: the desktop widget (`RunnerKeeperWidget` app extension). It's
  sandboxed, so it can't look at runners itself: it reads the
  `WidgetSnapshot` the app writes to their shared App Group container.
- `Packages/RunnerKeeperCore/`: everything that needs no AppKit (service
  plists, `.runner`, `launchctl print`, the service log, `pmset`, GitHub's
  runner list, `RunnerWatchdog`, the restart rules, and `WidgetSnapshot`,
  what the widget shows). Its tests run on
  Linux and macOS through `build.yml`'s `swift-packages`.
- `Resources/`: the asset catalog and `PrivacyInfo.xcprivacy`.
- `Config/`: `Base.xcconfig`, `Local.xcconfig.example`, the Info.plists and
  the entitlements of the app and the widget.
- `Design/make-icon.py` draws the icon into the asset catalog and
  `Design/AppIcon.png`.
- `README.md` is user documentation; `CHANGELOG.md` the release history;
  `PRIVACY.md` the privacy policy.

## Identifiers

Bundle ID `com.bismanautomations.runnerkeeper`; the widget's is
`com.bismanautomations.runnerkeeper.widget`. Their App Group is
`$(DEVELOPMENT_TEAM).com.bismanautomations.runnerkeeper` (`APP_GROUP_ID`):
macOS apps outside the App Store use Team ID prefixed groups, which need no
provisioning profile. Both Info.plists carry it as `RunnerKeeperAppGroup`,
which `WidgetSnapshot.fileURL()` reads. The keychain item for the
GitHub token uses the service `com.bismanautomations.runnerkeeper.github`.
The Team ID goes in the git-ignored `Config/Local.xcconfig`
(`DEVELOPMENT_TEAM = ...`), never in `project.yml`; CI passes it from the
`APPLE_TEAM_ID` secret.

## Checks

The shared checks below, plus the package tests:

```
swift test --package-path Packages/RunnerKeeperCore
xcodebuild build -project RunnerKeeper.xcodeproj -scheme RunnerKeeper \
  -destination 'generic/platform=macOS' CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO
```

## How runners stop, and what Runner Keeper does

- `svc.sh install` writes `~/Library/LaunchAgents/actions.runner.<scope>.<name>.plist`
  with `RunAtLoad` and no `KeepAlive`, and `.service` in the runner folder. The
  job runs `runsvc.sh`, which runs `bin/RunnerService.js`, which runs
  `bin/Runner.Listener` and restarts it 5 seconds after most exits.
- `RunnerService.js` stops for good on listener exit code 0, 1 or 5 (session
  conflict), or after 10 retryable failures in a row (code 2, or 3 and 4 while
  updating). The job then exits, and launchd won't start it until the next
  login. It logs `Runner listener exited with error code N` to the service's
  stdout log, which `ServiceLogSummary` reads.
- A LaunchAgent runs only in a logged-in session, so the Mac needs automatic
  login (and FileVault off) to bring runners back after a restart.
- `RunnerWatchdog` turns one check into a health and an action: `load`
  (`launchctl bootstrap gui/<uid>`), `start` (`kickstart`) or `restart`
  (`kickstart -k`). Grace periods, backoff and the hourly limit are in
  `WatchdogSettings`. It never acts while `Runner.Worker` is running.
- LaunchDaemons (`/Library/LaunchDaemons/actions.runner.*`) are shown, but only
  restarted from the menu, with the administrator password.
- Runners the person stopped from the menu, or turned off Keep Running for,
  are in `AppSettings.leftAlone` and shown as Stopped.

## Conventions

- Not sandboxed (`ENABLE_APP_SANDBOX: NO`): the App Sandbox doesn't allow
  `launchctl` on other jobs or reading runner folders. That's why there's no
  TestFlight or App Store workflow, and `developer-id-release.yml` is
  repo-specific. It's run by hand before publishing and attaches the
  notarized zip to the draft, so a release is never public without it; on
  publish it only builds if the zip is missing.
- macOS 26 is the deployment target, not 27, so Runner Keeper runs on Intel
  runner Macs too: macOS 27 doesn't run on Intel. Release builds are universal
  (arm64 and x86_64), and `developer-id-release.yml` checks both are in the
  app. Ask Donavan before raising the target.
- Nothing in the app may assume Apple silicon: no arm64-only code paths, and
  anything that downloads a runner picks the build for the Mac's own chip.
- Runner Keeper never edits a runner's plist or configuration. It installs a
  service only with the runner's own `svc.sh`, when the person asks. The one
  file it writes in a runner's folder is `.env`, to set `TMPDIR` to `_tmp` in
  that folder: always for runners it installs, and for others only from the
  menu.
- Install Runner puts each runner in `<AppSettings.runnersFolder>/<name>`
  (default `~/Library/RunnerKeeper/Runners`; the person can pick a folder on an
  external drive; no spaces, since some build scripts break on them). The
  folders it installed are in `AppSettings.installedRoots`. It installs only a
  download whose SHA-256 matches the `<!-- BEGIN SHA <platform> -->` line in
  the release notes, served from `github.com/actions/runner/releases`. It never
  passes `--replace`, so it can't take over another runner's registration.
- Remove Runner is offered only for runners in `installedRoots`, and asks first.
- A runner whose folder is missing (usually an external drive that isn't
  connected yet) needs attention and isn't restarted. The menu warns below
  15 GB free (`DiskSpace.warningBytes`) on the startup disk and each runners'
  drive. `NSRemovableVolumesUsageDescription` is in `Config/App-Info.plist`.
- Updates: Sparkle (`AppUpdater`), feed at the latest release's
  `appcast.xml` (`SUFeedURL` in `Config/App-Info.plist`), signed with the key
  whose public half is `SUPublicEDKey` there and whose private half is the
  `SPARKLE_PRIVATE_KEY` secret. Debug builds don't start the updater.
  `developer-id-release.yml` re-signs Sparkle's helpers with
  `Scripts/sign-app.sh`, then writes `appcast.xml` with `sign_update` and
  attaches it next to the zip. `sparkle:version` is the build number
  (`CURRENT_PROJECT_VERSION`, the workflow's run number), so it always rises.
- OrbStack runners: one Ubuntu machine per runner, named after it
  (`OrbStack.machineName`), with the runner in `~/actions-runner` as a systemd
  unit from `svc.sh`. The machines Runner Keeper made are in
  `AppSettings.orbMachines`; it never touches other machines. The scripts in
  `OrbStack.swift` take every value as an argument (`bash -c script bash
  args…`), never pasted in. A probe reports the unit's state, the runner's
  processes and the journal as `key=value` lines that `GuestProbe` reads, so the
  same `RunnerWatchdog` rules apply. Checking a stopped machine would start it,
  so Runner Keeper only probes machines that `orbctl list` shows running.
- macOS VM runners (Apple silicon only): one Tart VM per runner, named after
  it (`Tart.vmName`), cloned from `Tart.defaultImage` (editable in the
  window), with the runner in the VM user's `~/actions-runner` as a launchd
  service from `svc.sh`. Each VM's disk is in `TART_HOME` =
  `<runners folder>/.tart`, recorded per VM in `AppSettings.tartVMs`, so
  changing the runners folder later doesn't lose them. A LaunchAgent
  (`com.bismanautomations.runnerkeeper.vm.<name>`, `Tart.launchAgentPlist`)
  runs `tart run --no-graphics` with KeepAlive, waits while the drive is
  missing, and shuts the VM down with `tart stop` when unloaded. Runner Keeper
  reaches inside with `tart exec`, which needs the Tart Guest Agent (in Cirrus
  Labs' non-vanilla images); the probe reports `launchctl print` as
  `launchctl_status`/`launchctl`. A VM that's running but doesn't answer shows
  as starting for five minutes, then needs attention. macOS allows two macOS
  VMs at once (`Tart.maximumRunningVMs`); install checks all Tart folders it
  knows and Tart's default one.
- The GitHub token lives only in the keychain and is only sent to the
  runner's own GitHub API host.

## Open decisions

- The shared standards check expects `testflight.yml` and
  `app-store-release.yml`, which don't apply to a Developer ID app.
- Not tested on a Mac yet.

<!-- BEGIN BisMan-Catholic shared rules -->
<!-- This block is the same in every BisMan-Catholic repo. Edit it in
     BisMan-Catholic/.github (templates/CLAUDE.shared.md) and copy it to
     every repo; the Validate workflow's "standards" job checks it matches. -->

## Shared rules (every BisMan-Catholic repo)

### Releases

- The version lives in `MARKETING_VERSION` in `project.yml`. CI sets the
  build number (`CURRENT_PROJECT_VERSION`) to the workflow run number, so
  never bump it by hand.
- Versions follow [Semantic Versioning](https://semver.org): patch for fixes,
  translations, docs and CI; minor for new features, screens, widgets or
  intents; major when something users rely on is removed or their data has to
  be migrated in a way they'll notice.
- Check what is released before choosing a version:
  `git ls-remote --tags origin | awk -F/ '{print $3}' | sort -V | tail -1`
  (`sort -V`: plain sorting puts `v1.10.0` before `v1.9.0`). Never add
  changes to a released version. If `MARKETING_VERSION` has no tag yet, add
  to its CHANGELOG section instead of bumping again.
- In the release commit, named `Release X.Y.Z`, bump `MARKETING_VERSION` and
  write the notes directly under a new `## [X.Y.Z] - YYYY-MM-DD` heading in
  `CHANGELOG.md` (Keep a Changelog: Added, Changed, Deprecated, Removed,
  Fixed, Security), with that version's link at the bottom. There is no
  `## [Unreleased]` section. The standards check fails if one is present.
- Ask Donavan before every push. Push fast-forward only: never force-push,
  rebase or amend anything already pushed, or rewrite history in any other
  way.
- Pushing to `main` runs **Draft release**, which creates or refreshes a
  draft `vX.Y.Z` whose notes are just that version's CHANGELOG section and a
  Full Changelog link. **Donavan publishes the draft himself**; publishing
  creates the tag, and the tag runs **TestFlight**. Never create or push
  tags, publish releases, edit published releases, or run **App Store
  Release**.
- TestFlight first checks that the tag matches `project.yml` and the
  CHANGELOG and is on `main`. If it fails, fix it with a new patch release,
  not by moving the tag.

### Commits

- Author commits as `Donavan Becker <donavan.becker@icloud.com>` (set
  `git config user.name` / `user.email` in the clone). Credit an AI
  assistant with a `Co-Authored-By:` trailer if you like, never as the author.
- Subject lines are plain, imperative and say what changed for the user
  ("Show what's left in each category on the widget"). No `fix:`/`feat:`
  prefixes. Release commits are "Release X.Y.Z".
- Commit and push only when asked.

### CI (shared workflows)

- `.github/workflows/` holds thin callers of the reusable workflows in
  [BisMan-Catholic/.github](https://github.com/BisMan-Catholic/.github):
  `build.yml` (each scheme for its platform, package and unit tests),
  `validate.yml` (standards), `draft-release.yml`, `testflight.yml`,
  `app-store-release.yml` and, optionally, `screenshots.yml`. Don't add
  steps or other jobs to the callers. Use the shared workflow's inputs, or
  change the shared workflow so every app gets the improvement.
- The App Store Connect API key and Team ID are organization secrets
  (`ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`, `APPLE_TEAM_ID`), passed with
  `secrets: inherit`. Never write them, or a `.p8` file, into the repo.
- A workflow only this repo needs (a server deploy, a data sync) starts with
  `# Repo-specific: <why>`. Everything else is a shared caller.
- TestFlight archives are signed ad hoc and signed for the App Store at
  upload, so no Apple Development certificate is made. Don't switch a repo
  to `archive-signing: automatic` without a reason.
- The apps target the newest major OS (27) only, unless this repo's notes
  above say why it supports older ones. Changing the minimum means changing
  `project.yml`, the README's badge and Requirements, and a CHANGELOG entry
  together.

### Before saying work is done

Generate the project and build every target the way CI does:

```
xcodegen
xcodebuild build-for-testing -project <App>.xcodeproj -scheme <App> \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

Also run the unit tests when the repo has them, build each other platform in
`build.yml`, and run the standards check:
`python <path to BisMan-Catholic/.github>/scripts/check_repo.py .`.
Without a Mac, say what couldn't be built.

### Code and docs

- Change `project.yml`, never a generated `.xcodeproj`, `Info.plist` or
  entitlements file. `DEVELOPMENT_TEAM` stays `YOUR_TEAM_ID` in git.
- Bundle IDs, App Group and iCloud container IDs, CloudKit record types and
  fields, App Intent identifiers and widget kinds never change after a
  release. Data model changes are migrations; when the CloudKit schema
  changes, say so in the CHANGELOG and remind Donavan to deploy it to
  Production before the TestFlight build is tested.
- Keep the privacy promise: no analytics, ads, tracking or third-party SDKs,
  and no data leaves the user's devices and iCloud except what they choose to
  share. When what the app accesses changes, update `PRIVACY.md` and
  `PrivacyInfo.xcprivacy` in the same commit.
- Never put personal details in the repo (README, CHANGELOG, code, tests,
  screenshots, demo data): no names, email addresses, Team IDs, account or
  device identifiers, or real health or financial data. Use placeholders.
- `README.md` is user documentation with the standard header (icon, name,
  promise, badges) and sections Features, Getting started, Privacy,
  Requirements, Support, Development, License. Use plain language and the
  names the app's UI uses.
<!-- END BisMan-Catholic shared rules -->
