// The registration of the patched appium with mcloud-grid over TLS (SELENIUM_PROTOCOL=https,
// build/lib/bootstrap/grid-v3-register.js): the TLS trust of MCloud of the STF API (the pinned key MCLOUD_TLS_PIN, else
// the certificate verified with MCLOUD_CA_PEM), and the hub token of the answer of the hub, which Appium then takes
// instead of the node token and sends in the checks of its registration
import {test, describe, before, after, beforeEach, mock} from 'node:test';
import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import path from 'node:path';
import {BASE_DRIVER_DIR, certificate, listen, listenTls, sleep, withEnv} from './common.mjs';

const require = createRequire(import.meta.url);
const gridRegister = require(path.join(process.env.APPIUM_HOME, 'build/lib/bootstrap/grid-v3-register.js'));
const registerNode = gridRegister.default;
const {registrationFailureHint} = gridRegister;
const logger = require(path.join(process.env.APPIUM_HOME, 'build/lib/logger.js')).log;
const {hubToken, isNodeRequestAuthorized} = require(path.join(BASE_DRIVER_DIR, 'build/lib/express/mcloud-auth.js'));

const CYCLE = 5000;
const NODE_TOKEN = `mcn1.node-1.${'a'.repeat(43)}`;
const HUB_TOKEN = `mch1.${'h'.repeat(43)}`;
const TLS_ENV = {MCLOUD_TLS_PIN: undefined, MCLOUD_CA_PEM: undefined, STF_TLS_INSECURE: undefined, NODE_REGISTRATION_TOKEN: NODE_TOKEN};

// until(condition): waits for the condition up to 5 s
async function until(condition) {
  for (let i = 0; i < 100 && !condition(); i++) {
    await sleep(50);
  }
  assert.ok(condition(), 'timed out');
}

// the hub: registers anything, answers with the hub token (when given) and "registered"
function hubHandler(token) {
  return (req, res) => {
    if (req.url.startsWith('/grid/register')) {
      res.writeHead(200, token === undefined ? {} : {'x-mcloud-hub-token': token});
      res.end('ok');
    } else {
      res.writeHead(200, {'content-type': 'application/json'});
      res.end(JSON.stringify({success: true}));
    }
  };
}

// captureLog(t): the messages of the logger of appium by level
function captureLog(t) {
  const messages = {error: [], warn: [], info: [], debug: []};
  for (const level of Object.keys(messages)) {
    t.mock.method(logger, level, (message) => messages[level].push(message));
  }
  return messages;
}

// register(hub, env): registers a node with the hub (its url), the first registration at once; waits for it to end
async function register(hub, env, log, protocol = 'https') {
  const {port, hostname} = new URL(hub.url);
  mock.timers.enable({apis: ['setInterval']});
  try {
    await withEnv(env, async () => {
      // the end of the registration: its success or its failure
      const ended = () => log.error.concat(log.info, log.debug).some((m) =>
        /successfully registered|is registered with the grid|An attempt to register/.test(m));
      await registerNode(
        {
          capabilities: [{}],
          configuration: {
            hubProtocol: protocol, hubHost: hostname, hubPort: Number(port), register: true, registerCycle: CYCLE,
            custom: {registrationToken: NODE_TOKEN, nodeAuth: 'hub-token-v1'},
          },
        },
        'node',
        4723,
        '/wd/hub',
      );
      await until(ended);
      await sleep(100);
    });
  } finally {
    mock.timers.reset();
  }
}

describe('the registration over TLS', () => {
  let mcloud;
  let other;
  let mcloudHub;
  let otherHub;

  before(async () => {
    mcloud = certificate('mcloud-grid');
    other = certificate('other-grid');
    mcloudHub = await listenTls(mcloud, hubHandler(HUB_TOKEN));
    otherHub = await listenTls(other, hubHandler(HUB_TOKEN));
  });
  after(async () => {
    await mcloudHub.close();
    await otherHub.close();
  });
  beforeEach(() => {
    mcloudHub.requests.length = 0;
    otherHub.requests.length = 0;
    delete globalThis[Symbol.for('zebrunner.mcloud.hubToken')];
  });

  test('the pinned key: the node registers with the server of the key and takes its hub token', async (t) => {
    const log = captureLog(t);
    await register(mcloudHub, {...TLS_ENV, MCLOUD_TLS_PIN: mcloud.pin}, log);

    const registration = mcloudHub.requests.find((r) => r.url === '/grid/register');
    assert.ok(registration, 'registered');
    assert.equal(JSON.parse(registration.body).configuration.custom.registrationToken, NODE_TOKEN);
    assert.equal(hubToken(), HUB_TOKEN);
    assert.ok(log.info.some((m) => m.includes('gave this node its hub token')), log.info.join('\n'));
    assert.ok(!log.info.concat(log.debug, log.warn, log.error).some((m) => m.includes(HUB_TOKEN) || m.includes(NODE_TOKEN)),
      'no token in the log');
    await withEnv({NODE_REGISTRATION_TOKEN: NODE_TOKEN}, () => {
      const request = (headers) => ({socket: {remoteAddress: '10.0.0.9'}, headers});
      assert.equal(isNodeRequestAuthorized(request({'x-mcloud-node-token': NODE_TOKEN})), false, 'no node token any more');
      assert.equal(isNodeRequestAuthorized(request({'x-mcloud-hub-token': HUB_TOKEN})), true);
    });
  });

  for (const [name, extra] of [['', {}], [' with STF_TLS_INSECURE', {STF_TLS_INSECURE: 'true'}],
    [' with NODE_TLS_REJECT_UNAUTHORIZED=0', {NODE_TLS_REJECT_UNAUTHORIZED: '0'}]]) {
    test(`the pinned key: another server gets nothing${name}`, async (t) => {
      const log = captureLog(t);
      await register(otherHub, {...TLS_ENV, MCLOUD_TLS_PIN: mcloud.pin, ...extra}, log);

      assert.deepEqual(otherHub.requests, []);
      assert.equal(hubToken(), undefined);
      assert.match(log.error.join('\n'), /was unsuccessful: The TLS key of MCloud is not the pinned one\. The node registers over TLS with the pinned key of MCloud only/);
    });
  }

  test('an invalid pin refuses the registration', async (t) => {
    const log = captureLog(t);
    await register(mcloudHub, {...TLS_ENV, MCLOUD_TLS_PIN: 'not-a-pin'}, log);

    assert.deepEqual(mcloudHub.requests, []);
    assert.match(log.error.join('\n'), /was unsuccessful: MCLOUD_TLS_PIN must be base64 SHA-256 pins of the TLS key of MCloud\. The node registers over TLS/);
  });

  test('without the pin: the certificate of MCloud of MCLOUD_CA_PEM', async (t) => {
    const log = captureLog(t);
    await register(mcloudHub, {...TLS_ENV, MCLOUD_CA_PEM: mcloud.cert}, log);

    assert.ok(mcloudHub.requests.some((r) => r.url === '/grid/register'), log.error.join('\n'));
    assert.equal(hubToken(), HUB_TOKEN);
  });

  test('without the pin and the certificate: a self-signed certificate is refused', async (t) => {
    const log = captureLog(t);
    await register(mcloudHub, TLS_ENV, log);

    assert.deepEqual(mcloudHub.requests.filter((r) => r.url === '/grid/register'), []);
    assert.match(log.error.join('\n'), /The certificate of MCloud is not trusted: MCLOUD_CA_PEM or MCLOUD_TLS_PIN of mcloud-agent/);
  });
});

describe('the hub token of an http hub', () => {
  beforeEach(() => delete globalThis[Symbol.for('zebrunner.mcloud.hubToken')]);

  test('an earlier hub gives no hub token: the node token of the hub is taken as before', async (t) => {
    const hub = await listen(hubHandler(undefined));
    try {
      const log = captureLog(t);
      await register(hub, {...TLS_ENV, MCLOUD_TLS_PIN: `${'A'.repeat(43)}=`}, log, 'http');

      assert.ok(hub.requests.some((r) => r.url === '/grid/register'), 'an http hub (the WireGuard tunnel) with the pin');
      assert.equal(hubToken(), undefined);
      await withEnv({NODE_REGISTRATION_TOKEN: NODE_TOKEN}, () => {
        assert.equal(isNodeRequestAuthorized({socket: {remoteAddress: '10.0.0.9'}, headers: {'x-mcloud-node-token': NODE_TOKEN}}), true);
      });
    } finally {
      await hub.close();
    }
  });

  test('the hub token of a 503 of a registration the hub goes on with is taken', async (t) => {
    const hub = await listen((req, res) => {
      res.writeHead(503, {'x-mcloud-hub-token': HUB_TOKEN, 'retry-after': '5'});
      res.end('The hub did not register the node within 25s, it registers again later.');
    });
    try {
      const log = captureLog(t);
      await register(hub, TLS_ENV, log, 'http');

      assert.equal(hubToken(), HUB_TOKEN);
      assert.match(log.error.join('\n'), /HTTP 503: The hub did not register the node/);
    } finally {
      await hub.close();
    }
  });

  test('an invalid hub token is ignored', async (t) => {
    const hub = await listen(hubHandler('mch1.short'));
    try {
      const log = captureLog(t);
      await register(hub, TLS_ENV, log, 'http');

      assert.equal(hubToken(), undefined);
      assert.ok(log.warn.some((m) => m.includes('answered the registration with an invalid hub token')), log.warn.join('\n'));
    } finally {
      await hub.close();
    }
  });
});

// checkOfRegistration(t, token): registers a node with a hub that answers the hub token (when given), then the next
// cycle checks the registration; the request of the check
async function checkOfRegistration(t, token) {
  const hub = await listen(hubHandler(token));
  const log = captureLog(t);
  const {port, hostname} = new URL(hub.url);
  const checks = () => hub.requests.filter((r) => r.url.startsWith('/grid/api/proxy'));
  mock.timers.enable({apis: ['setInterval']});
  try {
    await withEnv(TLS_ENV, async () => {
      await registerNode(
        {
          capabilities: [{}],
          configuration: {
            hubProtocol: 'http', hubHost: hostname, hubPort: Number(port), register: true, registerCycle: CYCLE,
            custom: {registrationToken: NODE_TOKEN, nodeAuth: 'hub-token-v1', nodeCheck: 'hub-token-v1'},
          },
        },
        'node',
        4723,
        '/wd/hub',
      );
      await until(() => log.info.concat(log.debug).some((m) => /successfully registered|is registered with the grid/.test(m)));
      await sleep(100);
      mock.timers.tick(CYCLE);
      await until(() => checks().length === 1);
    });
    return checks()[0];
  } finally {
    mock.timers.reset();
    await hub.close();
  }
}

describe('the hub token in the checks of the registration', () => {
  beforeEach(() => delete globalThis[Symbol.for('zebrunner.mcloud.hubToken')]);

  test('the node sends the hub token of the hub in the check: the hub tells only it that the node is registered', async (t) => {
    const check = await checkOfRegistration(t, HUB_TOKEN);

    assert.equal(check.headers['x-mcloud-hub-token'], HUB_TOKEN);
    assert.equal(check.headers['x-mcloud-node-token'], undefined, 'never the node token');
  });

  test('an earlier hub gives no hub token: the check has none', async (t) => {
    const check = await checkOfRegistration(t, undefined);

    assert.equal(check.headers['x-mcloud-hub-token'], undefined);
    assert.equal(check.headers['x-mcloud-node-token'], undefined, 'never the node token');
  });
});

describe('the hints of a refused registration over TLS', () => {
  test('an earlier MCloud without the registration over TLS', () => {
    assert.match(registrationFailureHint('HTTP 404: Not Found', 'http://10.0.0.5:4723/wd/hub', 'https://mcloud.example.com:443'),
      /^MCloud does not take the registration of the nodes over TLS \(an earlier MCloud\): update MCloud on the server/);
    assert.equal(registrationFailureHint('HTTP 404: Not Found', 'http://10.0.0.5:4723/wd/hub', 'http://hub:4446'), '');
  });

  test('the hub refuses a plain registration', () => {
    assert.match(registrationFailureHint('HTTP 403: The hub takes the registrations of the nodes over TLS or the WireGuard tunnel of ' +
      'MCloud only (NODE_LEGACY_REGISTRATION=false of the hub)', 'http://10.0.0.5:4723/wd/hub', 'http://hub:4446'),
    /^Update mcloud-agent of this host/);
  });
});
