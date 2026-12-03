#!/bin/bash
# shellcheck disable=SC2034
# The settings and the checks of the project for tests/lint.sh (CONVENTIONS.md): appium.

scripts=(scripts/*.sh tests/fixtures/fake-adb files/entrypoint.sh files/healthcheck files/config/*.sh files/module/*.sh
  files/util/*.sh files/util/xcrun tests/*.sh)
generated=(files/patch)

# project_checks: the versions of the image in the README, the JavaScript of the tests and the Appium patch
project_checks() {
  section "image contents"
  # the versions of the Dockerfile and of the npm manifests are listed in the README (Image contents)
  versions=("$(sed -n -E 's/^FROM (appium\/appium:v[^ @]+)@sha256:[0-9a-f]{64} AS base$/\1/p' Dockerfile)")
  for module in appium:appium-uiautomator2-driver appium:appium-xcuitest-driver appium:appium-ios-remotexpc \
    images:@appium/images-plugin images:sharp; do
    versions+=("$(jq -r --arg m "${module#*:}" '.devDependencies[$m] // .dependencies[$m] // empty' "files/npm/${module%%:*}/package.json")")
  done
  versions+=("$(jq -r '.dependencies["playwright-core"] // empty' files/playwright/package.json)")
  for version in "${versions[@]}"; do
    if [[ -n "$version" ]] && grep -qF "$version" README.md; then
      pass "README lists ${version}"
    else
      fail "README lists the versions of the Dockerfile and files/npm" "'${version}' is missing in README.md" "update the Image contents of README.md"
    fi
  done
  # the Appium version of the base image is the only one mentioned
  base_image="$(sed -n -E 's/^FROM ([^ @]+)(@[^ ]+)? AS base$/\1/p' Dockerfile)"
  appium_version="$(sed -n -E 's/^FROM appium\/appium:v([0-9.]+)-[^ ]* AS base$/\1/p' Dockerfile)"
  docs=(README.md scripts/*.sh tests/*.sh tests/patch/*.mjs Makefile)
  check "README and the scripts mention only the base image ${base_image}" "" \
    "$(grep -noE 'appium/appium:v[0-9][^ `)]*' "${docs[@]}" | grep -vF ":${base_image}")"
  check "README and the scripts mention only Appium ${appium_version}" "" \
    "$(grep -noE '(Appium |appium@)[0-9]+\.[0-9]+\.[0-9]+' "${docs[@]}" | grep -vE "(Appium |appium@)${appium_version//./\\.}$")"
  check "README and the scripts mention only the patch diff of Appium ${appium_version}" "" \
    "$(grep -noE 'appium-[0-9]+_[0-9]+_[0-9]+\.diff' "${docs[@]}" | grep -vF "appium-${appium_version//./_}.diff")"

  section "javascript"
  for script in files/util/mjpeg-relay.js tests/image_checks.js tests/fixtures/*.js tests/patch/*.mjs files/playwright/lib/*.js \
    files/npm/exact-tree.js; do
    run_check "node --check ${script}" node --check "$script"
  done

  section "patch"
  # the .diff is the reviewable source of the patched build/lib/*.js files, both are kept in the repo
  # shellcheck disable=SC2016
  run_check "node --check of the patched js files" bash -c \
    'find files/patch/node_modules files/patch/build -name "*.js" -type f | while read -r f; do node --check "$f" || exit 1; done'
  # the diff of the Appium version of the base image is the only one
  diff_file="files/patch/appium-${appium_version//./_}.diff"
  check "the patch diff is the one of Appium ${appium_version} of the base image" "$diff_file" "$(ls files/patch/appium-*.diff)"
  run_check "the patch diff is well-formed" git apply --stat "$diff_file"
  # the code the patch adds (its built js files keep the comments of the Appium sources, which may have other characters)
  check "no non-ASCII characters in the code of the patch" "" \
    "$(LC_ALL=C grep -n '^+.*[^[:print:][:space:]]' "$diff_file")"
}
