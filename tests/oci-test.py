#!/usr/bin/python3 -I
# SPDX-License-Identifier: GPL-3.0-or-later
# Unit test of the image layer logic in lib/oci.py (apply_layer, write_tree): layers are built
# in memory, nothing is downloaded.
#
#   tests/oci-test.py
import importlib.util
import io
import os
import sys
import tarfile
import tempfile

KIT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("oci", os.path.join(KIT, "lib", "oci.py"))
oci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(oci)

P = F = 0
FAILS = []


def t(what, ok):
    global P, F
    print(("PASS: " if ok else "FAIL: ") + what)
    if ok:
        P += 1
    else:
        F += 1
        FAILS.append(what)


def layer(*entries):
    """entries: (name, kind, data/target[, mode]) with kind file|dir|sym|lnk|fifo"""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        for e in entries:
            name, kind = e[0], e[1]
            data = e[2] if len(e) > 2 else None
            ti = tarfile.TarInfo(name)
            ti.mode = e[3] if len(e) > 3 else (0o755 if kind == "dir" else 0o644)
            if kind == "file":
                ti.size = len(data)
                tf.addfile(ti, io.BytesIO(data))
                continue
            ti.type = {"dir": tarfile.DIRTYPE, "sym": tarfile.SYMTYPE,
                       "lnk": tarfile.LNKTYPE, "fifo": tarfile.FIFOTYPE}[kind]
            if kind in ("sym", "lnk"):
                ti.linkname = data
            tf.addfile(ti)
    buf.seek(0)
    return tarfile.open(fileobj=buf)


def apply(layers, prefixes=("vaultwarden", "web-vault")):
    fs = {}
    for lay in layers:
        oci.apply_layer(fs, lay, [oci.norm(p) for p in prefixes])
    return fs


def refused(layers, prefixes=("vaultwarden", "web-vault")):
    try:
        apply(layers, prefixes)
    except SystemExit:
        return True
    return False


base = lambda: layer(("vaultwarden", "file", b"bin1", 0o755), ("web-vault", "dir"),
                     ("web-vault/index.html", "file", b"old"), ("web-vault/app.js", "file", b"js"))

fs = apply([base()])
t("one layer: files and directory kept", set(fs) == {"vaultwarden", "web-vault", "web-vault/index.html", "web-vault/app.js"})
t("paths outside the prefixes are skipped", "etc/passwd" not in apply([layer(("etc/passwd", "file", b"x"))] + [base()]))

fs = apply([base(), layer((".wh..wh..opq", "file", b""))])
t("root-level opaque whiteout hides every lower entry", fs == {})
fs = apply([base(), layer((".wh..wh..opq", "file", b""), ("vaultwarden", "file", b"bin2", 0o755))])
t("root-level opaque whiteout keeps the same layer's entries", set(fs) == {"vaultwarden"} and fs["vaultwarden"][2] == b"bin2")

fs = apply([base(), layer(("web-vault/.wh..wh..opq", "file", b""), ("web-vault/index.html", "file", b"new"))])
t("nested opaque whiteout empties only that directory", set(fs) == {"vaultwarden", "web-vault", "web-vault/index.html"} and fs["web-vault/index.html"][2] == b"new")

fs = apply([base(), layer(("web-vault/.wh.app.js", "file", b""))])
t("whiteout removes one file", "web-vault/app.js" not in fs and "web-vault/index.html" in fs)
fs = apply([base(), layer((".wh.web-vault", "file", b""))])
t("whiteout of a directory removes everything below it", set(fs) == {"vaultwarden"})
fs = apply([base(), layer(("web-vault/.wh.app", "file", b""))])
t("whiteout matches names exactly (app does not hide app.js)", "web-vault/app.js" in fs)

fs = apply([base(), layer(("web-vault", "file", b"now a file"))])
t("a file replacing a directory hides everything below it", set(fs) == {"vaultwarden", "web-vault"} and fs["web-vault"][0] == "file")

fs = apply([layer(("web-vault", "dir"), ("web-vault/a", "file", b"A"), ("web-vault/b", "lnk", "web-vault/a"))])
t("hard link within the trees gets the target's contents", fs["web-vault/b"] == ("file", 0o644, b"A"))
t("hard link to a file outside the trees is refused",
  refused([layer(("etc/shadow", "file", b"s"), ("web-vault", "dir"), ("web-vault/b", "lnk", "etc/shadow"))]))

fs = apply([layer(("web-vault", "dir"), ("web-vault/a", "file", b"A"), ("web-vault/l", "sym", "a"))])
t("relative symlink within the trees is kept", fs["web-vault/l"] == ("sym", 0o777, "a"))
t("symlink leaving the trees (..) is refused", refused([layer(("web-vault", "dir"), ("web-vault/l", "sym", "../../etc/passwd"))]))
t("absolute symlink outside the trees is refused", refused([layer(("web-vault", "dir"), ("web-vault/l", "sym", "/etc/passwd"))]))
fs = apply([layer(("web-vault", "dir"), ("web-vault/target", "file", b"T"), ("web-vault/a", "sym", "/web-vault/target"))])
t("absolute symlink inside the trees is made relative", fs["web-vault/a"] == ("sym", 0o777, "target"))
fs = apply([layer(("web-vault", "dir"), ("web-vault/sub", "dir"), ("web-vault/sub/l", "sym", "/web-vault/index.html"))])
t("  ...also from a subdirectory", fs["web-vault/sub/l"] == ("sym", 0o777, "../index.html"))
t("relative symlink climbing above the image root is refused",
  refused([layer(("web-vault", "dir"), ("web-vault/l", "sym", "../../web-vault/x"))]))
t("an entry below a symlink is refused (same layer)",
  refused([layer(("web-vault", "dir"), ("web-vault/d", "sym", "."), ("web-vault/d/x", "file", b"x"))]))
t("an entry below a symlink is refused (later layer)",
  refused([layer(("web-vault", "dir"), ("web-vault/d", "sym", ".")), layer(("web-vault/d/x", "file", b"x"))]))
fs = apply([layer(("web-vault", "dir"), ("web-vault/d", "sym", ".")), layer(("web-vault/d", "dir"), ("web-vault/d/x", "file", b"x"))])
t("a directory replacing a symlink is fine", fs["web-vault/d"][0] == "dir" and "web-vault/d/x" in fs)
with tempfile.TemporaryDirectory() as tmp:
    out, outside = os.path.join(tmp, "out"), os.path.join(tmp, "outside")
    os.makedirs(out); os.makedirs(outside)
    hostile = {"web-vault": ("sym", 0o777, outside), "web-vault/x": ("file", 0o644, b"escaped")}
    try:
        oci.write_tree(hostile, out); stopped = False
    except SystemExit:
        stopped = True
    t("write_tree never writes through a link to outside OUT", stopped and not os.listdir(outside))
    out2 = os.path.join(tmp, "out2"); os.makedirs(out2)   # fresh: out already has web-vault
    hostile = {"web-vault": ("sym", 0o777, outside), "web-vault/a/b/c": ("file", 0o644, b"escaped")}
    try:
        oci.write_tree(hostile, out2); stopped = False
    except SystemExit:
        stopped = True
    t("  ...nor creates directories outside OUT for a nested path", stopped and not os.listdir(outside))
t("setuid file is refused", refused([layer(("vaultwarden", "file", b"x", 0o4755))]))
t("fifo (unsupported type) is refused", refused([layer(("web-vault", "dir"), ("web-vault/p", "fifo"))]))
fs = apply([layer(("./web-vault/../vaultwarden", "file", b"x"))])
t("entry names are normalised (./, ..)", set(fs) == {"vaultwarden"})

with tempfile.TemporaryDirectory() as out:
    oci.write_tree(apply([base(), layer(("web-vault/l", "sym", "index.html"))]), out)
    ok = (open(os.path.join(out, "web-vault/index.html"), "rb").read() == b"old"
          and os.stat(os.path.join(out, "vaultwarden")).st_mode & 0o777 == 0o755
          and os.stat(os.path.join(out, "web-vault/app.js")).st_mode & 0o777 == 0o644
          and os.readlink(os.path.join(out, "web-vault/l")) == "index.html")
    t("write_tree writes contents, modes 0755/0644 and symlinks", ok)

print(f"\n{P} passed, {F} failed")
for f in FAILS:
    print("  FAILED:", f)
sys.exit(1 if F else 0)
