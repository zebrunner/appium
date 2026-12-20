"use strict";
var __importDefault = (this && this.__importDefault) || function (mod) {
    return (mod && mod.__esModule) ? mod : { "default": mod };
};
Object.defineProperty(exports, "__esModule", { value: true });
exports.default = registerNode;
exports.registrationFailureReason = registrationFailureReason;
exports.registrationFailureHint = registrationFailureHint;
const support_1 = require("@appium/support");
const axios_1 = __importDefault(require("axios"));
const logger_1 = require("../logger");
// Fork (Zebrunner): the TLS trust of MCloud for the registration (the pinned key of MCLOUD_TLS_PIN, the certificate of
// MCloud) and the hub token the hub answers it with, which Appium takes from the hub instead of the node token
const mcloud_stf_1 = require("@appium/base-driver/build/lib/protocol/mcloud-stf");
const mcloud_auth_1 = require("@appium/base-driver/build/lib/express/mcloud-auth");
/**
 * Selenium **Grid 3** (legacy hub) node integration.
 *
 * Registers this Appium process as a node with a Selenium Grid 3 hub using the classic
 * `/grid/register` endpoint and `/grid/api/proxy` for re-registration checks.
 * This does **not** apply to Selenium Grid 4 (which uses a different topology and APIs).
 *
 * @see https://www.selenium.dev/documentation/legacy/grid_3/
 */
/** REST paths exposed by a Selenium Grid 3 hub. */
const GRID_V3_REGISTER_PATH = '/grid/register';
const GRID_V3_PROXY_API_PATH = '/grid/api/proxy';
/**
 * Registers this server as a node with a **Selenium Grid 3** hub.
 *
 * When `data` is a path to a JSON config file, `addr`, `port`, and `basePath` are required (they define
 * how the hub reaches this Appium server). When `data` is an inline config object, those parameters are
 * optional and only used to fill missing node URL fields in the config.
 *
 * @deprecated Selenium Grid 3 registration is legacy and slated for removal.
 * Use Selenium Grid 4 integration (node relay) instead.
 *
 * @param data - Path to a JSON file or an inline parsed config object
 * @param addr - Bind to this address
 * @param port - Bind to this port
 * @param basePath - Base path for the Appium server (used in the node URL sent to the hub; may be `''`)
 */
async function registerNode(data, addr, port, basePath) {
    if (typeof data === 'string') {
        if (addr === undefined || port === undefined || basePath === undefined) {
            throw logger_1.log.errorWithException('When the first argument is a Selenium Grid 3 node config file path, address, port, and basePath ' +
                'are required (e.g. match your Appium `--address`, `--port`, and base path).');
        }
        if (typeof port !== 'number' || !Number.isFinite(port)) {
            throw logger_1.log.errorWithException('When registering from a node config file path, port must be a finite number.');
        }
    }
    let configHolder;
    if (typeof data === 'string') {
        const configFilePath = data;
        let fileContent;
        try {
            fileContent = await support_1.fs.readFile(data, 'utf-8');
        }
        catch (err) {
            logger_1.log.error(`Unable to load Selenium Grid 3 node configuration file ${configFilePath} to ` +
                `register with the hub: ${err.message}`);
            return;
        }
        try {
            configHolder = JSON.parse(fileContent);
        }
        catch (err) {
            throw logger_1.log.errorWithException(`Syntax error in Selenium Grid 3 node configuration file ${configFilePath}: ` + err.message);
        }
    }
    else {
        configHolder = data;
    }
    postRequest(configHolder, addr, port, basePath);
}
/** Base URL for the Selenium Grid 3 hub (protocol + host + port). */
function hubUri(config) {
    const protocol = config.hubProtocol || 'http';
    return `${protocol}://${config.hubHost}:${config.hubPort}`;
}
// Fork (Zebrunner): the hub (mcloud-grid) refuses a node by an HTTP 500 error page of Jetty with the reason in its
// title; the reason and a hint what to check are logged instead of "Request failed with status code 500"
const REASON_MAX_LENGTH = 400;
// the registration is retried every registerCycle: the same reason is logged as an error once in this time
const REPEATED_FAILURE_LOG_INTERVAL_MS = 10 * 60 * 1000;
// the hub answers a registration after it checked the node: its url (NODE_REACHABILITY_TIMEOUT) and its node token
// with STF
const REGISTRATION_TIMEOUT_MS = 60 * 1000;
// the header of the hub token of the answer of the hub (mcloud-grid NodeHubToken)
const HUB_TOKEN_HEADER = 'x-mcloud-hub-token';
const HTML_ENTITIES = { quot: '"', amp: '&', lt: '<', gt: '>', apos: "'", nbsp: ' ' };
function decodeHtmlEntities(text) {
    return text.replace(/&(#x[0-9a-f]+|#[0-9]+|[a-z]+);/gi, (entity, name) => {
        if (name[0] !== '#') {
            return HTML_ENTITIES[name.toLowerCase()] ?? entity;
        }
        const code = /^#x/i.test(name) ? parseInt(name.slice(2), 16) : parseInt(name.slice(1), 10);
        return code <= 0x10ffff ? String.fromCodePoint(code) : entity;
    });
}
/** @param data - the response body parsed by axios */
function responseBodyText(data) {
    if (Buffer.isBuffer(data)) {
        return data.toString();
    }
    if (data && typeof data === 'object') {
        const message = data.message ?? data.value?.message ?? data.msg;
        return typeof message === 'string' ? message : JSON.stringify(data);
    }
    return data == null ? '' : String(data);
}
/** @param html - an error page, e.g. the one of Jetty: <title>Error 500 {message}</title> */
function htmlErrorText(html) {
    const match = /<title[^>]*>([\s\S]*?)<\/title>/i.exec(html) ?? /<th>\s*MESSAGE:\s*<\/th>\s*<td>([\s\S]*?)<\/td>/i.exec(html);
    const text = match ? match[1] : html.replace(/<(script|style)[^>]*>[\s\S]*?<\/\1>/gi, ' ');
    return text.replace(/<[^>]*>/g, ' ');
}
/**
 * The reason of a failed registration request
 * @param err - the error of axios
 * @param uri - the hub
 * @returns e.g. "HTTP 500: Node http://... is not reachable from the hub (...), so it is not registered. ..."
 */
function registrationFailureReason(err, uri) {
    const response = err?.response;
    if (!response) {
        // a refused connection to a host with several addresses is an AggregateError without a message
        const errors = Array.isArray(err?.errors) ? err.errors : [];
        const message = err?.message || errors.map((e) => e?.message).join(', ') || String(err);
        if (!err?.code) {
            return message;
        }
        return `the hub ${uri} is not reachable: ${message.includes(err.code) ? message : `${err.code} ${message}`}`;
    }
    let text = responseBodyText(response.data);
    if (/<(html|head|title|body)[\s>]/i.test(text)) {
        text = htmlErrorText(text);
    }
    text = decodeHtmlEntities(text)
        .replace(/\s+/g, ' ')
        .trim()
        .replace(/^(HTTP )?Error \d{3}:? /i, '');
    let previous;
    do {
        previous = text;
        text = text.replace(/^[\w.$]+Exception: /, '').replace(/^Error: /, '');
    } while (text !== previous);
    if (text.length > REASON_MAX_LENGTH) {
        text = `${text.slice(0, REASON_MAX_LENGTH - 3)}...`;
    }
    return `HTTP ${response.status}: ${text || response.statusText || 'no reason given'}`;
}
/**
 * What to check for a reason of registrationFailureReason
 * @param reason
 * @param nodeUrl - the url the node registers with
 * @param uri - the hub
 * @returns the hint or an empty string
 */
function registrationFailureHint(reason, nodeUrl, uri = '') {
    // the pinned key of MCloud (mcloud-stf.ts of the base driver)
    if (/MCLOUD_TLS_PIN|not the pinned one|not https, its TLS key/.test(reason)) {
        return ('The node registers over TLS with the pinned key of MCloud only: MCLOUD_TLS_PIN is the pin of the join string of ' +
            'mcloud-agent, a new certificate of MCloud needs a new join of the host');
    }
    if (/certificate|self[- ]signed|CERT_|UNABLE_TO_VERIFY/i.test(reason) && uri.startsWith('https:')) {
        return 'The certificate of MCloud is not trusted: MCLOUD_CA_PEM or MCLOUD_TLS_PIN of mcloud-agent (./zebrunner.sh doctor)';
    }
    if (/^HTTP (403|404|405)\b/.test(reason) && uri.startsWith('https:')) {
        return ('MCloud does not take the registration of the nodes over TLS (an earlier MCloud): update MCloud on the server ' +
            '(README.md#grid-of-the-nodes of mcloud)');
    }
    if (reason.startsWith('the hub ')) {
        return 'Check SELENIUM_HOST and SELENIUM_PORT and the network to the hub';
    }
    if (reason.includes('is not reachable from the hub')) {
        return (`The hub connects back to the node url ${nodeUrl}: STF_PROVIDER_HOST must be an address of this host ` +
            `that the hub can reach (in a LAN the LAN address: the public IP often fails without NAT hairpin); ` +
            `the appium port must be published`);
    }
    // the node token of the host (mcloud-grid NodeAuthentication): verified by STF for the address of the node
    if (/could not verify it|STF_URL and STF_TOKEN of the hub/.test(reason)) {
        return 'The hub verifies the node token with STF: check STF and STF_URL and STF_TOKEN of mcloud-grid';
    }
    if (reason.includes('node token')) {
        return ('NODE_REGISTRATION_TOKEN is the node token of this host: MCLOUD_NODE_TOKEN of mcloud-agent, written by ' +
            './zebrunner.sh join with an invite of ./zebrunner.sh node-invite of mcloud; the token is valid only for the ' +
            `address of the invite, the host of the node url ${nodeUrl} (STF_PROVIDER_HOST)`);
    }
    if (reason.includes('NODE_ALLOWED_NETWORKS')) {
        return 'Add the network of STF_PROVIDER_HOST to NODE_ALLOWED_NETWORKS of mcloud-grid';
    }
    if (reason.includes('over TLS or the WireGuard tunnel of MCloud only')) {
        return 'Update mcloud-agent of this host: it registers the node over TLS (SELENIUM_PROTOCOL=https) or the tunnel';
    }
    return '';
}
/**
 * The options of a request to the hub: the TLS trust of MCloud for an https hub (gridAgent), no proxy of the
 * environment and no redirect (the node token goes to the hub only); throws for an invalid MCLOUD_TLS_PIN
 */
function hubRequest(url) {
    const agent = (0, mcloud_stf_1.gridAgent)(new URL(url));
    return { options: { httpAgent: agent, httpsAgent: agent, proxy: false, maxRedirects: 0 }, agent };
}
/**
 * Keeps the hub token of the answer of the hub to the registration, for the requests of the hub to Appium
 * @param headers - the headers of the answer
 * @param uri - the hub
 */
function takeHubToken(headers, uri) {
    const token = headers?.[HUB_TOKEN_HEADER];
    if (token === undefined) {
        if (!(0, mcloud_auth_1.hubToken)() && process.env.NODE_REGISTRATION_TOKEN) {
            logger_1.log.debug(`[MCLOUD] The hub ${uri} gave no hub token (an earlier mcloud-grid): it sends the node token`);
        }
        return;
    }
    const previous = (0, mcloud_auth_1.hubToken)();
    if (!(0, mcloud_auth_1.setHubToken)(token)) {
        logger_1.log.warn(`[MCLOUD] The hub ${uri} answered the registration with an invalid hub token: it is ignored`);
    }
    else if (previous !== (0, mcloud_auth_1.hubToken)()) {
        logger_1.log.info(`[MCLOUD] The hub ${uri} gave this node ${previous ? 'a new' : 'its'} hub token: Appium takes the requests ` +
            `of the hub with it only, not with the node token`);
    }
}
/** @returns the text ending with a period */
const sentence = (text) => (/[.!?]$/.test(text) ? text : `${text}.`);
const noRegistrationFailures = () => ({ attempts: 0, suppressed: 0, reason: undefined, loggedAt: 0 });
function logRegistrationFailure(failures, uri, reason, hint) {
    const now = Date.now();
    failures.attempts++;
    const repeated = reason === failures.reason;
    if (repeated && now - failures.loggedAt < REPEATED_FAILURE_LOG_INTERVAL_MS) {
        failures.suppressed++;
        logger_1.log.debug(`An attempt to register with the grid ${uri} was unsuccessful again: ${reason}`);
        return;
    }
    const suppressed = failures.suppressed;
    const meanwhile = repeated && suppressed > 0
        ? ` ${suppressed} more attempt${suppressed === 1 ? '' : 's'} failed the same way since the last message.`
        : '';
    logger_1.log.error(`An attempt to register with the grid ${uri} was unsuccessful: ${sentence(reason)}` +
        (hint ? ` ${sentence(hint)}` : '') +
        meanwhile);
    Object.assign(failures, { suppressed: 0, reason, loggedAt: now });
}
/** POST registration payload to the Selenium Grid 3 hub. */
async function registerToGrid(postOptions, configHolder, failures) {
    const hubCfg = configHolder.configuration;
    if (!hubCfg) {
        return;
    }
    const uri = hubUri(hubCfg);
    let agent;
    try {
        const request = hubRequest(postOptions.url);
        agent = request.agent;
        const response = await (0, axios_1.default)({ ...postOptions, ...request.options });
        if (response.status !== 200) {
            throw Object.assign(new Error(`Request failed with code ${response.status}`), { response });
        }
        takeHubToken(response.headers, uri);
        if (failures.attempts > 0) {
            const attempts = failures.attempts;
            logger_1.log.info(`Appium is registered with the grid ${uri} after ${attempts} failed attempt${attempts === 1 ? '' : 's'}`);
        }
        else {
            logger_1.log.debug(`Appium successfully registered with the Selenium Grid 3 hub at ` + uri);
        }
        Object.assign(failures, noRegistrationFailures());
    }
    catch (err) {
        // a 503 of a registration the hub goes on with: the node finds itself registered later and keeps that registration
        if (err?.response?.headers?.[HUB_TOKEN_HEADER] !== undefined) {
            takeHubToken(err.response.headers, uri);
        }
        const reason = registrationFailureReason(err, uri);
        logRegistrationFailure(failures, uri, reason, registrationFailureHint(reason, hubCfg.url, uri));
    }
    finally {
        agent?.destroy();
    }
}
function postRequest(configHolder, addr, port, basePath) {
    // Move Selenium Grid 3 (flat) configuration properties into `configuration`
    if (configHolder != null && typeof configHolder === 'object' && !Object.hasOwn(configHolder, 'configuration')) {
        const configuration = {};
        const holder = configHolder;
        for (const property of Object.keys(holder)) {
            if (property !== 'capabilities') {
                configuration[property] = holder[property];
                delete holder[property];
            }
        }
        holder.configuration = configuration;
    }
    const cfg = configHolder.configuration;
    if (!cfg) {
        return;
    }
    // if the node config does not have the appium/webdriver url, host, and port,
    // automatically add it based on how appium was initialized
    // otherwise, we will take whatever the user setup
    // because we will always set localhost/127.0.0.1. this won't work if your
    // node and hub aren't in the same place
    if (!cfg.url || !cfg.host || !cfg.port) {
        cfg.url = `http://${addr}:${port}${basePath}`;
        cfg.host = addr;
        cfg.port = port;
    }
    // if the node config does not have id automatically add it
    if (!cfg.id) {
        cfg.id = `http://${cfg.host}:${cfg.port}`;
    }
    // the post options; a hub that does not answer must not hold the registration forever
    const regRequest = {
        url: `${hubUri(cfg)}${GRID_V3_REGISTER_PATH}`,
        method: 'POST',
        data: configHolder,
        timeout: REGISTRATION_TIMEOUT_MS,
    };
    if (cfg.register !== true) {
        logger_1.log.debug(`No Selenium Grid 3 hub registration sent (${cfg.register} = false)`);
        return;
    }
    const registerCycleInterval = cfg.registerCycle;
    if (registerCycleInterval === undefined || isNaN(registerCycleInterval) || registerCycleInterval <= 0) {
        logger_1.log.warn(`'registerCycle' is not a valid positive number. ` +
            `No registration request will be sent to the Selenium Grid 3 hub.`);
        return;
    }
    // initiate a new Thread
    let first = true;
    // Fork (Zebrunner): the first registration at once, not after a cycle: Appium takes the requests of the hub with the
    // hub token of its answer only
    // Fork (Zebrunner): a cycle still running (a slow hub) skips the next ones, the registrations do not overlap
    let running = false;
    const failures = noRegistrationFailures();
    logger_1.log.debug(`Starting auto-register thread for Selenium Grid 3. ` + `Will try to register every ${registerCycleInterval} ms.`);
    const registerRetry = async function registerRetry() {
        if (running) {
            logger_1.log.debug(`The previous registration with the grid is still running, this cycle is skipped`);
            return;
        }
        running = true;
        try {
            if (first) {
                first = false;
                await registerToGrid(regRequest, configHolder, failures);
            }
            else if (!(await isAlreadyRegistered(configHolder, failures))) {
                // make the http POST to the Selenium Grid 3 hub for registration
                await registerToGrid(regRequest, configHolder, failures);
            }
        }
        finally {
            running = false;
        }
    };
    setInterval(registerRetry, registerCycleInterval);
    void registerRetry();
}
/** Query the Selenium Grid 3 hub to see if this node id is already registered. */
async function isAlreadyRegistered(configHolder, failures) {
    // check if node is already registered
    const hubCfg = configHolder.configuration;
    if (!hubCfg?.id) {
        return;
    }
    const id = hubCfg.id;
    let agent;
    try {
        const url = `${hubUri(hubCfg)}${GRID_V3_PROXY_API_PATH}`;
        const request = hubRequest(url);
        agent = request.agent;
        // the hub tells a node that sends its hub token in the checks ("nodeCheck") it is registered only with that token
        const token = (0, mcloud_auth_1.hubToken)();
        const { data, status } = await (0, axios_1.default)({
            url,
            params: { id },
            headers: token ? { [HUB_TOKEN_HEADER]: token } : undefined,
            timeout: 10000,
            ...request.options,
        });
        if (status !== 200) {
            throw new Error(`Request failed with code ${status}`);
        }
        if (!data.success) {
            // a refused registration is logged by registerToGrid, once in a while for the same reason
            const log = failures.attempts > 0 ? logger_1.log.debug.bind(logger_1.log) : logger_1.log.warn.bind(logger_1.log);
            log(`[MCLOUD] Node is not registered on the hub, registering again: ${data.msg}`);
        }
        return data.success;
    }
    catch (err) {
        // Fork (Zebrunner): the hub ends the active session of a node that registers again (PROXY_REREGISTRATION), so a
        // slow or unavailable hub keeps the registration; only the explicit answer "not registered" registers the node again
        logger_1.log.warn(`[MCLOUD] Hub down or not responding, registration is kept: ${err.message}`);
        return true;
    }
    finally {
        agent?.destroy();
    }
}
//# sourceMappingURL=grid-v3-register.js.map