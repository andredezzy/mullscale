#!/bin/bash
# mullscale one-line installer:
#   curl -fsSL https://raw.githubusercontent.com/wiztek-llc/mullscale/main/install.sh | bash
# Downloads the source tarball and runs `mullscale install`. Asks for your admin password once.
set -euo pipefail
REPO="wiztek-llc/mullscale"
REF="${MULLSCALE_REF:-main}"
case "$(uname -s)" in Darwin|Linux) ;; *) echo "mullscale is for macOS and Linux only." >&2; exit 1 ;; esac
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
echo "Downloading mullscale ($REF)..."
curl -fsSL "https://codeload.github.com/$REPO/tar.gz/$REF" | tar -xz -C "$tmp" --strip-components 1
/bin/bash "$tmp/bin/mullscale" install
