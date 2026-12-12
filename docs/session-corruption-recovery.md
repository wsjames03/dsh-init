# Restoring a DSH instance after a half-finished workspace move

**Symptom**

```
typert gateway: directoryPicker/list: active Service "directoryPickerController" is unavailable
```

All three services are `Running`, ports 443 / 3080 / 3081 are listening, and the
gateway health check returns 200 - so it is not a process or network problem.

`dsh.err.log` holds the real story:

```
dsh: warning: 4 entries did not activate
workspace (@deepseek-ai/dsh-workspace): Error: corrupt session log
  "...\sessions\--C-Users-<new>--\session-153e67fa-.../session.v4.jsonl.zstd":
  header id "session-153e67fa-..." and cwd identify
  "...\sessions\--D-Users-<old>--\session-153e67fa-..."
session-controller (@deepseek-ai/dsh-api-session-controller): pending (waiting for service: workspaceRegistry)
workspace-controller (@deepseek-ai/dsh-api-workspace-controller): pending (waiting for service: workspaceRegistry)
ui-deliverables (@deepseek-ai/dsh-client-ui-deliverables): pending (waiting for service: sessionController)
```

---

## Root cause

DeepSeek Harness stores a session as:

```
%DSH_HOME%\sessions\<encoded-cwd>\session-<id>\session.v4.jsonl.zstd
```

The directory name encodes the working directory (`C:\A\B` becomes `--C-A-B--`),
and **the `cwd` recorded in the session header line must match that directory
name exactly**. The name is what the store uses to find the log; the header is
what validates it.

Here the move had been done in two halves:

- `storages\workspace.json` already pointed at the new `C:\...` path
- the session directories had already been renamed to the new encoding
- but the six session logs still carried the **old** `cwd` in their header line

`dsh-session-persistence-jsonl`'s `assertStoredIdentity` therefore rejected them
as corrupt, the whole `workspace` extension failed to activate, and the
dependency chain collapsed:

```
workspace fails
  -> workspaceRegistry missing
    -> session-controller / workspace-controller pending
      -> sessionController unavailable
        -> directoryPickerController unavailable
          -> frontend reports "active Service is unavailable"
```

The `session_projcache\sessions\*.json` records carried the same stale
`record.identity.cwd` and had to be updated in step.

---

## Fix

### 1. Back up, then stop the stack

Stop in reverse dependency order: `DSHCaddy` -> `DSHGateway` -> `DSHWeb`.
Stopping `DSHWeb` first fails with Windows error 1051 (dependent services are
running).

### 2. Rewrite only the first zstd frame of each log

The logs are multi-frame zstd streams (one frame per append). Rewriting the whole
file risks losing records, so the fix touches **frame 1 only**:

1. Parse the frame header: magic `28 B5 2F FD`, Frame_Header_Descriptor,
   Window/DictID/FCS fields, the block headers, and the optional 4-byte checksum,
   to find the exact length of frame 1
2. `zstdDecompressSync(frame1)`, replace the `"cwd":"<old>"` value in the first
   JSON line, `zstdCompressSync` it back
3. Concatenate `newFrame1 + original remaining bytes` untouched
4. Before writing, verify:
   `decompress(newFile) === decompress(oldFile).replace(oldCwd, newCwd)`

Apply the same textual replacement to `identity.cwd` in each
`storages\session_projcache\sessions\*.json`.

### 3. Restart in dependency order

`DSHWeb` -> `DSHGateway` -> `DSHCaddy`.

---

## Verification

`dsh.err.log` must be **0 bytes** after a clean start. Note that a single run can
append benign `[llm-deepseek-account] model listing ...` lines, so line count is
not a reliable health signal - prefer an empty file immediately after start.

Then exercise the failing RPC directly. Get the launch token from
`dsh.out.log`, exchange it for a cookie, and POST:

```http
POST http://127.0.0.1:3080/api/directoryPicker/list
Content-Type: application/json

{"type":"client-request","rpcId":"probe","method":"directoryPicker/list",
 "payload":{"args":{"path":"C:\\"}}}
```

Expect `{"result":{"ok":true,"value":{"path":"C:\\", ...}}}`.

**Gotchas:**

- Routes are named after the **service**, not the plugin id (`session`,
  `directoryPicker`).
- `session/list` wants its arguments wrapped in `_request`; `directoryPicker/list`
  wants `{"args":{"path":...}}` **directly** (wrapping it returns
  `unexpected "_request"`).
- The picker lists **directories only**, so a short entry list is not a fault.

---

## Lessons

- **Never move or rename `DSH_HOME` in two steps.** The directory name and the
  header `cwd` must change together, or every session is rejected on the next
  start.
- **Check `dsh.err.log` first** for any "service unavailable" symptom. The
  frontend error names the last link in the chain, not the first.
- A workspace path change is a data migration, not a config toggle. Back up
  `sessions\`, `storages\session_projcache\`, and `storages\workspace.json`
  together.