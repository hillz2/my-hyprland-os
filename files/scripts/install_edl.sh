#!/usr/bin/env bash
set -euo pipefail

# Installs bkerler/edl (Qualcomm Sahara / Firehose EDL client) from source.
#
# https://github.com/bkerler/edl
#
# Fedora does not package edl, and a plain `pip install` is a bad fit for an
# immutable image:
#   - upstream declares pylzma/keystone-engine, which have no wheels for
#     Python 3.15 and fail to build here (keystone is only optional at runtime),
#   - pip-installed third-party code in /usr is fragile across image updates.
#
# So we vendor the source tree into /usr/lib/edl and provide the runtime
# dependencies as RPMs (see recipe.yml). The Loaders database is looked up
# relative to the package (edlclient/../Loaders), so it must be copied next to
# edlclient. The `edl` entry point is a small wrapper around edl.py.
EDL_REPO="https://github.com/bkerler/edl.git"
# Pinned: master as of 2026-12-10 (edl 3.62). Bump deliberately.
EDL_COMMIT="2ce7cf2d8e7767e0d7f1bba9b25905a5095f85c4"
EDL_DIR="/usr/lib/edl"

echo "--- Installing edl (${EDL_COMMIT}) ---"

rm -rf /tmp/edl-build
mkdir -p /tmp/edl-build
cd /tmp/edl-build
git init -q
git remote add origin "$EDL_REPO"
git fetch -q --depth 1 origin "$EDL_COMMIT"
git checkout -q FETCH_HEAD

# The Loaders submodule ships the firehose loader database used for automatic
# loader detection. Without it only `--loader <file>` works.
git submodule update --init --recursive

# Fail the build early if the RPM-provided runtime dependencies are missing.
python3 - <<'PY'
import importlib.util

missing = [
    name
    for name in ("docopt", "usb", "serial", "Cryptodome", "colorama")
    if importlib.util.find_spec(name) is None
]
if missing:
    raise SystemExit("CRITICAL: edl runtime dependencies missing: " + ", ".join(missing))
PY

# Install the sources (no git metadata) under /usr/lib/edl.
rm -rf "$EDL_DIR"
install -d "$EDL_DIR"
cp -a edl.py edlclient Loaders "$EDL_DIR"/
rm -rf "$EDL_DIR/Loaders/.git"
find "$EDL_DIR" -name '__pycache__' -type d -prune -exec rm -rf {} +

# keystone-engine has no Python 3.15 build and edl only uses it from the
# standalone asmtools script, so silence the cosmetic import notice.
if grep -q 'Keystone library is missing (optional).' "$EDL_DIR/edlclient/Library/utils.py"; then
    sed -i 's/^\( *\)print("Keystone library is missing (optional).")$/\1pass  # keystone-engine: no Python 3.15 build (optional)/' \
        "$EDL_DIR/edlclient/Library/utils.py"
fi

# ostree sets every file's mtime to 0, which invalidates timestamp-based .pyc
# caches: precompiled bytecode would be ignored and modules recompiled on every
# run. Use hash-based invalidation, which does not depend on mtime.
python3 -m compileall -q -f --invalidation-mode checked-hash \
    "$EDL_DIR/edlclient" "$EDL_DIR/edl.py"

# Fedora's docopt RPM ships a timestamp-based pyc that is invalid in an ostree
# deployment, and docopt.py has invalid escape sequences, so the recompile
# prints SyntaxWarning on every edl invocation. Ship a valid hash-based pyc.
DOCOPT_PY=$(python3 -c 'import docopt; print(docopt.__file__)')
python3 -m compileall -q -f --invalidation-mode checked-hash "$DOCOPT_PY"

# `edl` wrapper: edl.py adds its own directory to sys.path, which is why the
# tree above must stay intact.
cat > /usr/bin/edl <<'EOF'
#!/bin/sh
exec /usr/bin/python3 /usr/lib/edl/edl.py "$@"
EOF
chmod 755 /usr/bin/edl

echo "edl installed successfully:"
/usr/bin/edl --version
