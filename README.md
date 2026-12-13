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

## config.env

| Setting | Meaning |
|---|---|
| `MAINTAINER` | `Name <address>` in the package's control file, changelog and copyright file (required) |
| `DIST` | Debian release named in the changelog and indexed by the repository; empty: the build machine's |
| `COPYRIGHT_YEARS` | year(s) for the packaging files' copyright |
| `WORKSPACE` | build workspace (default `~/vaultwarden-deb-build`; `VAULTWARDEN_DEB_WORKSPACE` or `--workspace` override it) |
| `WATCH_NOTIFY` | command that receives the release watcher's report on standard input |
| `REPO_KEY` | fingerprint of the repository's signing key (written by `publish-vaultwarden-deb.sh --init`) |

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
with the digest line to record, and with the diff of its recipes and settings list against the
reviewed snapshot. Read the release notes, then
`build-vaultwarden-deb.sh VERSION --accept-upstream` and commit `upstream-reviewed/`. The same
happens when the container recipes, the settings list or the licence change (the systemd unit
re-implements how the container starts the server; the settings diff shows added, renamed or
retired settings). A recorded release whose digests changed upstream
(re-tagged) is refused outright. The snapshot belongs to the newest accepted release: accepting
an older one (a rollback target, an upgrade baseline) records its digests only.

**Checks before packaging:** CPU type of the binary; it links only libraries the package
depends on (`libssl3t64`, `libmariadb3`, `libpq5`, glibc, libgcc); glibc no newer than this
machine's; smoke test (libraries resolve, server starts with the package defaults, answers
`/alive`, reports VERSION in `/api/version`, serves the web vault); Lintian `-I --pedantic`
(errors and warnings fail the build; overrides only for the upstream binary and web vault). Besides the smoke test, the build runs the binary only for
`--help`/`--version`, to generate its man page.

**Output:** `out/vaultwarden_<version>-<rev>_<arch>.deb` with `.sha256` (written only after
every check passed; the publish script requires it), `.buildinfo` (digests, upstream
commit, web vault version) and `.provenance.json` (the package's sha256, the image digests,
upstream commit, kit commit and input fingerprint).

**Reproducible builds.** Every timestamp in the package comes from the changelog entry. A new
entry is dated `SOURCE_DATE_EPOCH` when it is set (CI uses the kit commit's time), otherwise
the current time, and always after the entry before it. So the same inputs with the same
`SOURCE_DATE_EPOCH` give byte-identical packages, even in empty workspaces; without it, only
rebuilds in the same workspace are identical.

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

**Interrupted publishing.** New pool files are copied first, then the indexes, each also under
`by-hash/SHA256/` and `by-hash/SHA512/<checksum>`, and the signed `Release` files last
(`InRelease` last of all). Every file is written under a temporary `.new` name and renamed.
An apt client over HTTP fetches the indexes the `InRelease` it read names, by their checksum,
so if publishing stops at any point it still sees the old repository or the new one, never a
mix; the next publish removes the leftover `.new` files and finishes. `tests/publish-test.sh`
stops a publish after each stage and checks exactly that. A `file://` source (the publishing
machine itself) is the exception: apt reads its plain index names, so between an interrupted
publish and the next one `apt update` there reports a hash mismatch.

On each client: copy `vaultwarden.sources` to `/etc/apt/sources.list.d/` and the public key to
`/etc/apt/keyrings/vaultwarden-archive-keyring.gpg` (the `--init` output shows the commands),
check the key's fingerprint against `REPO_KEY` on the build machine, then `apt update`.

## Signing key

The repository is signed with a GPG key in the publishing user's keyring (`REPO_KEY` in
`config.env`). `--init` generates it without a passphrase, so publishing can run unattended:
protect that account. It expires after 5 years.

**Back it up** once, and keep the file offline; it is the only copy of the private key:

```sh
gpg --armor --export-secret-keys <REPO_KEY> > vaultwarden-repo-key.asc
```

**Restore** on a new or reinstalled publishing machine: copy the kit with its `config.env`,
then

```sh
gpg --import vaultwarden-repo-key.asc
./publish-vaultwarden-deb.sh --init --url <the URL clients use>   # installs the apt keyring here
```

**Expiry.** The publish script warns from 180 days before the key expires and refuses once it
has. Clients check expiry against their own copy of the public key, so extending it means
giving them the new copy before the old date:

```sh
gpg --quick-set-expire <REPO_KEY> 5y
./publish-vaultwarden-deb.sh --init     # refreshes this machine's keyring and the key file in the repository
# on each client (the key file named in its vaultwarden.sources, Signed-By:)
curl -fsSL http://<host>/vaultwarden/vaultwarden-archive-keyring.gpg | sudo tee /etc/apt/keyrings/vaultwarden-archive-keyring.gpg >/dev/null
```

**A new key** (the old one lost or compromised) cannot be introduced without a break: remove
`REPO_KEY` from `config.env` and the old key file
(`/etc/apt/keyrings/vaultwarden-archive-keyring.gpg`) on the publishing machine, run `--init`
(it makes a new key), and give every client the new key file as above.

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

Better: keep your root CA key off the server. Make an intermediate CA for it (signed by your
root, `pathlen:0`), and give that to `setup-tls --ca` / `--ca-key`, with the root certificate as
`--root` (required; each new certificate is checked up to it as devices check it, before
anything changes). The site then serves the certificate plus the intermediate (`--chain` adds
more), and your devices still trust only the root. mkcert's root can't do this: it is made with
`pathlen:0`, so devices reject anything below an intermediate of it (`setup-tls` refuses). A stolen server then gives away only the intermediate, which you can stop using.

Each issued pair goes into its own directory under `/etc/vaultwarden/tls/versions/`, taken into
use by switching one `current` symlink: a crash never pairs a new key with an old certificate,
a pair nginx rejects is switched back, and the timer and a manual run never interleave (lock).
Pairs from older package versions are moved into this layout by the next renewal.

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

## Rollback

```sh
apt list -a vaultwarden                         # versions the repository has
sudo apt install vaultwarden=<previous version>
```

A newer Vaultwarden may migrate its database in a way an older one does not understand: back
up the vault before an upgrade you may want to undo (`sqlite3 /var/lib/vaultwarden/db.sqlite3
".backup FILE"`, see README.Debian). `--prune-pool 2` keeps the previous version for this.

## GitHub Actions (amd64 and arm64)

`.github/workflows/build.yml` builds the package on GitHub's native amd64 and arm64 runners,
inside a `debian:trixie` container, so arm64 is checked without arm64 hardware. It runs the
same `build-vaultwarden-deb.sh`, so it does the same checks: image digests, review gate,
binary checks, smoke test and Lintian. Each package is then tested on Debian 13: on each
runner a Debian 13 container with systemd as PID 1 (`tests/debian13-systemd.Dockerfile`) runs
`tests/package-test.sh`, `tests/upgrade-test.sh`, `tests/publish-test.sh` and
`tests/watch-test.sh`. A lint job runs `bash -n` and shellcheck. It runs on pushes to `main`,
on pull requests, and by hand (Actions → build → Run workflow, optionally with a version).

- Builds are dated from the kit commit (`SOURCE_DATE_EPOCH`), and the newest release is built
  a second time in an empty workspace: the two `.deb` files must be identical.
- It builds the newest release in `upstream-reviewed/image-pins`, so commit an accepted
  release first; a release that is not accepted stops at the review gate there too.
- The upgrade test starts from the accepted release before it, which the workflow builds as
  well. With only one release accepted it starts from the same release repacked as revision
  0 (`tests/make-older.sh`), and the run says so in a notice.
- The packages are kept as workflow artifacts for 14 days. They are for checking, not for
  publishing: each run starts with an empty workspace, so its revision is always `-1` and its
  changelog and maintainer differ from your own builds. Publish packages built with your own
  workspace.

## Tests

- `tests/watch-test.sh`: the release watcher, offline with stand-ins (no sudo).
- `tests/oci-test.py`: the image layer logic of `lib/oci.py` (whiteouts, opaque directories,
  links leaving the extracted trees or climbing above the image root, absolute links made
  relative, entries below a symlink, nothing written outside the output directory, refused
  entry types) on layers built in memory.
- `tests/publish-test.sh`: the publish script against a throw-away repository: refusals,
  pruning, dependency ranges, a publish stopped after each stage, key backup, restore and
  expiry (sudo; needs `REPO_KEY`).
- `tests/package-test.sh <deb>`: install, service, sandbox, settings, upgrade, data folder
  drop-in, the nginx site, `setup-tls` and renewal (with a throw-away CA, also from an
  intermediate with the root key away; refusing a missing `--root` and a `pathlen:0` root as
  mkcert makes), renewal failures that must keep the pair in use (wrong
  CA key, nginx rejecting the site, a concurrent run, an interrupted run), the move from the
  older flat layout, remove, install again, and purge. Needs nginx and openssl. **Test machine only.**
- `tests/upgrade-test.sh <old.deb> <new.deb>`: an upgrade through a signed APT repository with
  the vault, an edited settings file, a drop-in and the HTTPS site in place; all must survive.
  `tests/make-older.sh` makes a revision-0 stand-in when there is no older build. **Test
  machine only.**

## Acknowledgements

Some unit and packaging details (start timeout, database ordering, extra sandboxing, man pages,
holding new releases for a few days) follow
[dionysius/vaultwarden-deb](https://github.com/dionysius/vaultwarden-deb), which builds
Vaultwarden from source.

## Licence

The kit: GPL-3.0-or-later. Vaultwarden: AGPL-3.0-only (`upstream-reviewed/LICENSE-AGPL-3.0`);
web vault: GPL-3.0. The package's copyright file names the upstream commit for the
corresponding source.
