#!/bin/bash
# Writes the npm lockfiles of the image in the base image of the Dockerfile; the Dockerfile installs exactly them with
# `npm ci`, which checks every package against the integrity of its lockfile entry:
# - files/npm/appium: APPIUM_HOME, the package.json of Appium of the base image with the drivers and the modules of the
#   image as its devDependencies and the overrides of the versions of the modules with a security fix (both are changed
#   in files/npm/appium/package.json);
# - files/playwright: the Playwright driver of the image (files/playwright/package.json);
# - files/npm/images: EXTRA_MODULE_DIR of the appium-image stage, the images plugin and sharp.
# The modules of Appium of the base image keep their versions (the patch of files/patch is built for them) but the
# overridden ones, a new module gets the newest version its dependents allow. npm runs as in the Dockerfile: without
# the install scripts and without the peer dependencies (the peer of the extensions is the Appium of APPIUM_HOME).
# Needs docker; the base image is amd64 only, on Apple silicon it runs emulated.
#
# Usage: scripts/npm-locks.sh

# the scripts that run in the base image are in single quotes, so are the node scripts in them
# shellcheck disable=SC2016
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PLATFORM="${PLATFORM:-linux/amd64}"
if [[ $# -gt 0 ]]; then
  echo "Usage: $0" >&2
  exit 2
fi

base_image="$(sed -n -E 's/^FROM ([^ ]+) AS base$/\1/p' "$REPO/Dockerfile")"
if [[ -z "$base_image" ]]; then
  echo "[error] no 'FROM <image> AS base' in the Dockerfile" >&2
  exit 1
fi

# in_base <script>: runs the bash script as root in a new container of the base image with the repository as /src;
# npm runs as androidusr (the owner of APPIUM_HOME, as in the Dockerfile) with the options of npm_opts, the Playwright
# driver (a local devDependency of APPIUM_HOME) is in /opt/playwright/driver; the copied files get the owner of the
# repository
in_base() {
  docker run --rm --platform "$PLATFORM" --user root --volume "$REPO:/src" \
    --env HOST_OWNER="$(id -u):$(id -g)" --entrypoint bash "$base_image" -c "set -euo pipefail
    export APPIUM_HOME=/usr/local/lib/node_modules/appium
    as_user() { runuser -u androidusr -- env HOME=/home/androidusr \"\$@\"; }
    npm_opts=(--ignore-scripts --legacy-peer-deps --no-audit --no-fund --update-notifier=false --loglevel=error)
    copy_out() { cp \"\${@:2}\" \"/src/\$1/\" && (cd \"/src/\$1\" && chown \"\$HOST_OWNER\" \"\${@:2}\"); }
    mkdir -p /opt/playwright/driver
    cp /src/files/playwright/package.json /opt/playwright/driver/
    chown -R androidusr:androidusr /opt/playwright
    $1"
}

echo "[info] files/npm/appium: APPIUM_HOME" >&2
in_base '
  cd "$APPIUM_HOME"
  # the package.json of Appium of the base image with the devDependencies and the overrides of files/npm/appium; a
  # dependency of Appium overridden by its reference ("ws": "$ws") gets the version of files/npm/appium
  as_user node -e '\''
    const fs = require("node:fs");
    const pkg = JSON.parse(fs.readFileSync("package.json", "utf8"));
    const src = JSON.parse(fs.readFileSync("/src/files/npm/appium/package.json", "utf8"));
    const {devDependencies, overrides} = src;
    const dependencies = {...pkg.dependencies};
    for (const [name, spec] of Object.entries(overrides ?? {})) {
      if (spec === `$${name}` && name in dependencies) {
        dependencies[name] = src.dependencies[name];
      }
    }
    const out = {...pkg, dependencies, devDependencies, overrides};
    fs.writeFileSync("package.json", JSON.stringify(out, null, 2) + "\n");
  '\''
  # the modules of the base image stay, the devDependencies are added with their dependencies below them (as the
  # driver install of Appium does), not among the modules of Appium
  as_user npm install --install-strategy=shallow "${npm_opts[@]}"
  # npm does not override the modules of a driver with an npm-shrinkwrap.json or bundled dependencies:
  # - the modules of the npm-shrinkwrap.json (old modules with known vulnerabilities) are left out with the
  #   shrinkwrap, npm resolves them again from the ranges of the driver, as for a driver without one: the newest
  #   versions, with the overrides;
  # - the bundled copies of the overridden modules (the vulnerable ws, glob, minimatch, plist and semver) are left out,
  #   the driver uses the module of APPIUM_HOME of the overridden version (a devDependency or a dependency of Appium);
  # npm drops the modules only they needed
  as_user node -e '\''
    const fs = require("node:fs");
    const lock = JSON.parse(fs.readFileSync("package-lock.json", "utf8"));
    const {overrides = {}, devDependencies = {}} = JSON.parse(fs.readFileSync("package.json", "utf8"));
    const name = (path) => path.slice(path.lastIndexOf("node_modules/") + "node_modules/".length);
    const left = [];
    for (const [path, entry] of Object.entries(lock.packages)) {
      if (entry.hasShrinkwrap && path === `node_modules/${name(path)}` && name(path) in devDependencies) {
        delete entry.hasShrinkwrap;
        left.push(`${path}/node_modules`);
      } else if (entry.inBundle && name(path) in overrides) {
        left.push(path);
      }
    }
    for (const path of Object.keys(lock.packages)) {
      if (left.some((l) => path === l || path.startsWith(`${l}/`))) {
        delete lock.packages[path];
      }
    }
    fs.writeFileSync("package-lock.json", JSON.stringify(lock, null, 2) + "\n");
  '\''
  as_user npm install --package-lock-only --install-strategy=shallow "${npm_opts[@]}"
  # the modules of the base image have no lockfile (a global install): their entries get the resolved url and the
  # integrity of the registry, as npm writes them for a new module
  as_user node -e '\''
    const fs = require("node:fs");
    const pacote = require("/usr/local/lib/node_modules/npm/node_modules/pacote");
    const lock = JSON.parse(fs.readFileSync("package-lock.json", "utf8"));
    const missing = Object.entries(lock.packages)
      .filter(([path, entry]) => path.startsWith("node_modules/") && !entry.link && !entry.resolved);
    const fill = async ([path, entry]) => {
      const name = entry.name || path.slice(path.lastIndexOf("node_modules/") + "node_modules/".length);
      const manifest = await pacote.manifest(`${name}@${entry.version}`, {fullMetadata: false});
      if (entry.integrity && entry.integrity !== manifest._integrity) {
        throw new Error(`${path}: the integrity of the registry differs`);
      }
      entry.resolved = manifest._resolved;
      entry.integrity = manifest._integrity;
    };
    (async () => {
      for (let i = 0; i < missing.length; i += 16) {
        await Promise.all(missing.slice(i, i + 16).map(fill));
      }
      fs.writeFileSync("package-lock.json", JSON.stringify(lock, null, 2) + "\n");
    })().catch((err) => {
      console.error(err.message);
      process.exit(1);
    });
  '\''
  copy_out files/npm/appium package.json package-lock.json
'

echo "[info] files/playwright: the Playwright driver" >&2
in_base '
  cd /opt/playwright/driver
  as_user npm install --package-lock-only "${npm_opts[@]}"
  copy_out files/playwright package-lock.json
'

echo "[info] files/npm/images: EXTRA_MODULE_DIR of the appium-image stage" >&2
in_base '
  mkdir -p /tmp/images && cp /src/files/npm/images/package.json /tmp/images/ && chown -R androidusr:androidusr /tmp/images
  cd /tmp/images
  as_user npm install --package-lock-only "${npm_opts[@]}"
  copy_out files/npm/images package-lock.json
'

# every package has the resolved url of the registry and its integrity (tests/npm_lock_test.sh checks it too)
for lock in files/npm/appium files/playwright files/npm/images; do
  python3 - "$REPO/${lock}/package-lock.json" << 'EOF'
import json
import sys

lock = json.load(open(sys.argv[1]))
# the local packages: the root and the targets of the links (the Playwright driver)
local = {""} | {entry["resolved"] for entry in lock["packages"].values() if entry.get("link")}
bad = [path for path, entry in lock["packages"].items()
       if path not in local and not entry.get("link")
       and not (entry.get("resolved", "").startswith("https://registry.npmjs.org/")
                and entry.get("integrity", "").startswith("sha512-"))]
if bad:
    sys.exit("[error] %s: no resolved url or integrity for %s" % (sys.argv[1], ", ".join(bad[:10])))
EOF
done
echo "[info] the lockfiles are written: rebuild the image and run make check" >&2
