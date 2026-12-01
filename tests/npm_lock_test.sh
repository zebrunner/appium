#!/bin/bash
# The npm lockfiles of the image (files/npm, files/playwright; written by scripts/npm-locks.sh), the npm installs of
# the Dockerfile from them and files/npm/exact-tree.js, which makes the installed modules exactly the lockfile.
source "$(dirname "$0")/lib.sh"
cd "$REPO" || exit 1
require_cmd node

LOCKS=(files/npm/appium files/npm/images files/playwright)

# lock_check <dir> <python expression on lock and pkg, printing the problems>
lock_check() {
  python3 - "$1" "$2" << 'EOF'
import json
import sys

lock = json.load(open(sys.argv[1] + "/package-lock.json"))
pkg = json.load(open(sys.argv[1] + "/package.json"))
packages = lock["packages"]
# the local packages: the root and the targets of the links (the Playwright driver)
local = {""} | {entry["resolved"] for entry in packages.values() if entry.get("link")}
exec(sys.argv[2])
EOF
}

section "lockfiles"
for dir in "${LOCKS[@]}"; do
  # the modules bundled in a package (bundleDependencies, e.g. the drivers) come with it and its integrity
  check "${dir}: every module has the resolved url of the registry and an sha512 integrity" "" "$(lock_check "$dir" '
for path, entry in packages.items():
    if path in local or entry.get("link") or entry.get("inBundle"):
        continue
    if not entry.get("resolved", "").startswith("https://registry.npmjs.org/") or \
            not entry.get("integrity", "").startswith("sha512-"):
        print(path)
')"
  check "${dir}: the lockfile is the one of package.json" "" "$(lock_check "$dir" '
for kind in ("dependencies", "devDependencies", "optionalDependencies"):
    if packages[""].get(kind, {}) != pkg.get(kind, {}):
        print(kind)
')"
  # the modules of the image: the devDependencies of APPIUM_HOME (its dependencies are the ones of Appium), else the
  # dependencies
  check "${dir}: the modules of the image have exact versions" "" "$(lock_check "$dir" '
import re
for kind in ["devDependencies" if "devDependencies" in pkg else "dependencies"]:
    for name, spec in pkg.get(kind, {}).items():
        if not spec.startswith("file:") and not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", spec):
            print(name, spec)
')"
  check "${dir}: the lockfile has the version of every module of the image" "" "$(lock_check "$dir" '
for kind in ["devDependencies" if "devDependencies" in pkg else "dependencies"]:
    for name, spec in pkg.get(kind, {}).items():
        entry = packages.get("node_modules/" + name, {})
        if not (entry.get("link") if spec.startswith("file:") else entry.get("version") == spec):
            print(name, spec)
')"
  # the modules with install scripts, which npm ci of the Dockerfile does not run: the root (the postinstall of Appium
  # installs the extensions of an npm option), sharp and appium-ios-tuntap (prebuilt binaries, checked in the image),
  # @appium/coresim of the XCUITest driver (CoreSimulator of macOS: its install script does nothing on Linux)
  check "${dir}: only the known modules have install scripts" "" "$(lock_check "$dir" '
known = {"sharp", "appium-ios-tuntap", "@appium/coresim"}
for path, entry in packages.items():
    if path and entry.get("hasInstallScript") and path.rsplit("node_modules/", 1)[-1] not in known:
        print(path)
')"
done
check "files/npm/appium: package.json is the one of Appium with devDependencies" "appium" \
  "$(jq -r 'select(.devDependencies and (.dependencies | length) > 0) | .name' files/npm/appium/package.json)"
# relative to APPIUM_HOME, /usr/local/lib/node_modules/appium of the base image
check "the Playwright driver is a local devDependency of APPIUM_HOME" "file:../../../../../opt/playwright/driver" \
  "$(jq -r '.devDependencies["appium-mcloud-playwright-driver"]' files/npm/appium/package.json)"

section "Dockerfile"
check "no npm install, driver or plugin install without a lockfile" "" \
  "$(grep -nE 'npm (install|i) |npm_config_|appium (driver|plugin) install|--no-package-lock|package-lock=false' Dockerfile |
    grep -vE '^[0-9]+: *#')"
check "npm ci runs without the install scripts and the peer dependencies" "" \
  "$(grep -nE '^ *(RUN )?npm ci ' Dockerfile | grep -vE -- '--ignore-scripts .*--legacy-peer-deps')"
check "every npm ci is made exactly its lockfile" "$(grep -cE '^ *(RUN )?npm ci ' Dockerfile)" \
  "$(grep -cE '^ *node /tmp/(npm/)?exact-tree.js \$' Dockerfile)"
check "the base images are pinned by digest" "" \
  "$(grep -nE '^FROM ' Dockerfile | grep -vE '^[0-9]+:FROM (scratch|appium) AS ' | grep -vE '@sha256:[0-9a-f]{64} ')"

section "exact-tree.js"
# project <dir> <lock packages json>: a project with that lockfile
project() {
  mkdir -p "$1" && printf '{"name": "p", "lockfileVersion": 3, "packages": %s}\n' "$2" > "$1/package-lock.json"
}
# module <dir> <version>: an installed module
module() {
  mkdir -p "$1" && printf '{"version": "%s"}\n' "$2" > "$1/package.json"
}
dir="${WORK}/extra"
project "$dir" '{"": {}, "node_modules/a": {"version": "1.0.0"}, "node_modules/@s/b": {"version": "2.0.0"},
  "node_modules/l": {"link": true, "resolved": "../l"}, "node_modules/o": {"version": "1.0.0", "optional": true}}'
module "$dir/node_modules/a" 1.0.0
module "$dir/node_modules/a/node_modules/appium" 3.2.0
module "$dir/node_modules/@s/b" 2.0.0
module "$dir/node_modules/@s/c" 1.0.0
module "$dir/node_modules/x" 1.0.0
module "$dir/l" 1.0.0
ln -s ../l "$dir/node_modules/l"
mkdir -p "$dir/node_modules/.bin" "$dir/node_modules/a/node_modules/.bin"
ln -s ../x/cli.js "$dir/node_modules/.bin/x"
ln -s ../a/package.json "$dir/node_modules/.bin/a"
ln -s ../appium/package.json "$dir/node_modules/a/node_modules/.bin/appium"
echo '{}' > "$dir/node_modules/.package-lock.json"
output="$(node files/npm/exact-tree.js "$dir" 2>&1)"
check "the modules the lockfile does not have are removed, also below another module" "0|" \
  "$?|$(cd "$dir/node_modules" && find . -name package.json -not -path './a/package.json' -not -path './@s/b/package.json' |
    sed -E 's|^\./||; s|/package.json$||' | sort | xargs)"
check_contains "the removed modules are logged" "removed 3 modules the lockfile does not have" "$output"
check "the bin links of the removed modules are removed" "a" \
  "$(cd "$dir/node_modules" && find .bin a/node_modules/.bin -mindepth 1 | sed 's|.*/||' | xargs)"
check "the links of the lockfile, its modules and a missing optional one stay" "l 2.0.0" \
  "$(readlink "$dir/node_modules/l" | sed 's|^\.\./||') $(jq -r .version "$dir/node_modules/@s/b/package.json")"
check "the npm record of node_modules is removed" "no" "$(test -e "$dir/node_modules/.package-lock.json" && echo yes || echo no)"

dir="${WORK}/bundle"
project "$dir" '{"": {}, "node_modules/d": {"version": "1.0.0"},
  "node_modules/d/node_modules/@img/bin-linux": {"version": "1.0.0", "inBundle": true, "optional": true},
  "node_modules/d/node_modules/s/node_modules/semver": {"inBundle": true, "optional": true},
  "node_modules/d/node_modules/s": {"version": "1.0.0", "inBundle": true}, "node_modules/e": {"version": "1.0.0"}}'
module "$dir/node_modules/d" 1.0.0
module "$dir/node_modules/d/node_modules/s" 1.0.0
mkdir -p "$dir/node_modules/d/node_modules/@img/bin-linux" "$dir/node_modules/d/node_modules/s/node_modules/semver" \
  "$dir/node_modules/e"
output="$(node files/npm/exact-tree.js "$dir" 2>&1)"
status=$?
bundled="$dir/node_modules/d/node_modules"
check "the empty folders of the optional modules a bundle does not have are removed" "1 no no yes" \
  "${status} $([[ -e "$bundled/@img/bin-linux" ]] && echo yes || echo no) $([[ -e "$bundled/s/node_modules/semver" ]] &&
    echo yes || echo no) $([[ -e "$bundled/s/package.json" ]] && echo yes || echo no)"
check_contains "a folder without package.json of a module that is not an optional bundled one fails" \
  "node_modules/e: no package.json" "$output"

dir="${WORK}/version"
project "$dir" '{"": {}, "node_modules/a": {"version": "1.0.0"}}'
module "$dir/node_modules/a" 1.0.1
output="$(node files/npm/exact-tree.js "$dir" 2>&1)"
check "another version fails" "1" "$?"
check_contains "another version is named" "node_modules/a: 1.0.1 is installed, the lockfile has 1.0.0" "$output"

dir="${WORK}/missing"
project "$dir" '{"": {}, "node_modules/a": {"version": "1.0.0"}, "node_modules/b": {"version": "1.0.0", "dev": true}}'
module "$dir/node_modules/a" 1.0.0
output="$(node files/npm/exact-tree.js "$dir" 2>&1)"
check "a missing module fails" "1" "$?"
check_contains "a missing module is named" "node_modules/b: missing" "$output"

dir="${WORK}/link"
project "$dir" '{"": {}, "node_modules/a": {"version": "1.0.0"}}'
module "$dir/a" 1.0.0
mkdir -p "$dir/node_modules" && ln -s ../a "$dir/node_modules/a"
output="$(node files/npm/exact-tree.js "$dir" 2>&1)"
check "a link instead of a module fails" "1" "$?"
check_contains "a link instead of a module is named" "node_modules/a: a link and a package of the lockfile differ" "$output"

finish
