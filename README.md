# firefight

Simple Flutter/Rust app for firing off arbitrary commands on a task across a fleet of Linux machines.

An administrator configures reusable tasks in a control deck, drags them onto host machines and starts
them. Every assigned host shows the live countdown, and when it finishes the host runs the task's
actions (play a sound, run a command such as `loginctl lock-session` or `systemctl poweroff`). The server
never runs actions itself.

### Quick links
- [Overview](#overview)
  - [Components](#components)
  - [Getting started](#getting-started)
  - [Android control deck](#android-control-deck)
  - [Pre-configured deployment](#pre-configured-deployment)
  - [Running as services](#running-as-services)
  - [TLS behind a reverse proxy](#tls-behind-a-reverse-proxy)
  - [Security model](#security-model)
- [Development](#development)

## Overview

### Components

| Component                        | Where it runs      | What it does                                                                   |
|----------------------------------|--------------------|--------------------------------------------------------------------------------|
| `firefight-server` (Rust)        | one machine        | Stores tasks and hosts, drives task state, pairs agents                        |
| `firefight-agent` (Rust)         | every host machine | Mirrors its assigned tasks, runs actions when they finish                      |
| `app` (Flutter, `--mode=server`) | admin machine      | Control deck: create/edit/start tasks, approve hosts, drag-and-drop assignment |
| `app` (Flutter, Android)         | admin's phone      | The same control deck, laid out for a phone                                    |
| `app` (Flutter, `--mode=client`) | host machines      | Display of the tasks assigned to this machine                                  |

```
 Flutter control deck ──REST + WebSocket──▶ firefight-server ◀──WebSocket── firefight-agent ◀── Flutter client display
                                                                         (runs the actions)      (127.0.0.1 only)
```

Agents schedule the finish locally from the server's deadline, so a short network outage right before a
task ends does not stop the actions from running. Each run fires at most once per agent.

v1 supports **Countdown** and **At a time** (once, daily, weekdays or specific days) tasks, and **Sound**
and **Command** actions. Actions can start in parallel or wait for the previous one to finish.
Bundled sounds are `gong`, `chime` and `bell`. Any absolute path to a wav/ogg/flac/mp3 file on the host
also works.

### Getting started

Everything builds inside the dev shell. `just build` enters it for you and builds the release server,
agent and Linux app:

```bash
just build
# or by hand
nix develop
cargo build --release
(cd app && flutter build linux --release)
```

1. **Start the server** on the machine that coordinates the fleet:
   ```bash
   ./target/release/firefight-server            # listens on 0.0.0.0:7878
   ```
   On first start it creates an admin token in `~/.local/share/firefight/admin_token`.

2. **Open the control deck** on the same machine. It picks up the admin token automatically:
   ```bash
   app/build/linux/x64/release/bundle/firefight --mode=server --server=localhost:7878
   ```
   From another machine, pass `--token=<admin token>` or paste the token into the settings screen.

3. **Start an agent** on each host machine:
   ```bash
   ./target/release/firefight-agent --server <server-host>:7878 --name "Front desk"
   ```
   The host appears under **Awaiting approval** in the control deck. Approve it, and the agent receives
   and stores its token in `~/.config/firefight/agent.toml`.

4. **Optionally show the client display** on the host machine by having the agent run it (add this to
   the agent's command line):
   ```bash
   --display app/build/linux/x64/release/bundle/firefight
   ```

5. **Create a task** with **+ New task**, drag its card onto a host, and press **Start** (or **Arm**
   for scheduled tasks).

Settings passed on the command line are remembered in `~/.config/firefight/app.json`.

The client display runs for as long as the agent does. The agent starts it a few seconds after starting
itself, relaunches it whenever it exits and stops it along with itself; options for the display go in
`--display-arg` (e.g. `--display-arg --start-hidden`). The display can't be quit and has no settings. It
lives in the system tray: closing its window hides it, a click on the tray icon brings it back (a double
click on GNOME), and it comes to the front by itself when one of its tasks starts firing, unless the
task is set not to. Start it with `--start-hidden` to go straight to the tray, or `--no-tray` to run without
one, in which case closing the window minimizes it. The tray needs a panel that hosts StatusNotifierItems
(most do; GNOME needs the AppIndicator extension).

### Android control deck

The Android app is the same control deck as the Linux one. It talks to the same server, so tasks, hosts
and assignments stay in sync across every deck and client display. The phone only stores the server
address and admin token.

```bash
just build android                         # build/firefight-release.apk, signed with the debug key
just install android                       # build it and install it on a USB-connected phone
```

On first launch enter the server's address (`https://<server-name>` behind a TLS proxy, or
`<server-host>:7878` on a trusted LAN) and the admin token from the server's data directory. On a phone, tasks and hosts are on separate tabs: assign tasks with
**Assign tasks…** in a host's ⋮ menu (or long-press and drag a task card where both are visible).
Android only trusts certificates from public CAs, so give the proxy one (e.g. Let's Encrypt).

### Pre-configured deployment

For fleets set up by configuration management (a NixOS module lives in
[nixos-config](https://github.com/phR0ze/nixos-config) under `modules/services/native/firefight`), every
piece can start already connected and keyed:

| Flag                                  | Effect                                                                     |
|---------------------------------------|----------------------------------------------------------------------------|
| `firefight-server --admin-token-file` | Use this admin token instead of generating one in the data directory       |
| `firefight-server --enroll-key-file`  | Agents presenting this shared key are approved automatically               |
| `firefight-server --config`           | Declarative tasks (below)                                                  |
| `firefight-agent --enroll-key-file`   | Present the shared key, so no manual approval is needed                    |
| `firefight-agent --system`            | Run as a system service that follows the desktop session (below)           |
| `firefight-agent --login-command`     | With `--system`: the command the **Log in** action runs                    |
| `firefight --token-file=<path>`       | Control deck reads the admin token from a file instead of the command line |

The `--config` file declares tasks by a stable `key` (the task id is derived from it):

```json
{
  "tasks": [{
    "key": "lab-closes",
    "name": "Lab closes",
    "kind": { "type": "countdown", "duration_secs": 900 },
    "actions": [{ "kind": { "type": "command", "cmd": "loginctl lock-session" }, "mode": "after_previous" }],
    "focus_on_fire": true
  }]
}
```

Declared tasks are managed: every server start rewrites them (edits made in the deck don't survive a
restart), and a task removed from the file is deleted. Which hosts get them is up to the control deck:
the config never assigns or unassigns anything, and tasks created in the deck are left alone.
`kind` and `actions` use the same JSON as the admin API (`at_time` tasks take `"time": "HH:MM"` and a
`repeat`).

### Running as services

Example systemd user units are in [`contrib/systemd`](contrib/systemd). The agent unit runs inside the
graphical session so sounds and session commands work. `loginctl lock-session` and, on most
distributions, `systemctl poweroff` are allowed for the active local user by polkit. Anything needing more
privileges must be granted explicitly (polkit rule or sudoers entry). The agent never escalates by itself.

#### System mode

With `--system` the agent runs as a root system service from boot instead (example unit:
[`contrib/systemd/firefight-agent-system.service`](contrib/systemd/firefight-agent-system.service)). The
machine then appears in the control deck once, whether or not anyone is logged in. Credentials are kept in
`$STATE_DIRECTORY/agent.toml` (default `/var/lib/firefight-agent/agent.toml`).

* The agent asks logind which graphical session is on the screen (`seat0`). When someone logs in, it starts
  the client display inside their session, as them; it stops the display when they log out.
* Commands and sounds run as the logged-in user with their session's environment, so the display, D-Bus
  and audio work as before. With nobody logged in they are skipped and reported as skipped.
* Two built-in actions, **Log in** and **Unlock**, run as root. **Log in** runs the `--login-command` set on
  the host (never sent by the server) and is skipped if someone is already logged in. **Unlock** runs
  `loginctl unlock-sessions`.

Agents older than 0.5 can't read tasks that contain **Log in** or **Unlock** and ignore their whole
assignment update, so upgrade every agent before adding those actions.

### TLS behind a reverse proxy

The server speaks plain HTTP/WebSocket. To encrypt traffic, run it behind a reverse proxy that
terminates TLS and forwards to it on loopback:

1. Bind the server to loopback: `firefight-server --bind 127.0.0.1:7878`.
2. Proxy `https://<server-name>` to `127.0.0.1:7878`, passing WebSocket upgrades through (the deck
   uses `/api/admin/ws`, agents `/api/agent/ws`). Only the server needs the proxy: agents and decks
   only make outbound connections.
3. Point the agents (`--server https://<server-name>`) and decks (`--server=https://<server-name>`)
   at it. Requests and WebSockets then use `https://` and `wss://`.

Recommended proxy TLS settings: TLS 1.3 only, key exchange restricted to the post-quantum hybrid
`X25519MLKEM768` (agents and the Linux deck both offer it), and a P-384 or ML-DSA certificate. Agents
trust the system's CA store (or the bundle in `SSL_CERT_FILE`). The deck warns **Not encrypted** when
it talks plain HTTP to another machine.

### Security model

* The server can make approved hosts run **arbitrary shell commands as the agent's user**. Only approve
  machines you recognise, and protect the admin token like a password.
* In system mode commands run as the user logged in on the screen, not as root. The server can only make
  the agent use root through the built-in **Log in** (whose command is set on the host) and **Unlock**.
* New agents start as *pending* and receive nothing until approved. On approval the server issues a
  per-host token; only its SHA-256 hash is stored on the server. A host removed from the deck loses
  its token immediately.
* With `--enroll-key-file`, anyone holding the enrollment key can add an approved host, so treat it
  like the admin token. Removing a host in the deck still revokes it; it can only come back by
  enrolling again with the key.
* The admin API requires the admin token as an `Authorization: Bearer` header, never in the URL, so
  it stays out of proxy logs.
* The server itself speaks plain HTTP/WebSocket. Without a TLS proxy in front of it (see above), the
  admin token, host tokens and task commands cross the network in clear text: use that only on a
  trusted LAN.
* The agent's display socket only listens on `127.0.0.1`.

## Development

```bash
nix develop
cargo test                          # core logic, server hub, agent, and a server+agent end-to-end test
cargo clippy --all-targets
(cd app && flutter analyze && flutter test)
```

Layout:

```
crates/core     shared models, wire protocol, schedule math, run state machine
crates/server   firefight-server (axum)
crates/agent    firefight-agent (tokio, rodio)
app/            Flutter app (control deck + client display; Linux and Android)
contrib/        systemd user units
docs/design     UI mockups
```

### Run locally

Each component runs in the foreground of its own terminal. Running a target again stops the previous
run of it first, so `just run <target>` also restarts it. Outside the dev shell the targets enter it
themselves.

| Command            | Runs                                                                                           |
|--------------------|------------------------------------------------------------------------------------------------|
| `just run server`  | Server with a throwaway data dir (`/tmp/ff-test`)                                              |
| `just run deck`    | Control deck, debug build with hot reload (press `r` to reload after edits)                    |
| `just run agent`   | Agent named "Test box" with a throwaway config                                                 |
| `just run client`  | Optional: the client display                                                                   |
| `just run android` | Optional: the Android control deck on a USB-connected phone or in an emulator, with hot reload |

Start the server first: the deck reads its admin token from the data dir. `just run android` uses a
USB-connected phone when there is one; otherwise it boots the emulator (KVM accelerated; the device
persists in `~/.local/share/firefight-emulator`) unless it is already running, and leaves it running on
restarts. Inside the emulator the host is `10.0.2.2`, so connect the app to `10.0.2.2:7878`. The exact
commands are in the [`justfile`](justfile); bare `just` lists the rest, including `install`,
`bump [rust|app] [patch|minor|major]` and `clean`.
