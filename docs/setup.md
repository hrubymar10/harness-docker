# Setup and host integration

The container entrypoint mirrors the invoking user's numeric UID and GID, home
path, login name, and shell. It creates the host home path in the container,
installs shared profile configuration, and runs the requested command as that
user. This keeps absolute project paths, Git ownership, and shell behavior
consistent across the host and sandbox.

The image keeps that build-time identity as its default for an environment-free
direct `docker run`; Compose supplies the same settings explicitly at runtime.

The setup scripts also:

- assemble `PATH` from system tools, the repository launchers, custom binaries,
  language toolchains, and the selected harness;
- copy supported host Git and CLI credential configuration into the sandbox
  user's home when those inputs are mounted;
- install the guarded `git` command while leaving the deliberately explicit real
  binary available for manual bypass; and
- preserve interactive terminals while keeping piped and editor-driven commands
  stream-safe.

Only mount paths and configuration that sandboxed processes may read. Machine
specific configuration belongs in ignored files under `config/`. Copy
[`config/.env.example`](../config/.env.example) to the ignored `config/.env`
only when automatic host detection needs an override. Only upper-case
variable names (`A-Z`, digits, `_`) and the proxy variables `http_proxy`,
`https_proxy`, `no_proxy`, `all_proxy` and `ftp_proxy` are read from it. Any
other lower-case key is skipped silently.

## Harness state and authentication

The controller creates missing state directories. Defaults and overrides are:

| Harness | Host directory | Override |
| --- | --- | --- |
| Claude Code | `~/.claude` | `CLAUDE_CONFIG_DIR` |
| Codex CLI | `~/.codex` | `CODEX_HOME` |
| pi | `~/.pi/agent` | `PI_CODING_AGENT_DIR` |
| Mistral Vibe | `~/.vibe` | `VIBE_HOME` |
| OpenCode config | `~/.config/opencode` | `OPENCODE_CONFIG_DIR` or `XDG_CONFIG_HOME` |
| OpenCode auth/data | `~/.local/share/opencode` | `XDG_DATA_HOME` |

Authenticate only the harnesses you use on the host: run `claude`, `codex
login`, pi or Vibe's `/login` flow, or provide the relevant provider API key.
OpenCode authenticates with `opencode auth login` or provider keys. Unused
harness directories may remain empty. GitHub/GitLab CLI tokens, Git
identity, Go settings, UID, home, and shell are detected where possible.

Claude's legacy single-file configuration cannot be updated safely through a
Docker Desktop file bind. Quit Claude processes, move `~/.claude.json` to
`~/.claude/.claude.json`, and persist
`CLAUDE_CONFIG_DIR="$HOME/.claude"`. Startup refuses the unsafe legacy layout.
`PI_PACKAGE_DIR` may select a separate pi package directory. Every configured
path must be absolute. OpenCode follows its XDG defaults without modifying the
container-wide XDG environment; only customized XDG variables are forwarded.

## Building the image

The Alpine-based image installs Docker tooling, Git, GitHub and GitLab CLIs,
AWS CLI, Node.js tooling, Python tooling, debuggers, language servers,
`rsync`, `column`, time zone data, `kcat` (Kafka client), `protoc` with the
protobuf well-known type definitions, `mise` (see [mise](#mise)), the
optional Go and Rust toolchains (see
[Language toolchains](#language-toolchains)), the optional browser/E2E toolchain
(see [Browser / E2E toolchain](#browser--e2e-toolchain)), the optional glibc
Python interpreters (see [Glibc Python](#glibc-python)), and the five supported
harnesses. Build arguments include `GO_VERSION`, `RUST_VERSION`, `CC_VERSION`, `CODEX_VERSION`, `PI_VERSION`, `VIBE_VERSION`,
`OPENCODE_VERSION`, and extra Alpine, npm, Go, Cargo, and Python package lists. Pinning
a harness version makes builds reproducible; empty harness-version values select
the upstream current release, except that Vibe selects the newest release
installable on the image (see [Mistral Vibe](vibe.md)).

Extra package lists execute during image build and are trusted inputs. Review
them as dependency changes before enabling them.

### Language toolchains

Go and Rust are optional. Each is switched in `config/.env`:

| Key | Values | Default |
| --- | --- | --- |
| `GO_TOOLCHAIN` | `yes`, `auto`, `no` | `auto` |
| `RUST_TOOLCHAIN` | `yes`, `auto`, `no` | `auto` |

Any other value stops the controller with an error. The controller resolves each
toolchain on the host before the build:

- `yes` installs the host's version (`go version` or `rustc --version`), or the
  latest stable release when the host has none. The latest Go comes from
  `https://go.dev/VERSION?m=text` and the latest Rust from the stable channel
  manifest `https://static.rust-lang.org/dist/channel-rust-stable.toml`. When the
  Go lookup fails, `go1.26.0` is used; when the Rust lookup fails and the host has
  no `rustc`, the build stops and asks for `RUST_VERSION`.
- `auto` installs the host's version, and nothing when the host has no such tool.
  **A host without Go no longer gets Go in the image by default.**
- `no` never installs it.

A host Go release candidate or beta (`go1.25rc1`) is used as printed. A host
`rustc` that is a nightly or beta (`1.87.0-nightly`) names a stable release that
may not exist yet, so under `yes` and `auto` it is ignored in favour of the latest
stable. Only the build commands (`start`, `rebuild`, `build-image`) look up the
latest release or stop on an invalid value or an `EXTRA_*` list for a toolchain
that is off; `status`, `stop`, `gc`, and `exec` never use the network or fail on
these, and `status` shows `version=unresolved` for a `yes` that needs a lookup.

`GO_VERSION` (for example `go1.26.0`) and `RUST_VERSION` (for example `1.85.0`)
pin the version when the toolchain is on; a pin also turns an `auto` toolchain
on, and is ignored, with a note, when the mode is `no`. The resolved version is
the build argument, and an empty one means off. `harness-docker-ctrl status` and
the build output list each toolchain's configured mode and version
(`Toolchains (configured):`), which is what the next build will install, not what
a running generation already has.

Each toolchain builds in its own Dockerfile stage keyed on its version, so
switching one on or off, or changing its version, rebuilds only that stage and
the final copy. Go installs with `scripts/go-install.sh` plus `gopls`. Rust
installs with `scripts/rust-install.sh` through `rustup-init`, the musl build for
the architecture from `static.rust-lang.org`, checked against its published
SHA-256. The toolchain lands in `/usr/local/rustup` and `/usr/local/cargo` on a
minimal profile with `rustfmt`, `clippy`, and `rust-analyzer`; the container user
cannot install further toolchains with `rustup`. A project whose
`rust-toolchain.toml` pins a channel or version other than the installed one
therefore does not build in the sandbox, because `RUSTUP_HOME` is read-only; set
`RUST_VERSION` to that pin and rebuild. `EXTRA_GO_PACKAGES` and
`EXTRA_CARGO_PACKAGES` (`cargo install --locked`) add packages and are errors
while their toolchain is off. A Rust image also carries `cargo-audit`,
`cargo-deny`, `cmake`, `perl`, and `sccache` from Alpine's prebuilt packages (none
depends on
Alpine's own `rust` or `cargo`, so none shadows the rustup toolchain);
`cargo-deny` needs `git`, which the base image already has. They are installed
only when Rust is on.

When a toolchain is off the image carries stub commands instead: `go`, `gofmt`,
and `gopls`, or `cargo`, `rustc`, `rustup`, `rustfmt`, `cargo-clippy`,
`clippy-driver`, and `rust-analyzer`. Each prints
`<go|rust> toolchain is not installed in harness-docker; set <GO|RUST>_TOOLCHAIN=yes in config/.env and run harness-docker-ctrl rebuild`
to stderr and exits 1. The real binaries replace them when the toolchain is on.
A stub is skipped for a command the image already has, so a toolchain installed
through `EXTRA_PACKAGES` (an Alpine `cargo`, for example) is left alone when its
switch is off. The switch is the recommended way to get Go or Rust.

Caches follow the toolchain through a Compose override the controller adds.
When a toolchain resolves to a version, the controller creates missing host
cache directories and mounts them: `${GOPATH}/pkg` at `~/go/pkg` for Go, and
`registry` and `git` under `${CARGO_HOME:-~/.cargo}` at the same paths for Rust.
With Rust on it also creates and mounts
`${SCCACHE_DIR:-~/.cache/sccache}` at the same path, so `sccache` shares one
compile cache across all sandbox containers and generations. Host builds do
not share it: on macOS the host rustc targets darwin while the container
targets linux, and on Linux the container uses a `*-linux-musl` toolchain
where the host is usually `*-linux-gnu`, so the cache keys never match — but
a host sccache on Linux defaults to the same `~/.cache/sccache` directory and
therefore shares this directory and its size cap. The controller sets
`RUSTC_WRAPPER=sccache`, `SCCACHE_DIR`, `SCCACHE_CACHE_SIZE`
(`$SCCACHE_CACHE_SIZE:-20G` caps the cache, after which sccache evicts the
oldest entries), and `CARGO_INCREMENTAL=0`, because sccache cannot cache
incremental compilation artifacts: with incremental builds on, the recompiles
they trigger bypass the shared cache and are as slow as without it, so the
setting trades slower edits inside one crate for a cache that serves every
build — one that saves each worktree or worker from recompiling the same
dependencies into its own `target/`. The wrapper is set whenever
Rust is on and `SCCACHE` is not `no`; the injected `RUSTC_WRAPPER` overrides
a project's `[build] rustc-wrapper` in `.cargo/config.toml`, and `SCCACHE=no`
is the way to keep that project setting effective.
`SCCACHE=yes|no` (default `yes`) turns the whole feature off: with `no`, no
directory is created, nothing is mounted, and none of the four environment
variables is set. `SCCACHE_DIR` and `SCCACHE_CACHE_SIZE` can also be
overridden in `config/.env`.
It also creates these directories when rendering configuration for commands
such as `status`; they are empty until the toolchain uses them. If a directory
cannot be created, the controller warns and skips only that mount so the build
can continue; a sccache directory that cannot be created also leaves out the
sccache environment, so Rust builds normally without the wrapper. An off
toolchain creates and mounts nothing. With Rust on,
`CARGO_HOME` in the container points to the host path (the entrypoint makes
that directory writable for the container user), and `$CARGO_HOME/bin` joins
`PATH` after `/usr/local/cargo/bin`.
The host and the container share `registry/` and `git/`, but each keeps its own
`.package-cache` lock in its own `CARGO_HOME` root, so cargo running on both sides
at once can race. Do not fetch the same crates on the host and in the sandbox at
the same time. The bind-mount allowlist is derived from the
rendered Compose file, so these mounts need no extra configuration.

### Browser / E2E toolchain

The browser/E2E toolchain installs headless Chromium for browser tests driven by
Node libraries such as Puppeteer or Playwright. It is switched in `config/.env`:

| Key | Values | Default |
| --- | --- | --- |
| `E2E_BROWSER_TOOLCHAIN` | `yes`, `no` | `no` |

Any other value stops the controller with an error. There is no `auto`: unlike
Go and Rust there is no host browser to mirror, and `auto` would silently add
roughly 870 MiB to every image. With `yes` the image carries these Alpine
packages (versions are whatever the rebuilt `alpine:3.24` repos hold):

- `chromium` and `chromium-swiftshader` — the browser and its software GL, so
  headless rendering and screenshots work without a GPU;
- `font-freefont` and `font-noto` — fonts, so rendered text is not tofu; and
- `ffmpeg` — the CLI for media checks. Chromium already pulls the `libav`
  libraries it needs as dependencies; the CLI itself adds little.

With the switch on, the image also installs `puppeteer-core` as a global npm
package, so a script can `require('puppeteer-core')` without the project
listing it as a dependency.

The toolchain lands where the system package manager puts it:
`/usr/bin/chromium`, also linked as `/usr/bin/chromium-browser`. Puppeteer and
Playwright find it through environment variables the controller adds to the
container's compose environment only when the toolchain is on — the image
itself sets none of them, not even empty ones, so a toolchain that is off
cannot shadow a project's own configuration:

```
PUPPETEER_SKIP_DOWNLOAD=true
PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium-browser
PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
```

With these set, a project's own `npm install` does not download a browser —
which is just as well, because the browsers Puppeteer and Playwright download
are glibc-linked and do not run on this musl system; the Alpine Chromium is the
only working browser here. The full `puppeteer` package then needs no further
configuration to find the browser:

```js
const puppeteer = require('puppeteer');
const browser = await puppeteer.launch({
  args: ['--no-sandbox', '--disable-dev-shm-usage'],
});
```

`puppeteer-core` reads no environment variables and must be
handed `executablePath: process.env.PUPPETEER_EXECUTABLE_PATH` like Playwright.
The image ships `puppeteer-core` as a global package when the toolchain is on,
so quick scripts can `require('puppeteer-core')` without a package.json:

```js
const puppeteer = require('puppeteer-core');
const browser = await puppeteer.launch({
  executablePath: process.env.PUPPETEER_EXECUTABLE_PATH,
  args: ['--no-sandbox', '--disable-dev-shm-usage'],
});
```

Playwright has no executable-path variable either, so its launch names the
browser explicitly:

```js
const { chromium } = require('playwright-core');
const browser = await chromium.launch({
  executablePath: '/usr/bin/chromium-browser',
  args: ['--no-sandbox', '--disable-dev-shm-usage'],
});
```

Two launch flags are required defaults in this sandbox (see
[docs/security.md](security.md) for the tradeoffs):

- `--no-sandbox`: Docker's default seccomp profile blocks the unprivileged
  namespace calls Chromium's own sandbox needs, and the SUID helper cannot work
  in a container. The container itself remains the boundary.
- `--disable-dev-shm-usage`: Chromium shares memory through `/dev/shm`, whose
  Docker default is a small tmpfs; this flag moves those temporary files to
  `/tmp` instead of raising the limit. Compose sets no `shm_size`.

The toolchain ships the global `puppeteer-core` itself, so `EXTRA_NPM_PACKAGES`
no longer needs to name it. Other than that, projects bring their own npm
dependencies, and a further global package through `EXTRA_NPM_PACKAGES` should
be one of the `puppeteer-core`/`playwright-core` variants, not the full
packages: the full ones download a browser during the image build, which
installs into the `base` stage where the skip-download variables above do not
exist yet, and they fetch glibc builds that could not run here anyway. Selenium's
`chromedriver` is not installed either.

When the toolchain is off the image carries stub commands for `chromium` and
`chromium-browser` that print
`browser toolchain is not installed in harness-docker; set E2E_BROWSER_TOOLCHAIN=yes in config/.env and run harness-docker-ctrl rebuild`
and exit 1. As with the language toolchains, a stub is skipped for a command
`EXTRA_PACKAGES` already provides, so a Chromium installed that way is left
alone when the switch is off.

### Glibc Python

The glibc Python toolchain installs CPython interpreters linked against glibc
for projects whose dependencies publish only manylinux (glibc) wheels, such as
`onnxruntime` on aarch64, which uv refuses on the image's musl base. It is
switched in `config/.env`:

| Key | Values | Default |
| --- | --- | --- |
| `GLIBC_PYTHON_VERSIONS` | space-separated Python minor versions, e.g. `3.13` or `"3.13 3.14"` | empty = off |

An entry must be a minor version such as `3.13`; the controller rejects any
other value and normalises the list (duplicates removed, sorted numerically), so
the same set always produces the same build argument and cache key. There is no
`auto` and no version lookup: the list is the whole switch. The build pulls the
`debian:trixie-slim` image once even with the list off (the stage then produces
nothing).

With the list set, the image carries the glibc runtime (about 7 MB) in
`/usr/lib/<triplet>` with the loader at its standard path, and one
python-build-standalone CPython per listed version (about 85 MB each) under
`/opt/glibc-python/<minor>`, linked as `python<minor>` on `PATH`. Alpine's own
`python3` (3.14 today, musl) stays as it is. The installed patch release is the
newest one the image's uv knows, because uv carries its download list in its
binary: a `rebuild --refresh` does not move it, while a `--no-cache` rebuild
with a newer uv in the image can. The install path is patch-free, so a project's
`.venv` stays valid across a patch bump.

uv prefers its own managed Pythons by default, and a musl one left in the
mirrored home would win and refuse manylinux wheels. uv also ignores glibc
Pythons stored as managed installs on a musl host, so `PATH` is the only
channel. The controller therefore adds `UV_PYTHON_PREFERENCE=system` to the
container's environment only when the list is set (the image itself never
carries it), making a listed version uv's first choice for every request it
satisfies, unpinned projects and `uvx` included. A project that wants uv's own
Python passes `--managed-python`. No Python download is needed: `uv sync` in a
project pinned to a listed version finds it on `PATH`. For example, with
`GLIBC_PYTHON_VERSIONS=3.13` in `config/.env`, run
`harness-docker-ctrl rebuild`, then `uv sync` in the project.

Known limits:

- A dependency with no manylinux wheel is compiled from source by Alpine's
  gcc, links against musl, and loads musl into the glibc Python process. A
  simple extension can appear to work, because glibc's symbols resolve first,
  but anything that depends on musl's own state (memory it allocated, its
  stdio, its thread-local data) can crash, so treat such a build as
  unsupported. Use `--managed-python` for that project, or a wheel.
- A wheel that needs a shared library outside the four copied packages (libc,
  libgcc_s, libstdc++, zlib) picks up Alpine's musl copy from `/usr/lib` and
  fails to load.
- `gcompat` or `libc6-compat` in `EXTRA_PACKAGES` installs the same loader path,
  so the build refuses that combination.
- glibc's iconv charset modules are not copied: `iconv` from C code works only
  for the charsets glibc has built in (UTF-8, ASCII, Latin-1 and the like).
  Python's own codecs are unaffected.
- The glibc runtime comes from the `debian:trixie-slim` image the build pulls
  and is not touched by `apk upgrade`: it is refreshed when that stage rebuilds
  (`rebuild --no-cache` after Debian publishes a fix).

### mise

[mise](https://mise.jdx.dev) installs the tool versions a project pins in its
`mise.toml`, `.mise.toml` or `.tool-versions`; the image adds no such tools of
its own beyond the ones listed above. It comes from Alpine's package, so its
version follows the base repositories and `apk upgrade`, and `mise self-update`
does not apply.

- Installs live in `$HOME/.local/share/mise` (`MISE_DATA_DIR`), with the cache
  and trust records under `$HOME/.cache/mise` and `$HOME/.local/state/mise`.
  None of these is mounted: they sit in the container's writable layer, so the
  sessions of one generation share them, and a rebuild or new generation starts
  empty. The next `mise install` or `mise run` in a project downloads its tools
  again.
- The shims directory is on `PATH` after `~/.local/bin` and `custom-bin` and
  ahead of the image's tools. Inside a project that pins a tool, its shim runs
  the pinned version once installed; elsewhere it runs the next tool of that
  name on `PATH`, so the image's Terraform and Terragrunt stay the default, and
  a tool the image lacks reports that no version is set.
- mise refuses a project's configuration until it is trusted, because the file
  can set environment variables and define tasks that run code. The image
  trusts nothing: run `mise trust` in the checkout, which records it until the
  next rebuild, or set `MISE_TRUSTED_CONFIG_PATHS` in `config/.env` to a
  colon-separated list of directories whose configurations are trusted, for
  example the directory that holds your own repositories. Keep that list to
  checkouts you would run anyway.

## Compose configuration

`docker-compose.yml` defines three cooperating services: the harness, the
request-validating filter proxy, and the method/path-limiting socket proxy. The
harness receives the host UID, login name, home path, shell, Git identity,
provider tokens, Go settings, and harness state paths through environment
variables.

Copy `config/docker-compose.local.example.yml` to
`config/docker-compose.local.yml` and mount
only the project roots needed for work. Keep the same absolute paths inside and
outside the container so editors, Git, Compose, and debuggers agree. Local
overrides may also add resources or GPU access without changing the shared file.
The controller exports `HOST_HOME`, `HOST_USER`, and `HOST_TMPDIR` for Compose
interpolation in that file. On macOS, `HOST_TMPDIR` is the per-user directory
reported by `getconf DARWIN_USER_TEMP_DIR`; elsewhere it uses the host's
`TMPDIR` or `/tmp`. Set `HOST_TMPDIR` to an absolute path to override detection.

The local file's `x-excludes` list masks selected files with `/dev/null` and
directories with empty read-only tmpfs mounts. Use it for secrets nested below a
mounted project root. It expands `HOST_HOME`, `HOST_USER`, and `HOST_TMPDIR`
there as well. It is a visibility guard inside this stack, not a promise
that hostile code cannot reach other exposed interfaces.

The Compose stack mounts harness state read-write, `gpg-keys/` and custom tools
read-only, and the Docker socket only into the socket proxy. `~/AGENTS.md` and
`~/CLAUDE.md` are mounted read-write when they exist, so a session can maintain
them. They are single-file binds: an edit that rewrites the file in place
reaches the host, but a tool that saves by renaming a new file over it fails
inside the sandbox, and a host editor that saves that way leaves running
containers on the old content until the next start or rebuild. Use the memory-limit
setting where desired. Docker Desktop and Docker Engine reach host helpers via
`host.docker.internal` and the configured host-gateway mapping.

## SSH agent forwarding

When `SSH_AUTH_SOCK` points at a socket, the controller keeps a `socat` relay on
`127.0.0.1:19922` (override with `SSH_RELAY_PORT` in `config/.env`) that bridges
the host agent, and the container entrypoint exposes it as `/tmp/ssh-agent.sock`.
No private key enters the sandbox; revoke access by stopping the host agent. The
relay runs detached from the terminal that started it and records its PID at
`~/.harness-docker-ssh-relay.pid` unless `SSH_RELAY_PID_FILE` says otherwise.

Every launch, and `harness-docker-ctrl start` while a generation is already
running, restores the relay without touching sessions: a relay that died, or one
whose agent socket no longer exists, is replaced. Launches use the port the
running container was started with, so a changed `SSH_RELAY_PORT` takes effect
on the next `start`. A port served by any other process, including a relay of a
standalone legacy stack, is reused as is and never stopped. The PID file is per
user, so several checkouts on one host share one relay.

## Starting the stack

Put the repository's `bin/` directory on `PATH`, then run
`harness-docker-ctrl start`. The controller checks Docker compatibility,
bootstraps missing local configuration and state directories, derives the bind
allowlist, builds when necessary, and starts the current generation. Use
`harness-docker-ctrl status` to inspect it.

Reaping a retired generation removes its Docker images too. Set
`HARNESS_DOCKER_KEEP_IMAGES=yes` in `config/.env` to keep them; the default
`no` removes them. See
[Generations and rebuilds](generations.md) for the retention rules.
