// The in-memory cache of the prepared apps of configureApp (APPLICATIONS_CACHE): the copy a driver prepares from an
// app (e.g. the .app the XCUITest driver unzips into /tmp) is kept for the next sessions of its url and removed when
// it leaves the cache, so the copies of a container stay within APPIUM_APPS_CACHE_MAX_ITEMS
import {test, describe, before, after, beforeEach} from 'node:test';
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import {BASE_DRIVER_DIR, listen, tmpDir} from './common.mjs';

// prepare(urls, env, {fastClock}): configureApp of every url in turn in a new node process (the limits of the cache
// are read when Appium loads, the cache lives in the process), with an onPostProcess that prepares the app as the
// XCUITest driver does: the cached copy when the package has its hash, else a new folder <PREP_DIR>/prep-*/App.app.
// fastClock: the timer of an entry that expires in 1 minute fires at once with the clock moved past it.
// Resolves {results, left}: the path of every session and the copies (App.app) left in PREP_DIR before the process
// ends (its exit removes all the cached copies).
function prepare(urls, env, {fastClock = false} = {}) {
  const code = `
    const fs = require('node:fs');
    const path = require('node:path');
    if (${fastClock}) {
      // APPIUM_APPS_CACHE_MAX_AGE=1: the purge timer of an entry is set to its ttl + 1 ms
      const realSetTimeout = globalThis.setTimeout;
      const realNow = performance.now.bind(performance);
      let skipped = 0;
      performance.now = () => realNow() + skipped;
      globalThis.setTimeout = (fn, ms, ...args) => ms === 60 * 1000 + 1
        ? realSetTimeout(() => { skipped += ms; fn(...args); }, 10)
        : realSetTimeout(fn, ms, ...args);
    }
    const {fs: supportFs} = require(path.join(process.env.APPIUM_HOME, 'node_modules/@appium/support'));
    const {configureApp} = require(${JSON.stringify(path.join(BASE_DRIVER_DIR, 'build/lib/basedriver/helpers.js'))});
    const prepDir = process.env.PREP_DIR;
    const onPostProcess = async ({cachedAppInfo, appPath}) => {
      const cached = cachedAppInfo?.fullPath;
      if (cached && fs.existsSync(cached) && cachedAppInfo.packageHash === (await supportFs.hash(appPath))) {
        return {appPath: cached};
      }
      const app = path.join(fs.mkdtempSync(path.join(prepDir, 'prep-')), 'App.app');
      fs.mkdirSync(app);
      fs.copyFileSync(appPath, path.join(app, 'App'));
      return {appPath: app};
    };
    (async () => {
      const results = [];
      for (const url of ${JSON.stringify(urls)}) {
        results.push(await configureApp(url, {supportedExtensions: ['.app', '.zip'], onPostProcess}));
      }
      // the removal of a copy (rimraf) and the purge timer run in the background
      await new Promise((resolve) => setTimeout(resolve, 500));
      // a removed copy leaves its empty temp folder, as with Appium
      const left = fs.readdirSync(prepDir).map((dir) => path.join(prepDir, dir, 'App.app')).filter(fs.existsSync).sort();
      console.log(JSON.stringify({results, left}));
    })().catch((e) => console.log(JSON.stringify({error: e.message})));`;
  const child = spawn(process.execPath, ['-e', code], {env: {...process.env, ...env}, stdio: ['ignore', 'pipe', 'ignore']});
  let out = '';
  child.stdout.on('data', (chunk) => (out += chunk));
  return new Promise((resolve) => child.on('close', () => {
    try {
      resolve(JSON.parse(out.trim().split('\n').pop()));
    } catch {
      resolve({error: `no result: ${out.slice(-200)}`});
    }
  }));
}

const BUILD_1 = {app: Buffer.alloc(2048, 1), etag: '"build-1"'};
const BUILD_2 = {app: Buffer.alloc(4096, 2), etag: '"build-2"'};

describe('the cache of the prepared apps', () => {
  let remote;
  // build(req): {app, etag} of the object for a request
  let build;
  before(async () => {
    // an object store: a strong ETag and 304 for a request with the ETag of the app (If-None-Match)
    remote = await listen((req, res) => {
      const {app, etag} = build(req);
      if (req.headers['if-none-match'] === etag) {
        res.writeHead(304, {etag});
        res.end();
        return;
      }
      res.writeHead(200, {'content-type': 'application/zip', 'content-length': app.length, etag});
      res.end(app);
    });
  });
  after(() => remote.close());

  let prepDir;
  let appsDir;
  let n = 0;
  let base;
  beforeEach(() => {
    build = () => BUILD_1;
    prepDir = tmpDir('prep');
    appsDir = tmpDir('apps');
    n++;
    base = `${remote.url}/bucket-${n}/App.zip`;
  });
  const env = (extra = {}) => ({
    PREP_DIR: prepDir,
    APPIUM_APPS_DIR: appsDir,
    APPIUM_APPS_CACHE_MAX_ITEMS: '8',
    APPIUM_APPS_CACHE_MAX_AGE: '1440',
    APPIUM_APPS_CACHE_IGNORE_URL_QUERY: '',
    ...extra,
  });
  const signed = (i) => `${base}?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Date=2026010${i}T000000Z&X-Amz-Expires=3600` +
    `&X-Amz-SignedHeaders=host&X-Amz-Signature=${String(i).repeat(64)}`;

  for (const storage of [true, false]) {
    test(`the sessions of new signatures of a signed url reuse one prepared copy (${storage ? 'with' : 'without'} the shared storage)`, async () => {
      const urls = [1, 2, 3, 4, 5].map(signed);
      const {results, left, error} = await prepare(urls, env(storage ? {} : {APPIUM_APPS_DIR: ''}));
      assert.equal(error, undefined);
      assert.equal(left.length, 1, `one copy: ${left}`);
      assert.deepEqual(results, urls.map(() => left[0]));
      const conditional = remote.requests.filter((r) => r.url.startsWith(`/bucket-${n}/`) && r.headers['if-none-match']);
      assert.deepEqual(conditional.map((r) => r.headers['if-none-match']), urls.slice(1).map(() => BUILD_1.etag),
        'every next session asks for a change, nothing is downloaded again');
    });
  }

  test('a new build of a signed url replaces its prepared copy', async () => {
    // the object changed before the second signature
    build = (req) => (req.url.includes('X-Amz-Signature=2') ? BUILD_2 : BUILD_1);
    const {results, left, error} = await prepare([signed(1), signed(2)], env());
    assert.equal(error, undefined);
    assert.notEqual(results[0], results[1], 'the new build is prepared');
    assert.deepEqual(left, [results[1]], 'the copy of the old build is removed');
  });

  test('urls that differ by another query parameter are different apps', async () => {
    const urls = [`${base}?id=1`, `${base}?id=2`];
    const {results, left, error} = await prepare(urls, env());
    assert.equal(error, undefined);
    assert.equal(left.length, 2);
    assert.notEqual(results[0], results[1]);
  });

  test('a url of every session (e.g. a token in the query) keeps at most APPIUM_APPS_CACHE_MAX_ITEMS copies', async () => {
    const urls = [1, 2, 3, 4, 5, 6].map((i) => `${base}?token=${i}`);
    const {results, left, error} = await prepare(urls, env({APPIUM_APPS_CACHE_MAX_ITEMS: '3'}));
    assert.equal(error, undefined);
    assert.deepEqual(left, results.slice(3).sort(), 'the copies of the least recently used apps are removed');
  });

  test('the copy of an app not used for APPIUM_APPS_CACHE_MAX_AGE is removed without a new session of its url', async () => {
    const kept = await prepare([`${base}?token=1`], env({APPIUM_APPS_CACHE_MAX_AGE: '1'}));
    assert.equal(kept.error, undefined);
    assert.equal(kept.left.length, 1, 'kept before it expires');
    fs.rmSync(prepDir, {recursive: true, force: true});
    fs.mkdirSync(prepDir);
    const {left, error} = await prepare([`${base}?token=2`], env({APPIUM_APPS_CACHE_MAX_AGE: '1'}), {fastClock: true});
    assert.equal(error, undefined);
    assert.deepEqual(left, [], 'removed when it expires');
  });

  test('a file of the shared storage is never removed by the cache', async () => {
    // a package the driver uses as it is: the first session caches its download, the next one the file of the storage
    // (304) instead, the session of another url evicts it
    const code = `
      const fs = require('node:fs');
      const {configureApp} = require(${JSON.stringify(path.join(BASE_DRIVER_DIR, 'build/lib/basedriver/helpers.js'))});
      (async () => {
        const results = [];
        for (const url of ${JSON.stringify([signed(1), signed(2), `${base}?token=1`])}) {
          results.push(await configureApp(url, {supportedExtensions: ['.zip']}));
        }
        await new Promise((resolve) => setTimeout(resolve, 500));
        console.log(JSON.stringify(results.map((file) => ({file, exists: fs.existsSync(file)}))));
      })();`;
    const child = spawn(process.execPath, ['-e', code], {
      env: {...process.env, ...env({APPIUM_APPS_CACHE_MAX_ITEMS: '1'})}, stdio: ['ignore', 'pipe', 'ignore'],
    });
    let out = '';
    child.stdout.on('data', (chunk) => (out += chunk));
    await new Promise((resolve) => child.on('close', resolve));
    const [download, stored, other] = JSON.parse(out.trim().split('\n').pop());
    assert.ok(!download.file.startsWith(appsDir) && !download.exists, 'the download is replaced by the stored file');
    assert.ok(stored.file.startsWith(appsDir), `${stored.file} is in the storage`);
    assert.ok(stored.exists, 'the stored file is kept when it leaves the cache');
    assert.ok(other.exists);
  });
});
