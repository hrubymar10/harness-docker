# shellcheck shell=bash
# Go build cache trim hook, sourced by scripts/entrypoint.sh and by
# test/test-entrypoint-gocache.sh. The trim only runs when GOCACHE names the Go
# build cache, which compose sets: a plain `docker run` without the variable
# must still start, so without it this hook is a silent no-op. When GOCACHE is
# set, the cap defaults to 40 when unset or empty (exported so the gosu child
# go-cache-trim sees it), the check runs in the
# foreground so a bad setting fails the start (fail-closed), and the trim loop
# starts in the background; see scripts/go-cache-trim.sh.
if [[ -n "${GOCACHE:-}" ]]; then
  export GO_CACHE_CAP_GB="${GO_CACHE_CAP_GB:-40}"
  gosu "$HOST_USER" /usr/local/bin/go-cache-trim --check
  gosu "$HOST_USER" /usr/local/bin/go-cache-trim &
fi
