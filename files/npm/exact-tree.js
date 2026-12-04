'use strict';
// Makes the node_modules of a project exactly its package-lock.json after `npm ci` of the image build. npm ci installs
// the whole npm-shrinkwrap.json and the bundled dependencies of a package, also the modules the lockfile left out (the
// bundled copies of the modules the image overrides, see scripts/npm-locks.sh): those are removed. A module of another
// version than its lockfile entry, or a missing one that is not optional, fails the build.
//
// Usage: node exact-tree.js <project dir>

const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(process.argv[2] || '.');
const lock = JSON.parse(fs.readFileSync(path.join(root, 'package-lock.json'), 'utf8'));
const errors = [];
const removed = [];

// walk <dir> <location>: the modules of <dir>/node_modules, <location> is the lockfile path of <dir>
function walk(dir, location) {
  const modules = path.join(dir, 'node_modules');
  if (!fs.existsSync(modules)) {
    return;
  }
  for (const name of fs.readdirSync(modules)) {
    if (name.startsWith('.')) {
      continue;
    }
    const names = name.startsWith('@') ?
      fs.readdirSync(path.join(modules, name)).map((sub) => `${name}/${sub}`) :
      [name];
    for (const pkg of names) {
      const pkgLocation = `${location ? `${location}/` : ''}node_modules/${pkg}`;
      const pkgDir = path.join(modules, pkg);
      const entry = lock.packages[pkgLocation];
      if (!entry) {
        fs.rmSync(pkgDir, {recursive: true, force: true});
        removed.push(pkgLocation);
        continue;
      }
      if (fs.lstatSync(pkgDir).isSymbolicLink() || entry.link) {
        if (!entry.link || !fs.lstatSync(pkgDir).isSymbolicLink()) {
          errors.push(`${pkgLocation}: a link and a package of the lockfile differ`);
        }
        continue;
      }
      const {version} = JSON.parse(fs.readFileSync(path.join(pkgDir, 'package.json'), 'utf8'));
      if (version !== entry.version) {
        errors.push(`${pkgLocation}: ${version} is installed, the lockfile has ${entry.version}`);
      }
      walk(pkgDir, pkgLocation);
    }
  }
  // the bin links of the removed modules
  const bin = path.join(modules, '.bin');
  for (const name of fs.existsSync(bin) ? fs.readdirSync(bin) : []) {
    if (!fs.existsSync(path.join(bin, name))) {
      fs.rmSync(path.join(bin, name), {force: true});
    }
  }
}

walk(root, '');
// the optional modules of other platforms (e.g. the prebuilt sharp binaries) are not installed
for (const [location, entry] of Object.entries(lock.packages)) {
  if (location.startsWith('node_modules/') && !entry.optional && !entry.devOptional &&
      !fs.existsSync(path.join(root, location))) {
    errors.push(`${location}: missing`);
  }
}
// npm trusts its record of node_modules, which does not know the removed modules
fs.rmSync(path.join(root, 'node_modules', '.package-lock.json'), {force: true});

if (removed.length) {
  console.log(`removed ${removed.length} modules the lockfile does not have: ${removed.join(', ')}`);
}
if (errors.length) {
  console.error(`[error] the modules differ from ${path.join(root, 'package-lock.json')}:\n${errors.join('\n')}`);
  process.exit(1);
}
