# SPDX-License-Identifier: GPL-3.0-or-later
# A Debian 13 test machine with systemd as PID 1, for the tests that install the package
# (package-test.sh, upgrade-test.sh, publish-test.sh), with nginx and openssl preinstalled
# (the package's Recommends; the tests use the nginx site and setup-tls).
# Run it privileged, e.g.
#   docker build -t vaultwarden-deb-test -f tests/debian13-systemd.Dockerfile tests
#   docker run -d --name vwt --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
#     -v "$PWD:/kit" vaultwarden-deb-test
#   until docker exec vwt systemctl is-system-running | grep -qE 'running|degraded'; do sleep 1; done
#   docker exec vwt bash /kit/tests/package-test.sh ...
# (podman: podman run -d --name vwt --systemd=always --privileged -v "$PWD:/kit" vaultwarden-deb-test)
FROM debian:trixie
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      systemd systemd-sysv dbus sudo adduser procps ca-certificates curl \
      gnupg gpg-agent gpgv dpkg-dev apt-utils python3 file man-db \
      nginx openssl sqlite3 iproute2 \
    # (lists are kept: the tests install the package, which pulls its libraries, with apt)
    # Debian's container images forbid package scripts to start services (policy-rc.d
    # exit 101); a real machine has no such file, and the tests check that the package's
    # scripts start and restart the service.
    && rm -f /usr/sbin/policy-rc.d \
    && systemctl mask systemd-logind.service getty.target console-getty.service \
         systemd-networkd-wait-online.service
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
