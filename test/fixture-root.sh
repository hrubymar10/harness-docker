#!/bin/bash
# Source after setting ROOT and TMP. Copy only code and public examples; never
# carry live config, credentials, or generation state into a test fixture.
make_fixture_root() {
  local source_root="$ROOT"
  ROOT="$TMP/checkout"
  mkdir -p "$ROOT/config" "$ROOT/mcpbridge"
  cp -R "$source_root/bin" "$ROOT/bin"
  cp -R "$source_root/scripts" "$ROOT/scripts"
  cp "$source_root/docker-compose.yml" "$ROOT/docker-compose.yml"
  cp "$source_root/config/"*.example "$ROOT/config/"
}
