#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Upstream drift guard. The package's systemd unit and defaults re-implement how Vaultwarden's
# container image installs and starts the server, and .env.template lists every setting the
# release knows (added, renamed or retired settings), so these files are compared with a
# reviewed copy in upstream-reviewed/. Version numbers are normalised out; any
# other change stops the build until the kit is checked against it.
#
#   drift.sh snapshot <recipes-dir> <reviewed-dir>   record the recipes as reviewed
#   drift.sh compare  <reviewed-dir> <recipes-dir>   exit 1 and print a diff if they differ
set -euo pipefail

RECIPES=(docker/Dockerfile.debian docker/start.sh docker/healthcheck.sh .env.template)

normalise() { [ -e "$1/$2" ] || { echo "(missing)"; return; }; sed -E 's/[0-9]+(\.[0-9]+)+(-[0-9a-z]+)?/<VERSION>/g; s/sha256:[0-9a-f]{64}/sha256:<DIGEST>/g' "$1/$2"; }
name() { local n; n=$(tr '/' '_' <<<"$1"); printf '%s\n' "${n#.}"; }   # .env.template -> env.template
render() { local f; mkdir -p "$2"; for f in "${RECIPES[@]}"; do normalise "$1" "$f" > "$2/$(name "$f")"; done; }

case ${1:-} in
  snapshot)
    find "$3" -maxdepth 1 -type f \( -name 'docker_*' -o -name 'env.template' \) -delete 2>/dev/null || true
    render "$2" "$3" ;;
  compare)
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    render "$3" "$tmp"
    rc=0
    for e in "${RECIPES[@]}"; do
      f=$(name "$e")
      if [ ! -f "$2/$f" ]; then echo "--- not yet reviewed: $e"; rc=1
      elif ! diff -u --label "reviewed/$e" --label "upstream/$e" "$2/$f" "$tmp/$f"; then rc=1; fi
    done
    exit $rc ;;
  *) echo "usage: drift.sh snapshot <recipes> <reviewed> | compare <reviewed> <recipes>" >&2; exit 2 ;;
esac
