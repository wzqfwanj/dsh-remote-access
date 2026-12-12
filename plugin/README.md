# dsh-remote-access

A DSH bundle that keeps **remote access to the running DSH Web GUI** alive: a
loopback relay plus an SSH reverse tunnel, supervised by the Host plugin.

```
remote browser ──HTTPS──▶ reverse proxy (Caddy/nginx)
                          │  adds X-Dsh-Relay-Key
                          ▼
                  jump host 127.0.0.1:<remotePort>
                          │  SSH reverse tunnel
                          ▼
                  this machine 127.0.0.1:<localPort>
                          │  relay.py (adds the DSH browser-session cookie)
                          ▼
                  this DSH Web GUI 127.0.0.1:<webPort>
```

The relay strips nothing and rewrites `Host`/`Origin`/`Referer` to the loopback
authority; it signs a DSH browser-session cookie with the persistent secret in
`~/.dsh/.credentials.yaml`, so the remote browser skips the launch-token URL.

## Requirements

- DSH `0.2.3-alpha.2` or `0.3.0-rc.1` (declared as
  `engines.dsh: ^0.2.3-alpha.2 || ^0.3.0-rc.1`). The Host half only reads
  `ctx.get('webServer').port`, which both releases provide.
- Python 3.9+ on `PATH` (or set `pythonExe`).
- An SSH destination you can reach without a password prompt: a
  `~/.ssh/config` alias (recommended) or `user@host`, with key authentication.
- A reverse proxy on that host that terminates TLS and forwards to
  `127.0.0.1:<remotePort>` while adding the `X-Dsh-Relay-Key` header.

## Install

Install this `plugin/` directory as a DSH bundle:

- **Plugins → Add plugin** and pick this directory, or
- `plugin_manager` `action: install_bundle` with `target` set to this directory.

The bundle inserts one Host row, `remote-access`.

## Configure

Set the row's `config` in your profile's `cordis.patch.yml` (or through the
plugin's configuration form). Omitted keys use these defaults:

| Key | Default | Meaning |
| --- | --- | --- |
| `sshHost` | `` (empty) | SSH destination, e.g. `aliyun` or `user@1.2.3.4`. Empty keeps the tunnel off. |
| `localPort` | `3080` | Loopback port the relay binds (127.0.0.1 only). |
| `remotePort` | `3080` | Loopback port opened on the jump host. |
| `pythonExe` | `python` | Interpreter that runs the bundled `relay/relay.py`. |
| `dataDir` | `~/.dsh/remote-access` | Holds `relay-key.txt` and `desktop-web-port.txt`. |
| `credentialsFile` | `~/.dsh/.credentials.yaml` | DSH credentials store the relay reads the signing secret from. |
| `publicUrl` | `` (empty) | Optional address printed in the log. |
| `startRelay` | `true` | Supervise the relay. |
| `startTunnel` | `true` | Supervise the SSH tunnel. |
| `healthIntervalMs` | `20000` | Health-pass interval (minimum 2000). |

Example row override:

```yaml
- id: remote-access-tunnel
  name: dsh-remote-access
  config:
    sshHost: aliyun
    localPort: 3080
    remotePort: 3080
    publicUrl: https://dsh.example.com/
```

## Reverse proxy snippet

```caddy
dsh.example.com {
	forward_auth @sso_protected 127.0.0.1:8340 {
		uri /auth
	}
	reverse_proxy 127.0.0.1:3080 {
		header_up X-Dsh-Relay-Key "<contents of ~/.dsh/remote-access/relay-key.txt>"
		flush_interval -1
	}
}
```

The relay rejects requests without the matching key (403), and refuses to bind
anything except `127.0.0.1`.

## Behaviour

- **Adoption, not duplication.** If a relay already listens on `localPort`, and
  the jump host really serves `remotePort` end to end (a request through the
  tunnel returns 200), the plugin monitors it and does not start a second one.
  The shell watchdog in this repository can therefore keep running side by side.
- **Dead tunnels are detected.** An sshd session whose client died keeps the
  forwarded port bound and answers nothing. The plugin probes through the tunnel
  instead of trusting the port, kills such a leftover session, and starts a fresh
  forward.
- **Port changes follow.** The current Host Web port is written to
  `desktop-web-port.txt`; the relay re-reads it when its mtime changes, so a DSH
  restart that picks a new port does not need a relay restart.
- **Lifecycle.** Processes the plugin started are killed when the bundle is
  disabled or the Host unloads. Because they are ordinary child processes, a
  relay that was already running when DSH exits stays alive and is adopted on
  the next boot.

## Limitations

- The tunnel needs an interactive or key-based SSH login; the plugin never asks
  for a password.
- The plugin does not install autostart entries and does not edit your reverse
  proxy; both remain manual.
- Without `sshHost`, only the loopback relay runs (useful behind a proxy on the
  same machine).
- The relay forwards the DSH Web GUI as-is: whoever reaches it still has to pass
  the proxy's own authentication, and the DSH cookie it forges is valid for a
  local loopback authority only.
