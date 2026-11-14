# Codex CLI

Codex is installed from `@openai/codex`. Set the `CODEX_VERSION` image build
argument to pin a release; an empty value installs the package's current release.
The image supplies `codex-session` and `codex-notifier` integration commands.

Codex state defaults to `~/.codex` through `CODEX_HOME`. Authenticate on the host
with `codex login` or provide `OPENAI_API_KEY`, then mount only the state and
projects the sandbox may access.

Run `codex-docker`; arguments are forwarded after
`--dangerously-bypass-approvals-and-sandbox --no-daemon`, or after
`CODEX_LAUNCH_FLAGS` when that override is set. For VS Code, set
`chatgpt.cliExecutable` to the absolute path of
`codex-docker-vscode-wrapper`. The launcher exports `CODEX_SESSION_ID` and uses
the mounted `CODEX_HOME`. Its feature probe reports `codex_home_shared`: the
container reads the same `auth.json` path as the host, so a controller can
verify the active login before reusing a long-lived Codex process. Older
launchers without this feature must use one process per turn. The probe also
prints `codex_home=<path>`, the running container's `CODEX_HOME`, when it can
read it; check `auth.json` there, and treat the home as unknown when the line is
missing.

`--no-daemon` keeps the container's Codex off the shared background app-server.
The host's Codex installs that daemon into `CODEX_HOME/packages` as a host
binary and talks to it over a socket in `CODEX_HOME`, so a container session that
tries to use it fails with `app server did not become ready`. Keep the flag in any
`CODEX_LAUNCH_FLAGS` override. Without the daemon, `codex agents` cannot browse
sessions that the host's daemon holds, and `codex queue`, which needs the shared
server, refuses to run in the container.

The controller also masks `packages/`, `app-server-daemon/`, and
`app-server-control/` under `CODEX_HOME` with empty read-only mounts when they
exist on the host. A Codex started in the sandbox without the launcher, such as
a script's `codex exec`, therefore never finds the host daemon either, and nothing
in the sandbox can write a daemon into the host's `CODEX_HOME`.

The package's expected `codex-path/rg` helper is intentionally a symlink to the
image's Alpine `/usr/bin/rg` (ripgrep 15.1.0 in the current base repositories).
Using the system binary avoids the incompatible bundled helper on Alpine while
preserving the path Codex invokes. The image build runs that exact symlink with
`--version`, so a missing or unusable helper fails the build.
