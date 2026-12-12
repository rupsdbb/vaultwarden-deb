#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Upgrade of an installed, set-up Vaultwarden through a signed APT repository, as a client
# sees it:
#
#   tests/upgrade-test.sh <old.deb> <new.deb>
#
# Publishes <old.deb> with publish-vaultwarden-deb.sh into a throw-away repository
# (/srv/apt/vaultwarden-upgrade-test, its own apt keyring), installs it with apt, lets the
# server create its vault, edits vaultwarden.env, adds a systemd drop-in and enables the
# HTTPS site; then publishes <new.deb> into the same repository and upgrades with apt-get.
# Checks the version change, that the service runs the new program from the package's unit,
# that the vault (database and server key), the edit, the drop-in and the site survive, that
# the old version stays available for a rollback, and that no old file is left behind.
#
# TEST MACHINE ONLY: like tests/package-test.sh it purges vaultwarden and deletes its data and
# settings; 127.0.0.1:8000 and 127.0.0.1:8443 must be free. Needs config.env (MAINTAINER, and
# REPO_KEY or none: publish --init then makes a key and records it there).
set -u
KIT=$(cd "$(dirname "$0")/.." && pwd)
OLD=$(readlink -f "$1"); NEW=$(readlink -f "$2")
[ -f "$OLD" ] && [ -f "$NEW" ] || { echo "usage: $0 <old.deb> <new.deb>" >&2; exit 2; }
OLDV=$(dpkg-deb -f "$OLD" Version); NEWV=$(dpkg-deb -f "$NEW" Version)
dpkg --compare-versions "$NEWV" gt "$OLDV" || { echo "$NEWV is not newer than $OLDV" >&2; exit 2; }
P=0 F=0
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then echo "PASS: $what"; P=$((P + 1)); else echo "FAIL: $what"; F=$((F + 1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
chmod 0755 "$T"
R=/srv/apt/vaultwarden-upgrade-test
KR=/etc/apt/keyrings/vaultwarden-upgrade-test.gpg
SRC=/etc/apt/sources.list.d/vaultwarden-upgrade-test.sources
ENV=/etc/vaultwarden/vaultwarden.env
DROPIN=/etc/systemd/system/vaultwarden.service.d/upgrade-test.conf
APTI=(sudo env DEBIAN_FRONTEND=noninteractive apt-get -y -qq)
wipe() {
  sudo systemctl stop vaultwarden 2>/dev/null; sudo apt-get purge -y -qq vaultwarden >/dev/null 2>&1 || true
  sudo rm -rf /var/lib/vaultwarden /etc/vaultwarden /etc/systemd/system/vaultwarden.service.d "$R" "$SRC" "$KR"
  sudo systemctl daemon-reload
  sudo apt-get update -qq >/dev/null 2>&1 || true
}
up() { for _ in $(seq 60); do curl -fsS -m 3 http://127.0.0.1:8000/alive >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
# site PATH: the HTTPS site answers (up to 30 s: nginx applies a reload in the background)
site() { for _ in $(seq 30); do curl -fsS -k -m 10 -o /dev/null --resolve vw.test:8443:127.0.0.1 "https://vw.test:8443$1" 2>/dev/null && return 0; sleep 1; done; return 1; }
export -f up site
wipe
echo "--- $OLDV from the repository"
t "publish $OLDV (--init: repository, key, client files)" "$KIT/publish-vaultwarden-deb.sh" --init --repo "$R" --keyring "$KR" --url "file://$R" --unchecked "$OLD"
t "client set up from the published vaultwarden.sources" sudo cp "$R/vaultwarden.sources" "$SRC"
t "apt update accepts the signed repository (no errors or warnings)" bash -c "! sudo apt-get update 2>&1 | grep -E '^(W|E|Err):' && apt-cache policy vaultwarden | grep -q 'Candidate: $OLDV'"
t "apt install vaultwarden gets $OLDV" bash -c "${APTI[*]} install vaultwarden && [ \"\$(dpkg-query -W -f='\${Version}' vaultwarden)\" = '$OLDV' ]"
t "the server created its vault" bash -c "up && sudo test -f /var/lib/vaultwarden/db.sqlite3 && sudo test -f /var/lib/vaultwarden/rsa_key.pem"
KEY_SUM=$(sudo sha256sum /var/lib/vaultwarden/rsa_key.pem | cut -d' ' -f1)
sudo sed -i 's|^#\?DOMAIN=.*|DOMAIN=https://vw.test:8443|' $ENV
echo "# upgrade-test-marker" | sudo tee -a $ENV >/dev/null
ENV_SUM=$(sudo sha256sum $ENV | cut -d' ' -f1)
sudo install -d /etc/systemd/system/vaultwarden.service.d
printf '[Service]\nEnvironment=UPGRADE_TEST=kept\n' | sudo tee $DROPIN >/dev/null
sudo systemctl daemon-reload; sudo systemctl restart vaultwarden; up
sudo sed -i -e 's/^SERVER_NAME=.*/SERVER_NAME=vw.test/' -e 's/^LISTEN_HTTPS=.*/LISTEN_HTTPS=127.0.0.1:8443/' -e 's/^LISTEN_HTTP=.*/LISTEN_HTTP=/' /etc/vaultwarden/nginx.env
sudo install -d -m 0750 /etc/vaultwarden/tls
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj /CN=vw.test -addext subjectAltName=DNS:vw.test \
    -keyout /etc/vaultwarden/tls/privkey.pem -out /etc/vaultwarden/tls/fullchain.pem >/dev/null 2>&1
sudo sed -i -e 's|^TLS_CERT=.*|TLS_CERT=/etc/vaultwarden/tls/fullchain.pem|' -e 's|^TLS_KEY=.*|TLS_KEY=/etc/vaultwarden/tls/privkey.pem|' /etc/vaultwarden/nginx.env
t "site enabled and serving" bash -c "sudo vaultwarden-nginx enable && site /alive"
PID1=$(systemctl show -P MainPID vaultwarden)

echo "--- upgrade to $NEWV"
t "publish $NEWV into the same repository" "$KIT/publish-vaultwarden-deb.sh" --repo "$R" --keyring "$KR" "$NEW"
t "apt sees $NEWV as the candidate" bash -c "sudo apt-get update -qq && apt-cache policy vaultwarden | grep -q 'Candidate: $NEWV'"
sudo env DEBIAN_FRONTEND=noninteractive apt-get upgrade -y > "$T/upgrade.log" 2>&1; rc=$?
t "apt-get upgrade installs it, without a question" bash -c "[ $rc = 0 ] && [ \"\$(dpkg-query -W -f='\${Version}' vaultwarden)\" = '$NEWV' ] && ! grep -q 'Configuration file' '$T/upgrade.log'"
t "  the old version stays available for a rollback" bash -c "apt-cache madison vaultwarden | grep -q ' $OLDV '"
t "  the service runs from the package's unit in /usr/lib/systemd/system" bash -c "[ \"\$(systemctl show -P FragmentPath vaultwarden)\" = /usr/lib/systemd/system/vaultwarden.service ]"
t "  service restarted (new process)" bash -c "for _ in \$(seq 60); do systemctl is-active --quiet vaultwarden && [ \"\$(systemctl show -P MainPID vaultwarden)\" != '$PID1' ] && exit 0; sleep 1; done; exit 1"
want=$(dpkg-deb --fsys-tarfile "$NEW" | tar -xO ./usr/bin/vaultwarden | sha256sum | cut -d' ' -f1)
t "  the running vaultwarden is the new package's program" bash -c "for _ in \$(seq 30); do p=\$(systemctl show -P MainPID vaultwarden); [ \"\$p\" != 0 ] && [ \"\$(sudo sha256sum /proc/\$p/exe 2>/dev/null | cut -d' ' -f1)\" = '$want' ] && exit 0; sleep 1; done; exit 1"
t "  vaultwarden.env unchanged (the administrator's edit kept)" bash -c "[ \"\$(sudo sha256sum $ENV | cut -d' ' -f1)\" = '$ENV_SUM' ]"
t "  systemd drop-in kept and in effect" bash -c "systemctl show -P Environment vaultwarden | grep -q UPGRADE_TEST=kept"
t "  vault kept (database, same server key)" bash -c "up && sudo test -f /var/lib/vaultwarden/db.sqlite3 && [ \"\$(sudo sha256sum /var/lib/vaultwarden/rsa_key.pem | cut -d' ' -f1)\" = '$KEY_SUM' ]"
t "  still enabled" systemctl is-enabled --quiet vaultwarden
t "  the HTTPS site still serves it" site /alive
t "  dpkg --verify clean" bash -c "[ -z \"\$(dpkg --verify vaultwarden)\" ]"
t "  no files of the old package left behind" bash -c "[ -z \"\$(comm -23 <(dpkg-deb -c '$OLD' | awk '{print \$6}' | sed 's#^\./#/#; s#/\$##' | sort) <(dpkg-deb -c '$NEW' | awk '{print \$6}' | sed 's#^\./#/#; s#/\$##' | sort) | while read -r f; do [ -e \"\$f\" ] && [ ! -d \"\$f\" ] && echo \"\$f\"; done)\" ]"

wipe
printf '\n%s passed, %s failed\n' "$P" "$F"; [ "$F" = 0 ]
