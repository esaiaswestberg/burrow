# Burrow — Project Plan

Burrow is a macOS menu bar utility for managing SSH port tunnels. You configure **Machines** (SSH hosts) and **Projects** (named sets of tunnels). Projects toggle on and off from the menu bar, and a full window handles configuration. Burrow checks for port collisions before and during activation and warns about them.

## 1. Decisions

| Area | Decision |
|---|---|
| Stack | Swift + SwiftUI (AppKit for the status item / NSMenu) |
| Minimum OS | macOS 14 Sonoma (`@Observable`, modern SwiftUI) |
| SSH engine | Spawns the system `/usr/bin/ssh` (path can be changed in prefs) |
| Process model | One ssh **ControlMaster** per machine; forwards added and removed with `ssh -O forward` / `-O cancel` |
| Distribution | Open source, MIT, signed and notarized DMG on GitHub Releases, Homebrew cask, Sparkle auto-update. Not sandboxed. |
| Config storage | YAML in `~/.config/burrow/`, live-reloaded on hand edits; secrets in the macOS Keychain |
| Concurrency | Any number of projects can be active at once |
| Collision policy | Start the tunnels that don't conflict, skip the ones that do, and warn (badge + notification) |
| Low ports (<1024) | No helper. Correction (found in milestone 14): macOS lets ordinary apps bind low ports only on the wildcard address, not on 127.0.0.1 or ::1. Local tunnels bind 127.0.0.1, so a tunnel on a port below 1024 fails with ssh's "permission denied"; the HTTPS proxy works around it (see §12) |
| Scope | Everything below ships in v1.0, built in the milestone order in §9 |

## 2. Domain model

```
Machine
  id: UUID
  name: String
  source: .sshConfigAlias(String) | .manual(ManualHost)
  ManualHost: hostname, user?, port (22), identityFile?, proxyJump?
  extraOptions: [String: String]     // free-form -o options
  auth: .agent | .keyWithPassphrase | .password   // secrets in Keychain
  keepalive: ServerAliveInterval / CountMax (defaults 15 / 3)

Project
  id: UUID
  name: String
  tunnels: [Tunnel]
  hooks: { onUp: String?, onDown: String? }
  hotkey: KeyCombo?

Tunnel
  id: UUID
  name: String                  // "Postgres"
  machineId: UUID               // set per tunnel, so a project can span hosts
  enabled: Bool                 // toggle inside a project
  kind:
    .local(bindAddress, localPort, remoteHost, remotePort)     // -L
    .remote(remoteBindAddress, remotePort, localHost, localPort) // -R
    .dynamic(bindAddress, localPort)                           // -D (SOCKS)
```

Runtime state (not persisted except "active projects" for restore-on-launch):

```
MachineConnection: .idle | .connecting | .authenticating | .connected | .reconnecting(attempt, nextAt) | .failed(Error)
TunnelState:      .inactive | .starting | .up | .conflict(Collision) | .failed(Error)
```

## 3. Config files (`~/.config/burrow/`)

```
~/.config/burrow/
  config.yaml          # preferences + machines + projects
  projects/*.yaml      # optional: one file per project (import/export format)
```

Example:

```yaml
version: 1
preferences:
  launchAtLogin: true
  sshPath: /usr/bin/ssh
  notifications: { connection: true, collisions: true, auth: true }
  reconnect: { enabled: true, maxBackoffSeconds: 60 }
  menuHotkey: "ctrl+opt+b"

machines:
  - id: 6f1c…
    name: Prod bastion
    sshConfigAlias: prod-bastion
  - id: 91ab…
    name: Staging DB box
    hostname: 10.0.4.12
    user: deploy
    port: 22
    identityFile: ~/.ssh/id_ed25519
    proxyJump: prod-bastion
    auth: keyWithPassphrase
    options: { Compression: "yes" }

projects:
  - id: a77e…
    name: Shop backend
    hotkey: "ctrl+opt+1"
    hooks:
      onUp: "open http://localhost:8080"
    tunnels:
      - name: Postgres
        machine: 91ab…
        local:  { bind: 127.0.0.1, port: 5432, to: db.internal:5432 }
      - name: Redis
        machine: 91ab…
        enabled: false
        local:  { port: 6379, to: localhost:6379 }
      - name: Webhook receiver
        machine: 6f1c…
        remote: { bind: 127.0.0.1, port: 9000, to: localhost:3000 }
      - name: SOCKS
        machine: 6f1c…
        dynamic: { port: 1080 }
```

- Location: `$XDG_CONFIG_HOME/burrow/config.yaml` when `XDG_CONFIG_HOME` is set, otherwise `~/.config/burrow/config.yaml`. A missing file is created from a short starter template. If the file is a symlink (dotfiles), Burrow writes through it.
- Codec: [Yams](https://github.com/jpsim/Yams) + `Codable`, with a schema `version` field. Migrations run on the parsed YAML node before decoding. Schema errors name the exact path, e.g. `projects[0].tunnels[2].local.to`. Defaults are left out when saving, and option keys are sorted so the output is stable.
- Ids: any non-empty string (`bastion`), so hand-written files stay readable. Entries without an id get a UUID, and the file is written back so ids stay stable. Rewriting drops comments, as does any save from the app.
- Validation: errors (duplicate ids, bad ports, empty names, relative `sshPath`) reject the file. Warnings (a tunnel pointing at an unknown machine, binding to all interfaces) load with the issue shown.
- Live reload: an FSEvents watcher on the directory catches atomic renames and in-place writes. Reloads are skipped when the bytes haven't changed, which is also how Burrow ignores its own saves. If the file is invalid, Burrow keeps the last good config and shows the error in the menu (the icon badge comes in milestone 5).
- Writes are atomic (write to a temp file, then rename).
- Full annotated reference: [docs/config.sample.yaml](docs/config.sample.yaml), which a test decodes on every run.
- Secrets are never written to YAML. Keychain items are keyed `burrow.<machineId>.password` / `.passphrase`.

## 4. SSH engine

### 4.1 Per-machine ControlMaster
```
ssh -M -N -S <ctlpath> \
    -o ControlPersist=no -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
    -o StrictHostKeyChecking=ask \
    [-J jump] [-i key] [-p port] [-o k=v …] <host-or-alias>
```
- Add a forward: `ssh -S <ctlpath> -O forward -L 127.0.0.1:5432:db.internal:5432 <host>`
- Remove one: `ssh -S <ctlpath> -O cancel -L …`
- Check: `ssh -S <ctlpath> -O check <host>`
- **ControlPath length:** Unix socket paths max out at 104 bytes. Use a short dir like `/tmp/burrow-$UID/` (mode 0700) with a hashed filename (`%C`-style), not Application Support.
- The master starts when the first tunnel on that machine activates and stops when the last one deactivates.
- Each machine's stdout/stderr goes into a ring buffer (feeds the Log view).
- **Always bind an explicit address.** Given no address, ssh binds `localhost`, meaning both 127.0.0.1 and ::1, and `-O forward` reports success if *either* works. A local service already on 127.0.0.1 would then quietly keep receiving the tunnel's traffic. So `-L`/`-D` default to `127.0.0.1`. With an explicit address, a busy port makes `-O forward` exit 255. The master's stderr gives the reason (`bind [127.0.0.1]:5432: Address already in use`), which Burrow shows as "127.0.0.1:5432 is already in use".
- Remote forward failures are also reported by `-O forward` (exit 255, `remote port forwarding failed`). `-R` omits the bind address unless one is configured, because the server only honours it with `GatewayPorts clientspecified`.
- **Option precedence:** ssh keeps the first value it sees for an option, so Burrow orders the arguments: its fixed settings (ControlPersist, ExitOnForwardFailure, BatchMode), then the machine's `keepalive`, then its `options`, then Burrow's defaults (ServerAlive 15/3, ConnectTimeout 15), then `~/.ssh/config`. Setting a fixed option in `options` gets a validator warning.
- **Shared forwards:** identical tunnels (same machine and spec) in two active projects share one forward, which stays open until neither project needs it. The same port with a different target is a conflict.
- **Parallel connects:** machines connect in parallel, so an unreachable host (up to ConnectTimeout) doesn't delay the others' tunnels.
- Desired state: the TunnelManager works out which forwards should exist from the active projects and the config, then adds or cancels forwards on each master until reality matches. Toggles and config edits just trigger another pass. A master whose machine settings changed is restarted.
- Until the askpass helper (milestone 6) exists, masters run with `BatchMode=yes`, so only agent and unencrypted keys work, and an unknown host key fails with a hint.

### 4.2 Resolving machines
- Hosts from `~/.ssh/config` are listed by parsing `Host` entries (following `Include`, skipping wildcard patterns).
- The effective settings for display and validation come from `ssh -G <alias>`. That output is authoritative and needs no custom config parser.

### 4.3 Auth via askpass
- `burrow-askpass` is a small helper (116 KB, depends only on `AskpassShared`) in `Contents/MacOS`. Every master runs with `SSH_ASKPASS=<helper>`, `SSH_ASKPASS_REQUIRE=force`, plus `BURROW_ASKPASS_SOCKET` and a per-connection `BURROW_ASKPASS_TOKEN`.
- The helper sends `{token, prompt, promptType}` as one JSON line to the app's Unix socket (`/tmp/burrow-$UID/askpass`, mode 0600 in a 0700 directory, peer uid checked). It prints the answer, or exits 1 for cancel. Unknown tokens get no answer.
- `SSHPrompt.classify` recognizes OpenSSH 10.x prompt text. `SSH_ASKPASS_PROMPT` is unset for questions, `confirm` for yes/no and `none` for messages:
  - **Host key**: "The authenticity of host '…' can't be established. ED25519 key fingerprint is: SHA256:…" → a trust dialog with the fingerprint. Trusting answers "yes" and ssh records the key in known_hosts. Changed host keys aren't prompted; ssh refuses and Burrow explains how to fix it.
  - **Passphrase**: "Enter passphrase for key '…'" (ssh cuts long paths short, so the dialog shows the configured `identityFile`).
  - **Password**: "user@host's password:" or "(user@host) Password:".
  - **Anything else** is keyboard-interactive (2FA codes): shown as-is, never saved, visible text unless it looks like a password.
- **Keychain** (`KeychainStore`, one password and one passphrase per machine, service = bundle id): the first ask in a connection is answered from Keychain without UI. If ssh asks again, the saved secret was wrong: it's deleted and you're asked. Secrets you choose to save are written only after the connection succeeds, so a typo is never stored.
- Failure reasons come from the prompts: "Login cancelled", "Host key not trusted", or ssh's error plus a note that a wrong saved secret was removed.
- Masters no longer run with `BatchMode=yes` (only without a prompt handler). The connect timeout is 3 minutes to leave time for typing; sshd's LoginGraceTime usually ends it sooner.
- Prompts are queued and shown one at a time in AppKit panels (SwiftUI's focus handling needs macros the Command Line Tools lack). The Dock icon shows while one is open.
- **Apple's `UseKeychain`:** with `UseKeychain yes` in ~/.ssh/config, Apple's ssh stores and supplies key passphrases itself, so Burrow isn't asked. That's fine, and it means the passphrase dialog mostly appears for users without it.
- **Dev caveat:** each ad-hoc-signed build counts as a new app for legacy Keychain access control lists, so macOS may ask "Burrow wants to use your keychain" after rebuilding. Developer ID releases keep a stable identity.

### 4.4 Connection test
- The "Test connection" button runs `ssh -o BatchMode=no … <host> exit` through the same askpass path and reports success, auth error, host key issue, or a network error, with the ssh stderr attached.

## 5. Collision detection

A `CollisionEngine` is a pure function over (all projects, active set, live socket table). It is fully unit-tested.

**Endpoint key:** `(side, scope, bindAddress, port)`
- `side = .local` for `-L` / `-D`. `side = .remote(machineId)` for `-R`.
- Wildcard binds (`0.0.0.0`, `*`, `::`) overlap every address on the same port. `localhost` normalizes to both `127.0.0.1` and `::1`.

**Checks:**
1. **Within a project:** two enabled tunnels with overlapping endpoints. Shown live in the editor.
2. **Against active tunnels:** activating project B would overlap an endpoint already up in project A.
3. **Against other processes (local side only):** before starting, try a test `bind()` on the address and port. If it fails, use `libproc` (`proc_pidfdinfo`) or `lsof -nP -iTCP:<port> -sTCP:LISTEN` to name the owner ("postgres, pid 812").
4. **Remote side (-R):** a check on the remote host isn't possible up front, so a `-O forward` failure (exit 255, "remote port forwarding failed") is reported as a collision on that tunnel. This was checked against OpenSSH 10.3.

**Activation policy:** start every tunnel that doesn't conflict; each conflicting one gets the `conflict` state (orange) with a reason and isn't started. Tunnels that are already up keep their port; otherwise the earlier-activated project wins, then the earlier tunnel in a project. A skipped tunnel is retried on the next pass (any toggle or config edit), so it starts once the port frees up. Reasons name the holder:
- "127.0.0.1:5432 is already used by Postgres in Shop backend"
- "127.0.0.1:5000 is in use by ControlCenter (pid 1015)" (AirPlay Receiver, a real-world case)
- "… is in use by another process" (a root-owned daemon libproc can't see; the test bind catches it)
- "Port 9000 on Prod bastion is already in use, or remote forwarding isn't allowed there" (`-R`, reported by ssh)

The scan of listening sockets uses libproc (`proc_listallpids`, `PROC_PIDLISTFDS`, `PROC_PIDFDSOCKETINFO`). It sees the user's own processes in about 5 ms, and Burrow's own ssh masters are excluded. If a port gets taken between the check and ssh's bind, ssh's failure is reported as a conflict too, with the owner looked up then.

**Badges:** the menu bar icon gets a red dot when something failed (a machine, a tunnel, or the config file) and an orange dot when tunnels were skipped for conflicts. Config warnings, including within-project collisions, are listed in a "N config warnings" submenu and don't badge the icon.

**Notifications** for skipped tunnels arrive with the other notifications in milestone 9.

**Edit-time:** the validator already flags within-project collisions, replaying activation order so a tunnel identical to an earlier one (which shares its forward) isn't flagged. In the editor (milestone 8), port fields show a live ⚠︎ with a tooltip naming what they collide with: within-project collisions and current OS listeners.

**Port overview table:** every defined endpoint across all projects, sortable, with conflicts and the current OS owner highlighted.

## 6. Lifecycle and health

- **Machine states:** idle, connecting, connected, *reconnecting (attempt n)*, *waiting for network*, failed. Tunnels on a reconnecting machine show as starting, and the menu bar icon gets an orange dot.
- **Reconnect with backoff** (`ReconnectPolicy`): a dropped connection is retried at once. After that, and for a failed first connect, waits are 1, 2, 4, 8… seconds with ±20% jitter, up to `preferences.reconnect.maxBackoffSeconds`. Connecting again resets the count. In the app, a fully stopped server was retried at 0, 1, 2 and 4 s and recovered the moment it came back.
- **Not retried on their own:** login cancelled, host key not trusted, authentication or host-key failures, a missing ssh binary, or `reconnect.enabled: false`. Retrying these would loop a login prompt or repeat a refusal. Turning the project on again, or editing that machine, is the user's go-ahead. A test checks that a cancelled login isn't asked again however many health passes run.
- **Forwards ssh refused** (not a busy port, e.g. "administratively prohibited") are retried only on user action or after the machine reconnects, so they don't fill the log every 30 s.
- **Sleep/wake and network changes:** `NSWorkspace.didWakeNotification` and `NetworkMonitor` (NWPathMonitor, debounced 1 s, reacting only to real changes in reachability or interfaces). After either, each connection gets a real round trip: `ssh -S <socket> -T host true` with a 5 s timeout. `-O check` isn't enough, because after sleep the master can be alive with a dead TCP connection. Any reply counts as alive, even a refusal from a forwarding-only account. Unresponsive connections are restarted, and machines in backoff retry at once. While offline, no attempts are made (state "waiting for network").
- **Health checks** every 30 s while anything is active:
  - Each local forward's listening socket must still belong to its ssh master (checked with libproc). A vanished one is re-added. Burrow never connects *through* a tunnel to test it, because that would open a real connection to the target (a database, say) every time.
  - Tunnels skipped for a port conflict are retried in the same pass, so they start once the port frees.
  - ServerAlive (15 s × 3) still catches half-dead connections in between.
- **Restore on launch:** the active projects (in activation order) are saved in UserDefaults whenever the user changes them. Quitting deliberately doesn't count as a change, and launch re-activates them. Ids no longer in the config are skipped.
- **Launch at login:** `SMAppService.mainApp`, kept in sync with `preferences.launchAtLogin` at launch and on every config change. Settings shows the system's status (e.g. "move it to Applications first" for a development copy).
- **Quit:** cancel forwards, stop masters (`-O exit`), and remove control sockets. Masters left by a crash are exited on launch (only 16-hex-digit socket names; the askpass socket is skipped).
- **Hooks** (`HookRunner`): `onUp` runs once per activation, when all of a project's enabled tunnels are first up. It doesn't run again after reconnects, since "open the browser" twice would be wrong. `onDown` runs after the user turns the project off, if `onUp` ran, but not on quit, because the app can't wait. Commands run via `/bin/zsh -lc` (so PATH from the shell profile works) with `BURROW_PROJECT`, `BURROW_PROJECT_ID`, `BURROW_EVENT` and `BURROW_PORTS`. They time out after 30 s, and output and failures go to the log.

## 7. UI

### 7.1 Menu bar (NSStatusItem + native NSMenu)
```
[icon]
 ─ Projects ─────────────
 ✓ Shop backend        ⚠︎     ⌃⌥1
   Analytics
   Customer VPN-ish
 ─ Machines ─────────────
 ● Prod bastion      connected
 ◐ Staging DB box    reconnecting…
 ○ Lab server        idle
 ────────────────────────
 Open Burrow…            ⌘,
 Quit Burrow             ⌘Q
```
- **Icon states:** outline = nothing active. Filled = something active. Orange dot = a warning (collision, reconnecting). Red dot = an error (auth or config failure). Template images handle light and dark mode.
- The menu rebuilds live from `@Observable` state through `menuNeedsUpdate` / `NSMenuDelegate`.

### 7.2 Main window (SwiftUI `NavigationSplitView`)
- **Sidebar:** Projects and Machines (each with a status dot and a context menu: turn on/off, delete), then Port Overview and Logs. "+" in the toolbar and the File menu (⌘N, ⇧⌘N) add projects and machines, or import from `~/.ssh/config`.
- **Editing model:** each editor works on a draft copy and nothing is written until **Save** (⌘S). Typing a port into an active project shouldn't reconnect on every keystroke. Switching items or closing the window with unsaved changes asks Save / Discard / Cancel. The draft is validated live, and errors disable Save ("Fix the errors to save").
- **Project editor:**
  - Name, an **Active** switch with status, and hooks.
  - One card per tunnel: enable switch, name, type, machine, bind, port and target (typed as text, parsed on save), reorder (earlier wins port clashes) and remove, plus a plain-language sentence of what it does.
  - Markers under each card: validator errors and warnings, another program holding the port right now (libproc scan every 2 s, ignoring Burrow's own ssh), and why it's skipped or failed when the project is on.
- **Machine editor:**
  - Status; "host in ~/.ssh/config" (with a picker of aliases and a warning if the alias isn't there) or manual host, user, port, key file (Choose… opens ~/.ssh) and jump host.
  - Login method, "Forget Saved Secrets" when Keychain holds some, and **Test Connection**. It does a one-off login with the unsaved settings through the same prompts and reports e.g. "Logged in using publickey".
  - Keepalive and ssh options rows.
  - "What ssh will use" (`ssh -G`, refreshed as you type).
- **Port Overview:** a sortable table of every tunnel: port, where it listens, tunnel, project, machine, target, live status and notes (same port in other projects, current owner, skip or failure reasons).
- **Logs:** filter by machine or Burrow, warnings only, search, Copy; follows new lines.
- **Delete** asks first and says what breaks ("2 tunnels use this machine…"). Deleting a machine also removes its Keychain secrets, and deleting an active project closes its tunnels first.
- **Preferences** and **Onboarding** arrive in milestone 9.
- **Dock policy:** `.accessory` normally, switching to `.regular` while the main window or a prompt is open.

### 7.3 Notifications (UserNotifications)
`TunnelManager.onEvent` emits `TunnelEvent`s, and `Notifier` shows them if the matching preference is on:
- **Connection lost:** only if the machine is still down 5 s later, so blips and quick reconnects stay quiet. "Connected again" is only sent after a loss was announced.
- **Tunnels skipped:** port conflicts, reported once per tunnel and reason, not on every 30 s retry.
- **Login failed:** authentication refused, or a saved secret that was wrong. A cancelled login isn't reported, because it was the user's own action.

Permission is requested the first time something needs showing. Notifications need a real app bundle, so `swift run` skips them.

### 7.4 Global hotkeys
- `Hotkey` (BurrowCore) parses `ctrl+opt+1`, `⌃⌥1`, `cmd+shift+b`, `F5`, … and writes the canonical form. Anything other than F-keys needs ctrl, opt or cmd, so it can't steal normal typing. The validator warns about invalid and duplicate hotkeys, which are ignored.
- `HotkeyCenter` registers them with Carbon's `RegisterEventHotKey`, which needs no Accessibility permission: the menu hotkey opens the menu, and a project hotkey toggles it. Combinations another app already owns are reported in Settings and the editor.
- Recording (Settings and project editor) captures the next key press and pauses all hotkeys meanwhile, so pressing an existing one records it instead of triggering it. Esc cancels.
- The menu shows each project's hotkey next to it (letter and digit keys).

### 7.5 Import / export
`ProjectBundle`: a YAML file with `kind: burrow-project`, the project and the machines its tunnels use (no secrets, since those are in Keychain). Import:
- reuses a machine that matches by id and settings, or by settings alone (same alias, or same host, user and port)
- adds the rest, renaming ids that clash
- renames a clashing project or tunnel id
- drops the project's hotkey (it could clash with yours)
- reports what it added and reused

It's available from the File menu and the sidebar's context menu.

### 7.6 Settings (⌘,)
Launch at login (with system status), the menu hotkey, the three notification switches, reconnect on/off and maximum wait, the ssh program (warns if missing), and the config file path with Show in Finder / Open in Editor. Changes save immediately, like macOS settings.

### 7.7 Onboarding
On first launch with an empty config, the main window opens with a guide:
1. Welcome.
2. Pick hosts from ~/.ssh/config, or skip.
3. Create a first project: name, machine, local port and target, with a sentence explaining the result. Without machines, it explains how to add one.
4. Where to find things: the hare, the dot colours, reconnects.

It's shown once (`didOnboard` in UserDefaults).

## 8. Code layout

The project is a single SwiftPM package (no `.xcodeproj`), so it builds with only the Command Line Tools and on CI. `scripts/bundle.sh` assembles `build/Burrow.app` from the built executable and `Support/Info.plist`. Xcode can open `Package.swift` directly. `make build | test | app | run | clean` wraps the common commands.

```
Package.swift
Support/Info.plist              # LSUIElement, bundle id, min OS
scripts/bundle.sh               # swift build + assemble and ad-hoc sign Burrow.app
Sources/BurrowCore/             # library, no UI, fully testable
  Model/        Machine, Project, Tunnel, Endpoint
  Config/       YAML codec, migrations, ConfigStore (+ file watcher)
  SSH/          SSHCommandBuilder, ControlMaster, SSHConfigReader (Host list, ssh -G)
  Collision/    CollisionEngine, PortProbe (bind test, libproc/lsof owner lookup)
  Runtime/      TunnelManager (state machine), HealthMonitor, Reconnector, HookRunner
  Secrets/      KeychainStore
  Askpass/      AskpassServer (socket), PromptClassifier
Sources/Burrow/                 # executable app target (AppKit entry point hosting SwiftUI views)
  App/          main, AppDelegate, MainMenu
  MenuBar/      StatusItemController, MenuBuilder, IconRenderer
  Windows/      Projects, Machines, PortOverview, Logs, Preferences, Onboarding, Prompts
Sources/BurrowAskpass/          # tiny CLI target, copied into Contents/MacOS by bundle.sh
Tests/
  BurrowCoreTests/              # unit: codec, collisions, arg building, prompt classifier
  IntegrationTests/             # against a local sshd (Docker linuxserver/openssh-server)
```

Dependencies: Yams, KeyboardShortcuts, Sparkle. Nothing else.

## 9. Milestones (all ship in v1.0)

1. **Skeleton.** Xcode project, BurrowCore package, menu bar item with Open/Quit, activation policy switching, CI (GitHub Actions: build and test).
2. **Model and config.** Codable models, YAML codec, ConfigStore with atomic writes and live reload, sample config.
3. **SSH core.** Command builder, ControlMaster lifecycle, `-O forward/cancel/check`, log capture. `-L` end to end with agent auth.
4. **All tunnel types.** `-R` and `-D`, per-tunnel enable, per-tunnel machine, multiple concurrent projects.
5. **Collisions.** CollisionEngine, bind probe and owner lookup, the "start rest + warn" policy, menu badges.
6. **Auth.** Askpass helper and IPC, passphrase and password prompts with Keychain, host-key trust dialog, 2FA prompts.
7. **Resilience.** Health monitor, backoff reconnect, sleep/wake and NWPathMonitor, restore on launch, clean quit, stale socket cleanup.
8. **Main window.** Projects and Machines editors with inline collision markers, ssh config import, Test connection, Port overview, Logs.
9. **Polish features.** Preferences, launch at login, notifications, global hotkeys, hooks, import/export, onboarding.
10. **Release.** App icon and menu bar glyphs, Developer ID signing, notarization in CI, DMG, Sparkle appcast, Homebrew cask, README and docs, MIT LICENSE.
    - Icon and glyphs are drawn in code (a hare in a burrow) and rendered to every size, so they're easy to replace.
    - Pushing a version tag (`v1.0.0`) runs the release workflow: build, Developer ID sign, notarize and staple, DMG, GitHub Release, Sparkle appcast, cask update.
    - The cask lives in our own tap, `esaiaswestberg/homebrew-burrow`: `brew install --cask esaiaswestberg/burrow/burrow`.
    - Minimum macOS stays 14.
    - Needs from the maintainer (Apple Developer Program member): the Developer ID Application certificate as a .p12 and its password, an App Store Connect API key for notarization, a backup of the Sparkle EdDSA private key, and a token that can push to the tap. All stored as GitHub secrets; docs/releasing.md walks through each.
    - Sparkle's feed is `releases/latest/download/appcast.xml`, a release asset, so no web hosting is needed. Dev builds (no `VERSION`) ship without the feed and key and never update.
    - Sparkle's XPC services are removed from the bundle: they're only needed by sandboxed apps.

## 10. Testing strategy
- **Unit:**
  - Collision matrix: wildcard vs specific binds, IPv4/IPv6, and remote vs local sides
  - YAML round-trips and migrations
  - Exact ssh argv snapshots per tunnel type
  - Askpass prompt classification using real OpenSSH prompt strings
- **Integration:** a Dockerized sshd with password, key, and keyboard-interactive users. Cases: forwards actually pass traffic, killing sshd triggers reconnect, a remote port in use triggers a `-R` failure, and an occupied local port triggers a skip.
- **Manual QA checklist:** sleep/wake, Wi-Fi switch, VPN up/down, 1Password and Secretive agents, ProxyJump chains.

## 11. Risks and open questions
- **`SSH_AUTH_SOCK` in GUI apps.** Some agents (1Password, Secretive) set it only in the shell. Need a strategy: read `IdentityAgent` from `ssh -G`, which ssh handles itself, or let the user set it in Preferences.
- **ControlMaster and 2FA.** One master means one 2FA prompt per machine connection, which is good. Each reconnect still prompts again, which can get noisy on flaky networks.
- **Remote collisions** can only be detected reactively, when `-O forward` fails.
- **Bind-test race:** a port can be taken between the probe and ssh's bind. `ExitOnForwardFailure` and `-O forward` errors catch this, and it's reported the same way.
- **`0.0.0.0` binds** expose ports to the LAN. Show a warning in the editor.
- **Building with only the Command Line Tools.** They ship no SwiftUI macro plugin, so with the macOS 27 SDK only `@State` and `#Preview` fail to compile (`@Bindable`, `@Binding`, `@FocusState`, `@Environment`, `@AppStorage`, `Table`, sheets and alerts all work; checked in milestone 8). View state that would be `@State` lives in the window's `@Observable` model instead, because an object created inside a view is rebuilt with it. swift-testing needs `-plugin-path …/host/plugins/testing`, which the Makefile adds. Installing Xcode removes both limits, and CI already uses Xcode.
- **App Store** is out of scope. The sandbox is incompatible with spawning ssh and reading `~/.ssh`.

## 12. Burrow 1.1: Local HTTPS

Give a tunnel (or any local port) a domain such as `dev.prisgruvan.se`, and Burrow makes `https://dev.prisgruvan.se` work on this Mac: the name resolves to 127.0.0.1, a local proxy serves it over TLS with a certificate from Burrow's own trusted root, and forwards to the port. Same idea as Caddy, mkcert, Valet or puma-dev, but driven by Burrow's projects.

### 12.1 Decisions

| Area | Decision |
|---|---|
| Name resolution | Burrow runs a small DNS server on `127.0.0.1:53053` (unprivileged). For each configured domain it writes `/etc/resolver/<domain>` (`nameserver 127.0.0.1`, `port 53053`) once, with one admin prompt per new domain. Later changes need no prompt. |
| Allowed names | Any domain, including real ones. The editor warns that a real domain is hidden on this Mac while it's configured. |
| Routing | Domain plus optional path prefix (longest prefix wins, exact domain beats wildcard). Wildcards like `*.dev.prisgruvan.se` are supported. |
| Targets | A local (`-L`) tunnel's port, or any port on this Mac (a dev server running locally). |
| Host header | Per route: keep the real domain (default, with `X-Forwarded-Proto/Host/For`), or rewrite to `localhost:<port>` for servers that reject unknown hosts. |
| Ports | HTTPS on 443 by default, configurable. HTTP on 80 redirects to HTTPS and can be turned off. Never reachable from the LAN: listeners bind the wildcard address (the only way to use ports below 1024 without root) and are tied to the loopback interface with `IP_BOUND_IF`/`IPV6_BOUND_IF`, and connections not from this Mac are closed on accept. |
| Root certificate | P-256 root generated on first use, private key non-exportable in the login Keychain. Unrestricted (no name constraints), by choice: fewer prompts, at the cost of a bigger impact if the key leaked. Trusted for the user with one password prompt. |
| Leaf certificates | One per domain (wildcards included), issued on demand, valid 90 days, renewed at 60. Kept in memory and cached as files (keys mode 0600): the proxy's TLS library needs the key material anyway, and a leaf on its own is short-lived and only good for its domain. |
| Other trust stores | Firefox: check that it uses the macOS trust store and say how to turn it on. Node/Bun/Deno: show the `NODE_EXTRA_CA_CERTS` / `DENO_CERT` lines to copy. curl/Python and others: export the root as PEM, plus a bundle of the system roots and Burrow's, at a stable path in `~/Library/Application Support/Burrow/`. |
| Protocols (v1) | HTTP/1.1 and HTTP/2 to the browser (ALPN), WebSockets, server-sent events and other streaming without buffering. Upstream is HTTP/1.1 to the port. |
| When unreachable | A Burrow status page: which project and port the domain belongs to, why it's down (project off, tunnel failed, server not answering), refreshing itself until it's back. |
| Config UI | An optional HTTPS section on each local tunnel (domain, path, strip prefix, Host header). Each project also gets a "Local sites" list for plain local ports. |
| Rollout | Burrow 1.1, on by default: the first time a domain is added, a short setup sheet explains and triggers the two prompts (trust the root, write the resolver file). Nothing is touched before that. |

### 12.2 Config

```yaml
preferences:
  localHTTPS:
    enabled: true
    httpsPort: 443
    httpRedirect: true           # listen on 80 and redirect to HTTPS

projects:
  - id: prisgruvan
    tunnels:
      - id: frontend
        machine: lola
        local: { port: 5174, to: localhost:5174 }
        https:
          domain: dev.prisgruvan.se
          hostHeader: keep         # keep | localhost
      - id: backend
        machine: lola
        local: { port: 3000, to: localhost:3000 }
        https:
          domain: dev.prisgruvan.se
          path: /api
          stripPath: false         # forward /api/x as /x when true
    sites:                         # plain local ports, no tunnel
      - domain: "*.tenants.prisgruvan.test"
        port: 4000
```

Validation: the same domain and path claimed twice among active projects is a conflict, handled like port collisions (the first activated wins, the rest are skipped with a warning). Invalid names, ports and wildcards in the wrong place are errors.

### 12.3 Components

- **`LocalCA`** (BurrowCore): creates the root with swift-certificates and Security, stores the key in Keychain, sets user trust (`SecTrustSettingsSetTrustSettings`), issues leaf certificates (SAN, `serverAuth`, 90 days), and exports PEM and the combined bundle. "Remove everything" in Settings untrusts and deletes the root, the leaf certificates and the resolver files.
- **`LocalDNS`**: UDP and TCP on 127.0.0.1:53053. Answers A `127.0.0.1` and AAAA `::1` for configured names (and wildcard matches). Other names under a resolver domain are forwarded to the system's upstream DNS, so real neighbours like `www.dev.prisgruvan.se` keep working.
- **`ResolverFiles`**: writes and removes `/etc/resolver/*` with an admin prompt (no privileged helper). Removing a domain batches the cleanup into one prompt.
- **`HTTPSProxy`**: SwiftNIO with swift-nio-ssl (SNI picks the certificate; ALPN offers h2 and http/1.1), swift-nio-http2, and WebSocket upgrades that switch to raw byte piping. Streams both ways with backpressure. Serves the status page and the HTTP→HTTPS redirect.
- **`RouteTable`**: built from config and tunnel states. Routes go live when their tunnel is up; other routes show the status page.
- **UI**: the HTTPS section in the tunnel card with an "Open" button; "Open https://…" items in the menu's project entries; a Domain column in Port Overview; a "Local HTTPS" section in Settings (on/off, ports, root status, trust helpers, Remove everything); the first-use setup sheet.

### 12.4 Milestones

11. **Model and routing.** Config schema, validation and conflicts, `RouteTable` with path and wildcard matching.
    - Model: `HTTPSRoute` on `Tunnel.https`, `LocalSite` in `Project.sites` (the route's fields sit at the site's level in YAML), `Preferences.localHTTPS` (written only once changed). Sites share the id namespace with tunnels.
    - Domains (`DomainName`): ASCII only (punycode for others), at least two labels, a wildcard only as the whole first label and covering exactly one label, like certificates. `.test`, `.localhost`, `.example`, `.invalid`, `.internal` and `home.arpa` count as reserved; other names get the "may be a real site" warning, and `.local` a Bonjour warning.
    - Validation: errors for bad domains and paths, `https:` on remote or dynamic tunnels, bad proxy ports, and sites pointing at the proxy's own port; warnings for duplicate routes within a project and tunnels listening on the proxy's ports (only while any route exists and Local HTTPS is on).
    - `RouteTable`: one route per normalized domain and path. Active projects win in activation order, then inactive ones in file order (kept for the status page); losing active routes are listed as conflicts. Matching uses the host's own routes if it has any, otherwise a matching wildcard's, then the longest whole-segment path prefix. Upstream is the tunnel's bind address, with wildcards and `localhost` meaning 127.0.0.1.
    - The project editor sets a tunnel's HTTPS settings aside when it's switched away from Local, and restores them if it's switched back, so saving never fails on a route the editor can't show yet.
12. **Local CA.** Root and leaf certificates, Keychain storage, user trust, PEM and bundle export.
    - `LocalCA` (swift-certificates 1.21.1, swift-crypto 4.x; 5.x needs Swift 6.2): a P-256 root valid 10 years (`CA:true, pathlen 0`, keyCertSign and cRLSign), replaced when less than a year is left. Leaves: P-256, `serverAuth`, SAN only for their domain, 90 days, reissued with 30 days left or when the root changes. Files in `~/Library/Application Support/Burrow/LocalHTTPS`: `root-ca.pem`, `ca-bundle.pem` and `certificates/`.
    - `KeychainRootKeyStore`: the root key is created in the login keychain non-extractable and sensitive. The file-based keychain only honours that at the top level of the attributes, not inside `kSecPrivateKeyAttrs` alone; a test checks the key can't be exported. CI showed that macOS 15 still lets the creating app export it (macOS 27 doesn't), so Burrow relies on the Keychain access list (other apps need the user's approval) and the export check is a known issue before macOS 27. Decided against a Secure Enclave key for now: the stronger option, but it doesn't move to a new Mac and CI's virtual machines have no Secure Enclave to test it.
    - `KeychainAccess`: one lock for every Keychain call. Creating or deleting a key while a password is saved or read in the same process made those calls see stale or missing items (7 of 15 runs); with the lock, 0 of 20.
    - `RootTrust`: checks trust by evaluating the root with the system's settings; trusting adds it to the login keychain and sets user trust (a password prompt), untrusting reverses both.
    - `ToolTrust`: shell lines for `NODE_EXTRA_CA_CERTS` (Node, Bun), `DENO_CERT`, `SSL_CERT_FILE` and `REQUESTS_CA_BUNDLE`; the bundle is the system roots plus Burrow's, since those variables replace a tool's defaults.
    - Tests check issued certificates with `SecTrust` and the SSL policy, as Safari would, with the test root as the only anchor; they never change system trust. Trusting for real is first exercised in milestone 14's setup sheet.
13. **Proxy.** NIO listeners, TLS with SNI, HTTP/2, WebSockets, streaming, status page, redirect, port-in-use errors.
    - `HTTPSProxy` (swift-nio 2.105.0, swift-nio-ssl 2.37.6, swift-nio-http2 1.46.0, pinned): listens on `0.0.0.0` and `::` (IPv6-only socket; skipped if IPv6 is off), each tied to lo0. First built on 127.0.0.1 and ::1, which macOS refuses below port 1024 for ordinary apps ("permission denied" on 443 in the first real run); the wildcard is allowed, and the interface binding keeps it loopback-only. As a second guard, connections whose peer isn't loopback or this Mac's own address are closed on accept. TLS 1.2+; the certificate is chosen per connection from the SNI name through NIOSSL's context callback, issued off the event loop because signing uses the Keychain key. Unknown names get a certificate for `unknown.burrow.invalid`. ALPN picks HTTP/2 or HTTP/1.1; each HTTP/2 stream goes through the HTTP/2-to-HTTP/1 codec, so one `ProxyHandler` serves both.
    - `ProxyHandler`: one upstream HTTP/1.1 connection per request (`Connection: close`), opened on the same event loop. Hop-by-hop headers (and any named in `Connection`) are dropped both ways; `X-Forwarded-For/Proto/Host/Port` are added; Host follows the route. Bodies stream both ways and each chunk is flushed (server-sent events work); the server is paused while the browser can't keep up. Browsers' WebSockets use HTTP/1.1 (no RFC 8441 on HTTP/2): on `101`, once the decoder has reported the 101's end, both connections drop their HTTP codecs and a glue pair passes bytes.
    - A server closing right after its response is normal: if the body is complete (all of `Content-Length`, or no length and not chunked), the response is ended properly and the browser's connection stays open; only a cut-off response closes it. Events from an earlier request's server connection are ignored. (Found by a keep-alive test: the decoder can report the response's end after the close.)
    - Status pages (HTML, auto-reload every 2 s for temporary problems): 404 for unknown paths, listing the served sites; 503 for a project that's off, a tunnel that's starting or failed; 502 when nothing answers on the port.
    - HTTP listener: 308 redirect to the same URL on HTTPS. Before binding, another program listening on the port is reported by name ("Port 443 is already used by nc (pid 123)"); SO_REUSEADDR alone would let 127.0.0.1 quietly shadow another program's wildcard listener.
    - Tests: curl (HTTP/2, HTTP/1.1 keep-alive, bodies, streaming, redirect) and a small NIO WebSocket client against an in-process NIO test server, with a throwaway root as the only anchor. No client depends on the system resolving `*.localhost` (macOS 27 does, macOS 15 on CI doesn't): curl resolves those names itself, and the WebSocket client connects to 127.0.0.1 and sends the name for SNI.
14. **DNS.** The DNS server, resolver files, the setup sheet and Remove everything.
    - `LocalDNS`: UDP and TCP on 127.0.0.1 and ::1, port 53053. Served names (exact or one-label wildcard): A 127.0.0.1, AAAA ::1, an empty NOERROR answer for other types (browsers ask for HTTPS records); TTL 5 s. Everything else is forwarded over UDP to the first `nameserver` in /etc/resolv.conf (2 s, then SERVFAIL), so real names under a served domain keep working.
    - `ResolverFiles`: one file per domain (a wildcard's file is its base), each starting with a "Managed by Burrow" marker. Only marked files are rewritten or removed; another tool's file of the same name is reported as a conflict and left alone. Changes are staged in a temporary folder and applied with one `osascript … with administrator privileges` script that only installs and removes files. Removals wait for the next prompt (setup or Remove everything): while Burrow runs, a leftover file is harmless because unknown names are forwarded.
    - `LocalHTTPS` (BurrowCore, `@MainActor @Observable`): rebuilds the route table from the config, the activation order and tunnel states (up → ready, starting → "Connecting", conflict or failed → the reason). Runs the proxy and DNS while Local HTTPS is on, a domain is configured and a root exists; restarts them when ports change; reports `off`, `needsSetup([trustRoot, pointDomains])`, `running` or `problem`. Steps needing a password run only from the window's Set Up button; the window opens by itself once per new step.
    - Remove everything: stops serving, removes Burrow's resolver files (one prompt), untrusts and deletes the root and certificates. Domains stay in the config.
    - Settings gained a Local HTTPS section (on/off, HTTPS port, HTTP redirect and its port, "Certificates and DNS…").
    - Tests cover DNS (dig over UDP and TCP, forwarding, SERVFAIL), resolver files (temporary folder, current user) and the service end to end (fake trust; curl through the real proxy). The real password prompts, trust and browsers need a manual run on a Mac.
15. **UI and release.** Tunnel HTTPS section, menu links, Port Overview, Settings and trust helpers, docs, Burrow 1.1.
    - Editor: local tunnels have an HTTPS checkbox with domain, path, Strip path and Host header (keep the domain, or `localhost:<port>`), an Open button and a link to the setup window. Turning it off keeps the settings aside until saving. The first domain suggested is `<project>.test`, then `<name>.<project>.test`. Projects have a Local Sites section (name, port on this Mac, the same HTTPS fields). Site issues are scoped per site (`EntityIssues.sites`).
    - Menu: an active project lists its HTTPS domains (not wildcards) as "https://…" items that open the browser. A project with only sites can be turned on.
    - Port Overview: a Domain column and a row per local site.
    - Setup window: "Other browsers and tools": Firefox's `security.enterprise_roots.enabled` per profile (read from `user.js`/`prefs.js`, never changed), the shell lines with Copy, and the root certificate in Finder.
    - Validator: local and SOCKS tunnels below port 1024 on loopback warn that macOS won't let them start.

### 12.5 Testing

- **Unit:** route matching (paths, wildcards, conflicts); DNS packet encoding and decoding; certificate contents (SAN, EKU, validity) checked with `SecTrust` against the test root as a custom anchor; config round-trips.
- **Integration:** the proxy against a local HTTP, WebSocket and SSE test server, using a throwaway root as the anchor, so tests never change system trust or `/etc/resolver`. The DNS server queried with `dig @127.0.0.1 -p 53053`.
- **Manual:** Safari, Chrome and Firefox; Vite hot reload over WSS; the setup sheet and Remove everything; port 443 taken by another app.

### 12.6 Risks

- **Real domains go dark while Burrow isn't running.** The resolver file stays, but nothing answers on 53053, so the real `dev.prisgruvan.se` doesn't resolve on this Mac until Burrow starts or the domain is removed. The editor's warning says so.
- **Browsers with their own DNS-over-HTTPS** (Chrome or Firefox with a custom provider) skip `/etc/resolver`, so the domain resolves to the real site. Detect where possible and document.
- **An unrestricted trusted root** can sign for any site; its key is non-exportable, and Remove everything undoes the trust in one step.
- **Port 443 contention** with Docker, Valet, Caddy and similar; reported with the process holding it, as for tunnels.
- **Dev servers rejecting the Host header** (Vite's `allowedHosts`, Next's dev origins): the status page and log recognise the typical 403 and suggest the Host header switch.
- **Admin prompts without a helper:** writing `/etc/resolver` via an admin prompt from a hardened-runtime app must be verified early in milestone 14; a privileged helper (`SMAppService` daemon) is the fallback.
- **Low-port tunnels:** a local tunnel on a port below 1024 can't bind 127.0.0.1 without root (ssh can't use the lo0 trick). A follow-up should warn in the editor; binding the wildcard instead would expose the port to the LAN.
- **Dependencies** grow beyond §8's list: swift-nio, swift-nio-ssl, swift-nio-http2, swift-certificates and swift-crypto.
