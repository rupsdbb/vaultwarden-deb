#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Make a stand-in "previous version" of the vaultwarden package for tests/upgrade-test.sh when
# only one release is accepted: the same package with Debian revision 0 (1.37.5-1 ->
# 1.37.5-0), which dpkg and apt sort before it, so they see a real version change and run the
# upgrade scripts. The program is the same, so it tests the packaging's upgrade path, not a
# change of binaries.
#
# Only the version in the control archive changes; the data archive is kept byte for byte,
# so the files stay exactly as the build wrote them.
#
#   tests/make-older.sh <vaultwarden.deb> <out-dir>     prints the path of the older .deb
set -euo pipefail
NEW=$(readlink -f "$1"); OUT=$2
ver=$(dpkg-deb -f "$NEW" Version); arch=$(dpkg-deb -f "$NEW" Architecture)
old=${ver%-*}-0
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
(cd "$T" && ar x "$NEW")
ctl=$(cd "$T" && ls control.tar*); data=$(cd "$T" && ls data.tar*)
case $ctl in
  control.tar.gz) z=(gzip -9n) ;; control.tar.xz) z=(xz -6) ;; control.tar.zst) z=(zstd -q -19) ;;
  control.tar) z=(cat) ;; *) echo "unknown control archive $ctl" >&2; exit 1 ;;
esac
mkdir "$T/c"; tar -xf "$T/$ctl" -C "$T/c"
sed -i "s/^Version: .*/Version: $old/" "$T/c/control"
(cd "$T/c" && tar --owner=0 --group=0 --numeric-owner -cf - .) | "${z[@]}" > "$T/$ctl.new"
mv -f "$T/$ctl.new" "$T/$ctl"
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd); deb=$OUT/vaultwarden_${old}_$arch.deb
rm -f "$deb"
(cd "$T" && ar rc "$deb.part" debian-binary "$ctl" "$data") && mv -f "$deb.part" "$deb"
[ "$(dpkg-deb -f "$deb" Version)" = "$old" ] || { echo "the older package does not read back" >&2; exit 1; }
cmp -s <(dpkg-deb --fsys-tarfile "$NEW") <(dpkg-deb --fsys-tarfile "$deb") || { echo "the data archive changed" >&2; exit 1; }
(cd "$OUT" && sha256sum "$(basename "$deb")") > "$deb.sha256"
echo "$deb"
