#!/usr/bin/env bash
# Requires Python 3 and markdown-it-py. Usage: tools/build_site.sh [outdir]
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
. tools/repo.env
python3 tools/render_site.py "${1:-_site}" "$REPO_OWNER" "$REPO_NAME"
