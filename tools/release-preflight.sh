#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

: "${VITREUS_IGNIS_SOURCE:?Set VITREUS_IGNIS_SOURCE to the absolute path of the matching Ignis checkout}"
if [[ "$VITREUS_IGNIS_SOURCE" != /* || ! -d "$VITREUS_IGNIS_SOURCE/apps/ignis-server/server/ai-lan" ]]; then
  printf '%s\n' 'Invalid VITREUS_IGNIS_SOURCE: expected the matching Ignis source checkout.' >&2
  exit 1
fi

python3 tools/patch-ignis-proxy.py --check
python3 tools/patch-ignis-vault-manager.py --check
node --test tools/*.test.cjs tools/ai-connector/test/*.test.js \
  "$VITREUS_IGNIS_SOURCE/packages/ui/src/views/obsidian-login.test.mjs"
printf '\n%s\n' 'Automated preflight passed. Complete the signed-package device checks in README before submission.'
