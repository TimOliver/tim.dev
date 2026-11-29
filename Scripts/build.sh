#!/usr/bin/env bash
# Build and validate the deployable static site. Never deploy a failed build.
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"
Scripts/site posters   # fetches only posters not yet saved
Scripts/site media
swift run --disable-automatic-resolution IgniteStarter
Scripts/site minify    # squeezes Build/ only; Assets/ stays readable
Scripts/site check
