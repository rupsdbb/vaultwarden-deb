#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build a Debian package of Vaultwarden from an upstream release, taken from the official
# container image (no Docker, nothing compiled).
#
#   build-vaultwarden-deb.sh [VERSION] [options]
#
# VERSION is a Vaultwarden release such as 1.37.5 (default: the latest GitHub release).
# The package is for this machine's architecture (amd64 or arm64): build on each architecture
# you install on, so that the smoke test runs the real binary.
#
# What goes into the package comes from ghcr.io/dani-garcia/vaultwarden:VERSION:
#   /vaultwarden   the server binary          -> /usr/bin/vaultwarden
#   /web-vault     the bw_web_builds web vault -> /usr/share/vaultwarden/web-vault
# The image is read through the registry API by digest; every manifest and layer is checked
# against its sha256. upstream-reviewed/image-pins records the index and per-architecture
# manifest digests of every release accepted so far (commit it): a release that is not
# recorded yet stops the build until you review it and re-run with --accept-upstream, and a
# recorded release whose digests changed upstream (re-tagged) is refused outright.
# The container recipes at the image's commit (docker/Dockerfile.debian, start.sh,
# healthcheck.sh) and the list of settings (.env.template) are compared with
# upstream-reviewed/ in the same way: this kit's systemd unit re-implements how the container
# starts the server, and the review shows added, renamed or retired settings.
#
# Checks before anything is packaged: the version label, the CPU type, that the binary links
# only the libraries the package depends on and needs no newer glibc than this machine's, and
# a smoke test (all libraries resolve; the server starts in a network namespace with only
# loopback and answers /alive, /api/version with this version, and serves the web vault).
#
# Options:
#   --workspace DIR   work directory (default: $VAULTWARDEN_DEB_WORKSPACE, else WORKSPACE in config.env)
#   --revision N      Debian revision (default: automatic, see below)
#   --message TEXT    extra changelog bullet (repeatable)
#   --no-lintian      skip the Lintian check
#   --clean           delete this version's extracted image and output first
#   --check           preflight only: resolve the release, compare pins and upstream recipes
#   --accept-upstream after reviewing a new release (or a reported recipe change), record it
#                     as reviewed in upstream-reviewed/
#   --prune N         afterwards keep only the N newest versions in the workspace (extracted
#                     images, packages in out/); unreferenced image blobs are deleted too
#
# Debian revision: 1 for a new upstream version; the previous revision again if nothing that
# goes into the package changed; previous+1 if the same version is rebuilt with different
# inputs (packaging or kit). Builds are reproducible: every timestamp comes from the changelog entry,
# which is dated SOURCE_DATE_EPOCH when that is set (else now), after the entry before it.
set -euo pipefail
shopt -s inherit_errexit

KIT=$(cd "$(dirname "$0")" && pwd)
ORIG_ARGS=("$@")
usage() { awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
for arg in "$@"; do case $arg in -h|--help) usage ;; esac; done
[ -f "$KIT/config.env" ] || { echo "missing $KIT/config.env: copy config.env.example to config.env and edit it" >&2; exit 2; }
# shellcheck source=config.env.example
. "$KIT/config.env"
case "${MAINTAINER:-}" in
  ""|*@example.org*) echo "set MAINTAINER in $KIT/config.env (it goes into the package)" >&2; exit 2 ;;
  *[!\ ]\ \<*@*\>) ;;
  *) echo "MAINTAINER in $KIT/config.env must look like \"Name <address>\", not \"$MAINTAINER\"" >&2; exit 2 ;;
esac

VERSION=""; REVISION=""; MESSAGES=(); LINTIAN=1; CLEAN=0; CHECK_ONLY=0; ACCEPT=0; PRUNE=0
WS=${VAULTWARDEN_DEB_WORKSPACE:-${WORKSPACE:-$HOME/vaultwarden-deb-build}}
while [ $# -gt 0 ]; do
  case $1 in
    --workspace) WS=$2; shift 2 ;;
    --revision) REVISION=$2; shift 2 ;;
    --message) MESSAGES+=("$2"); shift 2 ;;
    --no-lintian) LINTIAN=0; shift ;;
    --clean) CLEAN=1; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --accept-upstream) ACCEPT=1; shift ;;
    --prune) PRUNE=$2; shift 2 ;;
    -h|--help) usage ;;
    -*) echo "unknown option $1" >&2; usage 2 ;;
    *) [ -z "$VERSION" ] || usage 2; VERSION=${1#v}; shift ;;
  esac
done
[[ -z $VERSION || $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must look like 1.37.5" >&2; exit 2; }
[[ -z $REVISION || $REVISION =~ ^[1-9][0-9]*$ ]] || { echo "--revision must be a positive integer" >&2; exit 2; }
[[ $PRUNE =~ ^[0-9]+$ ]] || { echo "--prune takes a number" >&2; exit 2; }

DEB_ARCH=$(dpkg --print-architecture)
case $DEB_ARCH in
  amd64|arm64) ;;
  *) echo "unsupported architecture $DEB_ARCH (amd64 and arm64 are supported)" >&2; exit 2 ;;
esac
if [ -z "${DIST:-}" ]; then DIST=$(. /etc/os-release && echo "${VERSION_CODENAME:-}"); fi
[ -n "$DIST" ] || { echo "cannot tell the Debian release; set DIST in config.env" >&2; exit 2; }

# Build dependencies (Debian packages).
NEED=(curl ca-certificates python3 binutils file dpkg-dev lintian util-linux iproute2 help2man
      libssl3t64 libmariadb3 libpq5)   # the last three: the smoke test runs the binary
[ "$LINTIAN" = 1 ] || NEED=("${NEED[@]/lintian}")
missing_packages() {
  local p
  for p in "${NEED[@]}"; do
    [ -n "$p" ] || continue
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || echo "$p"
  done
}

# Re-run in a clean environment and a process group of our own, after
# anything that may need the terminal (sudo asking for a password).
if [ -z "${VAULTWARDEN_DEB_CLEAN_ENV:-}" ]; then
  mapfile -t missing < <(missing_packages)
  if [ ${#missing[@]} -gt 0 ]; then
    command -v sudo >/dev/null 2>&1 || {
      echo "missing build dependencies: ${missing[*]}" >&2
      echo "sudo is not available; install them as root (apt-get install ...) and re-run" >&2; exit 1; }
    echo "installing build dependencies: ${missing[*]}"
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" || {
      echo "could not install build dependencies (stale package lists? run: sudo apt-get update)" >&2; exit 1; }
  fi
  unshare -rn true 2>/dev/null || { echo "unprivileged user namespaces are required (unshare -rn)" >&2; exit 1; }
  exec env -i VAULTWARDEN_DEB_CLEAN_ENV=1 HOME="$HOME" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" \
    PATH=/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8 TERM="${TERM:-dumb}" \
    ${VAULTWARDEN_DEB_WORKSPACE:+VAULTWARDEN_DEB_WORKSPACE="$VAULTWARDEN_DEB_WORKSPACE"} \
    ${OCI_REGISTRY_URL:+OCI_REGISTRY_URL="$OCI_REGISTRY_URL"} \
    ${SOURCE_DATE_EPOCH:+SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH"} \
    setsid --wait bash "$KIT/$(basename "$0")" "${ORIG_ARGS[@]}"
fi
trap 'trap - INT TERM HUP; echo "interrupted; stopping all build processes" >&2; kill -TERM 0 2>/dev/null; exit 130' INT TERM HUP
# SOURCE_DATE_EPOCH from the environment dates a new changelog entry (and so every timestamp
# in the package); without it the entry gets the current time. Two builds of the same inputs
# with the same SOURCE_DATE_EPOCH, even in empty workspaces, give identical packages.
ENTRY_EPOCH=${SOURCE_DATE_EPOCH:-}; unset SOURCE_DATE_EPOCH
[[ -z $ENTRY_EPOCH || $ENTRY_EPOCH =~ ^[0-9]+$ ]] || { echo "SOURCE_DATE_EPOCH must be a number of seconds" >&2; exit 2; }

mkdir -p "$WS"; WS=$(cd "$WS" && pwd -P)
mkdir -p "$WS"/{cache/blobs,src,img,stage,out,state,logs}
exec 9>"$WS/.lock"; flock -n 9 || { echo "another build is running in $WS" >&2; exit 1; }
export TMPDIR=$WS/tmp; mkdir -p "$TMPDIR"; find "$TMPDIR" -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} +
export OCI_CACHE=$WS/cache/blobs
LOG=$WS/logs/build-$(date +%Y%m%d-%H%M%S).log
exec > >(tee -a "$LOG") 2>&1
T0=$(date +%s)
step() { printf '\n=== [%s +%ss] %s\n' "$(date +%T)" "$(( $(date +%s) - T0 ))" "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
stop_review() { echo "STOPPED FOR REVIEW: $*" >&2; exit 3; }
py() { python3 -I "$@"; }
oci() { py "$KIT/lib/oci.py" "$@"; }
IMAGE=ghcr.io/dani-garcia/vaultwarden
GH_REPO=dani-garcia/vaultwarden
# Libraries the package's Depends covers (packaging/control.in).
ALLOWED_NEEDED="libssl.so.3 libcrypto.so.3 libmariadb.so.3 libpq.so.5 libgcc_s.so.1 libm.so.6 libc.so.6"
REVIEWED=$KIT/upstream-reviewed
PINS=$REVIEWED/image-pins
CURL=(curl -fsSL --proto =https --proto-redir =https --retry 3 --connect-timeout 20 -m 300)

# ----------------------------------------------------------------------------- release
step "Release"
if [ -z "$VERSION" ]; then
  VERSION=$("${CURL[@]}" "https://api.github.com/repos/$GH_REPO/releases/latest" \
    | py -c 'import json,sys; print(json.load(sys.stdin)["tag_name"].lstrip("v"))') \
    || die "cannot look up the latest release"
  [[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "unexpected latest release tag '$VERSION'"
  echo "latest release: $VERSION"
fi
oci resolve "$IMAGE" "$VERSION" "amd64 arm64" > "$TMPDIR/resolve.$$" || die "cannot resolve $IMAGE:$VERSION"
INDEX=$(sed -n 1p "$TMPDIR/resolve.$$")
declare -A MAN
while read -r a d; do MAN[$a]=$d; done < <(tail -n +2 "$TMPDIR/resolve.$$")
rm -f "$TMPDIR/resolve.$$"
MANIFEST=${MAN[$DEB_ARCH]}
echo "$IMAGE:$VERSION = $INDEX"
echo "linux/$DEB_ARCH manifest $MANIFEST"

# ----------------------------------------------------------------------------- pins
step "Preflight: pinned digests and upstream recipes"
PIN_LINE="$VERSION $INDEX amd64=${MAN[amd64]} arm64=${MAN[arm64]}"
PINNED=$(awk -v v="$VERSION" '$1 == v' "$PINS" 2>/dev/null || true)
if [ -n "$PINNED" ] && [ "$PINNED" != "$PIN_LINE" ]; then
  die "the digests of $IMAGE:$VERSION changed since they were recorded (re-tagged upstream?):
  recorded: $PINNED
  now:      $PIN_LINE
  Refusing. Find out why before you change upstream-reviewed/image-pins by hand."
fi
newest_accepted() { awk 'NF { print $1 }' "$PINS" 2>/dev/null | sort -V | tail -n 1; }

# image config: version label, upstream commit, creation date
CFG=$WS/src/config-$VERSION-$DEB_ARCH.json
oci config "$IMAGE" "$MANIFEST" > "$CFG"
label() { py -c 'import json,sys; print(json.load(open(sys.argv[1]))["config"].get("Labels",{}).get(sys.argv[2],""))' "$CFG" "$1"; }
[ "$(label org.opencontainers.image.version)" = "$VERSION" ] \
  || die "the image's version label is '$(label org.opencontainers.image.version)', not $VERSION"
COMMIT=$(label org.opencontainers.image.revision)
[[ $COMMIT =~ ^[0-9a-f]{40}$ ]] || die "the image has no upstream commit label"
CREATED=$(label org.opencontainers.image.created)
echo "upstream commit $COMMIT, image created $CREATED"

# container recipes at that commit
SRC=$WS/src/recipes-$VERSION
if [ ! -f "$SRC/.complete-2" ]; then   # -2: since .env.template is part of the recipes
  rm -rf "$SRC"; mkdir -p "$SRC/docker"
  for f in docker/Dockerfile.debian docker/start.sh docker/healthcheck.sh .env.template LICENSE.txt; do
    "${CURL[@]}" -o "$SRC/$f" "https://raw.githubusercontent.com/$GH_REPO/$COMMIT/$f" || die "cannot download $f at $COMMIT"
  done
  touch "$SRC/.complete-2"
fi
drift() { bash "$KIT/lib/drift.sh" compare "$REVIEWED" "$SRC" > "$WS/logs/upstream-drift.diff" \
          && cmp -s "$SRC/LICENSE.txt" "$REVIEWED/LICENSE-AGPL-3.0"; }
if [ "$ACCEPT" = 1 ]; then
  if [ -z "$PINNED" ]; then
    { cat "$PINS" 2>/dev/null; printf '%s\n' "$PIN_LINE"; } | awk 'NF' | sort -V -k1,1 > "$PINS.new"
    mv -f "$PINS.new" "$PINS"
    echo "recorded $VERSION in upstream-reviewed/image-pins"
  fi
  # The snapshot of the recipes belongs to the newest accepted release: accepting an older one
  # (a rollback target, an upgrade baseline) must not replace it.
  if [ "$(newest_accepted)" = "$VERSION" ]; then
    bash "$KIT/lib/drift.sh" snapshot "$SRC" "$REVIEWED"
    install -m 0644 "$SRC/LICENSE.txt" "$REVIEWED/LICENSE-AGPL-3.0"
    echo "recorded the recipes of $VERSION ($COMMIT) as reviewed in $REVIEWED (commit the change)"
  else
    echo "the recipes stay those of the newest accepted release, $(newest_accepted) (commit image-pins)"
  fi
elif [ -z "$PINNED" ]; then
  # Shown with the release notes: what changed in the recipes since the newest reviewed release.
  if ! drift; then
    cat "$WS/logs/upstream-drift.diff"
    cmp -s "$SRC/LICENSE.txt" "$REVIEWED/LICENSE-AGPL-3.0" || echo "LICENSE.txt differs from upstream-reviewed/LICENSE-AGPL-3.0 too"
    echo "the container recipes or the settings list differ from the reviewed snapshot (diff above, also in"
    echo "$WS/logs/upstream-drift.diff): check packaging/ against it as well"
  fi
  stop_review "Vaultwarden $VERSION is not recorded in upstream-reviewed/image-pins yet.
  Read the release notes (https://github.com/$GH_REPO/releases/tag/$VERSION), then re-run with
  --accept-upstream to record its digests:
    $PIN_LINE"
elif [ "$(newest_accepted)" != "$VERSION" ]; then
  echo "digests match upstream-reviewed/image-pins; an older accepted release (the newest is"
  echo "$(newest_accepted)): the recipe comparison applies to the newest only"
elif ! drift; then
  cat "$WS/logs/upstream-drift.diff"
  stop_review "upstream container recipes, settings list or licence changed since they were last
  reviewed (diff above, also in $WS/logs/upstream-drift.diff). The systemd unit re-implements
  them: update the packaging to match, then re-run with --accept-upstream to record the review."
else
  echo "digests match upstream-reviewed/image-pins; upstream recipes match the reviewed snapshot"
fi
if [ "$CHECK_ONLY" = 1 ]; then step "Preflight passed (--check: nothing built)"; exit 0; fi

# ----------------------------------------------------------------------------- image
IMG=$WS/img/$VERSION-$DEB_ARCH
[ "$CLEAN" = 0 ] || { rm -rf "$IMG"; rm -f "$WS"/out/vaultwarden_"$VERSION"-*_"$DEB_ARCH".deb*; }
if [ -f "$IMG/.complete" ]; then
  step "Image files: cached ($IMG)"
else
  step "Extracting /vaultwarden and /web-vault from $IMAGE@$MANIFEST"
  rm -rf "$IMG"; mkdir -p "$IMG"
  OCI_USED_LOG=$IMG/.blobs oci extract "$IMAGE" "$MANIFEST" "$IMG" /vaultwarden /web-vault
  touch "$IMG/.complete"
fi

step "Binary checks"
BIN=$IMG/vaultwarden
[ -f "$BIN" ] && [ ! -L "$BIN" ] || die "/vaultwarden is not a regular file"
machine=$(readelf -h "$BIN" | sed -n 's/^ *Machine: *//p')
case $DEB_ARCH in amd64) want="Advanced Micro Devices X86-64" ;; arm64) want=AArch64 ;; esac
[ "$machine" = "$want" ] || die "/vaultwarden is for '$machine', not $DEB_ARCH"
for lib in $(readelf -d "$BIN" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
  [[ " $ALLOWED_NEEDED " = *" $lib "* ]] \
    || die "/vaultwarden links $lib, which the package's Depends does not cover (packaging/control.in, ALLOWED_NEEDED)"
done
GLIBC_NEED=$(readelf -V "$BIN" | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -uV | tail -n 1)
GLIBC_HAVE=$(dpkg-query -W -f='${Version}' libc6 | sed 's/-.*//')
dpkg --compare-versions "${GLIBC_NEED:-0}" le "$GLIBC_HAVE" || die "/vaultwarden needs glibc $GLIBC_NEED, this machine has $GLIBC_HAVE"
WEB_VERSION=$(py -c 'import json,re,sys; v=json.load(open(sys.argv[1]))["version"]; assert re.fullmatch(r"[0-9][0-9A-Za-z.+~-]*", v); print(v)' \
  "$IMG/web-vault/vw-version.json" 2>/dev/null) || die "/web-vault/vw-version.json missing or unreadable"
[ -f "$IMG/web-vault/index.html" ] || die "/web-vault has no index.html"
echo "ok: $machine, libraries $(readelf -d "$BIN" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | paste -sd' '), glibc >= $GLIBC_NEED"
echo "web vault $WEB_VERSION"

# ----------------------------------------------------------------------------- revision & changelog
step "Version and changelog"
# Input fingerprint: only what can change the package. Publishing settings, the drift and
# publishing helpers and comment lines of this script do not count.
FPR=$( { echo "$VERSION $INDEX $MANIFEST $DEB_ARCH $DIST"
         printf '%s\n' "MAINTAINER=$MAINTAINER" "COPYRIGHT_YEARS=${COPYRIGHT_YEARS:-}"
         grep -v '^[[:space:]]*#' "$KIT/build-vaultwarden-deb.sh"
         cd "$KIT" && find packaging lib/oci.py lib/smoke-test.sh -type f -print0 | sort -z | xargs -0 sha256sum; } \
       | sha256sum | cut -c1-16)
STATE=$WS/state/$DEB_ARCH
mkdir -p "$STATE"
LAST_UPSTREAM=""; LAST_REVISION=""; LAST_FPR=""
[ -f "$STATE/last.env" ] && . "$STATE/last.env"
if [ -n "$REVISION" ]; then :
elif [ -z "$LAST_UPSTREAM" ] || [ "$VERSION" != "$LAST_UPSTREAM" ]; then REVISION=1
elif [ "$FPR" = "$LAST_FPR" ]; then REVISION=$LAST_REVISION
else REVISION=$((LAST_REVISION + 1)); fi
DEB_VERSION=$VERSION-$REVISION
if [ -n "$LAST_UPSTREAM" ] && dpkg --compare-versions "$DEB_VERSION" lt "$LAST_UPSTREAM-$LAST_REVISION"; then
  die "$DEB_VERSION is older than the last build $LAST_UPSTREAM-$LAST_REVISION in this workspace"
fi
if [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ] && [ "$FPR" != "$LAST_FPR" ]; then
  die "the inputs changed since $DEB_VERSION was built, so the package would differ under the same
  version (apt and the publish script reject that); use --revision $((LAST_REVISION + 1)) or leave --revision out"
fi
if [ ${#MESSAGES[@]} -gt 0 ] && [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ]; then
  die "--message needs a new changelog entry, but nothing changed since $DEB_VERSION; add --revision $((REVISION + 1))"
fi
echo "package version $DEB_VERSION (inputs $FPR; last build ${LAST_UPSTREAM:-none}${LAST_REVISION:+-$LAST_REVISION})"

bullet() { printf '%s\n' "$*" | fold -s -w 74 | sed -e 's/ *$//' -e '1s/^/  * /' -e '2,$s/^/    /'; }
CHANGELOG=$(mktemp)
if [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ]; then
  cp "$STATE/changelog" "$CHANGELOG"        # identical inputs: unchanged changelog
else
  LAST_WEB=$(cat "$STATE/web-version" 2>/dev/null || true)
  {
    echo "vaultwarden ($DEB_VERSION) $DIST; urgency=medium"; echo
    if [ -z "$LAST_UPSTREAM" ]; then
      bullet "Initial package of Vaultwarden $VERSION (commit $COMMIT), from $IMAGE."
    elif [ "$VERSION" != "$LAST_UPSTREAM" ]; then
      bullet "New upstream release $VERSION (commit $COMMIT)."
    else
      bullet "Rebuild of $VERSION with updated packaging."
    fi
    if [ -z "$LAST_WEB" ] || [ "$LAST_WEB" != "$WEB_VERSION" ]; then
      bullet "Web vault ${LAST_WEB:+$LAST_WEB -> }$WEB_VERSION."
    fi
    bullet "Image index $INDEX."
    for m in "${MESSAGES[@]}"; do bullet "$m"; done
    # The entry must be dated after the one before it (Lintian rejects an entry without a new
    # date), also when SOURCE_DATE_EPOCH is older: one second after it, still deterministic.
    epoch=${ENTRY_EPOCH:-$(date +%s)}
    if [ -f "$STATE/changelog" ]; then
      prev=$(dpkg-parsechangelog -l "$STATE/changelog" -S Timestamp)
      [ "$epoch" -gt "$prev" ] || epoch=$((prev + 1))
    fi
    echo; echo " -- $MAINTAINER  $(if [ -n "$ENTRY_EPOCH" ]; then LC_ALL=C date -R -u -d "@$epoch"; else date -R -d "@$epoch"; fi)"
    if [ -f "$STATE/changelog" ]; then echo; cat "$STATE/changelog"; fi
  } > "$CHANGELOG"
fi
dpkg-parsechangelog -l "$CHANGELOG" -S Version | grep -qx "$DEB_VERSION" || die "changelog does not parse"
long=$(sed -n '1,/^ -- /p' "$CHANGELOG" | awk '!/^ -- / && length > 80 { print NR ": " $0 }')
[ -z "$long" ] || die "changelog lines longer than 80 characters (Lintian rejects them):
$long"
sed -n '1,/^ -- /p' "$CHANGELOG"
export SOURCE_DATE_EPOCH; SOURCE_DATE_EPOCH=$(dpkg-parsechangelog -l "$CHANGELOG" -S Timestamp)

# ----------------------------------------------------------------------------- staging
step "Staging tree"
export TPL_DEB_VERSION=$DEB_VERSION TPL_DEB_ARCH=$DEB_ARCH TPL_MAINTAINER=$MAINTAINER \
       TPL_VW_VERSION=$VERSION TPL_WEB_VERSION=$WEB_VERSION TPL_IMAGE_REF=$IMAGE TPL_INDEX=$INDEX \
       TPL_MANIFEST=$MANIFEST TPL_VW_REVISION=$COMMIT TPL_COPYRIGHT_YEARS=${COPYRIGHT_YEARS:-$(date +%Y)}
subst() {  # template -> stdout, failing on unresolved @PLACEHOLDERS@
  py - "$1" <<'PYEOF'
import os, re, sys
s = open(sys.argv[1]).read()
s = re.sub(r"@([A-Z][A-Z0-9_]*)@", lambda m: os.environ.get("TPL_" + m.group(1), m.group(0)), s)
left = re.findall(r"@[A-Z][A-Z0-9_]*@", s)
if left:
    sys.exit(f"{sys.argv[1]}: unresolved {', '.join(sorted(set(left)))}")
sys.stdout.write(s)
PYEOF
}
P=$KIT/packaging
ST=$WS/stage/vaultwarden
rm -rf "$ST"
install -d -m 0755 "$ST/DEBIAN" "$ST/usr/bin" "$ST/usr/share/vaultwarden" "$ST/usr/lib/systemd/system" \
  "$ST/usr/share/doc/vaultwarden" "$ST/usr/share/lintian/overrides"
install -m 0755 "$BIN" "$ST/usr/bin/vaultwarden"
cp -a "$IMG/web-vault" "$ST/usr/share/vaultwarden/web-vault"
install -m 0644 "$P/vaultwarden.env" "$ST/usr/share/vaultwarden/vaultwarden.env"
install -m 0644 "$P/nginx.env" "$ST/usr/share/vaultwarden/nginx.env"
# upstream's list of settings for this release (check-settings compares vaultwarden.env with it)
install -m 0644 "$SRC/.env.template" "$ST/usr/share/vaultwarden/env.template"
install -d -m 0755 "$ST/usr/libexec/vaultwarden"
install -m 0755 "$P/check-settings" "$ST/usr/libexec/vaultwarden/check-settings"
install -m 0644 "$P/nginx-site.conf.in" "$ST/usr/share/vaultwarden/nginx-site.conf.in"
install -d -m 0755 "$ST/usr/sbin"
install -m 0755 "$P/vaultwarden-nginx" "$ST/usr/sbin/vaultwarden-nginx"
install -m 0644 "$P/vaultwarden.service" "$ST/usr/lib/systemd/system/vaultwarden.service"
install -m 0644 "$P/vaultwarden-tls-renew.service" "$P/vaultwarden-tls-renew.timer" "$ST/usr/lib/systemd/system/"
install -m 0644 "$P/doc/README.Debian" "$ST/usr/share/doc/vaultwarden/README.Debian"
subst "$P/doc/copyright.in" > "$ST/usr/share/doc/vaultwarden/copyright"
gzip -9n -c "$CHANGELOG" > "$ST/usr/share/doc/vaultwarden/changelog.Debian.gz"
subst "$P/doc/NEWS.Debian" | gzip -9n > "$ST/usr/share/doc/vaultwarden/NEWS.Debian.gz"
install -m 0644 "$P/doc/lintian-overrides" "$ST/usr/share/lintian/overrides/vaultwarden"
install -m 0755 "$P/DEBIAN/postinst" "$P/DEBIAN/prerm" "$P/DEBIAN/postrm" "$ST/DEBIAN/"
find "$ST" -type d -exec chmod 0755 {} +
find "$ST/usr/share" -type f -exec chmod 0644 {} +
bash -n "$ST/usr/sbin/vaultwarden-nginx" || die "vaultwarden-nginx has a syntax error"
nkeys=$(grep -cE '^#?[[:space:]]*[A-Z][A-Z0-9_]+=' "$ST/usr/share/vaultwarden/env.template")
[ "$nkeys" -ge 50 ] || die ".env.template lists only $nkeys settings; upstream's format changed? (check-settings depends on it)"
for k in DOMAIN SIGNUPS_ALLOWED INVITATIONS_ALLOWED ADMIN_TOKEN DATA_FOLDER ROCKET_PORT; do
  grep -qE "^#?[[:space:]]*$k=" "$ST/usr/share/vaultwarden/env.template" || die ".env.template no longer lists $k"
done
# manual pages (before the size and md5sums below)
# help2man runs --help/--version of the staged programs (on this build machine only).
install -d -m 0755 "$ST/usr/share/man/man1" "$ST/usr/share/man/man8"
help2man --no-info --version-string="$VERSION" -n "Bitwarden-compatible password manager server" \
    "$ST/usr/bin/vaultwarden" | gzip -9n > "$ST/usr/share/man/man1/vaultwarden.1.gz" \
  || die "help2man failed for vaultwarden"
help2man --no-info --no-discard-stderr --version-string="$DEB_VERSION" -s 8 -n "manage the nginx site and TLS certificate of Vaultwarden" \
    "$ST/usr/sbin/vaultwarden-nginx" | gzip -9n > "$ST/usr/share/man/man8/vaultwarden-nginx.8.gz" \
  || die "help2man failed for vaultwarden-nginx"
zcat "$ST/usr/share/man/man1/vaultwarden.1.gz" | grep -q '^\.SH' || die "empty manual page for vaultwarden"
zcat "$ST/usr/share/man/man8/vaultwarden-nginx.8.gz" | grep -qF 'setup\-tls' || die "manual page of vaultwarden-nginx lacks setup-tls"
chmod 0644 "$ST"/usr/share/man/man*/*.gz

TPL_INSTALLED_SIZE=$(du -sk --apparent-size --exclude=DEBIAN "$ST" | cut -f1); export TPL_INSTALLED_SIZE
subst "$P/control.in" > "$ST/DEBIAN/control"
( cd "$ST" && find usr -type f -print0 | sort -z | xargs -0 md5sum ) > "$ST/DEBIAN/md5sums"
chmod 0644 "$ST/DEBIAN/control" "$ST/DEBIAN/md5sums"

step "Smoke test"
bash "$KIT/lib/smoke-test.sh" "$ST" "$VERSION" || die "smoke test failed"

# ----------------------------------------------------------------------------- build
step "Building the package"
# Written and checked in out/.incoming/, moved into out/ only after every check passed: a
# package there without its .sha256 never passed them (publish refuses it).
INC=$WS/out/.incoming
rm -rf "$INC"; mkdir -p "$INC"
IDEB=$INC/vaultwarden_${DEB_VERSION}_$DEB_ARCH.deb
find "$ST" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
dpkg-deb --root-owner-group -Zxz --build "$ST" "$IDEB" >/dev/null
dpkg-deb --fsys-tarfile "$IDEB" >/dev/null || die "$IDEB does not read back completely"
{ echo "vaultwarden $DEB_VERSION"; echo "image $IMAGE:$VERSION $INDEX"; echo "manifest $DEB_ARCH $MANIFEST"
  echo "upstream_commit $COMMIT"; echo "web_vault $WEB_VERSION"; echo "inputs $FPR"
  echo "built $(date -R) on $DIST"; } > "$IDEB.buildinfo"
if [ "$LINTIAN" = 1 ]; then
  step "Lintian"
  rc=0; lintian -I --pedantic --tag-display-limit 0 "$IDEB" > "$IDEB.lintian" 2>&1 || rc=$?
  if [ "$rc" -gt 1 ] && ! grep -qE '^[EWIPXCO]: ' "$IDEB.lintian"; then
    tail -5 "$IDEB.lintian"; die "Lintian did not run (exit $rc); the package stays in $INC"
  fi
  if grep -qE '^[EW]: ' "$IDEB.lintian"; then
    grep -E '^[EW]: ' "$IDEB.lintian" | awk '{print $1, $3}' | sort | uniq -c
    cp "$IDEB.lintian" "$WS/out/$(basename "$IDEB").lintian"
    rm -rf "$INC"
    die "Lintian reported errors/warnings (see $WS/out/$(basename "$IDEB").lintian); package removed, state not updated"
  fi
  if grep -qE '^[IP]: ' "$IDEB.lintian"; then echo "Lintian: no errors or warnings; info/pedantic:"
    grep -E '^[IP]: ' "$IDEB.lintian"
  else echo "Lintian: clean (-I --pedantic)"; fi
fi
(cd "$INC" && sha256sum "$(basename "$IDEB")") > "$IDEB.sha256"
# Provenance manifest. The kit commit is "<commit>+dirty" when uncommitted changes went into
# the build, and empty when the kit is not a git checkout.
KIT_COMMIT=""
if command -v git >/dev/null && git -C "$KIT" -c safe.directory="$KIT" rev-parse HEAD >/dev/null 2>&1; then
  KIT_COMMIT=$(git -C "$KIT" -c safe.directory="$KIT" rev-parse HEAD)
  [ -z "$(git -C "$KIT" -c safe.directory="$KIT" status --porcelain --untracked-files=no)" ] || KIT_COMMIT+="+dirty"
fi
PROV_DEB=$(basename "$IDEB") PROV_DEB_SHA256=$(cut -d' ' -f1 "$IDEB.sha256") PROV_DEB_VERSION=$DEB_VERSION \
PROV_DEB_ARCH=$DEB_ARCH PROV_DIST=$DIST PROV_SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH PROV_VERSION=$VERSION \
PROV_IMAGE=$IMAGE PROV_INDEX=$INDEX PROV_MANIFEST=$MANIFEST PROV_COMMIT=$COMMIT PROV_WEB_VERSION=$WEB_VERSION \
PROV_PROGRAM_SHA=$(sha256sum < "$BIN" | cut -d' ' -f1) PROV_KIT_COMMIT=$KIT_COMMIT PROV_FPR=$FPR \
  py "$KIT/lib/provenance.py" > "$IDEB.provenance.json" || die "could not write the provenance manifest"
for f in "$IDEB".*; do mv -f "$f" "$WS/out/"; done
mv -f "$IDEB" "$WS/out/"
rmdir "$INC"

# ----------------------------------------------------------------------------- state
cp "$CHANGELOG" "$STATE/changelog"; rm -f "$CHANGELOG"
echo "$WEB_VERSION" > "$STATE/web-version"
printf 'LAST_UPSTREAM=%s\nLAST_REVISION=%s\nLAST_FPR=%s\n' "$VERSION" "$REVISION" "$FPR" > "$STATE/last.env"
rm -rf "$ST"
if [ "$PRUNE" -gt 0 ]; then
  step "Pruning to the $PRUNE newest versions"
  mapfile -t KEEPV < <(ls -1 "$WS/img" | sed 's/-[a-z0-9]*$//' | sort -uV | tail -n "$PRUNE")
  for d in "$WS"/img/*; do
    v=$(basename "$d" | sed 's/-[a-z0-9]*$//')
    [[ " ${KEEPV[*]} " = *" $v "* ]] && continue
    echo "removing $v"; rm -rf "$d" "$WS/src/recipes-$v" "$WS"/src/config-"$v"-*.json "$WS"/out/vaultwarden_"$v"-*
  done
  # image blobs no longer used by a kept version (each extraction lists its blobs in .blobs)
  for b in "$WS"/cache/blobs/sha256-*; do
    [ -e "$b" ] || continue
    d=$(basename "$b" | sed 's/^sha256-/sha256:/')
    cat "$WS"/img/*/.blobs 2>/dev/null | grep -qxF "$d" || rm -f "$b"
  done
fi
step "Done"
echo "  $WS/out/$(basename "$IDEB")"
