#!/usr/bin/env bash
#
# One-time setup for a fresh clone: builds the `site` tools (Tools/) and
# installs the git hooks. Safe to re-run.
#
#     bash Scripts/setup.sh
#
# Everything else is Swift: macOS with Xcode is all a clone needs.
#
set -euo pipefail
cd "$(dirname "$0")/.."  # repo root

echo "Building the site tools (the first build takes a few minutes)..."
Scripts/site --help >/dev/null

bash Scripts/install-hooks.sh

echo
echo "Done. Build the site with: bash Scripts/build.sh"
