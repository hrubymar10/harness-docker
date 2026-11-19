# Session lifecycle

Run a harness launcher from a working directory that is mounted at the same
absolute path inside the Compose service. The shared launch code resolves the
current generation once, validates the working directory against the container's
bind mounts, and pins one immutable container ID for the session.

Interactive callers receive a TTY. Piped commands and editor wrappers keep
stdin/stdout stream-safe. Arguments after the launcher are forwarded to the
harness, and session PID bookkeeping is removed on normal exit or signals.

Each launcher prepends a built-in permission flag (see the harness guides).
Set `<HARNESS>_LAUNCH_FLAGS`, for example `CLAUDE_LAUNCH_FLAGS`, in the host
environment or `config/.env` to replace those flags; an empty value clears
them. The override is read at launch, so it affects new sessions only and never
a running one. Override values are split on whitespace, so an individual flag
value cannot contain whitespace.

When `SSH_AUTH_SOCK` names a live agent socket, every launch also restores the
host-side relay that forwards it into the sandbox (see [Setup](setup.md)), so a
relay that died or lost its agent socket returns without a restart of the stack.

The launch also forwards the host terminal's identity when it is set:
`TERM_PROGRAM`, `TERM_PROGRAM_VERSION`, `LC_TERMINAL`, and `LC_TERMINAL_VERSION`.
`docker exec` would otherwise start from the container's environment, and the
harness would fall back to plain text for links and the clipboard.

A program that starts one harness process per turn, instead of an interactive
session, can hand the harness per-session settings that must not show up in a
process list. List their names in `HARNESS_DOCKER_FORWARD_ENV` (separated by
whitespace or commas) in the launcher's environment or `config/.env`. Each
listed name that is set is passed with `docker exec -e NAME`, which reads the
value from the launcher's own environment, so a value never appears in an
argument list; a listed name that is unset, and an empty entry, is skipped. The
launcher refuses, before it starts Docker, a name that is not a plain variable
name, a list of more than 64 names, the session variable, `HARNESS_DOCKER_*`,
`DOCKER_*`, `SSH_*`, `LD_*`, `DYLD_*`, `CLAUDE_CONFIG_DIR` and `CODEX_HOME`
(those harnesses promise a shared home, and a forwarded value would point them
at a directory other than the mounted one), `PATH`, `HOME`, `USER`, `LOGNAME`,
`SHELL`, `IFS`, `ENV`, `BASH_ENV`, `TERM`, and the terminal identity variables
above. See [Security](security.md) for who can read what is forwarded.

A launcher that receives TERM, INT, or HUP ends its session before it exits.
`docker exec` forwards no signal, so the launcher sends the session's wrapper in
the container a HUP, waits up to 5 seconds for it to exit, kills the wrapper's
process group if it is still there and checks that it is gone, and then exits
with 128 plus the signal number (143 after TERM). It exits that way only when
the stop is confirmed: the session stopped, was killed and is gone, or was
cancelled before it started. If the stop cannot be confirmed (`docker exec`
fails on every one of three attempts, or the wrapper is still alive after the
KILL), it exits 125 and leaves its watchdog in place, which ends the session
later. A supervisor that sends TERM and waits for the launcher to exit therefore
knows the harness is gone and can reuse its session, and treats 125 as "may
still be running". The launcher exits right after the confirmed stop: the reap
of retired generations (`docker compose down`) runs detached instead of before
the exit, so TERM to exit takes about as long as the session needs to stop,
well under 8 seconds even for a harness that ignores TERM. A session that is
still starting is cancelled instead and exits before it starts the harness. The
wrapper gives the session's processes up to 2 seconds to exit on TERM before it
kills those that remain. A launcher that is killed outright, or whose host goes
away, is cleaned up by its watchdog instead, within one 15-second heartbeat.

With `HARNESS_DOCKER_RUN_COMMAND` set, the launcher starts no harness. It runs
`sh -c "$HARNESS_DOCKER_RUN_COMMAND"` through the same in-container session
wrapper, so the command has the same user, mounts, pidfile, cancel marker,
watchdog, and heartbeat as a harness session, and a signal ends it as described
above. The command reaches the container by name only (`docker exec -e
HARNESS_DOCKER_RUN_COMMAND`), never in an argument list. There is no TTY and
stdin is `/dev/null`; stdout and stderr stream through unbuffered. The launcher
exits with the command's own status, or 128 plus the signal number when a signal
killed it. An empty command is refused. A container still running an image from
before command runs has a session wrapper that would start the harness instead,
so the launcher checks the wrapper first and, if it lacks support, starts
nothing, exits 126, and asks for `bin/harness-docker-ctrl rebuild`.

- `HARNESS_DOCKER_CWD` is the command's working directory, relative to the
  current directory (the checkout). Empty means the current directory. The
  launcher refuses, before it starts Docker, one that is absolute, has a `..`
  component, or is not an existing directory.
- `HARNESS_DOCKER_EXIT_MARKER`, when set, must be an absolute path inside the
  current directory, or the launcher refuses it. The launcher never writes or
  removes it; the command does.
- `HARNESS_DOCKER_FORWARD_ENV`, `<HARNESS>_LAUNCH_FLAGS`, and the terminal
  identity variables are ignored, even when `config/.env` sets them. Only the
  session variables go into the container. The mode is chosen from the
  launcher's own environment, so `config/.env` cannot switch it on.

With `HARNESS_DOCKER_REPORT_EXEC_ID=1`, a launch (harness or command) prints
`HARNESS_DOCKER_EXEC_ID=<container id>:<session id>` on stderr before `docker
exec` starts. Without it nothing is printed. A supervisor can hand that token
back to ask whether a tool is running under the harness of that session:

```bash
HARNESS_DOCKER_PROBE=<token> HARNESS_DOCKER_SINCE=<unix seconds> claude-docker
```

The probe prints `starting` while the session's `docker exec` is still
starting it (no pidfile yet, no cancel marker, and the launcher's `docker exec`
is still running on the host); a supervisor treats it like `busy`. Otherwise it
prints `busy` when the harness (the wrapper's child) has a live,
non-zombie descendant, other than itself, that started at or after
`HARNESS_DOCKER_SINCE` minus 2 seconds, and `idle` otherwise, and exits 0. It
runs one `docker exec` into the container named by the token, which need not be
the current generation's, and reads `/proc` there read-only: no relay heal, no
watchdog, no heartbeat, no `docker info`, no lock. A malformed (including empty), unknown, or
ended token, or a container that is not running, prints a message on stderr,
nothing on stdout, and exits 1. A missing or non-numeric
`HARNESS_DOCKER_SINCE` exits 2; leading zeros are read as decimal.

Such a program can tell what its launcher does: with
`HARNESS_DOCKER_PRINT_FEATURES=1` the launcher prints its features one per line
(`forward_env` for the forwarding above, `stop_on_signal` for the signal
handling, `run_command` for the command mode, and `turn_activity` for the exec
ID and probe above; `claude-docker` also prints `claude_home_shared`, which says the
container works in the host's Claude configuration directory, mounted at the
same path, so a session made on either side can be continued on the other;
`codex-docker` prints `codex_home_shared`, which says the container uses the
same `CODEX_HOME` path as the host) and exits without starting anything. For
`codex-docker` the probe then reads the running container's configuration,
read-only, and prints one more line, `codex_home=<path>`, with the container's
`CODEX_HOME`. A caller should check `auth.json` at that path. The line is absent
when the container is not running, cannot be inspected, or has no absolute
`CODEX_HOME`; the caller must then treat the shared home as unknown. This probe
waits for the Docker daemon to answer, so a caller should apply its own
deadline. A launcher that predates the probe runs the harness instead and prints
no feature, so give the probe an argument that is harmless there, such as
`--version`.

The launchers are `claude-docker`, `codex-docker`, `pi-docker`,
`vibe-docker`, and `opencode-docker`. Matching `*-docker-vscode-wrapper` commands provide an executable
path for editor integrations.

## Controller

`harness-docker-ctrl` owns the shared Compose lifecycle:

- `start [--no-cache]` validates and bootstraps configuration, then starts the
  current generation or creates one when necessary;
- `stop` stops every generation, while `restart` deliberately stops all of them
  before starting fresh;
- `status` reports generation state and live session counts;
- `shell` opens the configured container shell at the mirrored working path;
- `exec <claude|codex|pi|vibe|opencode> [args...]` invokes a supported launcher;
- `rebuild [--no-cache]` upgrades Alpine packages and refreshes harness
  installs on cached base layers,
  starts, health-checks, and switches to a replacement;
- `build-image [--no-cache]` builds without starting a generation; and
- `gc` removes non-current generations when they have no fresh host-side session heartbeats.

The controller can start and stop the optional host beeper and invokes a
configured notifier hook for lifecycle events. Notification setup is documented
with the user-facing examples when they are added.

When `config/mcpbridge.jsonc` contains an enabled server, `start` and `rebuild`
also start the optional host MCP gateway. An absent or empty configuration
stops a previously running gateway, and `stop` always stops it. Use
`mcpbridge-start` and `mcpbridge-stop` to apply configuration changes without a
container rebuild. See [Host MCP gateway](mcpbridge.md).

`start` and `build-image` reuse the last rebuild's harness layers by default.
If the saved refresh token is missing or invalid, the next build mints one.
`rebuild` uses the cache but upgrades Alpine packages and refreshes harness
installs. Use `--no-cache` with
any of those commands to rebuild every image layer.

Every successful image build also updates `harness-docker:latest` for direct
external `docker run` calls; managed generations remain pinned to versioned
image tags. When `start` creates a fresh generation, it finishes by listing the
five harness versions recorded in that image. `rebuild` instead compares them
with the outgoing image as described in [Generations and rebuilds](generations.md).

See [Generations and rebuilds](generations.md) for the current-pointer, session
pinning, retirement, and garbage-collection guarantees.

See [Updates](updates.md) for the default-branch eligibility and fast-forward
workflow.
