#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Lifecycle test of the installed vaultwarden package: maintainer scripts, the service and its
# sandbox, the settings file, a DATA_FOLDER elsewhere, upgrade, removal and purge.
# TEST MACHINE ONLY: it installs, reinstalls, removes and purges the package and deletes
# /var/lib/vaultwarden and /srv/vaultwarden at the end.
#
#   tests/package-test.sh <vaultwarden_*.deb for this machine>
#
# Upgrades are tested with a copy of the package under a higher version ("+t1" appended),
# made in a temporary directory and never published. Needs: sudo without a password, curl,
# and the package's dependencies available from apt.
set -u
DEB=$(readlink -f "${1:?usage: $0 <vaultwarden_*.deb>}")
P=0 F=0 FAILS=()
pass() { echo "PASS: $*"; P=$((P + 1)); }
fail() { echo "FAIL: $*"; F=$((F + 1)); FAILS+=("$*"); }
t() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
section() { printf '\n########## %s\n' "$*"; }
up() { for _ in $(seq 30); do curl -fsS -m 3 http://127.0.0.1:8000/alive >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
ENV=/etc/vaultwarden/vaultwarden.env

section "1. Fresh install"
# a leftover enable link would make the timer look enabled before any setup-tls --timer
t "no renewal timer enabled before the test" bash -c "sudo apt-get purge -y vaultwarden >/dev/null 2>&1; ! test -L /etc/systemd/system/timers.target.wants/vaultwarden-tls-renew.timer"
sudo systemctl stop vaultwarden 2>/dev/null; sudo apt-get purge -y vaultwarden >/dev/null 2>&1
sudo rm -rf /var/lib/vaultwarden /srv/vaultwarden /etc/systemd/system/vaultwarden.service.d /etc/vaultwarden/tls
sudo apt-get install -y "$DEB" > "$T/install.log" 2>&1; rc=$?
t "apt installs the package with its dependencies" [ "$rc" = 0 ]
t "user vaultwarden exists" getent passwd vaultwarden
t "settings file created 0640 root:vaultwarden" bash -c "[ \"\$(sudo stat -c '%a %U:%G' $ENV)\" = '640 root:vaultwarden' ]"
t "settings file is not a conffile" bash -c "! dpkg-query -W -f='\${Conffiles}' vaultwarden | grep -q vaultwarden.env"
t "service enabled" systemctl is-enabled vaultwarden
t "service active" systemctl is-active vaultwarden
t "answers /alive on 127.0.0.1:8000" up
t "not listening on other addresses" bash -c "! ss -Htln | awk '{print \$4}' | grep -E ':8000\$' | grep -vq '^127.0.0.1:'"
t "serves the web vault" bash -c "curl -fsS http://127.0.0.1:8000/ | cmp -s - /usr/share/vaultwarden/web-vault/index.html"
v=$(dpkg-deb -f "$DEB" Version); v=${v%-*}
t "/api/version reports $v" bash -c "[ \"\$(curl -fsS http://127.0.0.1:8000/api/version)\" = '\"$v\"' ]"
t "data folder created 0700 vaultwarden" bash -c "[ \"\$(sudo stat -c '%a %U' /var/lib/vaultwarden)\" = '700 vaultwarden' ]"
t "server wrote its database in the data folder" sudo test -f /var/lib/vaultwarden/db.sqlite3
t "runs as vaultwarden" bash -c "[ \"\$(ps -o user= -p \$(systemctl show -P MainPID vaultwarden))\" = vaultwarden ]"
score=$(systemd-analyze security vaultwarden 2>/dev/null | sed -n 's/.*Overall exposure level[^:]*: *\([0-9.]*\).*/\1/p')
t "sandbox exposure score is low (${score:-?})" bash -c "awk -v s='${score:-99}' 'BEGIN { exit !(s < 2.5) }'"
# (vaultwarden hash reads the password from the terminal, so only its presence is checked here)
t "vaultwarden --version and the hash command" bash -c "/usr/bin/vaultwarden --version | grep -qx 'Vaultwarden $v' && /usr/bin/vaultwarden --help | grep -q 'hash'"

t "manual pages installed" bash -c "man -w vaultwarden && man -w 8 vaultwarden-nginx"
t "NEWS.Debian shipped (apt-listchanges shows it)" test -f /usr/share/doc/vaultwarden/NEWS.Debian.gz
t "start timeout 15 min (database migrations)" bash -c "[ \"\$(systemctl show -P TimeoutStartUSec vaultwarden)\" = 15min ]"
t "ordered after the database services" bash -c "systemctl show -P After vaultwarden | grep -q postgresql.service"
t "extra sandboxing active (PrivateIPC, ProtectProc=noaccess)" bash -c "[ \"\$(systemctl show -P PrivateIPC vaultwarden)\" = yes ] && [ \"\$(systemctl show -P ProtectProc vaultwarden)\" = noaccess ]"

section "2. Settings kept, reinstall and upgrade"
echo "SIGNUPS_ALLOWED=true # test-marker" | sudo tee -a $ENV >/dev/null
sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1
t "reinstall keeps the settings file" sudo grep -q test-marker $ENV
mkdir -p "$T/up"; dpkg-deb -R "$DEB" "$T/up/x"
sed -i "s/^Version: .*/&+t1/" "$T/up/x/DEBIAN/control"
dpkg-deb --root-owner-group -b "$T/up/x" "$T/up/new.deb" >/dev/null
sudo apt-get install -y "$T/up/new.deb" > "$T/up.log" 2>&1; rc=$?
t "upgrade to a higher version" [ "$rc" = 0 ]
t "upgrade keeps the settings file without a prompt" bash -c "sudo grep -q test-marker $ENV && ! grep -q 'Configuration file' '$T/up.log'"
t "service running after the upgrade" up
t "database kept across the upgrade" sudo test -f /var/lib/vaultwarden/db.sqlite3
sudo apt-get install -y --allow-downgrades "$DEB" >/dev/null 2>&1
t "downgrade back to the package under test" bash -c "[ \"\$(dpkg-query -W -f='\${Version}' vaultwarden)\" = '$(dpkg-deb -f "$DEB" Version)' ]"
sudo sed -i '/test-marker/d' $ENV

CS=/usr/libexec/vaultwarden/check-settings
t "check-settings: a fresh settings file is fully known" sudo $CS
t "upstream's settings list shipped" bash -c "grep -q '^# *SIGNUPS_ALLOWED=' /usr/share/vaultwarden/env.template"
echo "NOT_A_VAULTWARDEN_SETTING=1" | sudo tee -a $ENV >/dev/null
t "check-settings names an unknown setting (exit 1)" bash -c "sudo $CS > '$T/cs.log' 2>&1; [ \$? = 1 ] && grep -q '^  NOT_A_VAULTWARDEN_SETTING$' '$T/cs.log'"
sudo apt-get install -y --reinstall "$DEB" > "$T/cs-upgrade.log" 2>&1
t "apt upgrade output warns about it" grep -q 'NOT_A_VAULTWARDEN_SETTING' "$T/cs-upgrade.log"
t "and the upgrade still succeeds" bash -c "dpkg-query -W -f='\${Status}' vaultwarden | grep -q 'install ok installed'"
sudo sed -i '/^NOT_A_VAULTWARDEN_SETTING=/d' $ENV

section "3. Disabled stays disabled"
sudo systemctl disable --now vaultwarden >/dev/null 2>&1
sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1
t "reinstall does not re-enable a disabled service" bash -c "! systemctl is-enabled vaultwarden"
t "nor start it" bash -c "! systemctl is-active vaultwarden"
sudo systemctl enable --now vaultwarden >/dev/null 2>&1

section "4. DATA_FOLDER elsewhere (with a ReadWritePaths drop-in)"
sudo install -d -o vaultwarden -g vaultwarden -m 0700 /srv/vaultwarden
echo "DATA_FOLDER=/srv/vaultwarden" | sudo tee -a $ENV >/dev/null
sudo systemctl restart vaultwarden; sleep 3
t "without a drop-in the sandbox refuses the other folder" bash -c "! sudo test -f /srv/vaultwarden/db.sqlite3"
sudo install -d /etc/systemd/system/vaultwarden.service.d
printf '[Unit]\nRequiresMountsFor=/srv/vaultwarden\n[Service]\nReadWritePaths=/srv/vaultwarden\n' \
  | sudo tee /etc/systemd/system/vaultwarden.service.d/data.conf >/dev/null
sudo systemctl daemon-reload; sudo systemctl reset-failed vaultwarden 2>/dev/null; sudo systemctl restart vaultwarden
t "with the drop-in it serves from the other folder" bash -c "up_() { for _ in \$(seq 30); do curl -fsS -m 3 http://127.0.0.1:8000/alive >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }; up_ && sudo test -f /srv/vaultwarden/db.sqlite3"
sudo sed -i '/^DATA_FOLDER=/d' $ENV; sudo rm -rf /etc/systemd/system/vaultwarden.service.d
sudo systemctl daemon-reload; sudo systemctl restart vaultwarden

section "5. nginx site"
NG=/etc/vaultwarden/nginx.env
t "nginx settings file created" sudo test -f $NG
t "site not enabled after installation" bash -c "! test -e /etc/nginx/sites-enabled/vaultwarden"
t "settings file has INVITATIONS_ALLOWED=false" sudo grep -qx 'INVITATIONS_ALLOWED=false' $ENV
sudo sed -i -e 's/^SERVER_NAME=.*/SERVER_NAME=vw.test/' -e 's/^LISTEN_HTTPS=.*/LISTEN_HTTPS=127.0.0.1:8443/' \
    -e 's/^LISTEN_HTTP=.*/LISTEN_HTTP=127.0.0.1:8080/' $NG
t "enable refuses without a certificate" bash -c "! sudo vaultwarden-nginx enable && ! test -e /etc/nginx/sites-enabled/vaultwarden && ! test -e /etc/nginx/sites-available/vaultwarden"
sudo install -d -m 0750 /etc/vaultwarden/tls
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj /CN=other.test -addext subjectAltName=DNS:other.test \
    -keyout /etc/vaultwarden/tls/privkey.pem -out /etc/vaultwarden/tls/fullchain.pem >/dev/null 2>&1
t "enable refuses a certificate for another name" bash -c "! sudo vaultwarden-nginx enable 2>&1 | grep -q enabled; ! test -e /etc/nginx/sites-enabled/vaultwarden"
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 90 -subj /CN=vw.test -addext subjectAltName=DNS:vw.test \
    -keyout /etc/vaultwarden/tls/privkey.pem -out /etc/vaultwarden/tls/fullchain.pem >/dev/null 2>&1
sudo vaultwarden-nginx enable > "$T/enable.log" 2>&1; rc=$?
t "enable with a matching certificate" [ "$rc" = 0 ]
c=(curl -fsS -k -m 5 --resolve vw.test:8443:127.0.0.1)
t "HTTPS through nginx answers /alive" bash -c "for _ in 1 2 3 4 5; do ${c[*]} https://vw.test:8443/alive && exit 0; sleep 1; done; exit 1"
t "HTTPS reports $v" bash -c "[ \"\$(curl -fsS -k --resolve vw.test:8443:127.0.0.1 https://vw.test:8443/api/version)\" = '\"$v\"' ]"
t "HSTS header sent" bash -c "curl -sS -k -D - -o /dev/null --resolve vw.test:8443:127.0.0.1 https://vw.test:8443/alive | grep -qi '^strict-transport-security: max-age=31536000'"
t "HTTP redirects to HTTPS" bash -c "curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --resolve vw.test:8080:127.0.0.1 http://vw.test:8080/x | grep -qx '301 https://vw.test:8443/x'"
t "site sends X-Real-IP and the websocket upgrade" bash -c "grep -q 'X-Real-IP' /etc/nginx/sites-available/vaultwarden && grep -q 'Upgrade \$http_upgrade' /etc/nginx/sites-available/vaultwarden"
# RFC 6455 handshake through nginx: 101 and the accept value derived from this sample key
# (the connection then stays open, so curl stops at -m; its exit status is ignored)
wsh=(--http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==')
curl -sS -k -m 3 -D "$T/ws.h" -o /dev/null "${wsh[@]}" --resolve vw.test:8443:127.0.0.1 'https://vw.test:8443/notifications/anonymous-hub?token=x' >/dev/null 2>&1
t "websocket handshake through nginx: 101 Switching Protocols" grep -q '^HTTP/1.1 101' "$T/ws.h"
t "  ...with the correct Sec-WebSocket-Accept" grep -qi '^sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=' "$T/ws.h"
t "  ...and a request without upgrade headers is not upgraded" bash -c "! curl -sS -k -m 3 -o /dev/null -w '%{http_code}' --resolve vw.test:8443:127.0.0.1 'https://vw.test:8443/notifications/anonymous-hub?token=x' 2>/dev/null | grep -q 101"
export cp_site; cp_site=$(sudo cat /etc/nginx/sites-available/vaultwarden)
sudo sed -i 's/^MAX_BODY=.*/MAX_BODY=bad value/' $NG
t "invalid settings refused, site unchanged" bash -c "! sudo vaultwarden-nginx enable && [ \"\$(sudo cat /etc/nginx/sites-available/vaultwarden)\" = \"\$cp_site\" ]" 
sudo sed -i 's/^MAX_BODY=.*/MAX_BODY=525M/' $NG
sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1
t "reinstall keeps the site enabled and working" "${c[@]}" https://vw.test:8443/alive
t "status reports enabled" bash -c "sudo vaultwarden-nginx status | grep -q '^enabled'"
[ "$(id -u)" = 0 ] || t "without sudo: says to run as root, not that a file is missing" bash -c "! /usr/sbin/vaultwarden-nginx status > '$T/nonroot.log' 2>&1 && grep -q 'run as root: sudo vaultwarden-nginx status' '$T/nonroot.log' && ! grep -q missing '$T/nonroot.log'"
sudo vaultwarden-nginx disable >/dev/null 2>&1
# (nginx's reload is asynchronous: the old workers answer for a moment)
t "disable removes the link and the site stops answering" bash -c "! test -e /etc/nginx/sites-enabled/vaultwarden && for i in \$(seq 10); do curl -fsS -k -m 3 --resolve vw.test:8443:127.0.0.1 https://vw.test:8443/alive >/dev/null 2>&1 || exit 0; sleep 1; done; exit 1"
sudo vaultwarden-nginx enable >/dev/null 2>&1
sudo mv /etc/nginx/sites-available/vaultwarden "$T/ours"; echo "# someone else's" | sudo tee /etc/nginx/sites-available/vaultwarden >/dev/null
t "enable refuses to overwrite a foreign site file" bash -c "! sudo vaultwarden-nginx enable && sudo grep -qx \"# someone else's\" /etc/nginx/sites-available/vaultwarden"
sudo mv -f "$T/ours" /etc/nginx/sites-available/vaultwarden
sudo vaultwarden-nginx disable >/dev/null 2>&1
sudo rm -rf /etc/vaultwarden/tls   # test certificate (purge leaves files it did not create)

section "6. setup-tls from your own CA, renewal (manual by default, --timer)"
# A throw-away CA under /root, like mkcert's CAROOT in a home directory (the renewal service
# reads it through ProtectHome=read-only).
CA=/root/vw-test-ca
sudo rm -rf $CA; sudo install -d -m 0700 $CA
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=vw-test-ca \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout $CA/rootCA-key.pem -out $CA/rootCA.pem >/dev/null 2>&1
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=not-a-ca \
    -addext basicConstraints=critical,CA:FALSE -keyout $CA/leaf-key.pem -out $CA/leaf.pem >/dev/null 2>&1
sudo openssl genpkey -algorithm RSA -out $CA/other-key.pem >/dev/null 2>&1
sudo cat $CA/rootCA.pem > "$T/ca.pem"
st() { sudo vaultwarden-nginx setup-tls --name vw.test "$@" > "$T/st.log" 2>&1; }
serial() { sudo openssl x509 -in /etc/vaultwarden/tls/fullchain.pem -noout -serial; }
cc=(curl -fsS -m 5 --cacert "$T/ca.pem" --resolve vw.test:8443:127.0.0.1)
t "refuses a certificate that is not a CA" bash -c "! sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/leaf.pem --ca-key $CA/leaf-key.pem 2>&1 | grep -q issued; ! sudo test -e /etc/vaultwarden/tls/fullchain.pem"
t "refuses a key that is not the CA's" bash -c "! sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/rootCA.pem --ca-key $CA/other-key.pem; ! sudo test -e /etc/vaultwarden/tls/fullchain.pem"
sudo install -d -m 0750 /etc/vaultwarden/tls; echo mine | sudo tee /etc/vaultwarden/tls/fullchain.pem >/dev/null
t "refuses to replace a certificate it did not issue" bash -c "! sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem && sudo grep -qx mine /etc/vaultwarden/tls/fullchain.pem"
sudo rm -rf /etc/vaultwarden/tls
sudo sed -i 's|^TLS_CERT=.*|TLS_CERT=/etc/ssl/elsewhere.pem|' $NG
t "refuses while TLS_CERT points to your own certificate" bash -c "! sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem"
sudo sed -i 's|^TLS_CERT=.*|TLS_CERT=/etc/vaultwarden/tls/fullchain.pem|' $NG
st --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem; rc=$?
t "setup-tls issues and enables" [ "$rc" = 0 ]
t "a client trusting only the CA connects (no -k)" "${cc[@]}" https://vw.test:8443/alive
t "certificate: issued by the CA, for vw.test, server auth" bash -c "sudo openssl verify -CAfile $CA/rootCA.pem /etc/vaultwarden/tls/fullchain.pem && sudo openssl x509 -in /etc/vaultwarden/tls/fullchain.pem -noout -checkhost vw.test | grep -q 'does match' && sudo openssl x509 -in /etc/vaultwarden/tls/fullchain.pem -noout -ext extendedKeyUsage | grep -q 'Server Authentication'"
t "key and renewal settings root-only" bash -c "[ \"\$(sudo stat -L -c %a /etc/vaultwarden/tls/privkey.pem /etc/vaultwarden/tls/renew.env | sort -u)\" = 600 ]"
t "the CA key was not copied" bash -c "! sudo grep -rl 'PRIVATE KEY' /etc/vaultwarden/tls | grep -v privkey.pem"
t "renewal timer stays off by default" bash -c "! systemctl is-enabled vaultwarden-tls-renew.timer"
t "status says renewal is manual" bash -c "sudo vaultwarden-nginx status | grep -q '^renewal: manual'"
s0=$(serial)
t "manual renew when not due: unchanged" bash -c "sudo vaultwarden-nginx renew && [ \"\$(sudo openssl x509 -in /etc/vaultwarden/tls/fullchain.pem -noout -serial)\" = '$s0' ]"
t "manual renew --force reissues, still trusted" bash -c "sudo vaultwarden-nginx renew --force && [ \"\$(sudo openssl x509 -in /etc/vaultwarden/tls/fullchain.pem -noout -serial)\" != '$s0' ] && sleep 2 && ${cc[*]} https://vw.test:8443/alive"
st --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem --timer; rc=$?
t "setup-tls --timer (again, own certificate replaced)" [ "$rc" = 0 ]
t "renewal timer enabled and active with --timer" bash -c "systemctl is-enabled vaultwarden-tls-renew.timer && systemctl is-active vaultwarden-tls-renew.timer"
t "status says renewal is automatic, from the CA" bash -c "sudo vaultwarden-nginx status | grep -q 'renewal: automatic (vaultwarden-tls-renew.timer), from $CA/rootCA.pem'"
st --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem
t "setup-tls without --timer leaves an enabled timer on" systemctl is-enabled vaultwarden-tls-renew.timer
s1=$(serial)
sudo systemctl start vaultwarden-tls-renew.service
t "renewal when not due: certificate unchanged" bash -c "[ \"\$(sudo openssl x509 -in /etc/vaultwarden/tls/fullchain.pem -noout -serial)\" = '$s1' ]"
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=400/' /etc/vaultwarden/tls/renew.env
sudo systemctl start vaultwarden-tls-renew.service; rc=$?
t "renewal service (sandboxed) reissues when due" bash -c "[ $rc = 0 ] && [ \"\$(sudo openssl x509 -in /etc/vaultwarden/tls/fullchain.pem -noout -serial)\" != '$s1' ]"
sleep 2
t "the renewed certificate is served and trusted" "${cc[@]}" https://vw.test:8443/alive
s2=$(serial)
sudo mv $CA/rootCA-key.pem $CA/moved-key.pem
sudo systemctl start vaultwarden-tls-renew.service 2>/dev/null; rc=$?
t "renewal fails visibly when the CA key is gone" [ "$rc" != 0 ]
t "status warns about the unreadable CA key" bash -c "sudo vaultwarden-nginx status | grep -q 'WARNING: the CA key'"
t "after the failed renewal the old certificate still serves" bash -c "[ \"\$(sudo openssl x509 -in /etc/vaultwarden/tls/fullchain.pem -noout -serial)\" = '$s2' ] && ${cc[*]} https://vw.test:8443/alive"
sudo mv $CA/moved-key.pem $CA/rootCA-key.pem; sudo systemctl reset-failed vaultwarden-tls-renew.service 2>/dev/null
sudo sed -i 's/^RENEW_BEFORE=.*/RENEW_BEFORE=30/' /etc/vaultwarden/tls/renew.env
section "6b. Certificate pair switched in one step; failures keep the pair in use"
TD=/etc/vaultwarden/tls
cur() { sudo readlink $TD/current; }
nver() { sudo find $TD/versions -mindepth 1 -maxdepth 1 -type d | wc -l; }
t "fullchain.pem and privkey.pem are links into current/" bash -c "[ \"\$(sudo readlink $TD/fullchain.pem)\" = current/fullchain.pem ] && [ \"\$(sudo readlink $TD/privkey.pem)\" = current/privkey.pem ]"
t "current points to one pair in versions/" bash -c "sudo readlink $TD/current | grep -q '^versions/' && sudo test -f $TD/current/privkey.pem"
t "only the pair in use is kept" [ "$(nver)" = 1 ]
t "pair directory and key root-only" bash -c "[ \"\$(sudo find $TD/versions -mindepth 1 \( -type d -o -name privkey.pem \) -printf '%m\n' | sort -u | tr '\n' ' ')\" = '600 750 ' ]"
s3=$(serial) c3=$(cur)
sudo sed -i "s|^CA_KEY=.*|CA_KEY=$CA/other-key.pem|" $TD/renew.env
t "renew with the wrong CA key fails" bash -c "! sudo vaultwarden-nginx renew --force"
t "  ...and the pair in use is unchanged and served" bash -c "[ \"\$(sudo openssl x509 -in $TD/fullchain.pem -noout -serial)\" = '$s3' ] && [ \"\$(sudo readlink $TD/current)\" = '$c3' ] && ${cc[*]} https://vw.test:8443/alive"
sudo sed -i "s|^CA_KEY=.*|CA_KEY=$CA/rootCA-key.pem|" $TD/renew.env
echo 'this is not nginx syntax;' | sudo tee /etc/nginx/conf.d/zz-vw-broken.conf >/dev/null
t "renew when nginx -t fails is refused" bash -c "! sudo vaultwarden-nginx renew --force"
t "  ...the previous pair is switched back, the new one removed" bash -c "[ \"\$(sudo readlink $TD/current)\" = '$c3' ] && [ \"\$(sudo find $TD/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ] && [ \"\$(sudo openssl x509 -in $TD/fullchain.pem -noout -serial)\" = '$s3' ]"
sudo rm -f /etc/nginx/conf.d/zz-vw-broken.conf
t "  ...and still served once nginx is fixed" bash -c "sudo nginx -t && ${cc[*]} https://vw.test:8443/alive"
t "renew refuses an unknown option" bash -c "! sudo vaultwarden-nginx renew --forse 2>&1 | grep -q renewed && sudo vaultwarden-nginx renew --forse 2>&1 | grep -q 'unknown option'"
t "renew refuses extra arguments" bash -c "! sudo vaultwarden-nginx renew --force extra 2>&1 | grep -q renewed && [ \"\$(sudo readlink $TD/current)\" = '$c3' ]"
# without openssl, enable must refuse rather than skip the certificate checks
sudo mv /usr/bin/openssl /usr/bin/openssl.vw-test
sudo cp -p /etc/nginx/sites-available/vaultwarden "$T/site.before"
sudo vaultwarden-nginx enable > "$T/noossl.log" 2>&1; rc=$?
sudo mv /usr/bin/openssl.vw-test /usr/bin/openssl
t "enable without openssl refuses clearly" bash -c "[ $rc != 0 ] && grep -q 'openssl is needed' '$T/noossl.log'"
t "  ...and leaves the site unchanged" sudo cmp -s "$T/site.before" /etc/nginx/sites-available/vaultwarden
sudo flock $TD/.lock sleep 6 & lp=$!; sleep 1
t "a second renewal while one runs is refused (lock)" bash -c "! sudo vaultwarden-nginx renew --force 2>&1 | grep -q renewed && [ \"\$(sudo readlink $TD/current)\" = '$c3' ]"
wait $lp
sudo install -d -m 0750 $TD/versions/.new.crashed; sudo ln -sfn versions/nowhere $TD/current.tmp
t "renew after an interrupted run succeeds" sudo vaultwarden-nginx renew --force
t "  ...leftovers cleaned, one pair, served" bash -c "! sudo test -e $TD/versions/.new.crashed && ! sudo test -L $TD/current.tmp && [ \"\$(sudo find $TD/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ] && sleep 2 && ${cc[*]} https://vw.test:8443/alive"
# flat files as older package versions wrote them
sudo cp -L $TD/fullchain.pem "$T/flat-cert"; sudo cp -L $TD/privkey.pem "$T/flat-key"
sudo rm -rf $TD/fullchain.pem $TD/privkey.pem $TD/current $TD/versions
sudo install -m 0644 "$T/flat-cert" $TD/fullchain.pem; sudo install -m 0600 "$T/flat-key" $TD/privkey.pem; sudo rm -f "$T/flat-key"
t "the old flat layout still serves" bash -c "sudo vaultwarden-nginx enable && ${cc[*]} https://vw.test:8443/alive"
s4=$(serial)
t "renew moves the flat files into the new layout" bash -c "sudo vaultwarden-nginx renew --force && [ \"\$(sudo readlink $TD/fullchain.pem)\" = current/fullchain.pem ] && [ \"\$(sudo openssl x509 -in $TD/fullchain.pem -noout -serial)\" != '$s4' ] && [ \"\$(sudo find $TD/versions -mindepth 1 -maxdepth 1 -type d | wc -l)\" = 1 ]"
sleep 2
t "  ...and the renewed pair is served" "${cc[@]}" https://vw.test:8443/alive

section "6c. Intermediate CA (root key offline)"
ica() {  # ica NAME ISSUER: an intermediate CA signed by ISSUER (pathlen 0 unless it signs another)
    printf '%s\n' "basicConstraints=critical,CA:TRUE${3:+,pathlen:$3}" "keyUsage=critical,keyCertSign,cRLSign" > "$T/ica.cnf"
    sudo openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$1" -keyout $CA/$1-key.pem -out "$T/$1.csr" >/dev/null 2>&1
    sudo openssl x509 -req -in "$T/$1.csr" -CA $CA/$2.pem -CAkey $CA/$2-key.pem -set_serial 0x$RANDOM$RANDOM \
        -days 3000 -sha256 -extfile "$T/ica.cnf" -out $CA/$1.pem >/dev/null 2>&1
}
ica vw-int rootCA 0
sudo mv $CA/rootCA-key.pem $CA/offline-root-key.pem
s5=$(serial)
t "an intermediate without --root is refused, pair unchanged" bash -c "! sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/vw-int.pem --ca-key $CA/vw-int-key.pem 2>&1 | grep -q issued && [ \"\$(sudo openssl x509 -in $TD/fullchain.pem -noout -serial)\" = '$s5' ]"
t "--root that is not the intermediate's root is refused" bash -c "! sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/vw-int.pem --ca-key $CA/vw-int-key.pem --root $CA/leaf.pem"
st --ca $CA/vw-int.pem --ca-key $CA/vw-int-key.pem --root $CA/rootCA.pem; rc=$?
t "setup-tls from an intermediate, root key offline" [ "$rc" = 0 ]
t "renew.env records the root" sudo grep -qx "ROOT=$CA/rootCA.pem" $TD/renew.env
t "served chain: certificate + intermediate" bash -c "[ \"\$(sudo grep -c 'BEGIN CERTIFICATE' $TD/current/fullchain.pem)\" = 2 ]"
sleep 2
t "a client trusting only the root connects" "${cc[@]}" https://vw.test:8443/alive
t "renewal from the intermediate (root key still offline)" bash -c "sudo vaultwarden-nginx renew --force && sleep 2 && ${cc[*]} https://vw.test:8443/alive"
sudo mv $CA/offline-root-key.pem $CA/rootCA-key.pem
ica vw-int1 rootCA 1; ica vw-int2 vw-int1 0
t "a CA not issued by --chain is refused" bash -c "! sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/vw-int2.pem --ca-key $CA/vw-int2-key.pem --root $CA/rootCA.pem --chain $CA/vw-int.pem"
st --ca $CA/vw-int2.pem --ca-key $CA/vw-int2-key.pem --root $CA/rootCA.pem --chain $CA/vw-int1.pem; rc=$?
t "setup-tls from a second-level intermediate with --chain" bash -c "[ $rc = 0 ] && [ \"\$(sudo grep -c 'BEGIN CERTIFICATE' $TD/current/fullchain.pem)\" = 3 ] && sleep 2 && ${cc[*]} https://vw.test:8443/alive"
t "status shows days left and the pair in use" bash -c "sudo vaultwarden-nginx status | grep -q 'days left' && sudo vaultwarden-nginx status | grep -q 'pair in use: $TD/versions/'"
# a root that may sign only server certificates (pathlen:0, as mkcert makes its root):
# an intermediate under it is rejected by every device, so setup-tls must refuse it
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=vw-root-pathlen0 \
    -addext basicConstraints=critical,CA:TRUE,pathlen:0 -addext keyUsage=critical,keyCertSign,cRLSign \
    -keyout $CA/root0-key.pem -out $CA/root0.pem >/dev/null 2>&1
ica vw-int0 root0 0
s6=$(serial) c6=$(cur)
sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/vw-int0.pem --ca-key $CA/vw-int0-key.pem --root $CA/root0.pem > "$T/p0.log" 2>&1; rc=$?
t "an intermediate under a pathlen:0 root is refused" bash -c "[ $rc != 0 ] && grep -q 'path length' '$T/p0.log'"
t "  ...and the pair in use is unchanged and served" bash -c "[ \"\$(sudo openssl x509 -in $TD/fullchain.pem -noout -serial)\" = '$s6' ] && [ \"\$(sudo readlink $TD/current)\" = '$c6' ] && ${cc[*]} https://vw.test:8443/alive"
t "a root given as --ca with a different --root is refused" bash -c "! sudo vaultwarden-nginx setup-tls --name vw.test --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem --root $CA/root0.pem"
sudo sed -i '/^ROOT=/d' $TD/renew.env
t "renewal from an intermediate without ROOT in renew.env is refused" bash -c "! sudo vaultwarden-nginx renew --force 2>&1 | grep -q renewed && [ \"\$(sudo readlink $TD/current)\" = '$c6' ]"
st --ca $CA/rootCA.pem --ca-key $CA/rootCA-key.pem

sudo apt-get install -y --reinstall "$DEB" >/dev/null 2>&1
t "reinstall keeps the certificate, the site and the timer" bash -c "${cc[*]} https://vw.test:8443/alive && systemctl is-enabled vaultwarden-tls-renew.timer"

section "7. Remove and purge"
sudo apt-get remove -y vaultwarden >/dev/null 2>&1
t "remove stops the service" bash -c "! systemctl is-active vaultwarden"
t "remove keeps the settings and the data" bash -c "sudo test -f $ENV && sudo test -f /var/lib/vaultwarden/db.sqlite3"
sudo apt-get install -y "$DEB" >/dev/null 2>&1
t "install after remove: service active again" up
t "install after remove: units not masked" bash -c "! systemctl list-unit-files vaultwarden.service vaultwarden-tls-renew.timer | grep -q masked"
sudo apt-get remove -y vaultwarden >/dev/null 2>&1
sudo apt-get purge -y vaultwarden > "$T/purge.log" 2>&1
t "purge removes the settings" bash -c "! sudo test -e /etc/vaultwarden"
t "purge keeps the vault data and says so" bash -c "sudo test -f /var/lib/vaultwarden/db.sqlite3 && grep -q 'was kept' '$T/purge.log'"
t "purge keeps the vaultwarden user" getent passwd vaultwarden
t "no unit state left behind" bash -c "! systemctl list-unit-files vaultwarden.service | grep -q masked"
t "purge removes the certificates setup-tls issued" bash -c "! sudo test -e /etc/vaultwarden/tls"
t "purge leaves no renewal timer enabled (no enable link left)" bash -c "! test -L /etc/systemd/system/timers.target.wants/vaultwarden-tls-renew.timer"
t "purge removes the nginx site and its link" bash -c "! test -e /etc/nginx/sites-available/vaultwarden && ! test -L /etc/nginx/sites-enabled/vaultwarden"
t "nginx still valid after the purge" sudo nginx -t
sudo rm -rf /var/lib/vaultwarden /srv/vaultwarden /root/vw-test-ca

printf '\n########## %s passed, %s failed\n' "$P" "$F"
for f in "${FAILS[@]}"; do echo "  FAILED: $f"; done
[ "$F" = 0 ]
