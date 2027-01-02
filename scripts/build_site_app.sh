#!/bin/bash
# Build the browser version for https://kuhy.duckdns.org/apps/system-maintenance/.
# The page runs this repo's own planning code in Pyodide. Only the files named
# here go out: never home-tidy*.toml or packages/ (they are one PC's data).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
out=build/site
rm -rf "$out"
mkdir -p "$out/py" "$out/units"
cp site/index.html site/{tokens,components-controls,components-content,components-surfaces,style}.css \
  site/{app,tips,tip-demos}.js "$out/"
cp site/web_api.py bin/pkgsync.py bin/_pkgsync_{read,install,refused}.py \
  bin/_home_tidy_{manifest,scan,freshness,check,sweep}.py "$out/py/"
cp systemd/{home-tidy,pkgsync,auto-system-update}.{service,timer} \
  bin/auto-system-update.sh "$out/units/"
