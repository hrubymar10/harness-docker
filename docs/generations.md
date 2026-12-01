# Generations and rebuilds

Each deployment is a Compose project with an immutable generation name. A small
current-generation pointer chooses the container used by new terminal and editor
sessions. A launcher resolves that pointer once and pins the resulting container
ID for the entire session; a later rebuild never retargets a running harness.

`harness-docker-ctrl rebuild` builds and starts a replacement, waits for its
health checks, then atomically switches the pointer. Existing sessions remain on
the retired generation and new sessions enter the replacement. `start` and
`build-image` reuse the last rebuild's harness layers by default; only `rebuild`
or `--no-cache` refresh them. If the saved refresh token is missing or invalid,
the next build mints one. Rebuilds reuse cached base-image layers by default
while upgrading the image's Alpine packages and refreshing all harness CLI
installs, so trust-store and other security updates arrive with any rebuild.
Pass `--no-cache` to rebuild every image layer from scratch.

After a successful handoff, `rebuild` compares the harness versions baked into
the outgoing and replacement images. Changed harnesses show the old and new
versions, unchanged harnesses are marked as already up to date, and a missing
legacy or pruned image falls back to listing only the replacement versions.
When the build could not install a harness's newest upstream release, for
example because no wheel exists for the image's platform, that line also names
the incompatible latest version.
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
