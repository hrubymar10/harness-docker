# Generations and rebuilds

Each deployment is a Compose project with an immutable generation name. A small
current-generation pointer chooses the container used by new terminal and editor
sessions. A launcher resolves that pointer once and pins the resulting container
ID for the entire session; a later rebuild never retargets a running harness.
A rebuild creates a new container, so paths inside the container that are not
bind-mounted — including home-directory locations outside the mounted state
directories and `/tmp` — are lost with the old generation; anything that must
survive goes in a mounted path (see [State and mounts](setup.md#state-and-mounts)).

`harness-docker-ctrl rebuild` builds and starts a replacement, waits for its
health checks, then atomically switches the pointer. Existing sessions remain on
the retired generation and new sessions enter the replacement. `start` and
`build-image` reuse cached layers by default. Before each build the controller
resolves every reinstallable harness's latest upstream release on the host
(npm registry, PyPI, the Claude Code release feed, and the Antigravity CLI
release manifest, all over HTTP) and passes it as that harness's
`CC_REFRESH`, `CODEX_REFRESH`, `PI_REFRESH`, `VIBE_REFRESH`,
`OPENCODE_REFRESH`, or `AGY_REFRESH` build arg (see [Antigravity CLI](agy.md)).
A harness
reinstalls only when its own key (or a
`*_VERSION` pin) changes, so a rebuild with nothing new reuses every harness
layer and a new release of one harness reinstalls just that one. Each harness installs in its own
Dockerfile stage (npm harnesses under a private prefix merged into
`/usr/local` by the final stage), because layers within one stage chain and
would otherwise reinstall every harness after the changed one. The install
still takes the newest installable release, so Vibe keeps falling back to an
older wheel when the newest one has none for this image. If a version cannot be
resolved (for example offline, or without curl on the host), a notice
is printed and that harness is keyed to a value unique to the build, so it
reinstalls on every build as it did before keys existed. The lookups need only
`curl` on the host (no npm), plus `jq` or `python3` to read the JSON answers, and
each is bounded to about ten seconds. The Claude key is the `latest` release,
which is what the installer installs when no version is given.

The Wolfi package upgrade runs after the harness installs and is keyed to the
shared refresh token in `config/.harness-refresh`. That token is reused for a
day; it is minted again when it is missing, invalid, or older than 24 hours, on
`rebuild --refresh`, and on `--no-cache`. Trust-store and other security fixes
therefore arrive within a day, or immediately on request, without reinstalling
the harnesses. Pass `--no-cache` to rebuild every image layer from scratch.
Image builds set `BUILDX_NO_DEFAULT_ATTESTATIONS=1` to disable provenance
attestations and keep the exported image small.

After a successful handoff, `rebuild` compares the harness versions baked into
the outgoing and replacement images. Changed harnesses show the old and new
versions, unchanged harnesses are marked as already up to date, and a missing
legacy or pruned image falls back to listing only the replacement versions.
When the build could not install a harness's newest upstream release, for
example because no wheel exists for the image's platform, that line also names
the incompatible latest version; the Antigravity CLI reports a newer upstream
release when its install had to fall back to its pinned copy (see [Antigravity
CLI](agy.md)).
Version reporting is informational and never blocks a successful handoff.

Each session has a host-side heartbeat under
`config/.generations/<generation>/<session-id>.hb`. The detached session
watchdog creates it before launch and refreshes it every 15 seconds while the
launcher's exact process identity remains alive. A heartbeat is live for 60
seconds after its last refresh, so a force-quit or host crash eventually makes
the session eligible for collection without relying on state inside the
container.

A launch also sweeps sessions whose launcher is gone. A session counts as gone
only when no host process carries its session variable and its heartbeat has
expired. The heartbeat matters for launchers that run inside the sandbox: they
live in another process namespace, so the host's process table never shows
them, but the checkout and its heartbeats are mounted at the same path.

A start protects itself the same way. Before a new generation's Compose project
can first exist, `start` and `rebuild` write a builder heartbeat under
`config/.generations/<generation>/` and keep it fresh while the image builds
and the health checks run, so a cleanup running concurrently counts the
starting generation as live instead of composing it down mid-start. The marker
is removed right after the pointer switches. If the starting controller dies,
its refresher dies with it and the marker simply expires, so an abandoned
start is collected like any other idle generation.

Automatic cleanup and `harness-docker-ctrl gc` discover generations from their
Compose project labels. They always protect the current pointer and any
non-current generation with a live heartbeat; every other non-current Compose
project is removed. This is the core blue-green invariant: a rebuild may change
the destination for new work but must not interrupt active work, while abandoned
generations are reclaimed after their final heartbeat expires. `status` reports
each generation's live-session count and newest heartbeat age.

On either a normal or signalled session end, the launcher removes that
session's heartbeat and starts the retired-generation reap in a detached
process. A slow `docker compose down` therefore does not delay the launcher's
exit. Concurrent reaps may overlap safely: a second `docker compose down` of
the same retired project is a no-op after the first has removed it.

Retiring a generation also removes its images. Before the container is gone,
the reap reads the harness image tag from the retired container's version label
and its image ID from the container itself, looking up a stopped container too.
It then runs `docker compose down --rmi local`. That removes the Compose-built
filter-proxy image; newer Compose versions may also remove the harness image,
because it inherits the project label they select by. Whatever is left is then
removed by ID, regardless of whether the plain compose file gives the harness
service an `image:` tag. The image is kept when its ID is the current
generation's image or the image behind `harness-docker:latest`. Otherwise the
reap removes the version tag when it still resolves to that ID, and removes the
bare ID when the tag has moved on. That second case is a same-version rebuild:
the tag moves to the new image and the old image is left untagged, so removing
only the tag would leak it. If `down --rmi local` already removed the image,
the reap stays quiet instead of warning about a missing image. An image that
still carries any other tag, such as a user's, is left untouched, so removal by
ID cannot delete that last tag. `rmi` is never forced; an in-use refusal prints
one warning and never fails the reap or blocks later generations. Set
`HARNESS_DOCKER_KEEP_IMAGES=yes` (default `no`) in `config/.env` to keep the
previous behavior: a plain `docker compose down` and no image removal. Any
other value warns and is treated as `no`.

Container selection is unambiguous by label. Compose labels the images it builds
with the project and service labels, so a container started by hand from a
harness image (`docker run`, not Compose) inherits them. Real Compose service
containers additionally carry `com.docker.compose.oneoff=False`, which images
never get, so every container lookup — the current harness container, the
health-check trio, generation discovery, and `container_generation` — filters
on that label. A hand-started stray container is therefore ignored everywhere
and can never be picked as the generation's container or counted as a
generation. If more than one real harness service container still matches for a
generation, the lookup fails and lists the IDs instead of picking the first;
stop the stray container so exactly one remains.

`restart` has intentionally different semantics: it stops every generation
before starting a fresh one. Use it when zero-downtime handoff is not required.
