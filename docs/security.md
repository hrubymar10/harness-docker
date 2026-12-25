# Security model

`harness-docker` is designed to reduce accidental damage from coding-agent
commands. It is a safety net for bad prompts, not a boundary against hostile
code. Do not expose credentials or host paths that an untrusted process must not
read.

The initial defense-in-depth helpers are:

- `docker-filter-proxy`, which accepts only canonical API paths and validates
  container-create requests against allowed bind sources and safe namespace,
  capability, privilege, and device settings. It receives the same
  `ALLOWED_BIND_MOUNTS` value as the socket proxy and names a refused bind
  source in its 403 response, which the socket proxy rejects with a bare
  `Forbidden`; the check mirrors the socket proxy's rule, which stays
  authoritative;
- the in-container Docker wrapper, which narrows normal CLI use and blocks
  high-risk convenience commands while retaining common Compose, build, and
  debugging workflows. `rmi` is allowed so a session can remove images it
  built; it can also remove any other image on the host daemon, including a
  sandbox's own, which the next rebuild restores. `rm` is allowed so a
  session can remove containers it created; it can also remove any container
  on the host daemon, including another agent's stack or a sandbox's own
  containers. Removing a sandbox's own containers ends the sessions running
  there, and the next start or rebuild recreates them. Bulk cleanup such as
  `system prune` and `image prune` stays blocked; and
- the Git configuration and wrappers, which provide an explicit place for
  push-policy enforcement. The guarded Git command rejects tag publication and
  pushes to configured protected branches, while its explicitly named real
  binary remains available for deliberate bypass. The wrapper parses Git's
  leading global options before finding the subcommand, runs its remote and
  ref checks with those same options, and expands plain aliases (including
  chained aliases and both `alias.<name>` and `alias.<name>.command` values)
  that target `push`, so `-C`, `-c`, `--git-dir`, pager flags and plain
  aliases cannot hide a push. Aliases that shadow a builtin or existing
  `git-<cmd>` command are left to Git, except deprecated builtins, which Git
  still lets aliases shadow and which remain guarded. A real alias cycle that
  never reaches `push` passes through for Git to report, while an acyclic
  chain past the expansion depth cap fails closed. Quoting or backslashes
  touching an alias's leading globals or first word fail closed; a plain
  unquoted non-push builtin first word passes through whatever quoting
  follows, a first word of `push` refuses quoted arguments, and a first word
  of another alias resolves the chain first and refuses later quoting only
  when the chain reaches `push`. Unknown leading options with a later `push`
  or push alias fail closed, and `!` shell aliases still run through the
  wrapper.
  Every `/usr/libexec/git-core` entry and `/usr/bin/git-*` symlink except `git`
  and `git-push` points at that real binary so local fetch, clone and
  `ls-remote` keep argv[0] dispatch. `/usr/bin/git` and `git-core/git` stay on
  the wrapper, and `git-core/git-push` is a shim that runs `/usr/bin/git push`,
  so hook, `!` alias, script-subcommand and dashed `git-push` invocations still
  reach the guard. The remaining bypass is a direct call to the real binary or
  a plumbing helper such as `git-send-pack` or the transport helpers, the same
  exposure as calling the real binary. Server-side branch protection remains
  authoritative.

The entrypoint may copy mounted Git credentials, CLI tokens, signing keys, and
other host configuration into the sandbox user's home. Those values are
available to sandbox processes. Mount only the state needed for the intended
workflow and rely on provider-side permissions and server-side branch protection
for authoritative enforcement.

These controls reduce mistakes without pretending that arbitrary code is safe.
Server-side repository protection remains authoritative, and any mounted state,
credentials, or environment variables are visible to processes that can read
them.

The image grants passwordless sudo inside the container to preserve normal
development workflows. It also installs package managers and language tooling
that can download and execute code. These are intentional usability choices,
not containment guarantees; review image pins and additions as trusted supply
chain inputs.

The image base is a digest-pinned `cgr.dev/chainguard/wolfi-base` manifest
rather than its rolling `latest` tag, so a build moves to a newer base only
when the digest in `Dockerfile` is deliberately changed. To refresh it, resolve
the current multi-architecture manifest digest (for example with
`docker buildx imagetools inspect cgr.dev/chainguard/wolfi-base:latest`), update
the `FROM` digest, review the resulting package changes in arm64 and amd64
builds, and run `make lint && make test` before committing the new digest. The
daily `apk upgrade` layer still picks up package fixes within the pinned base;
it does not move the base digest.

## Docker access

Compose places two services between the harness and the host daemon. The filter
proxy validates canonical request paths and unsafe create options, and runs the
same bind-source check first, so a refusal names the offending source. The
upstream socket proxy then restricts methods, routes, and direct bind sources
before the request reaches the read-only-mounted host socket. The harness
receives only the filtered TCP endpoint.

Configured project roots and harness state are still visible read-write inside
the sandbox. Git/provider credentials passed through environment variables are
also visible to sandbox processes. Keep local mounts narrow and do not use this
stack for hostile-code isolation.

If mounting host temporary files with `HOST_TMPDIR`, mount only the needed
subdirectory read-only. Mounting the entire directory exposes all of the host
user's temporary files to sandbox processes.

## Known limitations

- A raw Docker API caller can create a local-driver volume backed by an arbitrary
  host path because the upstream socket proxy does not inspect volume-driver
  bind options.
- Docker inspection and logs can reveal sibling-container metadata and output.
- Harness state directories are read-write and may contain authentication or
  session data.
- With the Slack CLI tool on, the host's `~/.config/slackcli` directory is
  mounted read-write and holds live Slack credentials (`workspaces.json`,
  `browser-profile/`), so sandbox processes can read and use them. That
  exposure is the point of the tool; `SLACKCLI_TOOL=no` turns it off.
- Network egress is unrestricted.
- With Rust on, the host's cargo `registry/` and `git/` directories are created
  if missing and mounted read-write, like `GOPATH/pkg`, and so enter the derived
  bind-mount allowlist when creation succeeds.
  An edit made inside the sandbox can change dependency sources that the host
  later compiles. The sccache cache directory
  (`${SCCACHE_DIR:-~/.cache/sccache}`) is mounted read-write too and shared by
  every sandbox container and generation, so a sandbox can write cache entries,
  including compromised ones, that other builds then reuse.
- TLS trust comes from the image's OS store, which every rebuild upgrades.
  Programs that ship their own root store, such as Node's bundled store, the
  harness CLIs built on embedded runtimes, and the browser toolchain's
  Chromium, only stop trusting a distrusted CA once
  their own release does; a rebuild picks up such a release when Wolfi or the
  harness publishes it.
- `MISE_TRUSTED_CONFIG_PATHS` makes mise accept every configuration below the
  listed directories without `mise trust`. Such a configuration can set
  environment variables and define tasks that run code when a session runs
  `mise run` or a shim, so a checkout cloned there is trusted as soon as it
  lands. The default is empty, and the image trusts nothing. Like the other
  keys, a non-empty value exported in the shell that runs the controller wins
  over `config/.env`, so a host mise user's own trust list reaches the sandbox
  even when `config/.env` sets none.
- The guard directory keeps the `git` and `docker` wrappers ahead of the mise
  shims on a session's `PATH`, nothing more. `mise run` and `mise exec` put a
  pinned tool's own directories first, so a project that pins `docker-cli`
  reaches the unwrapped Docker CLI from a task (the filter and socket proxies
  still apply), and a pinned tool named like a harness in `/usr/local/bin`
  replaces it for sessions started in that checkout.
- mise is optional and switched by `MISE_TOOL` (`yes`, `auto`, or `no`;
  default `auto`, which enables it when the host has `mise` in `PATH`); it
  adds about 150 MB to the image when on, and `MISE_TOOL=no` leaves it out. It
  downloads the tools a project pins from their upstream release sources at
  run time. It verifies the checksums its backends know, but those downloads
  are not reviewed image inputs.
- With the browser toolchain on, Chromium in the sandbox must run with
  `--no-sandbox`: Docker's default seccomp profile blocks the unprivileged
  namespace calls Chromium's internal sandbox needs, and its SUID helper cannot
  work in a container. This removes only Chromium's second, in-process
  isolation layer between the pages it renders; the sandbox container itself
  remains the boundary, exactly as for every other process a session runs.
  Chromium also shares memory through `/dev/shm`, whose Docker default is a
  small tmpfs; the documented `--disable-dev-shm-usage` default moves those
  temporary files to `/tmp` instead of raising the limit with a compose
  `shm_size`.
- Variables forwarded with `HARNESS_DOCKER_FORWARD_ENV` are kept out of argument
  lists, but they are in the environment of that one session's processes, which
  every process of the same user in the sandbox can read, and in the
  environment of the host-side `docker` client for the length of the session.
  The caller chooses the list; the launcher only refuses names that would change
  how the container starts or finds programs, or that would redirect a harness
  with a shared home (Claude Code, Codex) away from its mounted state directory.
- `HARNESS_DOCKER_PATH_PREPEND` lets the launcher's caller put a directory first
  on `PATH` for that one session, so it can shadow any command, including the
  guarded `git` wrapper; the caller is trusted with that. The launcher limits
  the directory to the session's working directory (canonical path, so `..` and
  symlinks cannot leave it) and fails closed otherwise. It cannot come from
  `config/.env`. The sandbox itself can write into the checkout, so a program
  placed there before the session starts is run first; the check does not
  vouch for the directory's contents.
- A command run (`HARNESS_DOCKER_RUN_COMMAND`) gets a narrower environment than
  a harness session: the session variables, the command's own name, and the
  variables the caller itself lists in `HARNESS_DOCKER_FORWARD_ENV` reach
  `docker exec`. Launch flags and the terminal identity are ignored, and the
  list and the values it names are never taken from `config/.env`, so a
  supervisor's secrets and agent keys reach it only when the caller names
  them. `config/.env` cannot turn the mode on or change what it runs. The
  command has the same rights as a harness session in that container. Its
  working directory must stay inside the checkout by path (`..` is refused; a
  symlink inside the checkout is not resolved or checked), and the exit marker
  must lie inside the checkout. The exec-ID probe reads the container's process
  table read-only and can only report whether a descendant exists.
- A session end report (`HARNESS_DOCKER_SESSION_END_FD`) goes only to the fd
  the launcher's caller names, which the launcher closes in the session's
  `docker exec` and in every detached child, so a harness session cannot write
  it and cannot keep the consumer's pipe open. A launcher that was itself
  started inside the sandbox is the exception: a same-uid process in the
  container could reach the launcher's report fd through
  `/proc/<launcher pid>/fd/<n>` and forge or delay the report. That requires
  the session's own uid in the container and is outside the
  accident-prevention threat model; a supervisor that runs launchers inside
  the sandbox should not trust a session end report from them.
- Harness extensions, packages, plugins, skills, prompts, and local instruction
  files are trusted code or trusted input. `~/AGENTS.md` and `~/CLAUDE.md` are
  writable from the sandbox, so a session can change the instructions that
  later host and sandbox sessions load. Claude Code plugins from a marketplace
  with `autoUpdate` on update at session start (`FORCE_AUTOUPDATE_PLUGINS=1`),
  so that marketplace's new releases run without review in the image build.
- OpenCode configuration and data directories are both mounted read-write and
  can contain provider authentication as well as session data.
- The notification server's bundled sound playback is macOS-specific unless its
  player is replaced.

These accepted gaps and their rationale are maintained in
[`SECURITY_ISSUES.md`](../SECURITY_ISSUES.md).
