# vaultwarden-deb

Build and publish native (Docker-free) Debian packages of
[Vaultwarden](https://github.com/dani-garcia/vaultwarden) for your own APT repository.
Nothing is compiled: the server binary and the web vault are copied unchanged out of the
official multi-arch image `ghcr.io/dani-garcia/vaultwarden` (read through the registry API
by digest, no Docker) into a `.deb` with a hardened systemd unit. The image is built on
Debian trixie, so the binary uses Debian 13's own libraries.

```sh
git clone https://github.com/rupsdbb/vaultwarden-deb.git ~/vaultwarden-deb && cd ~/vaultwarden-deb
cp config.env.example config.env && $EDITOR config.env    # once: set MAINTAINER
./build-vaultwarden-deb.sh --check                        # preflight (first run installs build tools)
./build-vaultwarden-deb.sh 1.37.5                         # build (this machine's architecture)
./publish-vaultwarden-deb.sh --init --url file:///srv/apt/vaultwarden \
    ~/vaultwarden-deb-build/out/vaultwarden_1.37.5-1_$(dpkg --print-architecture).deb   # creates the repository
sudo cp /srv/apt/vaultwarden/vaultwarden.sources /etc/apt/sources.list.d/   # this machine as a client
sudo apt update && sudo apt install vaultwarden
```

| Package | Architecture | Contents |
|---|---|---|
| `vaultwarden` | amd64 / arm64 (the build machine's) | `/usr/bin/vaultwarden`; the bw_web_builds web vault in `/usr/share/vaultwarden/web-vault`; `vaultwarden.service` (user `vaultwarden`, 127.0.0.1:8000, hardened); settings in `/etc/vaultwarden/vaultwarden.env`; data in `/var/lib/vaultwarden`; an nginx HTTPS site, disabled until you set it up, and `/usr/sbin/vaultwarden-nginx` (`setup-tls`, `enable`, `renew`, `status`) with an optional renewal timer; man pages; upgrade notes in `NEWS.Debian` |

## Requirements

- Debian 13 (trixie) on **amd64 or arm64**. Build on each architecture you install on: the
  smoke test runs the real binary. Tested on amd64 and on arm64 (Raspberry Pi).
- About 1 GB free for the workspace; a user with working `sudo` (missing tools are installed
  with `apt-get`; publishing writes the repository with `sudo install`).
- Unprivileged user namespaces (`unshare -rn`, on by default): the smoke test runs the server
  in a network namespace with only loopback.
- Network access to ghcr.io, api.github.com and raw.githubusercontent.com.

## build-vaultwarden-deb.sh

`build-vaultwarden-deb.sh [VERSION] [--check] [--revision N] [--message TEXT] [--workspace DIR]
[--no-lintian] [--clean] [--accept-upstream] [--prune N]`

`VERSION` defaults to the latest GitHub release.

| What | From | Verified by |
|---|---|---|
| image index and linux/amd64, linux/arm64 manifests | `ghcr.io/dani-garcia/vaultwarden:VERSION` | recorded in `upstream-reviewed/image-pins`; must match on every build |
| `/vaultwarden`, `/web-vault` | the image layers | sha256 of every manifest and layer; version label = VERSION |
| container recipes (`docker/Dockerfile.debian`, `start.sh`, `healthcheck.sh`), the settings list `.env.template`, `LICENSE.txt` | GitHub at the image's commit label | compared with `upstream-reviewed/` |

**Review gate.** A release not yet in `upstream-reviewed/image-pins` stops the build (exit 3)
with the digest line to record. Read the release notes, then
`build-vaultwarden-deb.sh VERSION --accept-upstream` and commit `upstream-reviewed/`. The same
happens when the container recipes, the settings list or the licence change (the systemd unit
re-implements how the container starts the server; the settings diff shows added, renamed or
retired settings). A recorded release whose digests changed upstream
(re-tagged) is refused outright.

**Checks before packaging:** CPU type of the binary; it links only libraries the package
depends on (`libssl3t64`, `libmariadb3`, `libpq5`, glibc, libgcc); glibc no newer than this
machine's; smoke test (libraries resolve, server starts with the package defaults, answers
`/alive`, reports VERSION in `/api/version`, serves the web vault); Lintian (overrides only for
the upstream binary and web vault). Besides the smoke test, the build runs the binary only for
`--help`/`--version`, to generate its man page.

**Output:** `out/vaultwarden_<version>-<rev>_<arch>.deb` with `.sha256` (written only after
every check passed; the publish script requires it) and `.buildinfo` (digests, upstream
commit, web vault version). Packages are reproducible: timestamps come from the changelog
entry.

**Debian revision:** 1 for a new upstream version; the previous revision again if nothing
that goes into the package changed; previous+1 if the same version is rebuilt with different
inputs (packaging or kit). The changelog carries over in the workspace (`state/<arch>/`).

## publish-vaultwarden-deb.sh

Adds checked `.deb` files to `/srv/apt/vaultwarden`
(`--repo`), signs and verifies the indexes, never replaces a pool file with different content
(unless `--replace`), `--prune-pool N` keeps N versions per architecture, one publish at a time.
`--init` creates the layout and signing key (recorded as `REPO_KEY`; back it up with
`gpg --export-secret-keys --armor <fpr>`), and puts `vaultwarden.sources` and the public key in
the repository root. See `./publish-vaultwarden-deb.sh --help`.

On each client: copy `vaultwarden.sources` to `/etc/apt/sources.list.d/` and the public key to
`/etc/apt/keyrings/vaultwarden-archive-keyring.gpg` (the `--init` output shows the commands),
check the key's fingerprint against `REPO_KEY` on the build machine, then `apt update`.

## Releasing a new version

```sh
./watch-vaultwarden-releases.sh --check        # or: wait for the timer's report
./build-vaultwarden-deb.sh 1.38.0              # stops for review: read the release notes
./build-vaultwarden-deb.sh 1.38.0 --accept-upstream
git add upstream-reviewed && git commit -m "Accept Vaultwarden 1.38.0"
./publish-vaultwarden-deb.sh --prune-pool 2 ~/vaultwarden-deb-build/out/vaultwarden_1.38.0-1_*.deb
```

On the arm64 machine: `git pull` (it brings the committed `upstream-reviewed/`, so no
`--accept-upstream` is needed there), build the same version, then publish its `.deb` with its
`.sha256` on the repository host.

### Watching for new releases

`watch-vaultwarden-releases.sh` asks GitHub for the latest release and runs
the build; it never publishes. Since every new release stops for review, its usual report is
"stopped for review" with the command to run; `--notify CMD` (or `WATCH_NOTIFY`) sends it on.
A daily systemd user timer is in `systemd/`; it builds a release only once it is 3 days old
(`--min-age 72`), so a quick follow-up fix release can replace a bad one first:

```sh
cp systemd/vaultwarden-deb-watch.* ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now vaultwarden-deb-watch.timer
sudo loginctl enable-linger "$USER"    # run without a login session
```

## On the client

`apt install vaultwarden` also installs nginx and openssl (Recommends). The server listens on
127.0.0.1:8000; Bitwarden clients need HTTPS, which the package's nginx site provides:

```sh
sudo sed -i 's|^#\?DOMAIN=.*|DOMAIN=https://vaultwarden.home|' /etc/vaultwarden/vaultwarden.env
sudo systemctl restart vaultwarden
# certificate (397 days) from a CA your devices already trust (e.g. mkcert's: see
# `mkcert -CAROOT`); also enables the site
sudo vaultwarden-nginx setup-tls --ca /path/rootCA.pem --ca-key /path/rootCA-key.pem
```

Renewal is manual by default: `sudo vaultwarden-nginx renew` before it expires (reissues when
fewer than 30 days remain). Add `--timer` to `setup-tls` for a daily timer that does it for you
(it needs the CA key to stay where it is).

Or bring your own certificate: set `TLS_CERT`/`TLS_KEY` in `/etc/vaultwarden/nginx.env` and run
`sudo vaultwarden-nginx enable` (renewing it is then up to you). `vaultwarden-nginx status`
shows the site, the certificate's expiry and the renewal source.

The site (settings in `/etc/vaultwarden/nginx.env`) proxies websockets for live sync, sends
`X-Real-IP` (Vaultwarden logs and rate-limits by client address), allows 525M uploads,
redirects HTTP to HTTPS and sends HSTS for one year. `enable` refuses a missing or mismatched
certificate and never overwrites a site file it did not write.

Defaults in the settings file: signups and organisation invitations off (`/admin` can still
invite once `ADMIN_TOKEN` is set: `vaultwarden hash`). The settings file is written once and
never touched by upgrades (not a conffile); each upgrade warns about settings in it that the new
release no longer knows (`sudo /usr/libexec/vaultwarden/check-settings` checks by hand). A `DATA_FOLDER` elsewhere needs a
`ReadWritePaths=` drop-in; see `/usr/share/doc/vaultwarden/README.Debian`. Purge removes the
settings and the site, never the vault data.

## Tests

- `tests/watch-test.sh`: the release watcher, offline with stand-ins (no sudo).
- `tests/publish-test.sh`: the publish script against a throw-away repository (sudo; needs
  `REPO_KEY`).
- `tests/package-test.sh <deb>`: install, service, sandbox, settings, upgrade, data folder
  drop-in, the nginx site, `setup-tls` and renewal (with a throw-away CA), remove and purge.
  Needs nginx and openssl. **Test machine only.**

## Acknowledgements

Some unit and packaging details (start timeout, database ordering, extra sandboxing, man pages,
holding new releases for a few days) follow
[dionysius/vaultwarden-deb](https://github.com/dionysius/vaultwarden-deb), which builds
Vaultwarden from source.

## Licence

The kit: GPL-3.0-or-later. Vaultwarden: AGPL-3.0-only (`upstream-reviewed/LICENSE-AGPL-3.0`);
web vault: GPL-3.0. The package's copyright file names the upstream commit for the
corresponding source.
