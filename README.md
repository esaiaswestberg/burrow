<p align="center"><img src="docs/images/icon.png" width="128" height="128" alt="Burrow's icon: a hare peeking out of its burrow"></p>

<h1 align="center">Burrow</h1>

<p align="center">SSH port tunnels, one click away in the macOS menu bar.</p>

Burrow keeps the SSH tunnels you use every day in the menu bar. You set up **machines** (the SSH hosts to go through) and **projects** (sets of ports you use together, like the database and cache of one app), then turn projects on and off with a click or a hotkey.

- **Your own ssh.** Burrow runs the Mac's `/usr/bin/ssh`, so your keys, ssh-agent, `~/.ssh/config`, ProxyJump and everything else work as they do in Terminal. Machines can come straight from your ssh config.
- **Every kind of forward.** Local (`-L`), remote (`-R`) and SOCKS (`-D`) tunnels, through one shared connection per machine.
- **No port surprises.** Burrow checks for clashes inside a project, between active projects and with other apps, and names the process holding a port. Tunnels that clash are skipped and the rest start.
- **Logins handled.** Key passphrases, passwords, 2FA codes and host key checks are asked in native dialogs, and secrets can be saved in Keychain.
- **Stays up.** Reconnects with backoff after drops, sleep and network changes, re-checks forwards in the background, and brings your projects back when it starts.
- **Plain-text config.** Everything lives in `~/.config/burrow/config.yaml`, which you can edit by hand or keep in your dotfiles. Burrow reloads it on save.
- Notifications, global hotkeys, hooks that run when a project comes up or goes down, project import and export, and launch at login.

## Install

With [Homebrew](https://brew.sh):

```bash
brew install --cask esaiaswestberg/burrow/burrow
```

Or download the DMG from the [latest release](https://github.com/esaiaswestberg/burrow/releases/latest) and drag Burrow to Applications.

Burrow needs macOS 14 Sonoma or later and runs natively on Apple silicon and Intel Macs. It updates itself; choose **Check for Updates…** in the menu to check now.

## Getting started

The first time Burrow opens, a short guide imports hosts from your `~/.ssh/config` and helps you create a first project. Afterwards:

- Click the hare in the menu bar to turn projects on and off and see each machine's state. A dot on the hare means something needs a look: orange for skipped ports or reconnecting, red for errors.
- **Open Burrow…** (⌘O in the menu) edits machines and projects, lists every forwarded port, and shows the logs.
- **Settings…** (⌘,) covers launch at login, notifications, reconnecting and the menu hotkey.

## Configuration

Burrow's window and the config file are two views of the same thing. The file is `~/.config/burrow/config.yaml` (or `$XDG_CONFIG_HOME/burrow/config.yaml`), and [docs/config.sample.yaml](docs/config.sample.yaml) documents every field. A small example:

```yaml
machines:
  - id: bastion
    name: Prod bastion
    sshConfigAlias: prod-bastion

projects:
  - id: shop
    name: Shop backend
    hotkey: ctrl+opt+1
    tunnels:
      - id: shop-postgres
        name: Postgres
        machine: bastion
        local:
          port: 5432
          to: db.internal:5432
      - id: shop-redis
        name: Redis
        machine: bastion
        local:
          port: 6379
          to: cache.internal:6379
```

`local` listens on this Mac and connects to `to` from the machine; `remote` listens on the machine; `dynamic` is a SOCKS proxy.

Hooks run with `/bin/zsh -lc` and get `BURROW_PROJECT`, `BURROW_PROJECT_ID`, `BURROW_EVENT` (`up` or `down`) and `BURROW_PORTS`.

Passwords and passphrases are never written to the config file. Burrow keeps them in your login Keychain, and only after a login with them has worked.

## Limits

- Ports below 1024 work without a helper on current macOS, which allows unprivileged binds. If a bind still fails, Burrow says so rather than asking for admin rights.
- Burrow isn't sandboxed: it runs ssh and your hook commands, and looks up which process holds a port.

## Building from source

You need Swift 6 (Xcode 16 or the Command Line Tools).

```bash
make test
```

```bash
make app
```

`make app` writes `build/Burrow.app`, signed ad hoc for local use. `make run` builds and opens it. Development builds don't update themselves.

The app icon is drawn in code; after changing [scripts/make-icon.swift](scripts/make-icon.swift), run `make icon`. Releases are built by GitHub Actions; [docs/releasing.md](docs/releasing.md) explains the setup.

## License

[MIT](LICENSE)
