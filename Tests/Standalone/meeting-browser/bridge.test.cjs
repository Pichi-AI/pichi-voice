'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const vm = require('node:vm');

const root = join(__dirname, '../../../tools/meeting-browser');
const load = name => readFileSync(join(root, name), 'utf8');
const manifest = JSON.parse(load('manifest.json'));
const scripts = new Map(['worker.js', 'routing.js', 'sensors.js', 'content.js']
    .map(name => [name, new vm.Script(load(name), { filename: name })]));
const extension = 'a'.repeat(32);
const meet = 'https://meet.google.com/abc-defg-hij?private=synthetic#local';
const session = n => '12345678-1234-4000-8000-' + String(n).padStart(12, '0');
const sender = { url: meet, id: extension, documentLifecycle: 'active', frameId: 0, tab: { id: 321, incognito: false } };
const empty = { phase: 'unknown', mute: 'unknown', sharing: 'unknown', participants: null, activeSpeakers: null };
const call = { ...empty, phase: 'connected', mute: 'muted', participants: 2, activeSpeakers: 1 };
const packet = (sequence, data = call, token = session(1)) => ({ provider: 'google-meet', session: token, sequence, ...data });

function clock() {
    let now = 0, handle = 0;
    const timers = new Map();
    return {
        setTimeout(callback, delay) {
            timers.set(++handle, { callback, due: now + delay });
            return handle;
        },
        clearTimeout(id) { timers.delete(id); },
        advance(ms) {
            const end = now + ms;
            for (let i = 0; i < 500; i++) {
                const first = [...timers].sort((a, b) => a[1].due - b[1].due)[0];
                if (!first || first[1].due > end) { now = end; return; }
                timers.delete(first[0]);
                now = first[1].due;
                first[1].callback();
            }
            assert.fail('unbounded timer loop');
        },
        pending: () => timers.size
    };
}

function context(t, globals) {
    const attempts = [];
    function network() { attempts.push('network'); }
    t.after(() => assert.deepEqual(attempts, []));
    return vm.createContext({
        URL, fetch: network, XMLHttpRequest: network, WebSocket: network, EventSource: network,
        navigator: { sendBeacon: network }, ...globals
    });
}

function channel() {
    const listeners = [];
    return {
        addListener(fn) { listeners.push(fn); },
        fire(...args) { for (const listener of listeners) listener(...args); }
    };
}

function worker(t) {
    const time = clock(), ports = [], sent = [], hosts = [];
    const runtime = {
        id: extension,
        onMessage: channel(),
        connectNative(name) {
            hosts.push(name);
            const port = {
                onMessage: channel(), onDisconnect: channel(), closed: false,
                postMessage(frame) {
                    if (this.failed) throw Error('host closed');
                    sent.push(structuredClone(frame));
                },
                disconnect() { this.closed = true; this.onDisconnect.fire(); }
            };
            ports.push(port);
            return port;
        }
    };
    const scope = context(t, {
        chrome: { runtime }, ...time,
        importScripts: name => scripts.get(name).runInContext(scope)
    });
    scripts.get(manifest.background.service_worker).runInContext(scope);
    return {
        ports, hosts, sent, time, routes: scope.PichiMeetingRoutes,
        deliver(message, from = sender) { runtime.onMessage.fire(message, from); }
    };
}

// Separate worlds connected only through serialized runtime messages. Sensor fixtures are
// deterministic except in the integration test, which runs the production DOM reader too.
function tab(t, { href = meet, incognito = false, frame = false, snapshot = call, realDOM = false } = {}) {
    const host = worker(t), time = clock(), messages = [], events = {}, scans = [];
    let id = 0, observer, active = false, options;
    const observed = new Set();
    const location = new URL(href);
    const listen = target => (name, handler) => { (events[target + name] ??= []).push(handler); };
    const document = { addEventListener: listen('document'), querySelectorAll: () => [] };
    const window = { addEventListener: listen('window'), navigation: { addEventListener: listen('window') } };
    window.top = frame ? {} : window;
    const scope = context(t, {
        window, document, location, addEventListener: window.addEventListener, ...time,
        crypto: { randomUUID: () => session(++id) },
        MutationObserver: class {
            constructor(fn) { observer = fn; }
            observe(target, config) { observed.add(target); active = observed.has(document); options = config; }
            disconnect() { observed.clear(); active = false; }
        },
        chrome: {
            extension: { inIncognitoContext: incognito },
            runtime: { sendMessage(message) {
                const copy = structuredClone(message);
                messages.push(copy);
                host.deliver(copy, { ...sender, url: location.href });
                return Promise.resolve();
            } }
        }
    });
    const api = {
        host, time, messages, location, document, scans, snapshot, observed,
        observing: () => active, options: () => options,
        mutate(...changes) { if (active) observer(changes.length ? changes : [{ type: 'childList' }]); },
        fire(name, event = {}) {
            const target = ['freeze', 'resume', 'visibilitychange'].includes(name) ? 'document' : 'window';
            for (const action of events[target + name] || []) action({ type: name, ...event });
        }
    };
    for (const name of manifest.content_scripts[0].js) {
        if (name === 'sensors.js' && !realDOM) {
            scope.PichiMeetingSensors = { inspect(page, provider) {
                scans.push({ page, provider });
                return { ...api.snapshot };
            } };
        } else scripts.get(name).runInContext(scope);
    }
    return api;
}

test('manifest limits automatic injection and permissions to the five providers and local bridge', () => {
    assert.equal(manifest.manifest_version, 3);
    assert.deepEqual(manifest.permissions, ['nativeMessaging']);
    assert.equal(manifest.incognito, 'not_allowed');
    for (const field of ['host_permissions', 'optional_host_permissions', 'optional_permissions', 'externally_connectable']) {
        assert.deepEqual(manifest[field] ?? [], []);
    }
    assert.equal(manifest.content_scripts.length, 1);
    const [script] = manifest.content_scripts;
    assert.equal(script.all_frames, false);
    assert.equal(script.world ?? 'ISOLATED', 'ISOLATED');
    assert.equal(script.run_at, 'document_idle');
    assert.deepEqual(script.js, ['routing.js', 'sensors.js', 'content.js']);
    assert.deepEqual([...script.matches].sort(), [
        'https://meet.google.com/*', 'https://telemost.yandex.ru/*', 'https://telemost.yandex.com/*',
        'https://*.ktalk.ru/*', 'https://teams.microsoft.com/*', 'https://teams.live.com/*', 'https://*.zoom.us/*'
    ].sort());
});

test('five supported providers route from the sender URL, without exposing page or tab identity', t => {
    for (const [provider, href] of [
        ['google-meet', meet], ['yandex-telemost', 'https://telemost.yandex.ru/j/123456'],
        ['yandex-telemost', 'https://telemost.yandex.com/j/a-b_c/'], ['kontur-talk', 'https://sample.ktalk.ru/team-room'],
        ['kontur-talk', 'https://ktalk.ru/room'], ['microsoft-teams', 'https://teams.microsoft.com/v2/'],
        ['microsoft-teams', 'https://teams.live.com/meet/12345'], ['microsoft-teams', 'https://teams.microsoft.com/l/meetup-join/synthetic/0'],
        ['zoom', 'https://app.zoom.us/wc/123456/join'], ['zoom', 'https://zoom.us/wc/join/123456']
    ]) {
        const page = tab(t, { href });
        assert.deepEqual(page.scans, [{ page: page.document, provider }]);
        assert.deepEqual(page.messages, [{ ...packet(1), provider }]);
        assert.deepEqual(page.host.sent, [{ version: 1, ...packet(1), provider }]);
        assert.deepEqual(page.host.hosts, ['ai.pichi.voice.meetings']);
    }
});

test('nonmeeting pages, alternate schemes, malformed URLs and settings do not route', t => {
    const { routes } = worker(t);
    for (const url of [
        'nonsense', 'http://meet.google.com/abc-defg-hij', 'https://meet.google.com:8080/abc-defg-hij',
        'https://synthetic@meet.google.com/abc-defg-hij', 'https://meet.google.com.invalid/abc-defg-hij',
        'https://example.invalid/', 'https://meet.google.com/', 'https://meet.google.com/settings',
        'https://telemost.yandex.ru/', 'https://telemost.yandex.ru/j/', 'https://telemost.yandex.ru/j/1/settings',
        'https://admin.ktalk.ru/example', 'https://ktalk.ru/test-webrtc', 'https://ktalk.ru/settings',
        'https://two.levels.ktalk.ru/meeting', 'https://teams.live.com/settings', 'https://teams.microsoft.com/chat',
        'https://zoom.us/j/123456', 'https://zoom.us/wc/12345/settings', 'https://zoom.us/wc/join/room'
    ]) assert.equal(routes.provider(url), null, url);
    const page = tab(t, { href: 'https://meet.google.com/settings' });
    page.mutate();
    page.time.advance(5000);
    assert.deepEqual(page.scans, []);
    assert.deepEqual(page.messages, []);
});

test('frames and private tabs cannot start observation or deliver events through the worker', t => {
    for (const condition of [{ frame: true }, { incognito: true }]) {
        const page = tab(t, condition);
        page.fire('resume');
        page.fire('pageshow', { persisted: true });
        assert.equal(page.observing(), false);
        assert.equal(page.time.pending(), 0);
        assert.deepEqual(page.scans, []);
        assert.deepEqual(page.messages, []);
    }
    const host = worker(t);
    host.deliver(packet(1), null);
    for (const invalid of [
        { frameId: 1 }, { id: 'other' }, { tab: { id: 1, incognito: true } }, { tab: null },
        { tab: { id: -1, incognito: false } }, { tab: { id: 0 } }, { documentLifecycle: 'prerender' },
        { documentLifecycle: 'cached' }, { url: 'https://meet.google.com/settings' },
        { url: 'https://telemost.yandex.ru/j/1' }
    ]) host.deliver(packet(1), { ...sender, ...invalid });
    assert.deepEqual(host.ports, []);
});

test('native envelope rejects unrecognized keys, invalid sessions, counters, states and impossible lifecycle data', t => {
    const host = worker(t);
    for (const invalid of [null, 'text', [], {}, { ...packet(1), provider: 'other' }]) host.deliver(invalid);
    for (const key of Object.keys(packet(1))) {
        const missing = packet(1);
        delete missing[key];
        host.deliver(missing);
    }
    for (const delta of [
        { tabId: 1 }, { url: meet }, { name: 'Synthetic' }, { version: 1 }, { session: 'not-a-uuid' },
        { session: session(1).replace('-4000-', '-3000-') }, { session: session(1).replace('-8000-', '-7000-') },
        { sequence: 0 }, { sequence: -1 }, { sequence: 1.5 }, { sequence: 2 ** 53 }, { sequence: '1' },
        { participants: 0 }, { participants: 100001 }, { participants: 1.1 }, { participants: true },
        { activeSpeakers: -1 }, { activeSpeakers: 65 }, { activeSpeakers: '1' }, { activeSpeakers: Infinity },
        { phase: 'ringing' }, { mute: 'on' }, { sharing: 'screen' },
        { phase: 'lobby' }, { phase: 'unknown' }, { phase: 'ended' }
    ]) host.deliver({ ...packet(1), ...delta });
    assert.deepEqual(host.ports, []);
    for (const [i, data] of [
        { ...call, participants: 1, activeSpeakers: 0, sharing: 'inactive' },
        { ...call, participants: 100000, activeSpeakers: 64, sharing: 'active' },
        empty, { ...empty, phase: 'ended' }, { ...empty, phase: 'lobby' }
    ].entries()) {
        host.deliver(packet(i + 1, data));
        assert.deepEqual(host.sent.at(-1), { version: 1, ...packet(i + 1, data) });
    }
});

test('bursts have a leading deadline, suppress identical snapshots and send full counter changes', t => {
    const page = tab(t, { snapshot: empty });
    const options = page.options();
    for (const key of ['childList', 'subtree', 'characterData', 'attributes']) assert.equal(options[key], true);
    for (const key of ['aria-label', 'aria-disabled', 'disabled', 'aria-hidden', 'hidden', 'inert', 'title', 'role', 'class', 'style', 'id', 'data-tid', 'data-is-muted', 'aria-expanded']) {
        assert.ok(options.attributeFilter.includes(key));
    }
    assert.deepEqual(page.messages, []);
    page.snapshot = call;
    for (let n = 0; n < 9; n++) {
        page.mutate();
        page.time.advance(9);
    }
    assert.equal(page.scans.length, 1);
    page.time.advance(9);
    assert.equal(page.scans.length, 2);
    page.mutate({ type: 'characterData' });
    page.time.advance(90);
    assert.equal(page.messages.length, 1);
    const changed = { ...call, participants: 3, activeSpeakers: 2 };
    page.snapshot = changed;
    page.mutate({ type: 'attributes', attributeName: 'aria-label' });
    page.time.advance(90);
    assert.deepEqual(page.messages, [packet(1), packet(2, changed)]);
    assert.equal(page.time.pending(), 1);
});

test('heartbeat renews unchanged connected state, gives way to changes and stops on loss', t => {
    const page = tab(t);
    page.time.advance(3999);
    assert.deepEqual(page.messages, [packet(1)]);
    page.time.advance(1);
    assert.deepEqual(page.messages, [packet(1), packet(2)]);
    page.snapshot = { ...call, mute: 'unmuted' };
    page.mutate();
    page.time.advance(90);
    assert.deepEqual(page.messages.at(-1), packet(3, page.snapshot));
    page.snapshot = empty;
    page.fire('visibilitychange');
    page.time.advance(90);
    page.time.advance(10000);
    assert.equal(page.messages.length, 4);
    assert.deepEqual(page.messages.at(-1), packet(4, empty));
    assert.equal(page.time.pending(), 0);
});

test('no DOM monitoring on home and settings, same-document navigation wakes the sensor', t => {
    const page = tab(t, { href: 'https://meet.google.com/' });
    assert.equal(page.observing(), false);
    page.mutate();
    page.time.advance(4000);
    assert.equal(page.scans.length, 0);
    page.location.pathname = '/abc-defg-hij';
    page.fire('currententrychange');
    page.time.advance(90);
    assert.equal(page.observing(), true);
    assert.deepEqual(page.messages, [packet(1)]);
    page.location.pathname = '/settings';
    page.fire('currententrychange');
    page.time.advance(90);
    assert.equal(page.observing(), false);
    assert.equal(page.time.pending(), 0);
});

test('SPA navigation retires the previous session, resets sequence and ignores query-only changes', t => {
    const page = tab(t);
    page.location.search = '?private=changed';
    page.fire('popstate');
    page.time.advance(90);
    assert.deepEqual(page.messages, [packet(1)]);
    page.location.pathname = '/xyz-abcd-xyz';
    page.fire('popstate');
    page.time.advance(90);
    assert.deepEqual(page.messages, [packet(1), packet(2, empty), packet(1, call, session(2))]);
    page.location.pathname = '/settings';
    page.mutate();
    page.time.advance(90);
    assert.deepEqual(page.messages.at(-1), packet(2, empty, session(2)));
    // The unapproved sender URL takes precedence over forwarding a final neutral frame.
    assert.equal(page.host.sent.length, 3);
    assert.equal(page.time.pending(), 0);
});

test('native port is reused, expires after inactivity and recovers after disconnect or failed write', t => {
    const host = worker(t);
    host.deliver(packet(1));
    host.time.advance(14999);
    host.deliver(packet(2));
    host.ports[0].onMessage.fire({ ok: true });
    host.time.advance(14999);
    assert.equal(host.ports.length, 1);
    assert.equal(host.ports[0].closed, false);
    host.time.advance(1);
    assert.equal(host.ports[0].closed, true);
    host.deliver(packet(3));
    host.ports[1].disconnect();
    host.deliver(packet(4));
    host.ports[1].onDisconnect.fire();
    host.ports[2].failed = true;
    host.deliver(packet(5));
    assert.equal(host.ports[2].closed, true);
    host.deliver(packet(6));
    assert.equal(host.ports.length, 4);
    assert.deepEqual(host.sent.map(event => event.sequence), [1, 2, 3, 4, 6]);
});

test('isolated script to native port with actual DOM sensor detects a local mute transition', t => {
    const page = tab(t, { realDOM: true });
    const toolbar = {};
    const button = label => ({
        label,
        getAttribute(key) { return key === 'aria-label' ? this.label : null; },
        matches() { return false; },
        closest(selector) { return selector.includes('[role="toolbar"]') ? toolbar : null; },
        checkVisibility: () => true, getBoundingClientRect: () => ({ width: 20, height: 20 })
    });
    const mic = button('Turn on microphone');
    const controls = [mic, button('Leave call'), button('Participants (3)'), button('Stop presenting')];
    page.document.querySelectorAll = selector => selector.includes('button') ? controls : [];
    page.mutate();
    page.time.advance(90);
    mic.label = 'Turn off microphone';
    page.mutate({ type: 'attributes', attributeName: 'aria-label', target: mic });
    page.time.advance(90);
    const data = { ...call, participants: 3, activeSpeakers: null, sharing: 'active' };
    assert.deepEqual(page.host.sent, [
        { version: 1, ...packet(1, data) },
        { version: 1, ...packet(2, { ...data, mute: 'unmuted' }) }
    ]);
});

test('freeze and pagehide cancel pending work until resume or persisted pageshow', t => {
    for (const [pause, resume] of [['freeze', 'resume'], ['pagehide', 'pageshow']]) {
        const page = tab(t);
        page.mutate();
        page.fire(pause, { persisted: pause === 'pagehide' });
        page.fire(pause, { persisted: pause === 'pagehide' });
        assert.equal(page.observing(), false);
        assert.deepEqual(page.messages, [packet(1), packet(2, empty)]);
        page.fire('visibilitychange');
        page.fire('popstate');
        page.fire('pageshow', { persisted: false });
        page.mutate();
        page.time.advance(10000);
        assert.equal(page.time.pending(), 0);
        assert.equal(page.scans.length, 1);
        page.fire(resume, { persisted: true });
        page.fire('pageshow', { persisted: true });
        assert.equal(page.observing(), true);
        assert.equal(page.scans.length, 2);
        assert.deepEqual(page.messages.at(-1), packet(3));
    }
});

test('resume on a different route cannot retain the suspended room identity', t => {
    const page = tab(t);
    page.fire('freeze');
    page.location.pathname = '/xyz-abcd-xyz';
    page.fire('resume');
    assert.deepEqual(page.messages, [packet(1), packet(2, empty), packet(1, call, session(2))]);
});

test('ending retires the session even if a lobby or an empty page intervenes before reconnect', t => {
    for (const intermediate of [null, empty, { ...empty, phase: 'lobby' }]) {
        const page = tab(t);
        const ended = { ...empty, phase: 'ended' };
        for (const snapshot of [ended, intermediate, call].filter(Boolean)) {
            page.snapshot = snapshot;
            page.mutate();
            page.time.advance(90);
        }
        assert.deepEqual(page.messages, [packet(1), packet(2, ended), packet(1, call, session(2))]);
    }
});

test('ignore unrelated animation but detect a newly visible nested toolbar in the same batch', t => {
    for (const attributeName of ['class', 'style']) {
        const page = tab(t, { snapshot: empty });
        const target = { matches: () => false, closest: () => null, querySelector: () => null };
        const mutation = { type: 'attributes', attributeName, target };
        page.mutate(mutation);
        page.time.advance(100);
        assert.equal(page.scans.length, 1);
        page.snapshot = call;
        const wrapper = { ...target, querySelector: selector => selector.includes('button') ? {} : null };
        page.mutate(mutation, { ...mutation, target: wrapper });
        page.time.advance(90);
        assert.deepEqual(page.messages, [packet(1)]);
    }
});

test('an intermediate DOM teardown does not swallow explicit call end', t => {
    const page = tab(t);
    const ended = { ...empty, phase: 'ended' };
    for (const snapshot of [empty, ended, ended]) {
        page.snapshot = snapshot;
        page.mutate();
        page.time.advance(90);
    }
    assert.deepEqual(page.messages, [packet(1), packet(2, empty), packet(3, ended)]);
    assert.equal(page.time.pending(), 0);
});

test('Telemost watches one open meeting root, follows replacement and rejects two stages', t => {
    const page = tab(t, { href: 'https://telemost.yandex.ru/j/fixture', snapshot: empty });
    const host = { shadowRoot: {} }, next = { shadowRoot: {} };
    let hosts = [host];
    page.document.querySelectorAll = selector => selector === '.yamb-windowed-meeting > div > div > div' ? hosts : [];
    page.snapshot = call;
    page.mutate();
    page.time.advance(90);
    assert.equal(page.scans.at(-1).page, host.shadowRoot);
    assert.equal(page.observed.has(host.shadowRoot), true);
    assert.equal(page.observed.has(page.document), true);
    hosts = [next];
    page.snapshot = { ...call, mute: 'unmuted' };
    page.mutate();
    page.time.advance(90);
    assert.equal(page.scans.at(-1).page, next.shadowRoot);
    assert.equal(page.observed.has(host.shadowRoot), false);
    assert.equal(page.host.sent.at(-1).mute, 'unmuted');
    hosts = [host, next];
    page.mutate();
    page.time.advance(90);
    assert.equal(page.host.sent.at(-1).phase, 'unknown');
    assert.equal(page.observed.size, 1);
    page.fire('freeze');
    assert.equal(page.observed.size, 0);
});
