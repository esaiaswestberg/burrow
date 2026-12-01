<p align="center"><img src="docs/images/icon.png" width="128" height="128" alt="Burrow's icon: a hare peeking out of its burrow"></p>

<h1 align="center">Burrow</h1>

<p align="center">SSH tunnels and local HTTPS, one click away in the macOS menu bar.</p>

<p align="center"><img src="docs/images/demo.gif" width="880" alt="Turning on a project from Burrow's menu: Safari shows Burrow's &quot;Shop is off&quot; page for https://shop.test, then reloads into the shop once the project's tunnels are up"></p>

Burrow keeps the SSH tunnels you use every day in the menu bar. You set up **machines** (the SSH hosts to go through) and **projects** (sets of ports you use together, like the database and cache of one app), then turn projects on and off with a click or a hotkey.

- **Your own ssh.** Burrow runs the Mac's `/usr/bin/ssh`, so your keys, ssh-agent, `~/.ssh/config`, ProxyJump and everything else work as they do in Terminal. Machines can come straight from your ssh config.
- **Every kind of forward.** Local (`-L`), remote (`-R`) and SOCKS (`-D`) tunnels, through one shared connection per machine.
- **No port surprises.** Burrow checks for clashes inside a project, between active projects and with other apps, and names the process holding a port. Tunnels that clash are skipped and the rest start.
- **Logins handled.** Key passphrases, passwords, 2FA codes and host key checks are asked in native dialogs, and secrets can be saved in Keychain.
- **Stays up.** Reconnects with backoff after drops, sleep and network changes, re-checks forwards in the background, and brings your projects back when it starts.
- **Plain-text config.** Everything lives in `~/.config/burrow/config.yaml`, which you can edit by hand or keep in your dotfiles. Burrow reloads it on save.
- **Local HTTPS.** Give a tunnel (or any port on your Mac) a domain like `shop.test`, and `https://shop.test` works in every browser: Burrow answers DNS for it, serves a trusted certificate from its own local certificate authority, and proxies to the port, WebSockets and HTTP/2 included.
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

<img src="docs/images/menu.png" width="320" align="right" alt="Burrow's menu: projects with checkmarks for the active ones and their https links, then each machine's connection state">

- Click the hare in the menu bar to turn projects on and off and see each machine's state. A dot on the hare means something needs a look: orange for skipped ports or reconnecting, red for errors.
- **Open Burrow…** (⌘O in the menu) edits machines and projects, lists every forwarded port, and shows the logs.
- **Settings…** (⌘,) covers launch at login, notifications, reconnecting and the menu hotkey.

<br clear="right">

<p align="center"><img src="docs/images/project-editor.png" width="840" alt="Burrow's window editing the Shop project: a hotkey, an Active switch, and tunnels with their machine, ports and HTTPS domain"></p>

<p align="center"><img src="docs/images/port-overview.png" width="840" alt="Port Overview: every forwarded port with its tunnel, project, machine, target, domain and status"></p>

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

## Local HTTPS

In a project, tick **HTTPS** on a local tunnel and give it a domain, optionally with a path such as `/api`. For a dev server running on your Mac itself, use **Add Site** under Local Sites instead. The first time, Burrow opens a short setup:

1. It creates its own certificate authority and asks macOS to trust it (your password).
2. It writes a file in `/etc/resolver` for each domain so the name points to this Mac (an administrator password).

<p align="center"><img src="docs/images/local-https.png" width="480" alt="The Local HTTPS window: serving https://docs.test and https://shop.test"></p>

After that, `https://<domain>` reaches the port whenever the project is on. Turned off, the domain shows a Burrow page saying so, which reloads by itself. The Burrow menu lists each domain under its project.

- **Names:** any domain works. Names under `.test` can never be real sites; a real domain such as `dev.example.com` hides the real site on this Mac while Burrow serves it, and the editor warns about that. A wildcard like `*.shop.test` covers one label (`acme.shop.test`).
- **Host header:** dev servers see the real domain by default. If one rejects it (Vite says "Blocked request … not allowed"), choose **Host header → localhost** for that tunnel, or allow the name in the server's config.
- **Firefox and browsers based on it** (Zen, LibreWolf, Floorp, Waterfox) read macOS's certificates only when they start: quit and reopen them after setting up, or they keep warning about the certificate. The same goes after Remove Everything.
- **Other tools:** Safari and Chrome trust Burrow's certificates right away. **Settings → Certificates and DNS… → Other browsers and tools** checks Firefox and gives the lines to add to `~/.zshrc` for Node, Bun, Deno, curl and Python.
- **Ports:** HTTPS on 443 and a redirect from 80 by default, both changeable in Settings. They're only reachable from this Mac.
- **Removing it:** **Remove Everything…** in the same window stops serving, removes Burrow's `/etc/resolver` files, and untrusts and deletes its certificates.

The certificate authority's private key stays in your login Keychain. Anyone holding it could make certificates your Mac trusts for any site, so Burrow never exports it, and Remove Everything deletes it.

## Limits

- macOS lets ordinary apps use ports below 1024 only on all network addresses, so a tunnel on such a port (bound to 127.0.0.1) can't start; the editor warns about it. Serve it at `https://<domain>` with Local HTTPS instead, which handles ports 443 and 80 without admin rights.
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
