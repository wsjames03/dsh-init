# DSH Init

Configuration and management scripts for running **DeepSeek Harness (DSH)**
as a background Windows service, reachable over HTTPS from the LAN and from a
VPN, with a cookie-based login page in front of it.

> **This repo holds source only.** Certificates, private keys, credentials,
> logs and Caddy PKI state live in the runtime directory (`C:\Caddy` by
> default) and are deliberately excluded via `.gitignore`.

---

## Architecture

```
browser / phone
      |
      | HTTPS :443  (TLS terminated here)
      v
   +---------+
   |  Caddy  |   DSHCaddy  - reverse proxy, serves the LAN/VPN certificate
   +---------+
      |
      | HTTP 127.0.0.1:3081
      v
   +------------------+
   |  auth gateway    |   DSHGateway - login page, cookie session, WS passthrough
   +------------------+
      |
      | HTTP 127.0.0.1:3080
      v
   +---------+
   |   dsh   |   DSHWeb - the DSH web UI itself
   +---------+
```

Three Windows services, registered with **NSSM**, started manually (no
auto-start on boot):

| Service      | Process                  | Port | Depends on   |
| ------------ | ------------------------ | ---- | ------------ |
| `DSHWeb`     | `node bin.js web`        | 3080 | -            |
| `DSHGateway` | `node auth-gateway.js`   | 3081 | `DSHWeb`     |
| `DSHCaddy`   | `caddy run`              | 443  | `DSHGateway` |

Startup order is enforced by service dependencies: `DSHWeb -> DSHGateway -> DSHCaddy`.

---

## Tech stack

| Layer          | Technology                                                    |
| -------------- | ------------------------------------------------------------- |
| Host runtime   | Windows 10/11, PowerShell 5.1                                 |
| Product        | DeepSeek Harness `@deepseek-ai/dsh` (npm global install)      |
| Service wrapper| [NSSM](https://nssm.cc/)                          |
| TLS / proxy    | [Caddy](https://caddyserver.com/) 2.x (Chocolatey)            |
| Auth gateway   | Node.js, built-in `http` / `crypto` / `net` modules only      |
| Certificates   | Self-signed local CA (RSA 4096, 10 years), 258-entry SAN      |
| Package mgr    | Chocolatey (`caddy`, `nssm`)                                  |

No external Node dependencies - the gateway uses only the standard library.

---

## Repository layout

```
dsh-init/
├── README.md                   this file
├── .gitignore                  excludes keys, certs, logs, credentials
│
├── auth-gateway.js             login page + cookie session + reverse proxy
├── Caddyfile                   Caddy template (deploy to C:\Caddy)
│
├── dsh-service.ps1             register / start / stop / status  (core)
├── dsh-console.ps1             interactive menu console
├── dsh-toggle.ps1              double-click start-or-stop toggle
├── dsh-launcher.ps1            crash-proof wrapper for the console
│
├── make-shortcut.ps1           create "DSH Console.lnk"
├── make-toggle-shortcut.ps1    create "DSH Toggle.lnk"
├── make-web-shortcut.ps1       create "DSH Web.lnk" (opens the site + token)
├── make-icon.ps1               build dsh.ico and apply it to shortcuts
│
├── clean-dsh-workspace-acl.ps1 remove restricted-sandbox ACL residue
│
└── docs/
    ├── session-corruption-recovery.md  "corrupt session log" / service-unavailable
    └── sandbox-modes-analysis.md       why confined modes fail on Windows
```

### Runtime directory (NOT in this repo)

```
C:\Caddy\
├── Caddyfile                   deployed copy of the template above
├── auth-gateway.js             deployed copy
├── certs\  dsh.crt  dsh.key    site certificate + PRIVATE KEY
├── data\   caddy\pki\...       local CA + root PRIVATE KEY
├── config\                     Caddy autosave state
├── logs\   *.out.log *.err.log service stdout/stderr
└── access.log                  request log
```

---

## Fresh setup

### 1. Prerequisites

```powershell
choco install caddy nssm -y
# dsh must already be installed globally:
npm install -g @deepseek-ai/dsh
node --version    # v20+ recommended
```

### 2. Set the gateway password

The password is never stored in this repo. Set it once, at user scope:

```powershell
[Environment]::SetEnvironmentVariable('DSH_AUTH_PASS', 'your-strong-password', 'User')
```

`dsh-service.ps1 -Action install` reads this variable and passes it to the
`DSHGateway` service as a process environment entry.

Optional variables:

| Variable            | Default              | Meaning                                          |
| ------------------- | -------------------- | ------------------------------------------------ |
| `DSH_AUTH_USER`     | `alice`              | Gateway username                                 |
| `DSH_RUNTIME_DIR`   | `C:\Caddy`           | Where live config, certs and logs live           |
| `DSH_HOME`          | `<USERPROFILE>\.dsh` | DSH state directory - see the warning below      |
| `DSH_LAN_IP`        | `192.168.1.100`      | Address dsh advertises and shortcuts open        |
| `DSH_TRUSTED_HOSTS` | `$DSH_LAN_IP`        | Comma-separated Host authorities dsh will accept |

Example for a host at `192.168.1.50` reachable over a VPN on `10.8.0.x`:

```powershell
[Environment]::SetEnvironmentVariable('DSH_LAN_IP', '192.168.1.50', 'User')
[Environment]::SetEnvironmentVariable('DSH_TRUSTED_HOSTS', '192.168.1.50,10.8.0.0/24', 'User')
```

> ### ⚠️ `DSH_HOME` is the single easiest way to break the whole UI
>
> Session logs live at `%DSH_HOME%\sessions\<encoded-cwd>\session-<id>\session.v4.jsonl.zstd`,
> and each log's first line records the `cwd` it belongs to. If `DSH_HOME`
> points somewhere other than where the sessions actually are, dsh throws
> `corrupt session log`, the `workspace` extension fails to activate, and the
> whole dependency chain collapses:
>
> ```
> workspace -> workspaceRegistry -> sessionController -> directoryPickerController
> ```
>
> The visible symptom is usually an unrelated-looking frontend error such as
> `directoryPickerController is unavailable`.
>
> **Never derive `DSH_HOME` from `$env:APPDATA` or `$env:USERPROFILE` when
> installing a service.** Services run as `LocalSystem`, where those resolve
> under `C:\Windows\System32\config\systemprofile`. The install path therefore:
>
> - resolves `DSH_HOME` up front (env var, then `<USERPROFILE>\.dsh`)
> - refuses to run if `USERPROFILE`/`APPDATA` disagree with it
> - **reads the value back from the service registry after install** and throws
>   if it does not match

### 3. Create the runtime directory and certificate

```powershell
New-Item -ItemType Directory -Force C:\Caddy\data, C:\Caddy\config, C:\Caddy\certs, C:\Caddy\logs
Copy-Item .\Caddyfile, .\auth-gateway.js C:\Caddy\
```

Generate a self-signed CA and a multi-SAN site certificate covering the LAN
address and any VPN range you need. Windows cannot
issue this with `New-SelfSignedCertificate` alone in a portable way, so use
the PowerShell/.NET snippet kept in the project history, or:

```powershell
# simpler: let Caddy mint a local CA certificate for the LAN address only
caddy run --config C:\Caddy\Caddyfile
# then point tls at the generated files under C:\Caddy\data\caddy\certificates
```

### 4. Register and start the services

```powershell
# elevate first
powershell -NoProfile -ExecutionPolicy Bypass -File .\dsh-service.ps1 -Action install
powershell -NoProfile -ExecutionPolicy Bypass -File .\dsh-service.ps1 -Action start
```

### 5. Create the desktop shortcuts

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\make-shortcut.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\make-toggle-shortcut.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\make-web-shortcut.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\make-icon.ps1
```

### 6. Firewall

Allow 443 only from trusted networks:

```powershell
# Restrict to your LAN and VPN ranges; private RFC1918 ranges are examples.
New-NetFirewallRule -DisplayName "Caddy DSH (LAN only)" `
  -Direction Inbound -Protocol TCP -LocalPort 443,80 `
  -RemoteAddress 192.168.1.0/24,10.8.0.0/24 `
  -Action Allow -Profile Private
```

Ports 3080 and 3081 must **not** be opened: they stay on loopback.

---

## Daily use

| Shortcut       | What it does                                              |
| -------------- | --------------------------------------------------------- |
| `DSH Toggle`   | one click: stop if running, start if stopped              |
| `DSH Console`  | menu: start/stop/restart, logs, install/uninstall, token  |
| `DSH Web`      | opens the site in the browser, with the launch token       |

Access:

```
LAN      https://192.168.1.100/?token=<launch token>
Local    https://localhost/            (no password required)
```

The launch token rotates every time `DSHWeb` restarts. It is printed to the
service log and surfaced by the Console/Toggle scripts. Browsers keep the
session cookie, so the plain address works after the first sign-in.

### Console menu

```
[1] Start services          [8] Uninstall services
[2] Stop services           [9] Reinstall services
[3] Restart services        [0] Exit (services keep running)
[4] View logs
[5] Restart + open browser
```

---

## Authentication

`auth-gateway.js` replaces HTTP Basic Auth, which browsers cannot autofill
reliably and which always shows a native dialog.

- Unauthenticated HTML navigation gets a login form (Edge can save it).
- On success an `HttpOnly; Secure; SameSite=Lax` cookie is issued for 7 days.
- Every other request needs that cookie; WebSocket upgrades too.
- No source-address exemption: Caddy always connects from `127.0.0.1`, so
  address checks cannot identify the real client.

Credentials come from the environment (`DSH_AUTH_USER`, `DSH_AUTH_PASS`).

---

## Certificates and clients

The site certificate is signed by a **local CA**, so devices must trust the
root certificate once. Copy `C:\Caddy\certs\dsh-root-ca.crt` to the device:

- **Windows**: `Import-Certificate -FilePath dsh-root-ca.crt -CertStoreLocation Cert:\LocalMachine\Root`
- **iOS**: install the profile, then enable it under
  *Settings -> General -> About -> Certificate Trust Settings*
- **Android**: *Settings -> Security -> Encryption & credentials -> Install a certificate -> CA certificate*

Without this step browsers report `ERR_CERT_AUTHORITY_INVALID`.

A public-CA certificate (Let's Encrypt) would remove this step, but requires
owning a domain and either a reachable port 80 or DNS-01 API access.

---

## Security notes

- **DSH is single-user software.** Anyone who signs in inherits full shell
  access on this machine, can read `%USERPROFILE%\.dsh\.credentials.yaml`
  (API keys) and every session history. Share access accordingly.
- The gateway binds `127.0.0.1` only; it is never exposed directly.
- Ports 3080/3081 stay on loopback; only Caddy's 443 is reachable.
- `--trusted-host` values in `dsh-service.ps1` gate which authorities dsh
  accepts. Add new addresses there, then reinstall the service.
- Keep `.gitignore` intact. Committing `certs/`, `data/` or `*.key` would leak
  the CA private key, letting anyone mint certificates your devices trust.

---

## Troubleshooting

| Symptom | Cause / fix |
| ------- | ----------- |
| Service stuck in `Paused` | Port already in use. The `start` action force-releases 3080/3081/443 first; check `C:\Caddy\logs\*.err.log` for `EADDRINUSE`. |
| `ERR_CERT_AUTHORITY_INVALID` | Root CA not trusted on that device. See *Certificates and clients*. |
| Startup error `Unexpected token '}'` | PowerShell 5.1 misparsed a non-ASCII file saved without a UTF-8 BOM. Keep these scripts ASCII, or re-save with BOM. |
| Script window flashes and closes | Run it in a terminal to see the error: `powershell -NoProfile -ExecutionPolicy Bypass -File .\dsh-console.ps1` |
| Console shows no token | dsh has not written its startup log yet. Restart services, or read `C:\Caddy\logs\dsh.out.log` directly. |
| Login always rejected | `DSH_AUTH_PASS` was not set when the service was installed. Set it and reinstall, or run `nssm set DSHGateway AppEnvironmentExtra "DSH_AUTH_USER=alice" "DSH_AUTH_PASS=..."`. |
| `<service> is unavailable` in the UI | An extension failed to activate. Read `dsh.err.log` first - the frontend names the last link in the chain, not the first. Most often a session/workspace path mismatch: see [docs/session-corruption-recovery.md](docs/session-corruption-recovery.md). |
| `no logon SID found among N token groups` | The service runs as `LocalSystem`, so the confined sandbox modes cannot start. This is expected; see [docs/sandbox-modes-analysis.md](docs/sandbox-modes-analysis.md). |

Logs: `C:\Caddy\logs\dsh.err.log`, `gateway.err.log`, `caddy.err.log`.
Service parameters: `nssm edit DSHGateway`, or `sc qc DSHWeb`.

Two deeper write-ups live in `docs/`:

- [Session corruption and recovery](docs/session-corruption-recovery.md) - the
  `corrupt session log` failure, and how to repair multi-frame zstd session logs
  without losing records.
- [Sandbox modes analysis](docs/sandbox-modes-analysis.md) - why `read-only` /
  `workspace-write` never start under `LocalSystem`, what the fence really
  bounds, and why enabling it is a net security loss on Windows.

---

## Divergence from the deployed runtime

The files in `C:\Caddy` are the **live** copies the services execute. This
repo is the editable source. After editing a script or the Caddyfile here,
deploy and restart the affected service:

```powershell
Copy-Item .\auth-gateway.js, .\Caddyfile C:\Caddy\ -Force
.\dsh-service.ps1 -Action restart      # elevated
```

Scripts resolve sibling files relative to themselves, so this repo can be
cloned anywhere and run directly without touching `C:\Caddy`.
