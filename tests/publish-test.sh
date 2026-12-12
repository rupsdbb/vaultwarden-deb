#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests of publish-vaultwarden-deb.sh against a throw-away repository and apt keyring (in a
# temporary directory) with small stand-in packages: what it accepts, what it refuses (and
# that a refusal leaves the repository as it was), pruning, and that apt accepts the result.
#
#   tests/publish-test.sh
#
# Uses the signing key REPO_KEY of config.env (run publish-vaultwarden-deb.sh --init once first)
# and sudo, as the publish script does. The real repository and the apt keyring of this
# machine are not touched; a second key it needs is made in a temporary GPG home.
set -u
KIT=$(cd "$(dirname "$0")/.." && pwd)
PUB=$KIT/publish-vaultwarden-deb.sh
# shellcheck source=../config.env.example
. "$KIT/config.env"
[ -n "${REPO_KEY:-}" ] || { echo "no REPO_KEY in config.env: run publish-vaultwarden-deb.sh --init first" >&2; exit 2; }
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }

T=$(mktemp -d); trap '[ ! -d "$T/other-gnupg" ] || gpgconf --homedir "$T/other-gnupg" --kill all 2>/dev/null; sudo rm -rf "$T"' EXIT
R=$T/repo K=$T/keyring.gpg OUT=$T/out.log
mkdir -p "$T/debs"
pub() { "$PUB" --repo "$R" --keyring "$K" --dist trixie "$@" > "$OUT" 2>&1; }
said() { grep -q -- "$1" "$OUT"; }
state() { sha256sum "$R/dists/trixie/InRelease" | cut -d' ' -f1; find "$R/pool" -type f | sort; }
# fake <package> <version> <arch> [variant]: a small package with the real packages' relations
fake() {
  local p=$1 v=$2 a=$3 d=$T/b/$1-$2-$3
  rm -rf "$d"; mkdir -p "$d/DEBIAN" "$d/usr/share/doc/$p"
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: Test <test@example.invalid>\nDepends: libc6\nDescription: stand-in for %s\n test package\n' \
    "$p" "$v" "$a" "$p" > "$d/DEBIAN/control"
  echo "${4:-}" > "$d/usr/share/doc/$p/variant"
  local f=$T/debs/${p}_${v}_$a.deb
  dpkg-deb --root-owner-group -b "$d" "$f" >/dev/null
  (cd "$T/debs" && sha256sum "$(basename "$f")") > "$f.sha256"
  echo "$f"
}
# apt as an ordinary user, with this repository as its only source
APTD=$T/apt
apt_read() {
  rm -rf "$APTD"; mkdir -p "$APTD"/{lists/partial,cache/archives/partial,etc/preferences.d,etc/apt.conf.d}
  printf 'Types: deb\nURIs: %s\nSuites: trixie\nComponents: main\nSigned-By: %s\n' "${APT_URI:-file://$R}" "$K" > "$APTD/etc/test.sources"
  local o=(-o Dir::Etc::sourcelist=/dev/null -o Dir::Etc::sourceparts="$APTD/etc" -o Dir::State::Lists="$APTD/lists"
           -o Dir::Cache="$APTD/cache" -o Dir::State::status=/dev/null -o Debug::NoLocking=1
           -o Dir::Etc::preferencesparts="$APTD/etc/preferences.d" -o Dir::Etc::parts="$APTD/etc/apt.conf.d")
  # As root (a test container), apt downloads as _apt, which cannot read this private
  # directory, and warns; as a normal user it downloads as that user.
  [ "$(id -u)" != 0 ] || o+=(-o APT::Sandbox::User=root)
  # APT_TEST_ARCH=arm64 reads the repository as an arm64 client would (from any machine)
  [ -z "${APT_TEST_ARCH:-}" ] || o+=(-o APT::Architecture="$APT_TEST_ARCH")
  apt-get "${o[@]}" update > "$T/apt-update.log" 2>&1 || return 1
  ! grep -qE '^(W|E):' "$T/apt-update.log" || return 1
  apt-cache "${o[@]}" madison "$@"
}

section "1. --init"
pub --init --url "file://$R"; rc=$?
t "--init creates a repository" [ "$rc" = 0 ]
t "pool/ and dists/ for amd64 and arm64" bash -c "[ -d '$R/pool/main' ] && [ -d '$R/dists/trixie/main/binary-amd64' ] && [ -d '$R/dists/trixie/main/binary-arm64' ]"
t "keyring installed at --keyring" gpg --batch --show-keys "$K"
t "client keyring published (under the --keyring name)" cmp -s "$K" "$R/keyring.gpg"
t "vaultwarden.sources names the URL and keyring" bash -c "grep -qx 'URIs: file://$R' '$R/vaultwarden.sources' && grep -qx 'Signed-By: $K' '$R/vaultwarden.sources'"
t "an empty repository is signed" gpgv --keyring "$K" "$R/dists/trixie/InRelease"
pub --init; rc=$?
t "--init again (no --url) succeeds and keeps the URL" bash -c "[ $rc = 0 ] && grep -qx 'URIs: file://$R' '$R/vaultwarden.sources'"
# (a throw-away key in its own GPG home: the user's keyring is not touched)
OG=$T/other-gnupg; mkdir -m 0700 "$OG"
GNUPGHOME=$OG gpg --batch --yes --pinentry-mode loopback --passphrase '' --quick-generate-key "other test key" ed25519 sign 1d >/dev/null 2>&1
GNUPGHOME=$OG gpg --batch --export "other test key" > "$T/other.gpg"
"$PUB" --repo "$R" --keyring "$T/other.gpg" --dist trixie --init > "$OUT" 2>&1; rc=$?
t "--init refuses a keyring holding another key" bash -c "[ $rc != 0 ] && grep -q 'does not contain' '$OUT'"

section "2. Publishing amd64 and arm64"
B1=$(fake vaultwarden 1.0-1 amd64); F1=$(fake vaultwarden 1.0-1 arm64)
pub "$B1" "$F1"; rc=$?
t "publish vaultwarden 1.0-1 amd64 + arm64" [ "$rc" = 0 ]
t "pool holds both" bash -c "[ -f '$R/pool/main/v/vaultwarden_1.0-1_amd64.deb' ] && [ -f '$R/pool/main/v/vaultwarden_1.0-1_arm64.deb' ]"
t "InRelease verifies" gpgv --keyring "$K" "$R/dists/trixie/InRelease"
t "Release.gpg verifies" gpgv --keyring "$K" "$R/dists/trixie/Release.gpg" "$R/dists/trixie/Release"
t "Release has Acquire-By-Hash" grep -qx 'Acquire-By-Hash: yes' "$R/dists/trixie/Release"
t "by-hash copy of Packages" bash -c "[ -f '$R/dists/trixie/main/binary-amd64/by-hash/SHA256/'\$(sha256sum '$R/dists/trixie/main/binary-amd64/Packages' | cut -d' ' -f1) ]"
t "  under SHA512 too (apt asks for the strongest hash in Release)" bash -c "[ -f '$R/dists/trixie/main/binary-amd64/by-hash/SHA512/'\$(sha512sum '$R/dists/trixie/main/binary-amd64/Packages.gz' | cut -d' ' -f1) ]"
t "arm64 index lists the arm64 package" grep -qx 'Architecture: arm64' "$R/dists/trixie/main/binary-arm64/Packages"
t "pool files are root-owned 0644" bash -c "[ \"\$(stat -c '%U %a' '$R/pool/main/v/vaultwarden_1.0-1_amd64.deb')\" = 'root 644' ]"
m=$(apt_read vaultwarden)
t "apt accepts the signed repository and sees the package" bash -c "echo '$m' | grep -qE '^ *vaultwarden +\| +1.0-1 '"
pub "$B1" "$F1"; rc=$?
t "publishing the same files again is a no-op" bash -c "[ $rc = 0 ] && grep -q 'already in pool (identical)' '$OUT'"
pub; rc=$?
t "without packages: only re-signs" bash -c "[ $rc = 0 ] && gpgv --keyring '$K' '$R/dists/trixie/InRelease'"

# an architecture-all package: one file, listed for both architectures
NX=$(fake vaultwarden-doc 1.0 all)
pub "$NX"; rc=$?
t "publish an architecture-all package" bash -c "[ $rc = 0 ] && [ -f '$R/pool/main/v/vaultwarden-doc_1.0_all.deb' ]"
t "  listed in the amd64 and the arm64 index" bash -c "grep -q '^Package: vaultwarden-doc' '$R/dists/trixie/main/binary-amd64/Packages' && grep -q '^Package: vaultwarden-doc' '$R/dists/trixie/main/binary-arm64/Packages'"
m=$(APT_TEST_ARCH=arm64 apt_read vaultwarden-doc)
t "  an arm64 client sees it" bash -c "echo '$m' | grep -qE '^ *vaultwarden-doc +\\| +1.0 '"

# Two plain clauses on the same package need one version meeting both: 1.5 would, 0.5 and 3
# do not (each meets one).
for v in 0.5 3; do fake vaultwarden-lib "$v" all >/dev/null; done
d=$T/b/vaultwarden-app; rm -rf "$d"; mkdir -p "$d/DEBIAN" "$d/usr/share/doc/vaultwarden-app"
printf 'Package: vaultwarden-app\nVersion: 1.0\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDepends: vaultwarden-lib (>= 1), vaultwarden-lib (<< 2)\nDescription: range test\n test package\n' > "$d/DEBIAN/control"
dpkg-deb --root-owner-group -b "$d" "$T/debs/vaultwarden-app_1.0_all.deb" >/dev/null
(cd "$T/debs" && sha256sum vaultwarden-app_1.0_all.deb > vaultwarden-app_1.0_all.deb.sha256)
S1=$(state)
pub "$T/debs/vaultwarden-lib_0.5_all.deb" "$T/debs/vaultwarden-lib_3_all.deb" "$T/debs/vaultwarden-app_1.0_all.deb"; rc=$?
S2=$(state)
t "a dependency range no single version meets is refused (0.5 and 3 for >= 1, << 2), repository unchanged" bash -c "[ $rc != 0 ] && grep -q 'satisfies all of it' '$OUT' && [ \"\$0\" = \"\$1\" ]" "$S1" "$S2"
fake vaultwarden-lib 1.5 all >/dev/null
pub "$T/debs/vaultwarden-lib_1.5_all.deb" "$T/debs/vaultwarden-lib_0.5_all.deb" "$T/debs/vaultwarden-lib_3_all.deb" "$T/debs/vaultwarden-app_1.0_all.deb"; rc=$?
t "  and accepted once a version in the range (1.5) is there" [ "$rc" = 0 ]

section "3. Refusals leave the repository unchanged"
S0=$(state)
refused() {  # what grep-pattern publish-args...
  local what=$1 pat=$2; shift 2
  pub "$@"; local rc=$?
  if [ "$rc" != 0 ] && said "$pat" && [ "$(state)" = "$S0" ]; then pass "$what"; else fail "$what (rc $rc: $(grep -m1 -E 'ERROR|error' "$OUT"))"; fi
}
B2=$(fake vaultwarden 1.1-1 amd64); rm "$B2.sha256"
refused "a package without its .sha256" "has no .*sha256" "$B2"
B2=$(fake vaultwarden 1.1-1 amd64); echo "0000000000000000000000000000000000000000000000000000000000000000  x" > "$B2.sha256"
refused "a package that does not match its .sha256" "does not match" "$B2"
B2=$(fake vaultwarden 1.1-1 amd64); head -c 600 "$B2" > "$T/debs/trunc.deb"; cp "$B2.sha256" "$T/debs/trunc.deb.sha256"
refused "a truncated package" "truncated\|not a valid" "$T/debs/trunc.deb"
X=$(fake vaultwarden 1.1-1 i386)
refused "an architecture the repository does not index" "not indexed" "$X"
C=$(fake vaultwarden 1.0-1 amd64 changed)
refused "different content under a published name" "different content" "$C"
B2=$(fake vaultwarden 1.1-1 amd64)
refused "a missing file" "not found" "$T/debs/nonexistent.deb"
t "--prune-pool 1 is refused" bash -c "! '$PUB' --repo '$R' --keyring '$K' --prune-pool 1 >/dev/null 2>&1"
exec 7<"/run/lock/vaultwarden-publish-$(printf '%s' "$(realpath -m "$R")" | sha256sum | cut -c1-16).lock"
flock 7
refused "a second publish while one runs" "another publish" "$B2"
exec 7<&-

section "4. Overrides"
pub --replace "$C"; rc=$?
t "--replace replaces a file under the same name" bash -c "[ $rc = 0 ] && cmp -s '$C' '$R/pool/main/v/vaultwarden_1.0-1_amd64.deb'"
U=$(fake vaultwarden 1.0-2 arm64); rm "$U.sha256"; B=$(fake vaultwarden 1.0-2 amd64)
pub --unchecked "$U" "$B"; rc=$?
t "--unchecked publishes a package without .sha256 (and warns)" bash -c "[ $rc = 0 ] && grep -q 'publishing it unchecked' '$OUT'"
sudo touch "$R/dists/trixie/Release.new" "$R/pool/main/v/stale.deb.new"
pub; rc=$?
t "leftovers of an interrupted publish are removed" bash -c "[ $rc = 0 ] && [ ! -e '$R/dists/trixie/Release.new' ] && [ ! -e '$R/pool/main/v/stale.deb.new' ]"

section "5. Pruning"
for v in 1.1-1 1.2-1 1.3-1; do pub --prune-pool 2 "$(fake vaultwarden $v amd64)" "$(fake vaultwarden $v arm64)" || fail "publish $v"; done
n=$(find "$R/pool" -name 'vaultwarden_*_amd64.deb' | wc -l); nf=$(find "$R/pool" -name 'vaultwarden_*_arm64.deb' | wc -l)
t "--prune-pool 2 keeps two amd64 versions ($n)" [ "$n" = 2 ]
t "and two arm64 versions ($nf)" [ "$nf" = 2 ]
t "the newest two (1.3-1, 1.2-1)" bash -c "ls '$R/pool/main/v/' | grep -q 'vaultwarden_1.3-1_amd64.deb' && ls '$R/pool/main/v/' | grep -q 'vaultwarden_1.2-1_amd64.deb'"
t "indexes list only what is in the pool" bash -c "[ \$(grep -c '^Package: vaultwarden$' '$R/dists/trixie/main/binary-amd64/Packages') = 2 ]"
t "by-hash keeps at most 6 files" bash -c "[ \$(ls '$R/dists/trixie/main/binary-amd64/by-hash/SHA256' | wc -l) -le 6 ]"
m=$(apt_read vaultwarden)
t "apt sees 1.3-1 as the newest" bash -c "echo '$m' | head -1 | grep -q '1.3-1'"

section "6. Interrupted publish"
# Stop the publish of 2.0-1 after each stage, as a crash would: apt must still see a complete,
# correctly signed repository (the old one, 1.3-1, or the new one), and publishing again must
# finish the job. "partial-file" stops after the first .new file was written, before renaming.
# Read over HTTP, as clients do: for a file:// source apt reads the plain index names, not the
# by-hash copies, so it can see a half-published state (see README, "Interrupted publishing").
python3 -u -m http.server --bind 127.0.0.1 --directory "$T" 0 > "$T/http.log" 2>&1 &
HTTP_PID=$!
for _ in $(seq 50); do PORT=$(sed -nE 's/.* port ([0-9]+).*/\1/p' "$T/http.log" | head -1); [ -n "$PORT" ] && break; sleep 0.1; done
[ -n "$PORT" ] || { fail "test web server did not start"; cat "$T/http.log"; }
APT_URI=http://127.0.0.1:$PORT/repo
for st in partial-file pool by-hash indexes Release Release.gpg; do
  N1=$(fake vaultwarden 2.0-1 amd64 "$st"); N2=$(fake vaultwarden 2.0-1 arm64 "$st")
  sudo find "$R/pool" -name 'vaultwarden_2.0-1_*' -delete   # each round starts from 1.3-1
  pub >/dev/null 2>&1 || fail "reset to 1.3-1 before '$st'"   # re-index the pool without 2.0-1
  rc=0; VAULTWARDEN_DEB_PUBLISH_STOP_AFTER=$st "$PUB" --repo "$R" --keyring "$K" --dist trixie "$N1" "$N2" > "$OUT" 2>&1 || rc=$?
  t "stopped after '$st'" bash -c "[ $rc = 99 ] && grep -q \"STOPPED after stage '$st'\" '$OUT'"
  m=$(apt_read vaultwarden); rc=$?
  newest=$(echo "$m" | head -1 | awk -F'|' '{gsub(/ /, "", $2); print $2}')
  t "  apt reads a complete signed repository (newest: ${newest:-none})" bash -c "[ $rc = 0 ] && { [ '$newest' = 1.3-1 ] || [ '$newest' = 2.0-1 ]; }"
  if [ "$newest" = 2.0-1 ]; then
    t "  what apt sees as 2.0-1 is in the pool" test -f "$R/pool/main/v/vaultwarden_2.0-1_amd64.deb"
  fi
  rc=0; pub "$N1" "$N2" || rc=$?
  t "  publishing again completes it" bash -c "[ $rc = 0 ] && [ -z \"\$(find '$R' -name '*.new')\" ]"
  m=$(apt_read vaultwarden)
  t "  and apt sees 2.0-1" bash -c "echo '$m' | head -1 | grep -q '2.0-1'"
done

kill "$HTTP_PID" 2>/dev/null; unset APT_URI

section "7. Signing key: backup, restore, expiry"
# Backup and restore as README "Signing key" describes: the secret key exported to a file and
# imported into an empty keyring (a new machine) publishes a repository existing clients
# accept unchanged.
gpg --batch --armor --export-secret-keys "$REPO_KEY" > "$T/repo-key-backup.asc"
t "backup: the secret key exports without a passphrase prompt" grep -q 'BEGIN PGP PRIVATE KEY BLOCK' "$T/repo-key-backup.asc"
NEWHOME=$T/restored-gnupg; mkdir -m 0700 "$NEWHOME"
before=$(state)
rc=0; GNUPGHOME=$NEWHOME "$PUB" --repo "$R" --keyring "$K" --dist trixie "$(fake vaultwarden 3.0-1 amd64)" "$(fake vaultwarden 3.0-1 arm64)" > "$OUT" 2>&1 || rc=$?
t "without the key (a new machine before the restore) publishing is refused" bash -c "[ $rc != 0 ] && grep -q 'not in this user' '$OUT'"
after=$(state)
t "  and the repository is unchanged" [ "$before" = "$after" ]
GNUPGHOME=$NEWHOME gpg --batch --quiet --import "$T/repo-key-backup.asc" 2>/dev/null
rc=0; GNUPGHOME=$NEWHOME "$PUB" --repo "$R" --keyring "$K" --dist trixie "$(fake vaultwarden 3.0-1 amd64)" "$(fake vaultwarden 3.0-1 arm64)" > "$OUT" 2>&1 || rc=$?
t "restore: after importing the backup the new machine publishes" [ "$rc" = 0 ]
m=$(apt_read vaultwarden)
t "  and an existing client (its keyring unchanged) accepts it" bash -c "echo '$m' | head -1 | grep -q '3.0-1'"
gpgconf --homedir "$NEWHOME" --kill all 2>/dev/null

# Expiry: a key close to expiring warns; extending it and running --init again refreshes the
# copy apt uses here and the copy clients download (clients judge expiry by their own copy).
EXPHOME=$T/exp-gnupg; mkdir -m 0700 "$EXPHOME"
GNUPGHOME=$EXPHOME gpg --batch --quiet --pinentry-mode loopback --passphrase '' \
  --quick-generate-key "expiry test <exp@test.invalid>" ed25519 sign 30d 2>/dev/null
XK=$(GNUPGHOME=$EXPHOME gpg --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '/^fpr/{print $10; exit}')
R2=$T/repo2 K2=$T/keyring2.gpg
exp_of() { gpg --batch --with-colons --show-keys "$1" 2>/dev/null | awk -F: '/^pub/{print $7; exit}'; }
rc=0; GNUPGHOME=$EXPHOME "$PUB" --init --repo "$R2" --keyring "$K2" --key "$XK" --url "file://$R2" --dist trixie > "$OUT" 2>&1 || rc=$?
t "a key expiring in 30 days publishes, with a warning" bash -c "[ $rc = 0 ] && grep -q 'expires in' '$OUT'"
old=$(exp_of "$K2")
GNUPGHOME=$EXPHOME gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-set-expire "$XK" 2y 2>/dev/null
rc=0; GNUPGHOME=$EXPHOME "$PUB" --init --repo "$R2" --keyring "$K2" --key "$XK" --dist trixie > "$OUT" 2>&1 || rc=$?
t "after extending it, --init refreshes this machine's apt keyring" bash -c "[ $rc = 0 ] && grep -q 'refreshed' '$OUT' && [ \"\$(gpg --batch --with-colons --show-keys '$K2' | awk -F: '/^pub/{print \$7; exit}')\" -gt '$old' ]"
t "  and the key file clients download" bash -c "cmp -s '$K2' '$R2/$(basename "$K2")'"
t "  and no longer warns" bash -c "! grep -q 'expires in' '$OUT'"
gpgconf --homedir "$EXPHOME" --kill all 2>/dev/null

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
