# SPDX-License-Identifier: GPL-3.0-or-later
# Write the provenance manifest of a built package (JSON, on stdout) from PROV_* variables
# set by build-vaultwarden-deb.sh. Every published package traces back through it to the
# official image (by digest), the upstream commit and the kit commit that built it.
import json, os

e = os.environ.get
manifest = {
    "format": "vaultwarden-deb-provenance/1",
    "package": {
        "name": "vaultwarden",
        "version": e("PROV_DEB_VERSION"),
        "architecture": e("PROV_DEB_ARCH"),
        "distribution": e("PROV_DIST"),
        "file": e("PROV_DEB"),
        "sha256": e("PROV_DEB_SHA256"),
        "source_date_epoch": int(e("PROV_SOURCE_DATE_EPOCH")),
    },
    "upstream": {
        "release": e("PROV_VERSION"),
        "image": e("PROV_IMAGE"),
        "index_digest": e("PROV_INDEX"),
        "manifest_digest": e("PROV_MANIFEST"),
        "commit": e("PROV_COMMIT"),
        "web_vault": e("PROV_WEB_VERSION"),
        "program_sha256": e("PROV_PROGRAM_SHA"),
        "checks": ["the index and platform manifest match upstream-reviewed/image-pins",
                   "every manifest and layer matches its sha256 digest",
                   "the image's version label is the release"],
        "reviewed_in": "upstream-reviewed/image-pins",
    },
    "build": {
        "kit_commit": e("PROV_KIT_COMMIT") or None,
        "inputs_sha256": e("PROV_FPR"),
    },
}
print(json.dumps(manifest, indent=2))
