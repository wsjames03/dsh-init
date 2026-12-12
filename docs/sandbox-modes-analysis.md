# Why the confined sandbox modes are unavailable - and why not to chase them

This note records what was measured when `read-only` / `workspace-write` failed
to start on Windows, and why the conclusion was to **leave the service on
`LocalSystem` and use `danger-full-access`** instead of changing the service
account.

Applies to `@deepseek-ai/dsh` 0.2.2-rc.5 on Windows 11.

---

## 1. The error

```
no sandbox backend is usable ... no logon SID found among 4 token groups
```

`dsh-sandbox-windows-acl/src/token.ts` looks for an interactive logon SID
(`S-1-5-5-x-y`) among the token's groups and **throws when it finds none**. It
does not fall back to spawning unrestricted (`"a child is NEVER spawned
unrestricted"`), so the failure is closed, not silent - but it is also
unavoidable under a given account.

## 2. Why `LocalSystem` can never satisfy it

A `LocalSystem` token has no interactive logon SID. Services run as
`LocalSystem` by NSSM's default, so the confined modes can never start for the
service - this is a structural property of the account, not a missing setting.

Changing the service to a real user account *would* satisfy the check. It was
still rejected, for the reasons below.

---

## 3. What the sandbox actually bounds (measured, not assumed)

From `dsh-sandbox-windows-acl/src/index.ts` and confirmed on a live install:

| Property | Reality |
| --- | --- |
| **Only intersects WRITE access** | Reads, network, and process visibility are unconstrained. A confined shell can still read `%DSH_HOME%\.credentials.yaml` (provider API keys) and send it out. **It is not a data-exfiltration boundary.** |
| **MCP stdio children are not wrapped** | `dsh-mcp-client` / `-manager` / `-resources` contain no `confine` calls; those processes are spawned directly by the host node with the service account's full rights. |
| **Extra writable roots do not apply on Windows** | `roots.ts`: "Windows process confinement ignores extra roots". You cannot widen the sandbox by adding a directory to the policy - only switch the whole session to full access. |
| **One root per session** | The writable root is the session's `header.cwd` (`dsh-sandbox-policy/src/index.ts` -> `sessionWorkspaceRoot`). |
| **Console isolation breaks** | Children created with `CREATE_NO_WINDOW` / `CREATE_NEW_CONSOLE` die with `STATUS_DLL_INIT_FAILED` under confinement, so tools that rely on `Start-Process` or detached children break. |

## 4. Why enabling it is a net security loss

This is the decisive argument.

> "WORKSPACE grants are deliberately never revoked."

Enabling the confined modes once leaves permanent, path-derived residue in every
workspace directory:

1. `S-1-4-<hash>:(OI)(CI)(W,D,DC)` - the sandbox write ACE
2. `Everyone:(CI)(DENY)(DC)` - an ambient-delete deny entry
3. `Mandatory Label\Low Mandatory Level:(OI)(CI)(NW)` - **integrity dropped to Low**

Item 3 is the problem. Leaving a workspace at Low integrity means **any Low-IL
process** - browser renderer processes, Office Protected View - can rewrite files
in it. Scripts in such a directory that are later executed elevated (for example
anything run through `Start-Process -Verb RunAs`) become a ready-made privilege
escalation path.

So enabling the sandbox does not buy containment; it **creates** a durable
weakness while only gating writes. The direction is wrong.

`clean-dsh-workspace-acl.ps1` in this repo removes that residue if it is already
present (`icacls /reset` plus `/setintegritylevel` back to Medium).

---

## 5. Two traps in the "just change the service account" path

Both were found while evaluating a script that tried to do exactly that. Neither
is obvious from the code, and the first is destructive machine-wide.

### 5.1 `secedit /configure /areas USER_RIGHTS` replaces, it does not append

Setting "Log on as a service" for the new account requires editing the policy.
`secedit /configure /areas USER_RIGHTS` **replaces the entire right** with the
list in the INF file. An INF that contains only the new account's SID silently
revokes "Log on as a service" from every other account and service that held it.

### 5.2 `secedit /export` fails silently without elevation

Run unelevated, `secedit /export` returns exit code **740
(ERROR_ELEVATION_REQUIRED)** and writes no file. A script that does not check
for this ends up feeding an empty or stale holder list into a *replace* operation
from 5.1. Any such script must fail closed if the export did not produce a file.

### 5.3 The account change also has side effects

- The Microsoft-account password is stored **decryptably in the registry** for
  service logon.
- The service then runs **unfiltered and un-elevated**, which breaks the
  `Start-Process -Verb RunAs` elevation paths that the management scripts rely on.

---

## 6. A related trap: `nssm remove` on a running service

`nssm remove` on a **running** service only marks it for deletion. The
immediately following `nssm install` with the same name then fails, leaving a
half-configured service - while a naive script still prints `[+] registered`
because a non-zero exit code from a native command does not raise in PowerShell.

`dsh-service.ps1` therefore:

- stops the service and **waits until it is really stopped** before removing it
- wraps every `nssm` call so a non-zero exit **throws** with nssm's own output

---

## 7. The decision

`DSHWeb` stays on `LocalSystem`. Confined modes stay unavailable. Use
`danger-full-access`.

`dsh-service.ps1` carries no service-account option, on purpose, and the install
path warns that confined modes are unavailable.

If the decision is ever revisited, the prerequisites are:

- fix both `secedit` traps (check the export, and merge rather than replace the
  right)
- accept that the fence never protected credentials from being read
- accept the permanent Low-integrity residue, or plan to clean it every time

---

## 8. Related: the pwsh launcher failure

Separately, `pwsh` failed with `spawn UNKNOWN` / `ENOENT` because PowerShell 7
had been installed from the Microsoft Store. That places a **0-byte app execution
alias** at `%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe`, which is not a real
executable. Installing the MSI build (`C:\Program Files\PowerShell\7\pwsh.exe`)
fixed it.

If `pwsh` works from a terminal but not from DSH, check which `pwsh.exe` the
service's `PATH` resolves first - a stale `WindowsApps` entry earlier in the list
reproduces the same failure.