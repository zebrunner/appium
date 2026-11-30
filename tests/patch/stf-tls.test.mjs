// The TLS of the requests to the STF API (STF_API_URL, mcloud-stf.ts): the pinned key of MCloud (MCLOUD_TLS_PIN), else
// a verified certificate (the CAs of Node.js, MCLOUD_CA_PEM), STF_TLS_INSECURE for these requests only
import {test, describe, before, after, beforeEach} from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createRequire} from 'node:module';
import fs from 'node:fs';
import https from 'node:https';
import path from 'node:path';
import {BASE_DRIVER_DIR, baseDriver, listen, request, startDriverServer, tmpDir, withEnv} from './common.mjs';

const require = createRequire(import.meta.url);
const stf = require(path.join(BASE_DRIVER_DIR, 'build/lib/protocol/mcloud-stf.js'));

// certificate <name>: a self-signed certificate of 127.0.0.1 with a key of its own, {key, cert, pin}
function certificate(name) {
  const dir = tmpDir(`tls-${name}`);
  execFileSync('openssl', ['req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes',
    '-keyout', path.join(dir, 'key.pem'), '-out', path.join(dir, 'cert.pem'), '-days', '1', '-subj', '/CN=127.0.0.1',
    '-addext', 'subjectAltName=IP:127.0.0.1'], {stdio: 'ignore'});
  const cert = fs.readFileSync(path.join(dir, 'cert.pem'), 'utf8');
  const der = Buffer.from(cert.replace(/-----[^-]+-----/g, '').replace(/\s+/g, ''), 'base64');
  return {key: fs.readFileSync(path.join(dir, 'key.pem'), 'utf8'), cert, pin: stf.spkiPin(der)};
}

// listenTls <certificate> [handler]: an https server of 127.0.0.1, {url, requests, close}
async function listenTls({key, cert}, handler) {
  const requests = [];
  const server = https.createServer({key, cert}, (req, res) => {
    let body = '';
    req.on('data', (chunk) => (body += chunk));
    req.on('end', () => {
      requests.push({method: req.method, url: req.url, headers: req.headers, body});
      if (handler) {
        handler(req, res);
        return;
      }
      res.writeHead(200, {'content-type': 'application/json'});
      res.end('{"success": true}');
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return {
    url: `https://127.0.0.1:${server.address().port}`,
    requests,
    close: () => {
      server.closeAllConnections();
      return new Promise((resolve) => server.close(resolve));
    },
  };
}

const TLS_ENV = {MCLOUD_TLS_PIN: undefined, MCLOUD_CA_PEM: undefined, STF_TLS_INSECURE: undefined};
const put = (url) => stf.stfRequest(url, {method: 'PUT', headers: {'Authorization': 'Bearer node-token'}, body: '{}'});

describe('the TLS of the STF API', () => {
  let mcloud;
  let other;
  let mcloudServer;
  let otherServer;
  let plain;

  before(async () => {
    mcloud = certificate('mcloud');
    other = certificate('other');
    mcloudServer = await listenTls(mcloud);
    otherServer = await listenTls(other);
    plain = await listen((req, res) => {
      res.writeHead(200, {'content-type': 'application/json'});
      res.end('{"success": true}');
    });
  });
  after(async () => {
    await mcloudServer.close();
    await otherServer.close();
    await plain.close();
  });
  beforeEach(() => {
    mcloudServer.requests.length = 0;
    otherServer.requests.length = 0;
    plain.requests.length = 0;
  });

  test('the pinned key: the request goes to the server of the key, whatever its chain', async () => {
    const res = await withEnv({...TLS_ENV, MCLOUD_TLS_PIN: mcloud.pin}, () => put(`${mcloudServer.url}/api/v1/x`));
    assert.equal(res.status, 200);
    assert.deepEqual(res.json, {success: true});
    assert.equal(mcloudServer.requests[0]?.headers.authorization, 'Bearer node-token');
  });

  test('the pin takes the sha256// prefix and several pins', async () => {
    const res = await withEnv({...TLS_ENV, MCLOUD_TLS_PIN: `sha256//${other.pin}; sha256//${mcloud.pin}`},
      () => put(`${mcloudServer.url}/api/v1/x`));
    assert.equal(res.status, 200);
  });

  for (const [name, extra] of [
    ['', {}],
    [' with STF_TLS_INSECURE', {STF_TLS_INSECURE: 'true'}],
    [' with its certificate in MCLOUD_CA_PEM', {}],
    [' with NODE_TLS_REJECT_UNAUTHORIZED=0', {NODE_TLS_REJECT_UNAUTHORIZED: '0'}],
  ]) {
    test(`the pinned key: another server gets nothing${name}`, async () => {
      const ca = name.includes('MCLOUD_CA_PEM') ? {MCLOUD_CA_PEM: other.cert} : {};
      await assert.rejects(
        withEnv({...TLS_ENV, MCLOUD_TLS_PIN: mcloud.pin, ...extra, ...ca}, () => put(`${otherServer.url}/api/v1/x`)),
        {name: 'TlsPinError'});
      assert.deepEqual(otherServer.requests, []);
    });
  }

  for (const pin of ['not-a-pin', `${'A'.repeat(43)}=;nope`]) {
    test(`an invalid pin refuses the requests (${pin})`, async () => {
      await assert.rejects(withEnv({...TLS_ENV, MCLOUD_TLS_PIN: pin}, () => put(`${mcloudServer.url}/api/v1/x`)),
        {name: 'TlsPinError'});
      assert.deepEqual(mcloudServer.requests, []);
    });
  }

  test('the pin refuses an http STF_API_URL', async () => {
    await assert.rejects(withEnv({...TLS_ENV, MCLOUD_TLS_PIN: mcloud.pin}, () => put(`${plain.url}/api/v1/x`)),
      {name: 'TlsPinError'});
    assert.deepEqual(plain.requests, []);
  });

  test('without the pin: an http STF_API_URL works as before', async () => {
    const res = await withEnv(TLS_ENV, () => put(`${plain.url}/api/v1/x`));
    assert.equal(res.status, 200);
  });

  test('without the pin: a certificate the CAs do not sign gets nothing', async () => {
    await assert.rejects(withEnv(TLS_ENV, () => put(`${mcloudServer.url}/api/v1/x`)), /self-signed|self signed/);
    assert.deepEqual(mcloudServer.requests, []);
  });

  test('without the pin: MCLOUD_CA_PEM trusts the certificate of MCloud', async () => {
    const res = await withEnv({...TLS_ENV, MCLOUD_CA_PEM: mcloud.cert}, () => put(`${mcloudServer.url}/api/v1/x`));
    assert.equal(res.status, 200);
    await assert.rejects(withEnv({...TLS_ENV, MCLOUD_CA_PEM: mcloud.cert}, () => put(`${otherServer.url}/api/v1/x`)));
    assert.deepEqual(otherServer.requests, []);
  });

  test('without the pin: STF_TLS_INSECURE=true does not verify the certificate', async () => {
    const res = await withEnv({...TLS_ENV, STF_TLS_INSECURE: 'true'}, () => put(`${otherServer.url}/api/v1/x`));
    assert.equal(res.status, 200);
  });

  test('a redirect is not followed', async () => {
    const redirect = await listen((req, res) => {
      res.writeHead(302, {location: `${plain.url}/elsewhere`});
      res.end();
    });
    try {
      const res = await withEnv(TLS_ENV, () => put(`${redirect.url}/api/v1/x`));
      assert.equal(res.status, 302);
      assert.deepEqual(plain.requests, []);
    } finally {
      await redirect.close();
    }
  });

  test('a server that does not answer times out', async () => {
    const silent = await listen(() => undefined);
    try {
      await withEnv(TLS_ENV, () => assert.rejects(stf.stfRequest(`${silent.url}/api/v1/x`, {method: 'PUT', body: '{}'}, 200),
        /did not answer in 200 ms/));
    } finally {
      await silent.close();
    }
  });
});

// the error handler of the patched protocol sends the device update with the TLS of the STF API
class FailingDriver extends baseDriver.BaseDriver {
  async getStatus() {
    throw new Error('Device setup is not yet complete');
  }
}

describe('the device updates of the error handler over TLS', () => {
  let mcloud;
  let other;
  let mcloudServer;
  let server;

  before(async () => {
    mcloud = certificate('mcloud');
    other = certificate('other');
    mcloudServer = await listenTls(mcloud);
    server = await startDriverServer(new FailingDriver({}));
  });
  after(async () => {
    await server.close();
    await mcloudServer.close();
  });
  beforeEach(() => {
    mcloudServer.requests.length = 0;
  });

  const env = (extra) => ({
    ...TLS_ENV,
    STF_API_URL: `${mcloudServer.url}/api/v1`,
    NODE_REGISTRATION_TOKEN: 'mcn1.node-1.secret',
    STF_AUTH_TOKEN: undefined,
    DEVICE_UDID: 'udid-1',
    DEVICE_NAME: 'Pixel 7',
    ...extra,
  });

  test('the node token goes to the pinned key of MCloud', async () => {
    const res = await withEnv(env({MCLOUD_TLS_PIN: mcloud.pin}), () => request(`${server.url}/status`));
    assert.equal(res.status, 500);
    assert.equal(mcloudServer.requests.length, 1, 'one STF call');
    assert.equal(mcloudServer.requests[0].url, '/api/v1/nodes/self/devices/udid-1');
    assert.equal(JSON.parse(mcloudServer.requests[0].body).device.status, 'Unhealthy');
  });

  test('a server of another key gets no node token, the error response is sent', async () => {
    const res = await withEnv(env({MCLOUD_TLS_PIN: other.pin}), () => request(`${server.url}/status`));
    assert.equal(res.status, 500);
    assert.match(res.json.value.message, /^Device setup is not yet complete/);
    assert.deepEqual(mcloudServer.requests, []);
  });
});
