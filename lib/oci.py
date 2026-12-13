#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Minimal anonymous OCI registry client (no Docker needed).

  oci.py tags     REF                        release tags X.Y.Z, oldest first
  oci.py resolve  REF TAG "ARCHES"           index digest of TAG, then "ARCH MANIFEST_DIGEST"
                                             per Debian architecture
  oci.py config   REF MANIFEST_DIGEST        the image config (JSON) of one platform manifest
  oci.py extract  REF MANIFEST_DIGEST OUT PATH...
                                             copy files/trees out of the image into OUT, as the
                                             container sees them (layers applied, whiteouts honoured)

REF is registry/repository (ghcr.io/dani-garcia/vaultwarden). Every manifest and blob is
checked against its sha256 digest; anything fetched by digest that does not match is fatal.
OCI_REGISTRY_URL (tests) replaces https://REGISTRY; OCI_CACHE keeps verified blobs by digest;
OCI_USED_LOG gets the digest of every blob read appended.
"""
import gzip
import hashlib
import http.client
import io
import json
import os
import posixpath
import re
import stat
import sys
import tarfile
import time
import urllib.error
import urllib.request

UA = "vaultwarden-deb-builder/1 (+python-urllib)"
INDEX_TYPES = ("application/vnd.oci.image.index.v1+json",
               "application/vnd.docker.distribution.manifest.list.v2+json")
ACCEPT = ", ".join(INDEX_TYPES + ("application/vnd.oci.image.manifest.v1+json",
                                  "application/vnd.docker.distribution.manifest.v2+json"))
# Debian architecture -> OCI platform (architecture, variant)
PLATFORM = {"amd64": ("amd64", None), "arm64": ("arm64", None),
            "armhf": ("arm", "v7"), "armel": ("arm", "v6")}


def die(msg):
    sys.exit(f"oci: {msg}")


def fetch(req):
    """urlopen with retries for 429, transient 5xx and network failures."""
    for attempt in range(6):
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                return r.read()
        except urllib.error.HTTPError as e:
            if e.code not in (429, 500, 502, 503, 504) or attempt == 5:
                raise
            wait = int(e.headers.get("Retry-After") or 0) or 5 * 2 ** attempt
            print(f"oci: HTTP {e.code}, retrying in {wait}s", file=sys.stderr)
        except (OSError, http.client.HTTPException) as e:
            if attempt == 5:
                raise
            wait = 5 * 2 ** attempt
            print(f"oci: {e}, retrying in {wait}s", file=sys.stderr)
        time.sleep(min(wait, 120))


class Registry:
    def __init__(self, ref):
        self.registry, self.repo = ref.split("/", 1)
        root = os.environ.get("OCI_REGISTRY_URL") or f"https://{self.registry}"
        self.root = root.rstrip("/")
        self.base = f"{self.root}/v2/{self.repo}"
        self.token = None

    def _req(self, url, accept=None):
        h = {"User-Agent": UA}
        if self.token is None:
            tok_url = f"{self.root}/token?scope=repository:{self.repo}:pull"
            self.token = json.loads(fetch(urllib.request.Request(tok_url, headers=h)))["token"]
        h["Authorization"] = f"Bearer {self.token}"
        if accept:
            h["Accept"] = accept
        return fetch(urllib.request.Request(url, headers=h))

    def manifest(self, ref):
        return self._req(f"{self.base}/manifests/{ref}", ACCEPT)

    def blob(self, digest):
        used = os.environ.get("OCI_USED_LOG")
        if used:
            with open(used, "a") as f:
                f.write(digest + "\n")
        cache = os.environ.get("OCI_CACHE")
        path = os.path.join(cache, digest.replace(":", "-")) if cache else None
        if path and os.path.exists(path):
            with open(path, "rb") as f:
                data = f.read()
            if sha(data) == digest:
                return data
            os.unlink(path)              # damaged cache entry: fetch again
        data = verified(self._req(f"{self.base}/blobs/{digest}"), digest)
        if path:
            os.makedirs(cache, exist_ok=True)
            with open(path + ".part", "wb") as f:
                f.write(data)
            os.replace(path + ".part", path)
        return data

    def tags(self):
        return json.loads(self._req(f"{self.base}/tags/list?n=10000")).get("tags", [])


def sha(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def verified(data, digest):
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest) or sha(data) != digest:
        die(f"digest mismatch for {digest}")
    return data


def cmd_tags(ref):
    rel = [t for t in Registry(ref).tags() if re.fullmatch(r"\d+\.\d+\.\d+", t)]
    for t in sorted(rel, key=lambda t: tuple(map(int, t.split(".")))):
        print(t)


def cmd_resolve(ref, tag, arches):
    reg = Registry(ref)
    raw = reg.manifest(tag)
    doc = json.loads(raw)
    if doc.get("mediaType") not in INDEX_TYPES and "manifests" not in doc:
        die(f"{ref}:{tag} is not a multi-platform index")
    print(sha(raw))
    for arch in arches.split():
        if arch not in PLATFORM:
            die(f"unsupported architecture {arch}")
        want, variant = PLATFORM[arch]
        picks = [m for m in doc["manifests"]
                 if m.get("platform", {}).get("os") == "linux"
                 and m["platform"].get("architecture") == want
                 and (variant is None or m["platform"].get("variant") == variant)]
        if len(picks) != 1:
            die(f"{ref}:{tag}: expected one linux/{want} manifest, found {len(picks)}")
        print(arch, picks[0]["digest"])


def platform_manifest(reg, digest):
    doc = json.loads(verified(reg.manifest(digest), digest))
    if "layers" not in doc:
        die(f"{digest} is not a platform manifest")
    return doc


def cmd_config(ref, digest):
    reg = Registry(ref)
    man = platform_manifest(reg, digest)
    sys.stdout.write(reg.blob(man["config"]["digest"]).decode())


def norm(name):
    name = posixpath.normpath("/" + name).lstrip("/")
    return "" if name == "." else name


def ancestors(path):
    parts = path.split("/")
    return ["/".join(parts[:i]) for i in range(1, len(parts))]


def under(path, prefixes):
    return any(path == p or path.startswith(p + "/") for p in prefixes)


def apply_layer(fs, tf, prefixes):
    """Apply one layer (an open tarfile) to FS (path -> (kind, mode, payload)), keeping only
    entries under PREFIXES. Device nodes, setuid bits and links that leave the extracted
    trees are refused."""
    members = tf.getmembers()
    # whiteouts first: they hide the lower layers only
    for m in members:
        p = norm(m.name)
        d, b = posixpath.split(p)
        if b == ".wh..wh..opq":   # opaque directory: drop everything below d ("" = the root)
            for k in [k for k in fs if not d or k.startswith(d + "/")]:
                del fs[k]
        elif b.startswith(".wh."):
            gone = posixpath.join(d, b[4:])
            for k in [k for k in fs if k == gone or k.startswith(gone + "/")]:
                del fs[k]
    for m in members:
        p = norm(m.name)
        b = posixpath.basename(p)
        if b.startswith(".wh.") or not under(p, prefixes):
            continue
        # nothing may be placed below a symlink: writing it would follow the link
        for a in ancestors(p):
            if fs.get(a, ("",))[0] == "sym":
                die(f"{p}: below the symlink {a}")
        # a non-directory replacing a directory hides everything below it
        if not m.isdir():
            for k in [k for k in fs if k.startswith(p + "/")]:
                del fs[k]
        mode = m.mode & 0o7777
        if mode & (stat.S_ISUID | stat.S_ISGID):
            die(f"{p}: setuid/setgid in the image; refusing")
        if m.isdir():
            fs[p] = ("dir", mode, None)
        elif m.isfile():
            fs[p] = ("file", mode, tf.extractfile(m).read())
        elif m.islnk():
            target = norm(m.linkname)
            if target not in fs or fs[target][0] != "file":
                die(f"{p}: hard link to {m.linkname} outside the extracted trees")
            fs[p] = ("file", mode, fs[target][2])
        elif m.issym():
            if m.linkname.startswith("/"):
                t = norm(m.linkname)   # absolute in the image: made relative, so it stays in OUT
            else:
                t = posixpath.normpath(posixpath.join(posixpath.dirname(p), m.linkname))
                if t == ".." or t.startswith("../"):
                    die(f"{p}: symlink to {m.linkname} climbs above the image root")
            if not t or not under(t, prefixes):
                die(f"{p}: symlink to {m.linkname} leaves the extracted trees")
            fs[p] = ("sym", 0o777, posixpath.relpath(t, posixpath.dirname(p) or "."))
        else:
            die(f"{p}: unsupported entry type in the image")


def make_parents(out, p):
    """Create the directories above P inside OUT one at a time, refusing any symlink on the
    way, so nothing is ever created through a link (os.makedirs would follow it)."""
    cur = out
    for part in p.split("/")[:-1]:
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            die(f"{p}: {cur} is a symlink; refusing to create anything below it")
        if not os.path.isdir(cur):
            os.mkdir(cur)


def write_tree(fs, out):
    root = os.path.realpath(out)
    for p in sorted(fs):
        kind, mode, payload = fs[p]
        dst = os.path.join(out, p)
        make_parents(out, p)
        # last line of defence: never write through a link to outside OUT
        parent = os.path.realpath(os.path.dirname(dst))
        if parent != root and not parent.startswith(root + os.sep):
            die(f"{p}: would be written outside {out}")
        if os.path.lexists(dst) and (os.path.islink(dst) or kind != "dir"):
            die(f"{p}: already exists in {out}")
        if kind == "dir":
            os.makedirs(dst, exist_ok=True)
            os.chmod(dst, 0o755)
        elif kind == "file":
            with open(dst, "wb") as f:
                f.write(payload)
            os.chmod(dst, 0o755 if mode & 0o111 else 0o644)
        else:
            os.symlink(payload, dst)


def cmd_extract(ref, digest, out, paths):
    """Apply the layers bottom to top, keeping only entries under PATHs (files, directories,
    symlinks, hard links within them), then write them below OUT."""
    reg = Registry(ref)
    man = platform_manifest(reg, digest)
    prefixes = [norm(p) for p in paths]
    if any(not p for p in prefixes):
        die("refusing to extract the whole image")
    fs = {}   # path -> (kind, mode, payload)
    for layer in man["layers"]:
        if "zstd" in layer.get("mediaType", ""):
            die(f"zstd layers are not supported ({layer['digest']})")
        blob = reg.blob(layer["digest"])
        raw = gzip.decompress(blob) if blob[:2] == b"\x1f\x8b" else blob
        with tarfile.open(fileobj=io.BytesIO(raw)) as tf:
            apply_layer(fs, tf, prefixes)
    for p in prefixes:
        if p not in fs:
            die(f"/{p} not found in {ref}@{digest}")
    write_tree(fs, out)


if __name__ == "__main__":
    a = sys.argv[1:]
    if len(a) == 2 and a[0] == "tags":
        cmd_tags(a[1])
    elif len(a) == 4 and a[0] == "resolve":
        cmd_resolve(*a[1:])
    elif len(a) == 3 and a[0] == "config":
        cmd_config(*a[1:])
    elif len(a) >= 5 and a[0] == "extract":
        cmd_extract(a[1], a[2], a[3], a[4:])
    else:
        sys.exit(__doc__)
