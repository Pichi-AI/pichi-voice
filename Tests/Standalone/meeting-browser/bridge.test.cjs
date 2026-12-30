'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const vm = require('node:vm');
const { createHash, webcrypto } = require('node:crypto');
const epoch = 1800000000000;

const root = join(__dirname, '../../../tools/meeting-browser');
const load = name => readFileSync(join(root, name), 'utf8');
const manifest = JSON.parse(load('manifest.json'));
const scripts = new Map(['worker.js', 'routing.js', 'sensors.js', 'content.js']
    .map(name => [name, new vm.Script(load(name), { filename: name })]));
const extension = 'a'.repeat(32);
const meet = 'https://meet.google.com/abc-defg-hij?private=synthetic#local';
const session = n => '12345678-1234-4000-8000-' + String(n).padStart(12, '0');
const sender = { documentId: 'test-document', url: meet, id: extension, documentLifecycle: 'active', frameId: 0, tab: { id: 321, incognito: false } };
const empty = { phase: 'unknown', mute: 'unknown', sharing: 'unknown', participants: null, activeSpeakers: null };
const call = { ...empty, phase: 'connected', mute: 'muted', participants: 2, activeSpeakers: 1 };
const plain = (sequence, data = call, token = session(1)) => ({ provider: 'google-meet', session: token, sequence, ...data });
const packet = (sequence, data = call, token = session(1), elapsed = 0) =>
    ({ ...plain(sequence, data, token), sampledAtMs: epoch + elapsed });
const frame = (message, room = 'abc-defg-hij', pinned = false) => ({
    version: 2, ...message, pinned,
    roomTag: createHash('sha256').update(message.session.toLowerCase() + '\n' + message.provider + '\n' + room).digest('hex')
});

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
        Date: { now: () => epoch + now },
        pending: () => timers.size
    };
}

function context(t, globals) {
    const attempts = [];
    function network() { attempts.push('network'); }
    t.after(() => assert.deepEqual(attempts, []));
    return vm.createContext({
        URL, TextEncoder, AbortController, fetch: network, XMLHttpRequest: network, WebSocket: network, EventSource: network,
        navigator: { sendBeacon: network }, ...globals
    });
}

function channel() {
    const listeners = [];
    return {
        addListener(fn) { listeners.push(fn); },
        fire(...args) { return listeners.map(listener => listener(...args))[0]; }
    };
}

function worker(t, { wall, autoReply = true, digest = (...args) => webcrypto.subtle.digest(...args) } = {}) {
    const time = clock(), ports = [], sent = [], hosts = [], digests = [], calls = [];
    const controls = channel();
    let activeTabs = [{ ...sender.tab, active: true }], delayed, delayedResample, delayedCheck;
    const lifecycle = { onRemoved: channel(), onReplaced: channel(), onUpdated: channel() };
    const chrome = {
        tabs: { ...lifecycle, async query(query) {
            assert.deepEqual(structuredClone(query), { active: true, currentWindow: true });
            return activeTabs;
        }, sendMessage(id, body, target) {
            calls.push({ id, body: structuredClone(body), target: structuredClone(target) });
            if (body.confirmStage && delayedCheck) return delayedCheck;
            if (body.resample && delayedResample) return delayedResample;
            if (delayed) return delayed;
            let result;
            controls.fire(structuredClone(body), { id: extension }, reply => { result = reply; });
            return Promise.resolve(result);
        } }
    };
    const runtime = {
        id: extension,
        getURL: path => 'chrome-extension://' + extension + '/' + path,
        onMessage: channel(),
        connectNative(name) {
            hosts.push(name);
            if (runtime.offline) throw Error('native host unavailable');
            const port = {
                onMessage: channel(), onDisconnect: channel(), closed: false,
                postMessage(frame) {
                    if (this.failed) throw Error('host closed');
                    sent.push(structuredClone(frame));
                    if (autoReply) this.onMessage.fire({ ok: true });
                },
                disconnect() { this.closed = true; this.onDisconnect.fire(); }
            };
            ports.push(port);
            return port;
        }
    };
    const scope = context(t, {
        chrome: { ...chrome, runtime }, ...time, Date: wall || time.Date,
        crypto: { subtle: { digest(...args) {
            const promise = digest(...args);
            digests.push(promise);
            return promise;
        } } },
        importScripts: name => scripts.get(name).runInContext(scope)
    });
    scripts.get(manifest.background.service_worker).runInContext(scope);
    function panel(request, from = { id: extension, url: runtime.getURL('popup.html') }) {
        return new Promise(resolve => {
            const async = runtime.onMessage.fire(request, from, value => resolve(structuredClone(value)));
            if (async !== true) resolve(undefined);
        });
    }
    return {
        ports, hosts, sent, time, controls, calls, digests, lifecycle, routes: scope.PichiMeetingRoutes,
        setOffline(value) { runtime.offline = value; },
        holdConfirmation(value) { delayedCheck = value; },
        holdResample(value) { delayedResample = value; },
        panel, show(tabs) { activeTabs = tabs; }, delay(value) { delayed = value; },
        async click(tab = { ...sender.tab, active: true }) {
            activeTabs = [tab];
            return panel({ select: sent.at(-1)?.session || session(1) });
        },
        async flush() {
            // Allow each Web Crypto completion and the worker VM microtasks it starts to finish.
            for (const digest of digests) {
                await digest.catch(() => {});
                await new Promise(setImmediate);
            }
        },
        deliver(message, from = sender) { runtime.onMessage.fire(message, from); }
    };
}

// Separate worlds connected only through serialized runtime messages. Sensor fixtures are
// deterministic except in the integration test, which runs the production DOM reader too.
function tab(t, { href = meet, incognito = false, frame = false, snapshot = call, realDOM = false, initialURL = false, senderURL = null } = {}) {
    const time = clock(), host = worker(t, { wall: time.Date }), messages = [], events = {}, scans = [];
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
            runtime: { id: extension, onMessage: {
                addListener(callback) {
                    host.controls.addListener((request, source, reply) => callback(request, source, result => {
                        // Resampling returns its observation only to the requesting worker.
                        // Record both directions, without forwarding the reply a second time.
                        if (request.resample && result?.session) messages.push(structuredClone(result));
                        reply(result);
                    }));
                }
            }, sendMessage(message) {
                const copy = structuredClone(message);
                messages.push(copy.navigated || copy);
                const from = { ...sender, url: senderURL ?? (initialURL ? href : location.href), origin: location.origin };
                if (initialURL || copy.navigated) queueMicrotask(() => host.deliver(copy, from));
                else host.deliver(copy, from);
                return Promise.resolve();
            } }
        }
    });
    const api = {
        host, time, messages, location, document, window, scans, snapshot, observed,
        observing: () => active, options: () => options,
        mutate(...changes) { if (active) observer(changes.length ? changes : [{ type: 'childList' }]); },
        fire(name, event = {}) {
            const target = ['freeze', 'resume', 'visibilitychange'].includes(name) ? 'document' : 'window';
            for (const action of events[target + name] || []) action({ type: name, ...event });
        }
    };
    for (const name of manifest.content_scripts[0].js) {
        if (name === 'sensors.js' && !realDOM) {
            scope.PichiMeetingSensors = { isToolbarMicrophone: () => false, inspect(page, provider) {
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
    assert.ok(manifest.action.default_title);
    assert.equal(manifest.name, 'Pichi Voice');
    assert.equal(manifest.action.default_popup, 'popup.html');
    assert.equal(manifest.action.default_title, '__MSG_actionTitle__');
    assert.deepEqual(manifest.action.default_icon, manifest.icons);
    for (const size of [16, 20, 24, 32, 48, 128]) assert.ok(load(manifest.icons[size]).length > 50);
    assert.equal(manifest.key, undefined);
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

test('five supported providers route from the sender URL, without exposing page or tab identity', async t => {
    for (const [provider, href] of [
        ['google-meet', meet], ['yandex-telemost', 'https://telemost.yandex.ru/j/123456'],
        ['yandex-telemost', 'https://telemost.yandex.com/j/a-b_c/'], ['kontur-talk', 'https://sample.ktalk.ru/team-room'],
        ['kontur-talk', 'https://ktalk.ru/room'], ['microsoft-teams', 'https://teams.microsoft.com/v2/'],
        ['microsoft-teams', 'https://teams.live.com/meet/12345'], ['microsoft-teams', 'https://teams.microsoft.com/l/meetup-join/synthetic/0'],
        ['zoom', 'https://app.zoom.us/wc/123456/join'], ['zoom', 'https://zoom.us/wc/join/123456']
    ]) {
        const page = tab(t, { href });
        assert.deepEqual(page.scans, [{ page: page.document, provider }]);
        await settle(page);
        const expected = { ...plain(1), provider };
        if (provider === 'kontur-talk' && href === 'https://sample.ktalk.ru/team-room') {
            const event = { ...packet(1), provider };
            assert.equal(page.host.calls[0].body.confirmStage, event.session);
            assert.deepEqual(page.messages, [event]);
            assert.deepEqual(page.host.sent, [frame(event, 'sample/team-room')]);
        } else if (provider === 'google-meet') {
            assert.deepEqual(page.messages, [packet(1)]);
            assert.deepEqual(page.host.sent, [frame(packet(1))]);
        } else {
            assert.deepEqual(page.messages, [expected]);
            assert.deepEqual(page.host.sent, [{ version: 1, ...expected }]);
        }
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

test('native envelope rejects unrecognized keys, invalid sessions, counters, states and impossible lifecycle data', async t => {
    const host = worker(t);
    for (const invalid of [null, 'text', [], {}, { ...packet(1), provider: 'other' }]) host.deliver(invalid);
    for (const key of Object.keys(packet(1))) {
        const missing = packet(1);
        delete missing[key];
        host.deliver(missing);
    }
    for (const delta of [
        { tabId: 1 }, { url: meet }, { name: 'Synthetic' },
        { roomTag: '0'.repeat(64) }, { pinned: true }, { mute: 'unknown' },
        { sampledAtMs: 0 }, { sampledAtMs: epoch + 0.5 }, { sampledAtMs: epoch + 3600 }, { sampledAtMs: epoch - 3600 }, { version: 1 }, { session: 'not-a-uuid' },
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
        empty, { ...empty, phase: 'lobby' }, { ...empty, phase: 'ended' }
    ].entries()) {
        host.deliver(packet(i + 1, data));
        await host.flush();
        assert.deepEqual(host.sent.at(-1), frame(packet(i + 1, data)));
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
    assert.deepEqual(page.messages, [packet(1, call, session(1), 90), packet(2, changed, session(1), 270)]);
    assert.equal(page.time.pending(), 1);
});

test('heartbeat renews unchanged connected state, gives way to changes and stops on loss', t => {
    const page = tab(t);
    page.time.advance(3999);
    assert.deepEqual(page.messages, [packet(1)]);
    page.time.advance(1);
    assert.deepEqual(page.messages, [packet(1), packet(2, call, session(1), 4000)]);
    page.snapshot = { ...call, mute: 'unmuted' };
    page.mutate();
    page.time.advance(90);
    assert.deepEqual(page.messages.at(-1), packet(3, page.snapshot, session(1), 4090));
    page.snapshot = empty;
    page.fire('visibilitychange');
    page.time.advance(90);
    page.time.advance(10000);
    assert.equal(page.messages.length, 4);
    assert.deepEqual(page.messages.at(-1), packet(4, empty, session(1), 4180));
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
    assert.deepEqual(page.messages, [packet(1, call, session(1), 4090)]);
    page.location.pathname = '/settings';
    page.fire('currententrychange');
    page.time.advance(90);
    assert.equal(page.observing(), false);
    assert.equal(page.time.pending(), 0);
});

test('SPA navigation retires the previous session, resets sequence and ignores query-only changes', async t => {
    const page = tab(t);
    page.location.search = '?private=changed';
    page.fire('popstate');
    page.time.advance(90);
    assert.deepEqual(page.messages, [packet(1)]);
    page.location.pathname = '/xyz-abcd-xyz';
    page.fire('popstate');
    page.time.advance(90);
    assert.deepEqual(page.messages, [packet(1), packet(2, empty, session(1), 180), packet(1, call, session(2), 180)]);
    await settle(page);
    assert.deepEqual(page.host.sent, [frame(page.messages[0]), frame(page.messages[1]), frame(page.messages[2], 'xyz-abcd-xyz')]);
    page.location.pathname = '/settings';
    page.mutate();
    page.time.advance(90);
    assert.deepEqual(page.messages.at(-1), packet(2, empty, session(2), 270));
    // The unapproved sender URL takes precedence over forwarding a final neutral frame.
    assert.equal(page.host.sent.length, 3);
    assert.equal(page.time.pending(), 0);
});

test('native port is reused, expires after inactivity and recovers after disconnect or failed write', t => {
    const host = worker(t);
    const send = n => host.deliver({ ...plain(n), provider: 'kontur-talk' }, { ...sender, url: 'https://ktalk.ru/room' });
    send(1);
    host.time.advance(14999);
    send(2);
    host.ports[0].onMessage.fire({ ok: true });
    host.time.advance(14999);
    assert.equal(host.ports.length, 1);
    assert.equal(host.ports[0].closed, false);
    host.time.advance(1);
    assert.equal(host.ports[0].closed, true);
    send(3);
    host.ports[1].disconnect();
    send(4);
    host.ports[1].onDisconnect.fire();
    host.ports[2].failed = true;
    send(5);
    assert.equal(host.ports[2].closed, true);
    send(6);
    assert.equal(host.ports.length, 4);
    assert.deepEqual(host.sent.map(event => event.sequence), [1, 2, 3, 4, 6]);
});

test('isolated script to native port with actual DOM sensor detects a local mute transition', async t => {
    const page = tab(t, { realDOM: true });
    const toolbar = {};
    const button = label => ({
        label,
        getAttribute(key) { return key === 'aria-label' ? this.label : null; },
        matches(selector) { return selector.includes('button'); },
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
    await page.host.flush();
    assert.deepEqual(page.host.sent, [
        frame(packet(1, data, session(1), 90)),
        frame(packet(2, { ...data, mute: 'unmuted' }, session(1), 90))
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
        assert.deepEqual(page.messages.at(-1), packet(3, call, session(1), 10000));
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
        assert.deepEqual(page.messages, [packet(1), packet(2, ended, session(1), 90),
            packet(1, call, session(2), intermediate ? 270 : 180)]);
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
        assert.deepEqual(page.messages, [packet(1, call, session(1), 190)]);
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
    assert.deepEqual(page.messages, [packet(1), packet(2, empty, session(1), 90), packet(3, ended, session(1), 180)]);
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

test('v2 binds exact room forms to the session without query strings, fragments or native identifiers', async t => {
    for (const [href, provider, code] of [
        ['https://meet.google.com/ABC-DEFG-HIJ/?local=1#fragment', 'google-meet', 'abc-defg-hij'],
        ['https://telemost.yandex.ru/j/00123456/#fragment', 'yandex-telemost', '00123456'],
        ['https://Tenant.ktalk.ru/Room.One_3/?other=1#fragment', 'kontur-talk', 'tenant/Room.One_3'],
        ['https://telemost.yandex.com/j/1234567890123456?synthetic=1', 'yandex-telemost', '1234567890123456']
    ]) {
        const host = worker(t);
        const message = { ...packet(1), provider, session: 'ABCDEF01-ABCD-4ADD-8000-123456789ABC' };
        host.deliver(message, { ...sender, url: href });
        host.deliver(message, { ...sender, url: href });
        await host.flush();
        assert.deepEqual(host.sent, [frame(message, code)]);
        assert.equal(host.digests.length, 1);
    }
    for (const code of ['1234567', '12345678901234567', 'abc-defg-hij', 'room_123']) {
        const page = tab(t, { href: 'https://telemost.yandex.ru/j/' + code });
        const data = { ...plain(1), provider: 'yandex-telemost' };
        assert.deepEqual(page.messages, [data]);
        assert.deepEqual(page.host.sent, [{ version: 1, ...data }]);
        await page.host.click();
        assert.deepEqual(page.host.calls, []);
    }
});

test('worker never accepts a downgrade, injected pin or a connected session moved to a different room', async t => {
    const host = worker(t);
    host.deliver(plain(1));
    host.deliver({ ...packet(1), provider: 'zoom' }, { ...sender, url: 'https://zoom.us/wc/join/123456' });
    host.deliver({ ...plain(1), roomTag: '0'.repeat(64) });
    host.deliver({ ...plain(1), pinned: true });
    assert.equal(host.ports.length, 0);
    host.deliver(packet(1));
    host.deliver(packet(2), { ...sender, documentId: 'other' });
    host.deliver(packet(2), { ...sender, url: 'https://meet.google.com/xyz-abcd-xyz' });
    host.deliver(packet(2));
    host.deliver(packet(1));
    await host.flush();
    assert.deepEqual(host.sent, [frame(packet(1)), frame(packet(2))]);
    assert.equal(host.digests.length, 1);
});

test('only the action click on the current document resamples and pins, without a state change', async t => {
    const page = tab(t);
    await page.host.flush();
    for (const fields of [{ active: false }, { incognito: true }, { id: 1001 }]) {
        await page.host.click({ ...sender.tab, active: true, ...fields });
    }
    const reject = () => assert.fail('unexpected page command');
    page.host.controls.fire({ resample: session(1) }, sender, reject);
    page.host.controls.fire({ resample: session(1) }, { id: 'other' }, reject);
    page.host.controls.fire({ resample: session(2) }, { id: extension }, reject);
    page.host.controls.fire({ resample: session(1), pinned: true }, { id: extension }, reject);
    assert.equal(page.host.calls.length, 0);
    assert.equal(page.scans.length, 1);
    page.time.advance(23);
    await page.host.click();
    assert.deepEqual(page.host.calls, [{
        id: sender.tab.id, target: { frameId: 0, documentId: sender.documentId }, body: { canSelect: session(1) }
    }, {
        id: sender.tab.id, target: { frameId: 0, documentId: sender.documentId }, body: { resample: session(1) }
    }]);
    assert.deepEqual(page.messages, [packet(1), packet(2, call, session(1), 23)]);
    assert.deepEqual(page.host.sent, [frame(packet(1)), frame(page.messages[1], 'abc-defg-hij', true)]);
    page.time.advance(4000);
    assert.equal(page.host.sent.at(-1).pinned, true);
    page.time.advance(9);
    await page.host.click();
    assert.equal(page.host.sent.at(-1).sampledAtMs, epoch + 4032);
    page.fire('freeze');
    assert.equal(page.host.sent.at(-1).pinned, false);
    page.fire('resume');
    assert.equal(page.host.sent.at(-1).pinned, false);
});

test('pin is tied to the current room and cannot carry over a navigation or race a pending navigation', async t => {
    for (const before of [true, false]) {
        const page = tab(t);
        await page.host.flush();
        if (before) await page.host.click();
        page.location.pathname = '/xyz-abcd-xyz';
        if (!before) await page.host.click();
        page.fire('currententrychange');
        page.time.advance(90);
        await page.host.flush();
        assert.equal(page.host.sent.filter(event => event.pinned).length, before ? 1 : 0);
        assert.deepEqual(page.host.sent.at(-1), frame(page.messages.at(-1), 'xyz-abcd-xyz'));
    }
});

function micChange(attributeName, options = {}) {
    return {
        type: 'attributes', attributeName,
        target: {
            matches: selector => selector.includes('button'),
            getAttribute: () => options.label || 'Turn off microphone',
            getRootNode: () => options.root,
            closest: selector => {
                if (selector.includes('MicrophoneButton')) return options.remote ? null : {};
                return options.remote && selector.includes('listitem') ? {} : null;
            }
        }
    };
}

for (const [provider, href, audioOn, audioOff] of [
    ['microsoft-teams', 'https://teams.microsoft.com/meet/123456789', 'Mute microphone', 'Unmute mic'],
    ['zoom', 'https://zoom.us/wc/12345678/join', 'Mute my audio (⌘ + M)', 'Unmute']
]) {
    test(provider + ' retains a short local mute in a hidden tab without granting v2 authority', async t => {
        const page = tab(t, { href, realDOM: true });
        const toolbar = {};
        const button = (label, remote = false) => ({
            label, attr: 'aria-label', childNodes: [],
            getAttribute(key) { return key === this.attr ? this.label : null; },
            matches: selector => selector.includes('button'),
            closest: selector => remote && selector.includes('listitem') ? {} :
                selector.includes('[role="toolbar"]') ? toolbar : null,
            checkVisibility: () => true, getBoundingClientRect: () => ({ width: 20, height: 20 })
        });
        const mic = button(audioOn);
        const controls = [button('Leave'), mic, button(audioOff, true)];
        let scans = 0;
        page.document.querySelectorAll = selector => {
            if (!selector.includes('button')) return [];
            scans++;
            return controls;
        };
        page.document.hidden = true;
        page.mutate();
        page.time.advance(90);
        await page.host.flush();
        assert.equal(page.messages.at(-1)?.mute, 'unmuted');
        const attr = (target, attributeName = 'aria-label') => ({ type: 'attributes', target, attributeName });
        const baseline = scans;
        page.mutate(attr(controls[2]), attr(button('Mute (guest)')), attr(button('Turn on camera')));
        assert.equal(scans, baseline, 'roster and irrelevant buttons still use the ordinary timer');
        mic.label = audioOff;
        page.mutate(attr(mic), attr(mic));
        assert.equal(scans, baseline + 1, 'one read for a burst even with a pending timer');
        assert.equal(page.messages.at(-1)?.mute, 'muted');
        mic.label = audioOn;
        mic.attr = 'title';
        page.mutate(attr(mic, 'title'));
        await page.host.flush();
        assert.deepEqual(page.host.sent.map(r => r.mute), ['unmuted', 'muted', 'unmuted']);
        for (const row of page.host.sent) {
            assert.equal(row.provider, provider);
            assert.equal(row.version, 1);
            for (const key of ['roomTag', 'pinned', 'sampledAtMs']) assert.equal(Object.hasOwn(row, key), false);
        }
        const replacement = button('Включить микрофон');
        controls[1] = replacement;
        const bar = { closest: () => null };
        page.mutate({ type: 'childList', target: bar, addedNodes: [replacement] });
        assert.equal(page.messages.at(-1)?.mute, 'muted');
        replacement.attr = '';
        replacement.firstChild = { nodeType: 3, nodeValue: 'Выключить микрофон', parentElement: replacement };
        replacement.childNodes = [replacement.firstChild];
        page.mutate({ type: 'characterData', target: replacement.firstChild });
        assert.equal(page.messages.at(-1)?.mute, 'unmuted');
        const wrapped = button(audioOff);
        const toolbarWrapper = {
            closest: selector => selector.includes('[role="toolbar"]') ? toolbar : null,
            firstElementChild: { firstElementChild: button('Settings'), nextElementSibling: wrapped }
        };
        controls[1] = wrapped;
        const beforeReplacement = scans;
        page.mutate({ type: 'childList', target: bar, addedNodes: [toolbarWrapper] });
        assert.equal(scans, beforeReplacement + 1);
        assert.equal(page.messages.at(-1)?.mute, 'muted');
        wrapped.label = audioOn;
        page.mutate(attr(wrapped));
        assert.equal(page.messages.at(-1)?.mute, 'unmuted');
        const beforeRemote = scans;
        const remote = { ...toolbarWrapper, firstElementChild: controls[2] };
        const deep = { ...toolbarWrapper };
        let child = deep;
        for (let i = 0; i < 32; i++) child = child.firstElementChild = {};
        Object.defineProperty(child, 'firstElementChild', {
            get() { assert.fail('bounded scheduling must not inspect a large subtree'); }
        });
        page.mutate({ type: 'childList', target: bar, addedNodes: [remote, deep] });
        assert.equal(scans, beforeRemote);
        // The two toolbar actions may be mounted at once. Only the current
        // visible one may be reported, even when no timer has fired yet.
        for (const property of ['hidden', 'aria-hidden', 'inert', 'disabled', 'aria-disabled']) {
            const alternate = button(audioOff);
            controls.push(alternate);
            wrapped.checkVisibility = () => false;
            page.mutate(attr(wrapped, property), attr(alternate, property));
            assert.equal(page.messages.at(-1)?.mute, 'muted', property);
            wrapped.checkVisibility = () => true;
            alternate.checkVisibility = () => false;
            page.mutate(attr(alternate, property), attr(wrapped, property));
            assert.equal(page.messages.at(-1)?.mute, 'unmuted', property);
            controls.pop();
        }
        controls.push(button(audioOff));
        page.mutate(attr(controls.at(-1)));
        assert.equal(page.messages.at(-1)?.phase, 'unknown', 'conflicting controls still invalidate the call');
        page.time.advance(100);
        assert.equal(page.messages.at(-1)?.phase, 'unknown');
    });
}

test('a background mic change preempts the pending timer and reads once per mutation batch', async t => {
    for (const attr of ['aria-label', 'title', 'data-is-muted']) {
        const page = tab(t);
        await page.host.flush();
        page.document.hidden = true;
        page.mutate();
        page.time.advance(7);
        page.snapshot = { ...call, mute: 'unmuted' };
        page.mutate(micChange(attr, { remote: true }), micChange(attr, { label: 'Turn on camera' }));
        assert.equal(page.scans.length, 1);
        const before = page.time.Date.now();
        page.mutate({ type: 'childList' }, micChange(attr), micChange(attr));
        assert.equal(page.scans.length, 2);
        assert.equal(page.messages.length, 2);
        assert.equal(page.host.sent.at(-1).sampledAtMs, before);
        assert.equal(page.host.sent.at(-1).mute, 'unmuted');
        page.time.advance(100);
        assert.equal(page.scans.length, 2);
        page.mutate(micChange(attr));
        assert.equal(page.messages.length, 2);
    }
});

test('Telemost takes the rapid path only in the active stage, never on the outer duplicate', async t => {
    const page = tab(t, { href: 'https://telemost.yandex.ru/j/12345678', snapshot: empty });
    const shadowRoot = {};
    page.document.querySelectorAll = selector => selector === '.yamb-windowed-meeting > div > div > div' ? [{ shadowRoot }] : [];
    page.snapshot = call;
    page.mutate();
    page.time.advance(90);
    await page.host.flush();
    page.snapshot = { ...call, mute: 'unmuted' };
    page.mutate(micChange('aria-label', { root: page.document }));
    assert.equal(page.messages.length, 1);
    page.time.advance(3);
    page.mutate(micChange('aria-label', { root: shadowRoot }));
    assert.equal(page.host.sent.at(-1).sampledAtMs, epoch + 93);
    assert.equal(page.host.sent.at(-1).mute, 'unmuted');
    await page.host.click();
    assert.deepEqual(page.host.sent.at(-1), frame(page.messages.at(-1), '12345678', true));
});

test('the first digest and per-frame acknowledgements preserve arrival order across sessions', async t => {
    const host = worker(t, { autoReply: false });
    host.deliver(packet(1));
    host.deliver(packet(2, { ...call, mute: 'unmuted' }));
    host.deliver(packet(1, call, session(2)), { ...sender, tab: { ...sender.tab, id: 200 } });
    await host.flush();
    assert.equal(host.sent.length, 1);
    host.ports[0].onMessage.fire({ ok: true });
    assert.equal(host.sent[1].mute, 'unmuted');
    host.ports[0].onMessage.fire({ ok: true });
    await host.flush();
    assert.deepEqual(host.sent[2], frame(packet(1, call, session(2))));
    assert.equal(host.digests.length, 2);
});

test('failed native acknowledgement, disconnect, timeout or saturation never replay the queued tail', async t => {
    for (const failure of ['negative', 'disconnect', 'timeout', 'overflow']) {
        const host = worker(t, { autoReply: false });
        host.deliver(packet(1));
        await host.flush();
        host.deliver(packet(2, { ...call, mute: 'unmuted' }));
        const old = host.ports[0];
        if (failure === 'negative') old.onMessage.fire({ ok: false });
        if (failure === 'disconnect') old.disconnect();
        if (failure === 'timeout') host.time.advance(1500);
        if (failure === 'overflow') {
            for (let i = 3; i <= 24; i++) host.deliver(packet(i, { ...call, mute: 'unmuted' }));
        }
        host.deliver(packet(25, call, session(1), host.time.Date.now() - epoch));
        old.onMessage.fire({ ok: true });
        await host.flush();
        assert.equal(old.closed, true);
        assert.deepEqual(host.sent.map(event => event.sequence), [1, 25]);
    }
});

test('a Web Crypto failure does not downgrade v2 or poison the next sample', async t => {
    let failed = false;
    const host = worker(t, { digest: (...args) => {
        if (failed) return webcrypto.subtle.digest(...args);
        failed = true;
        return Promise.reject(Error('unavailable'));
    } });
    host.deliver(packet(1));
    await host.flush();
    assert.deepEqual(host.sent, []);
    host.deliver(packet(2));
    await host.flush();
    assert.deepEqual(host.sent, [frame(packet(2))]);
});

const openMic = { ...call, mute: 'unmuted' };

// Background page timers and the worker run in separate event loops.
async function advanceBoth(page, ms) {
    page.time.advance(ms);
    page.host.time.advance(ms);
    await settle(page);
}

async function briefMute(t, { initial = false, pinned = false, duration = 250 } = {}) {
    const page = tab(t, { snapshot: initial ? call : openMic });
    await settle(page);
    if (pinned) assert.equal(await page.host.click(), true);
    page.document.hidden = true;
    page.host.show([{ ...sender.tab, id: 333 }]);
    if (!initial) {
        page.snapshot = call;
        page.mutate(micChange('aria-label'));
        await settle(page);
    }
    await advanceBoth(page, duration);
    page.snapshot = openMic;
    page.mutate(micChange('aria-label'));
    await settle(page);
    return page;
}

test('a short unpinned mute gets one fresh read after the Mac wait and keeps its normal heartbeat', async t => {
    for (const initial of [false, true]) {
        const page = await briefMute(t, { initial });
        const { host } = page;
        const open = host.sent.at(-1);
        assert.equal(open.mute, 'unmuted');
        await advanceBoth(page, 1849);
        assert.equal(host.calls.length, 0);
        assert.equal(host.sent.at(-1), open);
        await advanceBoth(page, 1);
        assert.equal(host.calls.length, 1);
        assert.deepEqual(host.calls[0].target, { frameId: 0, documentId: sender.documentId });
        assert.deepEqual(host.sent.at(-1), frame(packet(open.sequence + 1, openMic, session(1), 2100)));
        await advanceBoth(page, 2150);
        assert.deepEqual(host.sent.at(-1), frame(packet(open.sequence + 2, openMic, session(1), 4250)));
        await advanceBoth(page, 4000);
        assert.equal(host.calls.length, 1);
    }
});

test('a selected call, a long mute and a call without a document never issue a quick recheck', async t => {
    for (const page of [await briefMute(t, { pinned: true }), await briefMute(t, { duration: 3200 })]) {
        const before = page.host.calls.length;
        await advanceBoth(page, 3000);
        assert.equal(page.host.calls.length, before);
    }
    const host = worker(t);
    const anonymous = { ...sender, documentId: undefined };
    host.deliver(packet(1), anonymous);
    await host.flush();
    host.deliver(packet(2, openMic), anonymous);
    await host.flush();
    host.time.advance(2100);
    assert.equal(host.calls.length, 0);
});

test('a recheck stays with the original Telemost child and the verified Kontur session', async t => {
    for (const replace of [false, true]) {
        const stage = stageFixture(t);
        const { page } = stage;
        stage.sample();
        await settle(page);
        await advanceBoth(page, 250);
        page.snapshot = openMic;
        page.mutate(micChange('aria-label', { root: stage.child }));
        await settle(page);
        assert.equal(page.host.sent.length, 2);
        if (replace) stage.mount(stage.iframe);
        await advanceBoth(page, 1850);
        assert.equal(page.host.sent.length, replace ? 2 : 3);
        if (!replace) {
            const sample = { ...packet(3, openMic, session(1), 2190), provider: 'yandex-telemost' };
            assert.deepEqual(page.host.sent.at(-1), frame(sample, '12345678'));
        }
    }
    const page = tab(t, { href: 'https://team.ktalk.ru/First' });
    await settle(page);
    page.snapshot = openMic;
    page.mutate();
    await advanceBoth(page, 90);
    await advanceBoth(page, 2010);
    const sample = { ...packet(3, openMic, session(1), 2100), provider: 'kontur-talk' };
    assert.deepEqual(page.host.sent.at(-1), frame(sample, 'team/First'));
});

test('a Telemost frame replacing a shadow stage during a recheck keeps a single live heartbeat', async t => {
    const fixture = stageFixture(t);
    const { page, iframe, child } = fixture;
    const shadowRoot = {};
    fixture.frames = [];
    fixture.hosts = [{ shadowRoot }];
    fixture.sample();
    await settle(page);
    await advanceBoth(page, 250);
    page.snapshot = openMic;
    page.mutate(micChange('aria-label', { root: shadowRoot }));
    await settle(page);
    await advanceBoth(page, 1810);
    // The worker asks for a fresh read before the DOM mutation timer fires.
    fixture.hosts = [];
    fixture.frames = [iframe];
    page.mutate();
    await advanceBoth(page, 40);
    assert.equal(page.scans.at(-1).page, child);
    assert.deepEqual(page.host.sent.map(x => x.phase), ['connected', 'connected', 'unknown', 'connected']);
    assert.equal(page.host.sent.at(-1).pinned, false);
    await advanceBoth(page, 3999);
    assert.equal(page.host.sent.length, 4);
    await advanceBoth(page, 1);
    assert.equal(page.host.sent.length, 5);
    assert.equal(page.host.sent.at(-1).sampledAtMs, epoch + 6190);
    page.snapshot = call;
    page.mutate(micChange('aria-label', { root: child }));
    await settle(page);
    assert.equal(page.host.sent.at(-1).mute, 'muted');
});

test('the Mac wait starts at the first mute ACK, never at sampling or a later muted roster update', async t => {
    const host = worker(t, { autoReply: false });
    host.deliver(packet(1));
    await host.flush();
    host.time.advance(100);
    const ack = () => host.ports[0].onMessage.fire({ ok: true });
    ack();
    host.time.advance(120);
    host.deliver(packet(2, { ...call, participants: 3 }, session(1), 220));
    ack();
    host.time.advance(30);
    host.deliver(packet(3, openMic, session(1), 250));
    ack();
    host.time.advance(1949);
    assert.equal(host.calls.length, 0);
    host.time.advance(1);
    assert.equal(host.calls.length, 1);
    assert.deepEqual(host.calls[0].body, { recheck: { session: session(1), sequence: 3 } });
    await host.flush();
    assert.equal(host.sent.length, 3, 'a missing reply cannot produce a new unmute');
});

test('both deliveries need an ACK and a later explicit choice supersedes a pending recheck', async t => {
    for (const missing of ['open', 'mute']) {
        const host = worker(t, { autoReply: false });
        host.deliver(packet(1));
        await host.flush();
        if (missing === 'open') host.ports[0].onMessage.fire({ ok: true });
        host.deliver(packet(2, openMic));
        host.time.advance(4000);
        assert.equal(host.calls.length, 0);
    }
    const page = await briefMute(t);
    assert.equal(await page.host.click(), true);
    const selection = page.host.sent.at(-1);
    assert.equal(selection.pinned, true);
    await advanceBoth(page, 1850);
    assert.equal(page.host.sent.at(-1), selection);
    assert.equal(page.host.calls.some(call => call.body.recheck), false);
});

function brieflyCompete(host) {
    const peer = { ...sender, url: 'https://teams.live.com/v2/', tab: { ...sender.tab, id: 991 } };
    for (const [n, state] of [[1, call], [2, empty]]) {
        host.deliver({ ...plain(n, state, session(3)), provider: 'microsoft-teams' }, peer);
    }
}

test('retiring the active call or losing exclusive ownership cancels the scheduled check', async t => {
    for (const retire of [
        page => page.host.lifecycle.onRemoved.fire(sender.tab.id),
        page => page.host.lifecycle.onReplaced.fire(999, sender.tab.id),
        page => page.host.lifecycle.onUpdated.fire(sender.tab.id, { status: 'loading' }),
        page => page.host.ports[0].disconnect(),
        page => brieflyCompete(page.host),
        page => page.fire('freeze'),
        page => page.fire('pagehide'),
        page => { page.location.pathname = '/settings'; page.fire('currententrychange'); },
        page => { page.snapshot = { ...empty, phase: 'ended' }; page.mutate(); },
        page => { page.snapshot = call; page.mutate(micChange('aria-label')); },
        page => page.host.deliver(packet(4, openMic, session(1), 250), { ...sender, documentId: 'other' }),
        page => page.host.deliver(packet(1, openMic, session(4), 250))
    ]) {
        const page = await briefMute(t);
        retire(page);
        await advanceBoth(page, 100);
        await advanceBoth(page, 1750);
        assert.equal(page.host.calls.length, 0, String(retire));
        assert.equal(page.host.sent.filter(s => s.session === session(1) && s.mute === 'unmuted').length, 2);
    }
});

test('an in-flight reply cannot erase a newer mute, session change, contention or port loss', async t => {
    for (const reject of ['mute', 'remove', 'disconnect', 'competing', 'old', 'stale', 'timeout', 'wrong session', 'wrong provider']) {
        const page = await briefMute(t);
        let finish;
        page.host.delay(new Promise(resolve => { finish = resolve; }));
        await advanceBoth(page, 1850);
        assert.equal(page.host.calls.length, 1);
        let reply = packet(4, openMic, session(1), 2100);
        if (reject === 'mute') {
            page.snapshot = call;
            page.mutate(micChange('aria-label'));
            assert.equal(page.host.sent.at(-1).mute, 'muted');
        }
        if (reject === 'remove') page.host.lifecycle.onRemoved.fire(sender.tab.id);
        if (reject === 'disconnect') page.host.ports[0].disconnect();
        if (reject === 'competing') brieflyCompete(page.host);
        if (reject === 'old') reply.sampledAtMs -= 100;
        if (reject === 'stale') await advanceBoth(page, 600);
        if (reject === 'timeout') await advanceBoth(page, 900);
        if (reject === 'wrong session') reply.session = session(8);
        if (reject === 'wrong provider') reply.provider = 'yandex-telemost';
        const before = page.host.sent.length;
        finish(reply);
        await settle(page);
        assert.equal(page.host.sent.length, before, reject);
    }
});

test('a recheck reads the current button, including a missed mute, without granting a pin', async t => {
    const page = await briefMute(t);
    page.snapshot = call;
    await advanceBoth(page, 1850);
    assert.deepEqual(page.host.sent.at(-1), frame(packet(4, call, session(1), 2100)));
    assert.equal(page.host.sent.length, 4);
    await advanceBoth(page, 4000);
    assert.equal(page.host.calls.length, 1);
    assert.equal(page.host.sent.at(-1).mute, 'muted');
});

test('a dropped recheck leaves the normal heartbeat alone and a late wake cannot replay an old open', async t => {
    for (const failure of ['failure', 'late wake', 'route changed', 'away and back']) {
        const page = await briefMute(t);
        if (failure === 'failure') {
            const refused = Promise.reject(Error('document is gone'));
            refused.catch(() => {});
            page.host.delay(refused);
        } else if (failure === 'route changed') {
            page.location.pathname = '/xyz-abcd-xyz';
        } else if (failure === 'away and back') {
            page.location.pathname = '/xyz-abcd-xyz';
            page.fire('currententrychange');
            page.location.pathname = '/abc-defg-hij';
            page.fire('currententrychange');
        }
        await advanceBoth(page, failure === 'late wake' ? 2600 : 1850);
        assert.equal(page.host.sent.length, 3, failure);
        if (failure !== 'route changed') {
            await advanceBoth(page, 4250 - (page.time.Date.now() - epoch));
            assert.deepEqual(page.host.sent.at(-1), frame(packet(4, openMic, session(1), 4250)), failure);
        }
    }
});

async function awaitingOpen(t) {
    const host = worker(t, { autoReply: false });
    host.deliver(packet(1, openMic));
    await host.flush();
    host.time.advance(13);
    return host;
}

test('a failed ACK on either side of a mute cannot lose or retime the close boundary', async t => {
    for (const failure of ['negative', 'disconnect']) {
        for (const before of [false, true]) {
            const host = await awaitingOpen(t);
            const old = host.ports[0];
            const mute = packet(2, call, session(1), 13);
            const fail = () => failure === 'disconnect' ? old.disconnect() : old.onMessage.fire({ ok: false });
            if (before) fail();
            host.deliver(mute);
            if (!before) fail();
            host.time.advance(1);
            assert.deepEqual(host.sent, [frame(packet(1, openMic)), frame(mute)]);
            const fresh = host.ports[1];
            host.deliver(packet(3, openMic, session(1), 14));
            old.onMessage.fire({ ok: true });
            assert.equal(host.sent.length, 2);
            fresh.onMessage.fire({ ok: true });
            assert.equal(host.sent.at(-1).sequence, 3);
            fresh.onMessage.fire({ ok: true });
            host.time.advance(2000);
            assert.equal(host.hosts.length, 2);
        }
    }
});

test('short mute and unmute buffered behind a stuck ACK preserve the close only', async t => {
    const host = await awaitingOpen(t);
    const mute = packet(2, call, session(1), 13);
    host.deliver(mute);
    host.time.advance(10);
    host.deliver(packet(3, openMic, session(1), 23));
    host.time.advance(69);
    assert.equal(host.sent.length, 1);
    host.time.advance(1);
    assert.deepEqual(host.sent[1], frame(mute));
    assert.equal(host.ports[0].closed, true);
    host.ports[0].onMessage.fire({ ok: true });
    host.ports[1].onMessage.fire({ ok: true });
    host.time.advance(1200);
    assert.deepEqual(host.sent.map(event => event.sequence), [1, 2]);
    const observedAgain = packet(4, openMic, session(1), host.time.Date.now() - epoch);
    host.deliver(observedAgain);
    assert.deepEqual(host.sent.at(-1), frame(observedAgain));
});

test('an ordinary ACK completing on time never triggers a second close', async t => {
    const host = await awaitingOpen(t);
    host.deliver(packet(2, call, session(1), 13));
    host.time.advance(70);
    const port = host.ports[0];
    port.onMessage.fire({ ok: true });
    host.time.advance(20);
    port.onMessage.fire({ ok: true });
    host.time.advance(3000);
    assert.deepEqual(host.sent.map(event => event.sequence), [1, 2]);
    assert.equal(host.hosts.length, 1);
});

test('an absent or silent host cannot cause a retry storm or replay after the final failed attempt', async t => {
    for (const failure of ['offline', 'silent', 'negative']) {
        const host = await awaitingOpen(t);
        host.ports[0].onMessage.fire({ ok: true });
        host.ports[0].disconnect();
        host.setOffline(failure === 'offline');
        const mute = packet(2, call, session(1), 13);
        host.deliver(mute);
        if (failure === 'negative') {
            for (const delay of [30, 90, 0]) {
                host.ports.at(-1).onMessage.fire({ ok: false });
                host.time.advance(delay);
            }
        }
        host.time.advance(750);
        assert.equal(host.hosts.length, 4);
        host.setOffline(false);
        for (const port of host.ports) port.onMessage.fire({ ok: true });
        host.time.advance(8000);
        assert.equal(host.hosts.length, 4);
        assert.equal(host.time.pending(), 0);
        const attempts = host.sent.slice(1);
        assert.equal(attempts.length, failure === 'offline' ? 0 : 3);
        for (const attempt of attempts) assert.deepEqual(attempt, frame(mute));
        const heartbeat = packet(3, call, session(1), host.time.Date.now() - epoch);
        host.deliver(heartbeat);
        assert.deepEqual(host.sent.at(-1), frame(heartbeat));
    }
});

test('a new document, navigation, explicit leave, freeze or lost ownership cancels a retry', async t => {
    for (const invalidate of [
        host => host.lifecycle.onRemoved.fire(sender.tab.id),
        host => host.lifecycle.onReplaced.fire(987, sender.tab.id),
        host => host.lifecycle.onUpdated.fire(sender.tab.id, { status: 'loading' }),
        host => host.deliver(packet(3, empty, session(1), 13), { ...sender, url: 'https://meet.google.com/settings' }),
        host => host.deliver(packet(3, call, session(1), 13), { ...sender, url: 'https://meet.google.com/xyz-abcd-xyz' }),
        host => host.deliver(packet(3, call, session(1), 13), { ...sender, documentId: 'replacement' }),
        host => host.deliver(packet(3, { ...empty, phase: 'ended' }, session(1), 13)),
        host => host.deliver(packet(1, call, session(2), 13), { ...sender, documentId: 'replacement' }),
        host => host.deliver(packet(1, call, session(2), 13), { ...sender, url: 'https://meet.google.com/xyz-abcd-xyz' }),
        host => {
            host.deliver(packet(3, empty, session(1), 13));
            host.deliver(packet(4, call, session(1), 13));
        }
    ]) {
        const host = await awaitingOpen(t);
        host.ports[0].onMessage.fire({ ok: true });
        host.deliver(packet(2, call, session(1), 13));
        host.ports[0].onMessage.fire({ ok: false });
        invalidate(host);
        host.time.advance(40);
        await host.flush();
        assert.equal(host.sent.filter(event => event.sequence === 2).length, 1);
    }
});

test('a second tab cannot supply the close transition of the first tab', async t => {
    const host = await awaitingOpen(t);
    host.deliver(packet(1, call, session(2), 13), {
        ...sender, tab: { ...sender.tab, id: 1001 }, documentId: 'another'
    });
    host.ports[0].onMessage.fire({ ok: false });
    host.time.advance(1000);
    await host.flush();
    assert.equal(host.hosts.length, 1);
    assert.deepEqual(host.sent, [frame(packet(1, openMic))]);
});

test('expiry is checked against original capture time for a delayed close and a delayed open', async t => {
    const host = await awaitingOpen(t);
    host.ports[0].onMessage.fire({ ok: true });
    host.time.advance(720);
    host.deliver(packet(2));
    host.ports[0].onMessage.fire({ ok: false });
    host.time.advance(40);
    host.deliver(packet(3, openMic));
    assert.deepEqual(host.sent, [frame(packet(1, openMic)), frame(packet(2))]);
    assert.equal(host.hosts.length, 1);
});

test('Telemost retries the same sampled close and never a superseded count or unmute', async t => {
    const host = worker(t, { autoReply: false });
    const from = { ...sender, url: 'https://telemost.yandex.ru/j/12345678' };
    const observe = (n, data) => {
        const event = { ...packet(n, data, session(1), host.time.Date.now() - epoch), provider: 'yandex-telemost' };
        host.deliver(event, from);
        return event;
    };
    observe(1, openMic);
    await host.flush();
    host.ports[0].onMessage.fire({ ok: true });
    host.time.advance(20);
    const muted = observe(2, call);
    host.time.advance(15);
    observe(3, { ...call, participants: 3 });
    observe(4, openMic);
    host.ports[0].disconnect();
    host.time.advance(30);
    host.ports[1].onMessage.fire({ ok: true });
    host.time.advance(1500);
    assert.deepEqual(host.sent.slice(1), [frame(muted, '12345678'), frame(muted, '12345678')]);
});

// Only the top document runs the extension. These test doubles model the
// browser's ordinary same-origin iframe API, including document replacements.
function stageFixture(t, { realDOM = false, href = 'https://telemost.yandex.ru/j/12345678', initialURL = false } = {}) {
    const page = tab(t, { href, snapshot: empty, realDOM, initialURL });
    const container = {};
    const url = 'https://telemost.yandex.ru/private-join/12345678';
    function makeFrame() {
        return Object.assign(new EventTarget(), {
            src: url, isConnected: true, ownerDocument: page.document,
            hasAttribute() { return false; },
            closest: selector => selector === '.yamb-windowed-meeting' ? container : null,
            checkVisibility: () => true, getBoundingClientRect: () => ({ width: 960, height: 540 })
        });
    }
    function mount(iframe, actual = url) {
        const view = Object.assign(new EventTarget(), {
            top: page.window, parent: page.window, frameElement: iframe,
            location: new URL(actual), navigation: new EventTarget()
        });
        const child = Object.assign(new EventTarget(), {
            URL: actual, defaultView: view, readyState: 'complete', querySelectorAll: () => []
        });
        view.document = child;
        iframe.contentWindow = view;
        iframe.contentDocument = child;
        return child;
    }
    const iframe = makeFrame();
    const child = mount(iframe);
    const stage = {
        page, iframe, child, mount, makeFrame, frames: [iframe], hosts: [], containers: [container],
        widgets: [], outer: [], load() { iframe.dispatchEvent(new Event('load')); },
        sample() { page.mutate(); page.time.advance(90); }
    };
    page.document.querySelectorAll = selector => {
        if (selector === '.yamb-windowed-meeting iframe') return stage.frames;
        if (selector === '.yamb-windowed-meeting > div > div > div') return stage.hosts;
        if (selector === '.yamb-windowed-meeting') return stage.containers;
        if (selector === '.yamb-call-widget-placement') return stage.widgets;
        return selector.includes('button') ? stage.outer : [];
    };
    page.snapshot = call;
    return stage;
}

test('a verified Telemost child observes mic mutations immediately and stops listening on freeze', async t => {
    const stage = stageFixture(t);
    const { page, iframe, child } = stage;
    stage.sample();
    await page.host.flush();
    assert.equal(page.scans.at(-1).page, child);
    assert.ok(page.observed.has(child));
    assert.ok(page.observed.has(iframe));
    page.snapshot = { ...call, mute: 'unmuted' };
    page.document.hidden = true;
    page.mutate(micChange('aria-label', { root: page.document }));
    assert.equal(page.messages.length, 1);
    page.time.advance(6);
    page.mutate(micChange('aria-label', { root: child }));
    assert.deepEqual(page.host.sent.at(-1), frame({ ...packet(2, page.snapshot, session(1), 96),
        provider: 'yandex-telemost' }, '12345678'));
    page.fire('freeze');
    assert.equal(page.observed.size, 0);
    const scans = page.scans.length;
    stage.load();
    child.defaultView.navigation.dispatchEvent(new Event('currententrychange'));
    assert.equal(page.scans.length, scans);
    page.fire('resume');
    assert.equal(page.messages.at(-1).session, session(1));
});

test('loading the same frame again cannot carry a pin to a replacement document at the identical URL', async t => {
    const stage = stageFixture(t);
    const { page, iframe, child } = stage;
    stage.sample();
    await page.host.flush();
    await page.host.click();
    assert.equal(page.host.sent.at(-1).pinned, true);
    stage.load();
    assert.equal(page.messages.length, 2);
    assert.equal(page.messages.at(-1).session, session(1));
    const replacement = stage.mount(iframe);
    page.snapshot = { ...call, mute: 'unmuted' };
    stage.load();
    await page.host.flush();
    assert.ok(!page.observed.has(child));
    assert.ok(page.observed.has(replacement));
    const [retired, fresh] = page.host.sent.slice(-2);
    assert.equal(retired.phase, 'unknown');
    assert.equal(retired.session, session(1));
    assert.equal(retired.pinned, false);
    assert.equal(fresh.mute, 'unmuted');
    assert.equal(fresh.session, session(2));
    assert.equal(fresh.sequence, 1);
    assert.equal(fresh.pinned, false);
    const before = page.scans.length;
    child.defaultView.dispatchEvent(new Event('pagehide'));
    child.defaultView.navigation.dispatchEvent(new Event('currententrychange'));
    assert.equal(page.scans.length, before);
    assert.ok(page.observed.has(replacement));
});

test('pagehide retires the old inner controls before the next load, including an inaccessible replacement', t => {
    const stage = stageFixture(t);
    const { page, iframe, child } = stage;
    stage.sample();
    child.defaultView.dispatchEvent(new Event('pagehide'));
    assert.equal(page.messages.at(-1).phase, 'unknown');
    assert.ok(!page.observed.has(child));
    stage.sample();
    assert.equal(page.messages.length, 2);
    iframe.contentDocument = null;
    stage.load();
    assert.equal(page.messages.length, 2);
    const next = stage.mount(iframe);
    stage.load();
    assert.equal(page.scans.at(-1).page, next);
    assert.equal(page.messages.at(-1).session, session(2));
});

test('a changed src, redirect, ambiguous or detached frame invalidates a previously trusted document', t => {
    for (const change of [
        stage => { stage.iframe.src = 'https://telemost.yandex.ru/private-join/87654321'; },
        stage => { stage.child.URL = 'https://telemost.yandex.ru/private-join/87654321'; },
        stage => { stage.child.defaultView.location = new URL('https://telemost.yandex.com/private-join/12345678'); },
        stage => { stage.iframe.isConnected = false; },
        stage => { stage.frames.push(stage.makeFrame()); },
        stage => { stage.hosts.push({ shadowRoot: {} }); },
        stage => { stage.frames = []; }
    ]) {
        const stage = stageFixture(t);
        stage.sample();
        change(stage);
        stage.page.mutate({ type: 'attributes', attributeName: 'src', target: stage.iframe });
        assert.equal(stage.page.messages.at(-1).phase, 'unknown');
        assert.ok(!stage.page.observed.has(stage.child));
        stage.page.snapshot = { ...call, mute: 'unmuted' };
        stage.sample();
        assert.equal(stage.page.messages.at(-1).phase, 'unknown');
    }
});

test('only a direct readable child with matching declared and actual room is inspected', t => {
    for (const change of [
        ({ iframe }) => { iframe.ownerDocument = {}; },
        ({ iframe }) => { iframe.hasAttribute = key => key === 'srcdoc'; },
        ({ iframe }) => { iframe.contentDocument = null; },
        ({ iframe }) => { Object.defineProperty(iframe, 'contentDocument', { get() { throw Error('unavailable'); } }); },
        ({ iframe }) => { iframe.contentWindow = {}; },
        ({ iframe }) => { iframe.closest = () => null; },
        ({ iframe }) => { iframe.src = 'https://telemost.yandex.com/private-join/12345678'; },
        ({ iframe }) => { iframe.src = 'https://telemost.yandex.ru/j/12345678'; },
        ({ child }) => { child.readyState = 'loading'; },
        ({ child }) => { child.URL = 'about:blank'; },
        ({ child }) => { child.defaultView.frameElement = {}; },
        ({ child }) => { child.defaultView.parent = {}; },
        ({ child }) => { child.defaultView.top = {}; },
        ({ child }) => { child.defaultView.document = {}; },
        ({ child }) => { child.defaultView.location = new URL('https://telemost.yandex.ru/private-join/12345678/more'); },
        ({ containers }) => { containers.push({}); }
    ]) {
        const stage = stageFixture(t);
        change(stage);
        stage.page.snapshot = { ...call, mute: 'unmuted' };
        stage.sample();
        stage.load();
        assert.equal(stage.page.scans.length, 1);
        assert.equal(stage.page.messages.length, 0);
        assert.ok(!stage.page.observed.has(stage.child));
    }
    const unbound = stageFixture(t, { href: 'https://telemost.yandex.ru/j/short' });
    unbound.sample();
    assert.equal(unbound.page.messages.length, 0);
});

test('a blocked child is never inspected through contentWindow, and a disallowed src is never opened', t => {
    for (const wrongSource of [false, true]) {
        const stage = stageFixture(t);
        let reads = 0;
        if (wrongSource) {
            stage.iframe.src = 'https://example.invalid/private-join/12345678';
            Object.defineProperty(stage.iframe, 'contentDocument', { get() { reads++; return stage.child; } });
        } else {
            stage.iframe.contentDocument = null;
        }
        Object.defineProperty(stage.iframe, 'contentWindow', { get() { reads++; return {}; } });
        stage.sample();
        stage.load();
        assert.equal(reads, 0);
        assert.equal(stage.page.messages.length, 0);
    }
});

test('real Telemost sensor forwards only the verified inner mic and the outer count to the native bridge', async t => {
    const stage = stageFixture(t, { realDOM: true });
    const { page, child } = stage;
    const toolbar = { getAttribute: key => key === 'class' ? 'toolbar_local' : null,
        contains: node => node?.parentElement === toolbar };
    const control = (label, marker) => ({
        label, parentElement: { parentElement: toolbar, getAttribute: key => key === 'class' ? marker : null },
        getAttribute(key) { return key === 'aria-label' ? this.label : null; },
        matches: selector => selector.includes('button'),
        closest: selector => selector.includes('MicrophoneButton_') && marker.startsWith('MicrophoneButton_') ? toolbar : null,
        checkVisibility: () => true, getBoundingClientRect: () => ({ width: 24, height: 24 }),
        getRootNode: () => child
    });
    const mic = control('Включить микрофон', 'MicrophoneButton_local');
    const leave = control('Выйти из встречи', 'endCallButtonWrapper_local');
    const remote = control('Выключить микрофон', 'participant');
    child.querySelectorAll = selector => selector.includes('button') ? [mic, remote, leave] : [];
    const count = { firstChild: { nodeType: 3, length: 10, nodeValue: '1 участник' }, childNodes: [{}],
        closest: () => null, checkVisibility: () => true, getBoundingClientRect: () => ({ width: 60, height: 20 }) };
    stage.widgets = [{ querySelectorAll: selector => selector === '[role="button"] > div > span' ? [count] : [] }];
    stage.outer = [control('Выключить микрофон', 'MicrophoneButton_outer'), control('Завершить звонок', 'endCallButtonWrapper_outer')];
    stage.sample();
    await page.host.flush();
    assert.equal(page.host.sent.length, 1);
    assert.equal(page.host.sent[0].mute, 'muted');
    assert.equal(page.host.sent[0].participants, 1);
    page.time.advance(5);
    mic.label = 'Выключить микрофон';
    page.mutate({ type: 'attributes', attributeName: 'aria-label', target: mic });
    assert.equal(page.host.sent.at(-1).mute, 'unmuted');
    assert.equal(page.host.sent.at(-1).sampledAtMs, epoch + 95);
    child.defaultView.location.pathname = '/private-join/00000000';
    child.defaultView.navigation.dispatchEvent(new Event('currententrychange'));
    assert.equal(page.host.sent.at(-1).phase, 'unknown');
});

const home = 'https://telemost.yandex.ru/';
const homeSender = { ...sender, url: home, origin: new URL(home).origin };
const telemost = sequence => ({ ...packet(sequence), provider: 'yandex-telemost' });
async function settle(page) {
    await new Promise(setImmediate);
    await page.host.flush();
}

test('New call in Telemost home confirms a live child when Chrome retains the original sender URL', async t => {
    for (const wake of ['currententrychange', 'load']) {
        const stage = stageFixture(t, { href: home, initialURL: true });
        const { page, child } = stage;
        assert.equal(page.observing(), false);
        page.fire('load', { target: { matches: () => true } });
        assert.equal(page.time.pending(), 0);
        page.location.pathname = '/j/12345678';
        page.fire(wake, { target: { matches: s => s === '.yamb-windowed-meeting iframe' } });
        page.time.advance(90);
        await settle(page);
        const probe = { id: sender.tab.id, body: { confirmStage: session(1) },
            target: { frameId: 0, documentId: sender.documentId } };
        assert.deepEqual(page.host.calls, [probe]);
        assert.deepEqual(page.host.sent, [frame(page.messages[0], '12345678')]);
        await page.host.click();
        await settle(page);
        assert.equal(page.host.sent.at(-1).pinned, true);
        for (const mute of ['unmuted', 'muted']) {
            page.snapshot = { ...call, mute };
            page.time.advance(37);
            page.mutate(micChange('aria-label', { root: child }));
            await settle(page);
            assert.deepEqual(page.host.sent.at(-1), frame(page.messages.at(-1), '12345678', true));
        }
        assert.equal(page.host.calls.filter(c => c.body.confirmStage).length, 1);
        assert.ok(!JSON.stringify(page.host.sent).includes('/private-join/'));
        page.location.pathname = '/';
        page.fire('currententrychange');
        page.time.advance(90);
        await settle(page);
        assert.equal(page.host.sent.at(-1).phase, 'unknown');
        assert.equal(page.host.sent.at(-1).pinned, false);
        assert.equal(page.observing(), false);
    }
});

test('Telemost joins from home as soon as the verified child is interactive, before frame load', async t => {
    for (const event of ['readystatechange', 'DOMContentLoaded']) {
        const stage = stageFixture(t, { href: home, initialURL: true });
        const { page, child } = stage;
        child.readyState = 'loading';
        page.location.pathname = '/j/12345678';
        page.fire('currententrychange');
        page.time.advance(90);
        assert.equal(page.scans.length, 0);
        assert.ok(!page.observed.has(child));
        child.readyState = 'interactive';
        child.dispatchEvent(new Event(event));
        await settle(page);
        assert.equal(page.host.sent.length, 1);
        assert.equal(page.scans[0].page, child);
        assert.ok(page.observed.has(child));
        assert.deepEqual(page.host.sent[0], frame(page.messages[0], '12345678'));
        assert.equal(page.host.sent[0].sampledAtMs, epoch + 90);
        child.readyState = 'complete';
        child.dispatchEvent(new Event('readystatechange'));
        stage.load();
        await settle(page);
        assert.equal(page.host.sent.length, 1);
        assert.equal(page.host.calls.length, 1);
        assert.equal(page.time.pending(), 1, 'one normal heartbeat only');
    }
});

test('an early Telemost read cannot confirm or pin a room that becomes ambiguous before the worker asks', async t => {
    for (const event of ['readystatechange', 'DOMContentLoaded']) {
        for (const introduce of [
            s => { s.frames.push(s.makeFrame()); },
            s => { s.hosts.push({ shadowRoot: {} }); }
        ]) {
            const fixture = stageFixture(t, { href: home, initialURL: true });
            const { page, child } = fixture;
            child.readyState = 'loading';
            page.location.pathname = '/j/12345678';
            page.fire('currententrychange');
            page.time.advance(90);
            child.readyState = 'interactive';
            child.dispatchEvent(new Event(event));
            introduce(fixture);
            await settle(page);
            assert.equal(page.host.calls.length, 1);
            assert.equal(page.scans.length, 1, 'confirmation does not scan or publish a new state');
            assert.equal(page.messages.length, 1);
            assert.deepEqual(page.host.sent, []);
            assert.equal(await page.host.click(), false);
            assert.equal(page.host.hosts.length, 0);
        }
    }
});

test('a second Telemost source blocks selection even after the first frame was confirmed', async t => {
    for (const readiness of ['load', 'interactive']) {
        for (const introduce of [
            s => { s.frames.push(s.makeFrame()); },
            s => { s.hosts.push({ shadowRoot: {} }); }
        ]) {
            const fixture = stageFixture(t, { href: home, initialURL: true });
            const { page, child } = fixture;
            child.readyState = 'loading';
            page.location.pathname = '/j/12345678';
            page.fire('currententrychange');
            page.time.advance(90);
            child.readyState = readiness === 'load' ? 'complete' : 'interactive';
            if (readiness === 'load') fixture.load();
            else child.dispatchEvent(new Event('readystatechange'));
            await settle(page);
            assert.equal(page.host.sent.length, 1);
            introduce(fixture);
            assert.equal(await page.host.click(), false);
            await settle(page);
            assert.ok(page.host.sent.every(message => !message.pinned));
            assert.equal(page.host.sent.filter(message => message.phase === 'connected').length, 1);
        }
    }
});

test('a loading Telemost document must pass the same room and unique direct child checks again when ready', async t => {
    for (const invalidate of [
        s => { s.child.URL = 'https://telemost.yandex.ru/private-join/87654321'; },
        s => { s.child.defaultView.location = new URL('https://example.invalid/private-join/12345678'); },
        s => { s.iframe.src = 'https://telemost.yandex.com/private-join/12345678'; },
        s => { s.iframe.isConnected = false; },
        s => { s.iframe.contentDocument = null; },
        s => { s.iframe.contentWindow = {}; },
        s => { s.frames.push(s.makeFrame()); },
        s => { s.hosts.push({ shadowRoot: {} }); },
        s => { s.page.location.pathname = '/j/87654321'; }
    ]) {
        const fixture = stageFixture(t);
        const { page, child } = fixture;
        child.readyState = 'loading';
        fixture.sample();
        child.dispatchEvent(new Event('readystatechange'));
        assert.equal(page.messages.length, 0);
        invalidate(fixture);
        child.readyState = 'interactive';
        child.dispatchEvent(new Event('DOMContentLoaded'));
        await settle(page);
        assert.ok(!page.scans.some(s => s.page === child));
        assert.equal(page.observed.has(child), false);
        assert.deepEqual(page.host.sent, []);
    }
});

test('an unverified pending child never gets a readiness subscription or a control read', t => {
    for (const disallow of [
        s => { s.child.URL = 'https://example.invalid/private-join/12345678'; },
        s => { s.iframe.hasAttribute = key => key === 'srcdoc'; },
        s => { s.child.defaultView.top = {}; },
        s => { s.iframe.contentWindow = {}; },
        s => { s.containers.push({}); },
        s => { s.frames.push(s.makeFrame()); }
    ]) {
        const fixture = stageFixture(t);
        const { child, page } = fixture;
        child.readyState = 'loading';
        let subscriptions = 0;
        child.addEventListener = child.defaultView.addEventListener = () => subscriptions++;
        disallow(fixture);
        fixture.sample();
        assert.equal(subscriptions, 0);
        assert.equal(page.time.pending(), 0);
        assert.ok(!page.scans.some(s => s.page === child));
    }
});

test('Telemost defers a pending child after pagehide until the actual frame load', async t => {
    const fixture = stageFixture(t);
    const { child, page, iframe } = fixture;
    child.readyState = 'loading';
    fixture.sample();
    child.defaultView.dispatchEvent(new Event('pagehide'));
    child.readyState = 'interactive';
    child.dispatchEvent(new Event('readystatechange'));
    const next = fixture.mount(iframe);
    fixture.sample();
    next.dispatchEvent(new Event('DOMContentLoaded'));
    assert.equal(page.messages.length, 0);
    assert.equal(page.time.pending(), 0);
    fixture.load();
    await settle(page);
    assert.equal(page.host.sent.length, 1);
    assert.ok(page.observed.has(next));
});

test('a parent freeze or a temporary second frame cannot bypass a child pagehide', async t => {
    for (const mode of ['freeze', 'second frame']) {
        const fixture = stageFixture(t);
        const { page, child } = fixture;
        child.readyState = 'loading';
        fixture.sample();
        child.defaultView.dispatchEvent(new Event('pagehide'));
        child.readyState = 'interactive';
        if (mode === 'freeze') {
            page.fire('freeze');
            page.fire('resume');
        } else {
            fixture.frames.push(fixture.makeFrame());
            fixture.sample();
            fixture.frames.pop();
            fixture.sample();
        }
        child.dispatchEvent(new Event('DOMContentLoaded'));
        await settle(page);
        assert.equal(page.host.sent.length, 0, mode);
        assert.equal(page.observed.has(child), false);
        fixture.mount(fixture.iframe);
        fixture.load();
        await settle(page);
        assert.equal(page.host.sent.length, 1);
    }
});

test('a frame load captured during ambiguity lets the replacement join only when it becomes unique', async t => {
    const fixture = stageFixture(t);
    const { page, iframe, child } = fixture;
    fixture.sample();
    await settle(page);
    assert.equal(await page.host.click(), true);
    child.defaultView.dispatchEvent(new Event('pagehide'));
    fixture.frames.push(fixture.makeFrame());
    fixture.sample();
    const next = fixture.mount(iframe);
    page.fire('load', { target: iframe });
    assert.equal(page.observed.has(next), false);
    fixture.frames.pop();
    fixture.sample();
    await settle(page);
    assert.equal(page.observed.has(next), true);
    assert.equal(page.host.sent.at(-1).session, session(2));
    assert.equal(page.host.sent.at(-1).pinned, false);
});

test('the blank-to-loading transition waits for real controls after DOMContentLoaded', async t => {
    const fixture = stageFixture(t, { href: home, initialURL: true });
    const { page, iframe } = fixture;
    fixture.mount(iframe, 'about:blank');
    page.snapshot = empty;
    page.location.pathname = '/j/12345678';
    page.fire('currententrychange');
    page.time.advance(90);
    const child = fixture.mount(iframe);
    child.readyState = 'loading';
    page.time.advance(250);
    assert.equal(page.time.pending(), 0);
    assert.equal(page.observed.has(child), false);
    child.readyState = 'interactive';
    child.dispatchEvent(new Event('DOMContentLoaded'));
    assert.equal(page.observed.has(child), true);
    assert.equal(page.host.sent.length, 0);
    page.snapshot = call;
    page.mutate(micChange('aria-label', { root: child }));
    await settle(page);
    assert.deepEqual(page.host.sent, [frame(page.messages[0], '12345678')]);
    assert.equal(page.host.sent[0].sampledAtMs, epoch + 340);
});

test('a replacement Telemost document can become ready without load but cannot inherit a pin', async t => {
    const fixture = stageFixture(t);
    const { page, iframe } = fixture;
    fixture.sample();
    await settle(page);
    assert.equal(await page.host.click(), true);
    const loading = fixture.mount(iframe);
    loading.readyState = 'loading';
    fixture.sample();
    assert.equal(page.host.sent.at(-1).phase, 'unknown');
    const next = fixture.mount(iframe);
    next.readyState = 'loading';
    fixture.sample();
    const scans = page.scans.length;
    loading.readyState = 'interactive';
    loading.dispatchEvent(new Event('readystatechange'));
    assert.equal(page.scans.length, scans);
    next.readyState = 'interactive';
    next.dispatchEvent(new Event('DOMContentLoaded'));
    await settle(page);
    assert.equal(page.scans.at(-1).page, next);
    assert.equal(page.host.sent.at(-1).session, session(2));
    assert.equal(page.host.sent.at(-1).pinned, false);
});

test('closing, freezing or navigating away cancels pending Telemost reads, including a late resource load', async t => {
    for (const action of ['pagehide', 'freeze', 'navigate', 'replace']) {
        const fixture = stageFixture(t, { href: home, initialURL: true });
        const { page, child } = fixture;
        child.readyState = 'loading';
        page.location.pathname = '/j/12345678';
        page.fire('currententrychange');
        page.time.advance(90);
        if (action === 'navigate') {
            page.location.pathname = '/';
            page.fire('currententrychange');
            page.time.advance(90);
        } else if (action === 'replace') {
            fixture.frames = [fixture.makeFrame()];
            fixture.sample();
        } else page.fire(action);
        child.readyState = 'interactive';
        child.dispatchEvent(new Event('DOMContentLoaded'));
        fixture.load();
        child.defaultView.navigation.dispatchEvent(new Event('currententrychange'));
        await settle(page);
        assert.equal(page.scans.length, 0, action);
        assert.equal(page.time.pending(), 0, action);
        assert.deepEqual(page.host.sent, [], action);
        if (action === 'freeze') {
            page.fire('resume');
            await settle(page);
            assert.equal(page.host.sent.length, 1);
        }
    }
});

test('an initial about:blank may wake once, never spins or reads the blank document', async t => {
    for (const outcome of ['wait', 'replace', 'close', 'blocked']) {
        const fixture = stageFixture(t);
        const { page, iframe } = fixture;
        const blank = fixture.mount(iframe, 'about:blank');
        fixture.sample();
        assert.equal(page.time.pending(), 1);
        assert.equal(page.observed.has(blank), false);
        page.time.advance(249);
        const next = outcome === 'replace' ? fixture.mount(iframe) : null;
        if (outcome === 'close') page.fire('pagehide');
        if (outcome === 'blocked') iframe.contentDocument = null;
        page.time.advance(1);
        await settle(page);
        assert.equal(page.scans.some(s => s.page === blank), false);
        if (next) {
            assert.ok(page.observed.has(next));
            assert.equal(page.host.sent.length, 1);
        } else {
            page.time.advance(60000);
            assert.equal(page.time.pending(), 0);
            assert.equal(page.messages.length, 0);
        }
    }
});

test('no bare host, settings, other origin, detached frame, forged session or stale attestation can grant a room', async t => {
    const host = worker(t);
    for (const patch of [{ url: home + 'settings' }, { origin: 'https://telemost.yandex.com' },
        { frameId: 1 }, { id: 'bad' }, { documentId: '' }, { documentLifecycle: 'cached' },
        { url: 'http://telemost.yandex.ru/', origin: 'http://telemost.yandex.ru' },
        { url: 'https://telemost.yandex.ru.invalid/', origin: 'https://telemost.yandex.ru.invalid' },
        { url: 'https://u@telemost.yandex.ru/' }, { tab: { id: 1, incognito: true } }]) {
        host.deliver({ navigated: telemost(1) }, { ...homeSender, ...patch });
    }
    assert.equal(host.calls.length, 0);
    assert.equal(host.routes.checked(telemost(1), homeSender, extension), null);
    host.deliver({ navigated: telemost(1) }, homeSender);
    await new Promise(setImmediate);
    assert.equal(host.calls.length, 1);
    assert.equal(host.hosts.length, 0);
    for (const code of [null, 12345678, 'short', '0000000', '12345678/other', '12345678?secret',
        '12345678901234567', 'https://telemost.yandex.ru/j/12345678']) {
        assert.equal(host.routes.checked(telemost(1), homeSender, extension, code), null);
    }
    for (const change of [
        s => { s.iframe.isConnected = false; },
        s => { s.frames.push(s.makeFrame()); },
        s => { s.hosts.push({ shadowRoot: {} }); },
        s => { s.page.location.pathname = '/j/87654321'; },
        s => { s.child.defaultView.location.pathname = '/private-join/12345679'; },
        s => { s.page.fire('freeze'); },
        async s => {
            await Promise.resolve();
            s.page.host.lifecycle.onRemoved.fire(sender.tab.id);
        }
    ]) {
        const stage = stageFixture(t, { href: home, initialURL: true });
        const { page } = stage;
        page.location.pathname = '/j/12345678';
        page.fire('currententrychange');
        page.time.advance(90);
        await change(stage);
        await settle(page);
        assert.deepEqual(page.host.sent, []);
    }
});

test('room confirmation cannot forward stale unmute over a newer mute, or survive navigation', async t => {
    for (const cancel of ['none', 'load', 'neutral', 'expiry']) {
        const host = worker(t);
        host.controls.addListener((body, from, reply) => reply('12345678'));
        host.deliver({ navigated: { ...telemost(1), mute: 'unmuted' } }, homeSender);
        host.deliver({ navigated: telemost(2) }, homeSender);
        if (cancel === 'load') host.lifecycle.onUpdated.fire(sender.tab.id, { status: 'loading' });
        if (cancel === 'neutral') host.deliver({ navigated: { ...telemost(3), ...empty } }, homeSender);
        if (cancel === 'expiry') host.time.advance(600);
        await new Promise(setImmediate);
        await host.flush();
        assert.equal(host.calls.length, 1);
        assert.deepEqual(host.sent, cancel === 'none' ? [frame(telemost(2), '12345678')] : []);
    }
});

test('popup is the sole control sender and may only choose a fresh and unique active session', async t => {
    const page = tab(t);
    await page.host.flush();
    const host = page.host;
    const from = { id: extension, url: 'chrome-extension://' + extension + '/popup.html' };
    for (const bad of [{ ...from, tab: sender.tab }, { ...from, id: 'other' },
        { ...from, url: from.url + '?command' }, sender, null]) {
        assert.equal(await host.panel({ select: session(1) }, bad), undefined);
    }
    for (const command of [{ select: session(1), panel: 'read' }, { select: true }, { panel: 'setMute' }]) {
        assert.equal(await host.panel(command), undefined);
    }
    assert.equal(await host.panel({ select: session(2) }), false);
    const current = { ...sender.tab, active: true };
    for (const tabs of [[], [current, current], [{ ...current, incognito: true }], [{ ...current, id: -1 }]]) {
        host.show(tabs);
        assert.equal(await host.panel({ panel: 'read' }), null);
    }
    host.show([current]);
    assert.equal(host.calls.length, 0);
    const status = await host.panel({ panel: 'read' });
    assert.deepEqual(status, { ...call, provider: 'google-meet', delivered: true, selected: false,
        multiple: false, selectable: session(1) });
    assert.equal(JSON.stringify(status).includes('abc-defg-hij'), false);
    host.deliver(packet(1, call, session(2)), { ...sender, tab: { ...sender.tab, id: 543 } });
    await host.flush();
    const conflict = await host.panel({ panel: 'read' });
    assert.equal(conflict.multiple, true);
    assert.equal(conflict.selectable, null);
    assert.equal(await host.panel({ select: session(1) }), false);
    host.deliver(packet(2, empty, session(2)), { ...sender, tab: { ...sender.tab, id: 543 } });
    host.lifecycle.onRemoved.fire(543);
    assert.equal(await host.panel({ select: session(1) }), true);
    assert.equal((await host.panel({ panel: 'read' })).selected, true);
    host.ports.at(-1).onDisconnect.fire();
    const lost = await host.panel({ panel: 'read' });
    assert.equal(lost.selected, false);
    assert.equal(lost.delivered, false);
    host.lifecycle.onReplaced.fire(123, sender.tab.id);
    assert.equal(await host.panel({ select: session(1) }), false);
});

test('the panel only reports delivery for the matching acknowledged sequence', async t => {
    const host = worker(t, { autoReply: false });
    let observed = packet(1);
    host.controls.addListener((request, from, reply) => { if (request.panel) reply(observed); });
    host.deliver(observed);
    await host.flush();
    const read = () => host.panel({ panel: 'read' });
    assert.equal((await read()).delivered, false);
    observed = packet(2, { ...call, participants: 3 });
    host.deliver(observed);
    host.ports[0].onMessage.fire({ ok: true });
    assert.equal((await read()).delivered, false);
    host.ports[0].onMessage.fire({ ok: true });
    assert.equal((await read()).delivered, true);
    host.time.advance(10000);
    const expired = await read();
    assert.equal(expired.delivered, false);
    assert.equal(expired.selectable, null);
});

const unrelatedTab = { id: 941, incognito: false, active: true };
const uncertainBackground = { background: true, phase: 'unconfirmed' };

test('an unrelated tab gets only the acknowledged service and mute, never a choice or a background refresh', async t => {
    const host = worker(t);
    host.show([unrelatedTab]);
    host.deliver(packet(1));
    await host.flush();
    host.delay(Promise.reject(Error('no content script')));
    const state = await host.panel({ panel: 'refresh' });
    assert.deepEqual(state, {
        background: true, provider: 'google-meet', phase: 'connected', mute: 'muted',
        delivered: true, supportsSelection: true, selected: false
    });
    assert.equal(await host.panel({ select: session(1) }), false);
    assert.deepEqual(host.calls, [{ id: unrelatedTab.id, target: { frameId: 0 }, body: { panel: 'refresh' } }]);
    assert.deepEqual(host.sent, [frame(packet(1))]);
});

test('a background status needs the latest ACK and expires from the original observation', async t => {
    const host = worker(t, { autoReply: false });
    host.show([unrelatedTab]);
    const read = () => host.panel({ panel: 'read' });
    host.time.advance(200);
    host.deliver(packet(1));
    await host.flush();
    assert.deepEqual(await read(), uncertainBackground);
    host.ports[0].onMessage.fire({ ok: true });
    assert.equal((await read()).mute, 'muted');
    host.deliver(packet(2, openMic));
    assert.deepEqual(await read(), uncertainBackground);
    host.ports[0].onMessage.fire({ ok: true });
    assert.equal((await read()).mute, 'unmuted');
    host.time.advance(9800);
    assert.deepEqual(await read(), uncertainBackground);
    host.time.advance(200);
    assert.equal(await read(), null);
});

test('a pending document, conflicting room or lost connector hides status without changing the active choice', async t => {
    const host = worker(t);
    host.deliver(packet(1));
    await host.flush();
    host.show([unrelatedTab]);
    const read = () => host.panel({ panel: 'read' });
    host.holdConfirmation(new Promise(() => {}));
    host.deliver({ navigated: { ...telemost(1), session: session(2) } },
        { ...homeSender, tab: { ...sender.tab, id: 433 } });
    assert.deepEqual(await read(), uncertainBackground);
    host.time.advance(600);
    assert.equal((await read()).provider, 'google-meet');
    const peer = { ...sender, url: 'https://teams.live.com/v2/', tab: { ...sender.tab, id: 822 } };
    host.deliver({ ...plain(1, call, session(3)), provider: 'microsoft-teams' }, peer);
    assert.deepEqual(await read(), { background: true, phase: 'multiple' });
    host.deliver({ ...plain(2, empty, session(3)), provider: 'microsoft-teams' }, peer);
    assert.equal((await read()).mute, 'muted');
    host.ports[0].disconnect();
    assert.deepEqual(await read(), uncertainBackground);
    host.show([{ ...unrelatedTab, incognito: true }]);
    assert.equal(await read(), null);
});

test('neither a late ACK nor a retained session can restore a closed or replaced tab', async t => {
    for (const basic of [false, true]) {
        for (const invalidate of [
            host => host.lifecycle.onRemoved.fire(sender.tab.id),
            host => host.lifecycle.onReplaced.fire(889, sender.tab.id),
            host => host.lifecycle.onUpdated.fire(sender.tab.id, { status: 'loading' })
        ]) {
            const host = worker(t, { autoReply: false });
            host.show([unrelatedTab]);
            if (basic) host.deliver({ ...plain(1), provider: 'microsoft-teams' }, { ...sender, url: 'https://teams.live.com/v2/' });
            else host.deliver(packet(1));
            await host.flush();
            invalidate(host);
            host.ports[0].onMessage.fire({ ok: true });
            assert.deepEqual(await host.panel({ panel: 'read' }), uncertainBackground);
        }
    }
});

test('a missing script on the call tab does not turn that tab into a background meeting', async t => {
    const host = worker(t);
    host.deliver(packet(1));
    await host.flush();
    assert.equal(await host.panel({ panel: 'read' }), null);
    host.show([unrelatedTab]);
    host.deliver(packet(2, openMic), { ...sender, documentId: 'different-document' });
    assert.deepEqual(await host.panel({ panel: 'read' }), uncertainBackground);
    assert.equal(host.sent.length, 1);
});

test('a late v1 event may reach the port but cannot replace the newer background status', async t => {
    const host = worker(t);
    host.show([unrelatedTab]);
    const from = { ...sender, url: 'https://teams.live.com/v2/' };
    host.deliver({ ...plain(2), provider: 'microsoft-teams' }, from);
    assert.equal((await host.panel({ panel: 'read' })).mute, 'muted');
    host.deliver({ ...plain(1, openMic), provider: 'microsoft-teams' }, from);
    assert.deepEqual(host.sent.map(event => event.sequence), [2, 1]);
    assert.deepEqual(await host.panel({ panel: 'read' }), uncertainBackground);
    host.deliver({ ...plain(3, openMic), provider: 'microsoft-teams' }, from);
    assert.equal((await host.panel({ panel: 'read' })).mute, 'unmuted');
});

test('no background status crosses an active tab change during the foreground read', async t => {
    const host = worker(t);
    host.deliver(packet(1));
    await host.flush();
    host.show([unrelatedTab]);
    let finish;
    host.delay(new Promise(resolve => { finish = resolve; }));
    const request = host.panel({ panel: 'read' });
    await new Promise(setImmediate);
    host.show([{ ...sender.tab, active: true }]);
    finish(undefined);
    assert.equal(await request, null);
});

test('an answer from a previously active meeting cannot expose its choice or counts on the new tab', async t => {
    for (const method of ['read', 'refresh']) {
        const host = worker(t);
        host.deliver(packet(1));
        await host.flush();
        let finish;
        host.delay(new Promise(resolve => { finish = resolve; }));
        const response = host.panel({ panel: method });
        await new Promise(setImmediate);
        host.show([unrelatedTab]);
        finish(packet(1));
        assert.equal(await response, null);
        assert.deepEqual(host.sent, [frame(packet(1))]);
    }
});

test('a v1 neutral ACK ends competition while an older connected frame stays unconfirmed in the panel', async t => {
    for (const [provider, url] of [['microsoft-teams', 'https://teams.live.com/v2/'], ['zoom', 'https://zoom.us/wc/12345678/join']]) {
        for (const phase of ['unknown', 'ended']) {
            const host = worker(t);
            host.show([unrelatedTab]);
            const from = { ...sender, url };
            const event = (sequence, snapshot) => host.deliver({ ...plain(sequence, snapshot), provider }, from);
            const read = () => host.panel({ panel: 'read' });
            event(1, call);
            assert.equal((await read()).mute, 'muted');
            event(3, { ...empty, phase });
            assert.equal(await read(), null);
            event(2, openMic);
            assert.deepEqual(await read(), uncertainBackground);
            assert.deepEqual(host.sent.map(x => x.sequence), [1, 3, 2]);
            host.show([{ ...sender.tab, active: true }]);
            host.delay(Promise.resolve({ ...plain(2, openMic), provider }));
            assert.equal(await read(), null);
            host.delay(null);
            host.show([unrelatedTab]);
            event(4, openMic);
            if (phase === 'unknown') {
                assert.equal((await read()).mute, 'unmuted');
            } else {
                assert.deepEqual(await read(), uncertainBackground);
            }
        }
    }
});

test('v1 panel history is bounded and cannot keep a retired call in competition', async t => {
    const page = tab(t);
    await settle(page);
    const { host } = page;
    const from = { ...sender, tab: { ...sender.tab, id: 774 }, url: 'https://teams.live.com/v2/' };
    const send = (id, sequence, snapshot) => host.deliver({ ...plain(sequence, snapshot, session(id)), provider: 'microsoft-teams' }, from);
    for (let id = 2; id <= 25; id++) {
        send(id, 1, call);
        send(id, 2, empty);
    }
    assert.equal((await host.panel({ panel: 'read' })).multiple, false);
    assert.equal(await host.panel({ select: session(1) }), true);
    host.show([unrelatedTab]);
    host.delay(Promise.resolve(undefined));
    page.fire('pagehide');
    await settle(page);
    send(26, 1, call);
    assert.deepEqual(await host.panel({ panel: 'read' }), uncertainBackground);
    page.time.advance(10000);
    send(26, 2, openMic);
    assert.equal((await host.panel({ panel: 'read' })).provider, 'microsoft-teams');
});

test('background status distinguishes selectable rooms from basic calls and requires a known document', async t => {
    for (const [provider, url, timed] of [
        ['google-meet', meet, true],
        ['yandex-telemost', 'https://telemost.yandex.ru/j/12345678', true],
        ['kontur-talk', 'https://team.ktalk.ru/First', true],
        ['microsoft-teams', 'https://teams.live.com/v2/', false],
        ['zoom', 'https://zoom.us/wc/12345678/join', false]
    ]) {
        for (const documentId of [undefined, 'current']) {
            const host = worker(t);
            host.show([unrelatedTab]);
            host.deliver({ ...(timed ? packet(1) : plain(1)), provider }, { ...sender, url, documentId });
            await host.flush();
            const result = await host.panel({ panel: 'read' });
            assert.deepEqual(result, documentId ? {
                background: true, phase: 'connected', provider, mute: 'muted',
                delivered: true, selected: false, supportsSelection: timed
            } : uncertainBackground, provider);
        }
    }
});

function popup(t, page, locale = 'en', send = request => page.host.panel(structuredClone(request))) {
    const contents = load('popup.html');
    const messages = JSON.parse(load('_locales/' + locale + '/messages.json'));
    const events = {};
    const nodes = [...contents.matchAll(/<([a-z0-9]+)\b([^>]*)>/g)].map(([, tag, raw]) => {
        const id = raw.match(/\bid="([^"]+)"/)?.[1];
        const text = raw.match(/data-text="([^"]+)"/)?.[1];
        return {
            id, tag, hidden: raw.includes('hidden'), disabled: raw.includes('disabled'),
            dataset: { text }, setAttribute(name, value) { this[name] = value; },
            addEventListener(type, fn) { this[type] = fn; }
        };
    });
    const byID = id => {
        const result = nodes.filter(n => n.id === id);
        assert.equal(result.length, 1, 'missing or duplicate markup for ' + id);
        return result[0];
    };
    const document = {
        documentElement: {}, getElementById: byID,
        querySelectorAll(selector) {
            assert.equal(selector, '[data-text]');
            return nodes.filter(n => n.dataset.text);
        }
    };
    const time = clock();
    const script = new vm.Script(load(manifest.action.default_popup.replace('.html', '.js')), { filename: 'popup.js' });
    const requests = [];
    const scope = context(t, {
        ...time, window: { addEventListener(type, fn) { events[type] = fn; } }, document,
        chrome: {
            i18n: { getUILanguage: () => locale, getMessage(key) {
                assert.ok(messages[key]?.message, 'missing localization ' + key);
                return messages[key].message;
            } },
            runtime: { getManifest: () => manifest, sendMessage(request) {
                requests.push(structuredClone(request));
                return send(request);
            } }
        }
    });
    script.runInContext(scope);
    assert.equal(document.documentElement.lang, locale);
    assert.equal(byID('version').textContent, manifest.version);
    return { node: byID, requests, time, close: () => events.pagehide(),
        click: () => byID('action').click(), text: id => byID(id).textContent };
}

test('the background popup follows only delivered mic changes and clears its view after expiry in both languages', async t => {
    for (const [locale, service, mic, unmuted, hint] of [
        ['ru', 'Google Meet · В другой вкладке', 'Микрофон выключен', 'Микрофон включён', /Откройте вкладку звонка/],
        ['en', 'Google Meet · In another tab', 'Microphone off', 'Microphone on', /Open the meeting tab/]
    ]) {
        const host = worker(t);
        host.show([unrelatedTab]);
        host.deliver(packet(1));
        await host.flush();
        const ui = popup(t, { host }, locale);
        await settle({ host });
        assert.equal(ui.text('service'), service);
        assert.equal(ui.text('headline'), mic);
        assert.match(ui.text('hint'), hint);
        assert.equal(ui.node('connection').dataset.state, 'online');
        assert.equal(ui.node('roster').hidden, true);
        assert.equal(ui.node('activity').hidden, true);
        assert.equal(ui.node('action').disabled, true);
        assert.equal(ui.node('action').hidden, true);
        ui.click();
        assert.equal(ui.requests.length, 1);
        host.deliver(packet(2, openMic));
        ui.time.advance(1500);
        await settle({ host });
        assert.equal(ui.text('headline'), unmuted);
        assert.equal(host.sent.length, 2);
        assert.ok(host.calls.every(row => row.id === unrelatedTab.id && !row.body.select));
        host.time.advance(10000);
        ui.time.advance(1500);
        await settle({ host });
        assert.equal(ui.node('service').hidden, true);
        assert.equal(ui.node('metrics').hidden, true);
        assert.equal(ui.node('action').hidden, false);
        assert.equal(ui.time.pending(), 0);
        ui.close();
    }
});

test('returning to the actual tab restores selection and switching away never reselects a meeting', async t => {
    const page = tab(t);
    await settle(page);
    const { host } = page;
    function switchToOtherTab() {
        host.show([unrelatedTab]);
        host.delay(Promise.resolve(undefined));
    }
    switchToOtherTab();
    const ui = popup(t, page);
    await settle(page);
    assert.equal(ui.node('action').hidden, true);
    host.show([{ ...sender.tab, active: true }]);
    host.delay(null);
    ui.time.advance(1500);
    await settle(page);
    assert.equal(ui.node('action').hidden, false);
    assert.equal(ui.node('action').dataset.state, 'choose');
    ui.click();
    await settle(page);
    assert.equal(host.sent.at(-1).pinned, true);
    const sent = host.sent.length;
    switchToOtherTab();
    ui.time.advance(1500);
    await settle(page);
    assert.match(ui.text('hint'), /Meeting tab selected/);
    assert.equal(ui.node('action').hidden, true);
    ui.click();
    assert.equal(host.sent.length, sent);
    assert.equal(ui.requests.filter(r => r.select).length, 1);
    ui.close();
});

test('the popup never suggests choosing a basic provider or shows a microphone in an ambiguous call', async t => {
    const host = worker(t);
    host.show([unrelatedTab]);
    host.deliver({ ...plain(1), provider: 'microsoft-teams' }, { ...sender, url: 'https://teams.live.com/v2/' });
    const ui = popup(t, { host });
    await settle({ host });
    assert.equal(ui.text('service'), 'Microsoft Teams · In another tab');
    assert.match(ui.text('hint'), /microphone control/);
    assert.equal(ui.node('action').hidden, true);
    host.deliver(packet(1, openMic, session(2)), { ...sender, tab: { ...sender.tab, id: 922 } });
    await host.flush();
    ui.time.advance(1500);
    await settle({ host });
    assert.equal(ui.text('headline'), 'Several meetings detected');
    assert.equal(ui.node('service').hidden, true);
    assert.equal(ui.node('metrics').hidden, true);
    assert.equal(ui.node('action').hidden, true);
    host.ports[0].disconnect();
    ui.time.advance(1500);
    await settle({ host });
    assert.equal(ui.text('headline'), 'Meeting status unconfirmed');
    assert.equal(ui.node('action').disabled, true);
    ui.close();
    assert.equal(ui.time.pending(), 0);
});

test('the actual RU and EN popup selects the current page, follows mute and releases timers on close', async t => {
    for (const [locale, mic, selected, on] of [
        ['ru', 'Микрофон выключен', 'Встреча выбрана', 'Микрофон включён'],
        ['en', 'Microphone off', 'Meeting selected', 'Microphone on']
    ]) {
        const page = tab(t);
        await settle(page);
        const ui = popup(t, page, locale);
        await settle(page);
        assert.equal(ui.text('headline'), mic);
        assert.equal(ui.text('service'), 'Google Meet');
        assert.equal(ui.text('people'), '2');
        assert.equal(ui.text('speaking'), '1');
        assert.equal(ui.node('action').dataset.state, 'choose');
        assert.equal(ui.node('presenting').hidden, true);
        ui.click();
        ui.click();
        await settle(page);
        assert.equal(ui.requests.filter(r => r.select).length, 1);
        assert.equal(ui.text('action'), selected);
        assert.equal(ui.node('action').disabled, true);
        assert.equal(page.host.sent.at(-1).pinned, true);
        page.snapshot = { ...call, participants: null, activeSpeakers: 0, mute: 'unmuted', sharing: 'active' };
        page.mutate(micChange('aria-label', { root: page.document }));
        ui.time.advance(1500);
        await settle(page);
        assert.equal(ui.text('headline'), on);
        assert.equal(ui.node('roster').hidden, true);
        assert.equal(ui.text('speaking'), '0');
        assert.equal(ui.node('presenting').hidden, false);
        assert.equal(page.scans.length, 4);
        ui.close();
        assert.equal(ui.time.pending(), 0);
    }
});

test('popup works locally without a native host and never claims the microphone is recorded', async t => {
    const page = tab(t, { snapshot: empty });
    page.host.setOffline(true);
    page.snapshot = call;
    const ui = popup(t, page);
    await settle(page);
    ui.time.advance(350);
    await settle(page);
    assert.equal(ui.text('headline'), 'Microphone off');
    assert.equal(ui.text('connection'), 'Not confirmed');
    assert.equal(ui.node('action').dataset.state, 'retry');
    assert.equal(ui.node('action').disabled, false);
    page.host.setOffline(false);
    ui.click();
    await settle(page);
    ui.time.advance(350);
    await settle(page);
    assert.equal(ui.node('action').dataset.state, 'choose');
    assert.equal(ui.requests.some(r => r.select), false);
    page.location.pathname = '/other';
    ui.click();
    await settle(page);
    assert.equal(ui.node('metrics').hidden, true);
    assert.match(ui.text('hint'), /changed/);
    assert.equal(page.host.sent.some(f => f.pinned), false);
    ui.close();
});

test('the panel distinguishes settings, pre-join, unavailable controls and observation-only providers', async t => {
    for (const [href, snapshot, expected, metric] of [
        ['https://meet.google.com/settings', call, 'No meeting detected', false],
        [meet, { ...empty, phase: 'lobby' }, 'Waiting for you to join', false],
        [meet, empty, 'Controls unavailable', false],
        ['https://teams.microsoft.com/v2/', call, 'Microphone off', true]
    ]) {
        const page = tab(t, { href, snapshot });
        const ui = popup(t, page);
        await settle(page);
        assert.equal(ui.text('headline'), expected);
        assert.equal(ui.node('metrics').hidden, !metric);
        assert.notEqual(ui.node('action').dataset.state, 'choose');
        ui.close();
    }
    const offline = popup(t, null, 'ru', () => Promise.reject(Error('missing content script')));
    await new Promise(setImmediate);
    assert.equal(offline.text('headline'), 'Встреча не найдена');
    assert.equal(offline.time.pending(), 0);
    let resolve;
    const closed = popup(t, null, 'en', () => new Promise(done => { resolve = done; }));
    closed.close();
    resolve({ ...call, provider: 'google-meet' });
    await new Promise(setImmediate);
    assert.equal(closed.time.pending(), 0);
    assert.equal(closed.text('headline'), 'Checking this tab…');
});

test('an unconfirmed departure or a v1 meeting prevents v2 selection until retirement or expiry', async t => {
    for (const neutral of [true, false]) {
        const page = tab(t);
        await settle(page);
        const host = page.host;
        const from = { ...sender, tab: { ...sender.tab, id: 991 }, url: 'https://teams.microsoft.com/v2/' };
        const emit = (i, data) => host.deliver({ ...plain(i, data, session(2)), provider: 'microsoft-teams' }, from);
        emit(1, call);
        const read = () => host.panel({ panel: 'read' });
        assert.equal((await read()).multiple, true);
        assert.equal((await read()).selectable, null);
        assert.equal(await host.panel({ select: session(1) }), false);
        if (neutral) emit(2, empty);
        host.lifecycle.onRemoved.fire(991);
        if (!neutral) {
            page.time.advance(9999);
            assert.equal((await read()).multiple, true);
            page.time.advance(1);
        }
        assert.equal((await read()).multiple, false);
        assert.equal(await host.panel({ select: session(1) }), true);
    }
});

test('a second room never inherits the tag or choice of a stale messaging context', async t => {
    for (const service of ['google-meet', 'yandex-telemost']) {
        const stage = service === 'google-meet' ? { page: tab(t, { initialURL: true }) } :
            stageFixture(t, { initialURL: true });
        stage.sample?.();
        const page = stage.page;
        await settle(page);
        await page.host.click();
        await settle(page);
        assert.equal(page.host.sent.at(-1).pinned, true);
        const code = service === 'google-meet' ? 'xyz-abcd-xyz' : '87654321';
        if (stage.iframe) {
            page.location.pathname = '/j/' + code;
            stage.iframe.src = home + 'private-join/' + code;
            stage.mount(stage.iframe, stage.iframe.src);
        } else page.location.pathname = '/' + code;
        page.fire('currententrychange');
        page.time.advance(90);
        await settle(page);
        const latest = page.host.sent.at(-1);
        assert.deepEqual(latest, frame(page.messages.at(-1), code));
        assert.equal(latest.pinned, false);
        assert.notEqual(latest.session, session(1));
        assert.equal((await page.host.panel({ panel: 'read' })).selected, false);
    }
    const page = tab(t, { href: 'https://meet.google.com/', initialURL: true });
    page.location.pathname = '/abc-defg-hij';
    page.fire('currententrychange');
    page.time.advance(90);
    await settle(page);
    assert.deepEqual(page.host.sent, [frame(page.messages[0])]);
});

test('Meet creation pages can attest to a later joined room in exactly the same active document', async t => {
    for (const href of ['https://meet.google.com/new', 'https://meet.google.com/new/?authuser=1']) {
        const page = tab(t, { href, initialURL: true, snapshot: { ...empty, phase: 'lobby' } });
        assert.equal(page.observing(), false);
        assert.equal(page.host.routes.provider(href), null);
        assert.equal(page.host.routes.room(href), null);
        assert.equal(page.host.hosts.length, 0);
        page.location.pathname = '/abc-defg-hij';
        page.fire('currententrychange');
        page.time.advance(90);
        await settle(page);
        assert.equal(page.host.hosts.length, 0);
        page.snapshot = call;
        page.mutate();
        page.time.advance(90);
        await settle(page);
        assert.equal(page.host.calls.length, 1);
        assert.deepEqual(page.host.calls[0].target, { frameId: 0, documentId: sender.documentId });
        assert.deepEqual(page.host.sent, [frame(page.messages[0])]);
        assert.equal(await page.host.click(), true);
        await settle(page);
        assert.equal(page.host.sent.at(-1).pinned, true);
        for (const mute of ['unmuted', 'muted']) {
            page.snapshot = { ...call, mute };
            page.mutate();
            page.time.advance(90);
            await settle(page);
            assert.deepEqual(page.host.sent.at(-1), frame(page.messages.at(-1), 'abc-defg-hij', true));
        }
        page.location.pathname = '/new';
        page.fire('currententrychange');
        page.time.advance(90);
        await settle(page);
        assert.equal(page.observing(), false);
        assert.equal(page.host.sent.at(-1).phase, 'unknown');
        assert.equal(page.host.sent.at(-1).pinned, false);
    }
});

test('creating a room alone cannot prove a call or relax the origin and document restrictions', async t => {
    const href = 'https://meet.google.com/new';
    const page = tab(t, { href, initialURL: true });
    page.host.deliver({ navigated: packet(1) }, { ...sender, origin: 'https://meet.google.com', url: href });
    await settle(page);
    assert.equal(page.host.sent.length, 0);
    assert.equal(page.host.hosts.length, 0);
    for (const url of ['https://meet.google.com/settings', 'https://meet.google.com/new/extra',
        'https://telemost.yandex.ru/new', 'https://other.meet.google.com/new', 'http://meet.google.com/new']) {
        assert.equal(page.host.routes.stageSource({ ...sender, origin: new URL(url).origin, url }, extension), false);
    }
    for (const patch of [{ documentId: '' }, { documentLifecycle: 'cached' }, { frameId: 5 },
        { tab: { ...sender.tab, incognito: true } }, { origin: 'https://other.invalid' }]) {
        const from = { ...sender, origin: 'https://meet.google.com', url: href, ...patch };
        assert.equal(page.host.routes.stageSource(from, extension), false);
    }
});

test('background replacement of the local microphone button preserves a 60 ms mute without timers', async t => {
    for (const service of ['google-meet', 'yandex-telemost']) {
        const stage = service === 'google-meet' ? { page: tab(t, { snapshot: openMic }) } : stageFixture(t);
        const { page } = stage;
        page.snapshot = openMic;
        stage.sample?.();
        await settle(page);
        page.document.hidden = true;
        const root = stage.child || page.document;
        const swap = remote => ({
            type: 'childList',
            target: { getRootNode: () => root,
                closest: s => remote && s.includes('listitem') || !remote && service === 'yandex-telemost' && s.includes('MicrophoneButton') },
            addedNodes: [micChange('title', { root, remote }).target]
        });
        page.snapshot = call;
        const scans = page.scans.length;
        page.mutate(swap(true));
        assert.equal(page.scans.length, scans);
        page.mutate(swap(false));
        page.time.advance(60);
        page.snapshot = openMic;
        page.mutate(swap(false));
        const frames = page.host.sent;
        assert.deepEqual(frames.map(x => x.mute), ['unmuted', 'muted', 'unmuted']);
        assert.equal(frames[2].sampledAtMs - frames[1].sampledAtMs, 60);
    }
});

test('a lost initial mute ACK retries promptly on the original session and never follows a new document', async t => {
    for (const navigating of [true, false]) {
        const host = worker(t, { autoReply: false });
        host.deliver(packet(1));
        await host.flush();
        host.ports[0].onMessage.fire({ ok: false });
        if (navigating) host.lifecycle.onUpdated.fire(sender.tab.id, { status: 'loading' });
        host.time.advance(30);
        await host.flush();
        assert.deepEqual(host.sent, navigating ? [frame(packet(1))] : [frame(packet(1)), frame(packet(1))]);
        if (!navigating) host.ports.at(-1).onMessage.fire({ ok: true });
        host.time.advance(4000);
        assert.equal(host.sent.length, navigating ? 1 : 2);
    }
});

test('an unresponsive tab cannot pin a later heartbeat or block the popup indefinitely', async t => {
    const page = tab(t);
    await settle(page);
    let finish;
    const host = page.host;
    host.delay(new Promise(resolve => { finish = resolve; }));
    const choice = host.panel({ select: session(1) });
    const status = host.panel({ panel: 'read' });
    await new Promise(setImmediate);
    page.time.advance(4000);
    assert.equal(host.sent.at(-1).pinned, false);
    host.time.advance(900);
    assert.equal(await choice, false);
    assert.equal(await status, null);
    finish(true);
    host.delay(null);
    await settle(page);
    page.time.advance(4000);
    assert.equal(host.sent.at(-1).pinned, false);
    assert.equal(await host.panel({ select: session(1) }), true);
});

test('late content injection can only establish a home-page room with a document-specific response', async t => {
    const host = worker(t);
    host.controls.addListener((request, from, reply) => {
        if (request.confirmStage === session(1)) reply('12345678');
    });
    host.deliver(telemost(1), homeSender);
    await settle({ host });
    assert.deepEqual(host.sent, [frame(telemost(1), '12345678')]);
    host.deliver({ ...telemost(2), session: session(2) }, homeSender);
    await settle({ host });
    assert.equal(host.sent.length, 1);
});

test('a refreshed count before a negative ACK cannot suppress the first muted sample', async t => {
    const host = worker(t, { autoReply: false });
    host.deliver(packet(1));
    await host.flush();
    host.time.advance(8);
    host.deliver(packet(2, { ...call, participants: 7 }, session(1), 8));
    host.ports[0].onMessage.fire({ ok: false });
    host.time.advance(30);
    await host.flush();
    assert.deepEqual(host.sent, [frame(packet(1)), frame(packet(1))]);
    host.ports.at(-1).onMessage.fire({ ok: true });
    host.time.advance(1000);
    assert.equal(host.sent.length, 2);
});

test('Kontur Talk sends local device actions immediately and the popup selects only the right room', async t => {
    for (const locale of ['en', 'ru']) {
        const page = tab(t, { href: 'https://a-test.ktalk.ru/Weekly_9?x=synthetic#ignored', realDOM: true });
        const panel = { querySelectorAll: s => s === '.toolbar-buttons' ? [center] : [] };
        const center = { parentElement: panel, matches: s => s === '._center' };
        const device = { parentElement: center };
        const button = (label, isLocal = false) => ({
            label, parentElement: { matches: s => s === '.main-button' },
            getAttribute(key) { return key === 'aria-label' ? this.label : null; },
            matches: selector => selector.includes('button'),
            closest(selector) {
                if (selector === '.toolbar-buttons') return center;
                if (selector === 'conference-toolbar-button') return { parentElement: isLocal ? device : center };
                if (selector === 'conference-device-button') return isLocal ? device : null;
                if (selector === 'conference-toolbar') return panel;
                return null;
            },
            checkVisibility: () => true, getBoundingClientRect: () => ({ width: 30, height: 30 })
        });
        const mic = button('Turn on microphone', true);
        const controls = [button('Leave meeting'), mic, button('Turn off camera', true)];
        page.document.querySelectorAll = selector => selector === 'conference-toolbar' ? [panel] :
            selector.includes('button') ? controls : [];
        page.mutate();
        page.time.advance(90);
        await settle(page);
        const observed = { ...empty, phase: 'connected', mute: 'muted' };
        const event = (n, mute, at) => ({ ...packet(n, { ...observed, mute }, session(1), at), provider: 'kontur-talk' });
        assert.deepEqual(page.host.sent, [frame(event(1, 'muted', 90), 'a-test/Weekly_9')]);
        const ui = popup(t, page, locale);
        await settle(page);
        assert.equal(ui.node('action').dataset.state, 'choose');
        assert.match(ui.text('hint'), locale === 'ru' ? /совместим/ : /compatible/);
        ui.click();
        await settle(page);
        assert.match(ui.text('hint'), locale === 'ru' ? /Проверьте синхронизацию/ : /Check microphone sync/);
        // The popup first refreshes the active tab, then resamples the chosen document.
        assert.deepEqual(page.host.sent.slice(1), [
            frame(event(2, 'muted', 90), 'a-test/Weekly_9'),
            frame(event(3, 'muted', 90), 'a-test/Weekly_9', true)
        ]);
        assert.equal(ui.node('action').disabled, true);
        page.time.advance(10);
        mic.label = 'Turn off microphone';
        page.mutate({ type: 'attributes', attributeName: 'aria-label', target: mic });
        await settle(page);
        assert.deepEqual(page.host.sent.at(-1), frame(event(4, 'unmuted', 100), 'a-test/Weekly_9', true));
        page.time.advance(20);
        mic.label = 'Turn on microphone';
        page.mutate({ type: 'attributes', attributeName: 'aria-label', target: mic });
        await settle(page);
        assert.deepEqual(page.host.sent.at(-1), frame(event(5, 'muted', 120), 'a-test/Weekly_9', true));
        assert.doesNotMatch(JSON.stringify(page.host.sent), /ktalk[.]ru|a-test|Weekly|synthetic|ignored/);
        controls.pop();
        controls.shift();
        page.mutate();
        page.time.advance(90);
        await settle(page);
        assert.equal(page.host.sent.at(-1).phase, 'unknown');
        assert.equal(page.host.sent.at(-1).pinned, false);
        ui.close();
    }
});

test('Kontur never selects a service page, a bare domain or a different tenant', async t => {
    const host = worker(t);
    const home = 'https://team.ktalk.ru/';
    const from = { ...sender, url: home, origin: new URL(home).origin };
    const data = { ...packet(1), provider: 'kontur-talk' };
    for (const path of ['settings', 'login', 'api', 'test-webrtc', 'new', 'r', 'a..b', 'a%2fb', 'a/b', 'a'.repeat(129)]) {
        assert.equal(host.routes.room(home + path), null);
        assert.equal(host.routes.checked(data, from, extension, 'team/' + path), null);
    }
    for (const url of ['https://ktalk.ru/room', 'https://app.ktalk.ru/room', 'https://www.ktalk.ru/room',
        'https://-bad.ktalk.ru/room', 'https://help.ktalk.ru/room', 'https://two.domains.ktalk.ru/room']) {
        assert.equal(host.routes.room(url), null);
    }
    for (const value of ['other/same', 'team/same/extra', 'team/same?other', 'team/same#other', 'team/same/', 'team/same\n']) {
        assert.equal(host.routes.checked(data, from, extension, value), null);
    }
    const page = tab(t, { href: home, initialURL: true });
    page.location.pathname = '/Weekly';
    page.fire('currententrychange');
    page.time.advance(90);
    await settle(page);
    assert.deepEqual(page.host.sent, [frame(page.messages[0], 'team/Weekly')]);
    await page.host.click();
    await settle(page);
    assert.equal(page.host.sent.at(-1).pinned, true);
    page.location.pathname = '/OtherRoom';
    page.fire('currententrychange');
    page.time.advance(90);
    await settle(page);
    assert.equal(page.host.sent.at(-1).pinned, false);
    assert.equal(page.host.sent.at(-1).roomTag, frame(page.messages.at(-1), 'team/OtherRoom').roomTag);
    const panel = await page.host.panel({ panel: 'read' });
    assert.equal(panel.selected, false);
});

test('Kontur requires a fresh selection after a second room, a document change or a lost toolbar', async t => {
    const href = 'https://office.ktalk.ru/RoomOne';
    const page = tab(t, { href });
    await settle(page);
    await page.host.click();
    await settle(page);
    assert.equal(page.host.sent.at(-1).pinned, true);
    const peer = { ...sender, url: 'https://another.ktalk.ru/RoomOne', tab: { ...sender.tab, id: 322 }, documentId: 'peer' };
    page.host.deliver({ ...packet(1, call, session(2)), provider: 'kontur-talk' }, peer);
    await settle(page);
    assert.notEqual(page.host.sent.at(-1).roomTag, page.host.sent[0].roomTag);
    const panel = await page.host.panel({ panel: 'read' });
    assert.equal(panel.multiple, true);
    assert.equal(panel.selected, false);
    assert.equal(panel.selectable, null);
    page.host.lifecycle.onUpdated.fire(sender.tab.id, { status: 'loading' });
    const prior = page.host.sent.length;
    assert.equal(await page.host.click(), false);
    assert.equal(page.host.sent.length, prior);

    // A short mute must keep its own timestamp. A delayed open is never delivered.
    const isolated = worker(t);
    const emit = (sequence, mute, elapsed) => isolated.deliver(
        { ...packet(sequence, { ...call, mute }, session(4), elapsed), provider: 'kontur-talk' },
        { ...sender, url: href });
    emit(1, 'unmuted', 0);
    await isolated.flush();
    isolated.time.advance(15);
    emit(2, 'muted', 15);
    isolated.time.advance(650);
    emit(3, 'unmuted', 35);
    await isolated.flush();
    assert.deepEqual(isolated.sent.map(e => [e.sequence, e.mute, e.sampledAtMs - epoch]),
        [[1, 'unmuted', 0], [2, 'muted', 15]]);
});

test('a second call clears the actual choice, including any queued heartbeat and later retirement', async t => {
    const page = tab(t, { href: 'https://team.ktalk.ru/First' });
    await settle(page);
    assert.equal(await page.host.click(), true);
    await settle(page);
    assert.equal(page.host.sent.at(-1).pinned, true);
    const peer = { ...sender, url: 'https://teams.microsoft.com/v2/', tab: { ...sender.tab, id: 990 } };
    const other = (n, state) => page.host.deliver({ ...plain(n, state, session(3)), provider: 'microsoft-teams' }, peer);
    other(1, call);
    page.snapshot = openMic;
    page.mutate();
    page.time.advance(90);
    await settle(page);
    assert.equal(page.host.sent.at(-1).pinned, false);
    other(2, empty);
    const after = await page.host.panel({ panel: 'read' });
    assert.equal(after.selected, false);
    assert.equal(after.selectable, session(1));
    page.time.advance(4000);
    await settle(page);
    assert.equal(page.host.sent.at(-1).pinned, false);
    assert.equal(await page.host.click(), true);
    await settle(page);
    assert.equal(page.host.sent.at(-1).pinned, true);
});

test('a delayed Kontur room confirmation preserves an intervening short mute', async t => {
    const host = worker(t);
    const href = 'https://team.ktalk.ru/Before';
    const from = { ...sender, url: href, origin: new URL(href).origin };
    host.controls.addListener((body, sender, reply) => reply('team/Actual'));
    const send = (n, state) => host.deliver({ navigated: { ...packet(n, state, session(1),
        host.time.Date.now() - epoch), provider: 'kontur-talk' } }, from);
    send(1, openMic);
    host.time.advance(10);
    send(2, call);
    host.time.advance(60);
    send(3, openMic);
    await settle({ host });
    assert.deepEqual(host.sent.map(v => [v.sequence, v.mute, v.sampledAtMs - epoch]),
        [[2, 'muted', 10], [3, 'unmuted', 70]]);
    for (const v of host.sent) assert.equal(v.roomTag, frame(v, 'team/Actual').roomTag);
});

test('a freeze retires a queued open but delivers the preceding close once on the same document', async t => {
    const host = await awaitingOpen(t);
    const port = host.ports[0];
    const mute = packet(2, call, session(1), 13);
    host.deliver(mute);
    host.time.advance(20);
    host.deliver(packet(3, empty, session(1), 33));
    host.time.advance(20);
    port.onMessage.fire({ ok: true });
    assert.deepEqual(host.sent[1], frame(mute));
    port.onMessage.fire({ ok: true });
    assert.deepEqual(host.sent[2], frame(packet(3, empty, session(1), 33)));
    port.onMessage.fire({ ok: true });
    host.time.advance(1200);
    assert.equal(host.sent.length, 3);
});

test('an intermediate Kontur route retires the choice even if the page returns before a timer', async t => {
    const page = tab(t, { href: 'https://team.ktalk.ru/First', initialURL: true });
    await settle(page);
    await page.host.click();
    await settle(page);
    const prior = page.host.sent.at(-1);
    assert.equal(prior.pinned, true);
    page.location.pathname = '/Second';
    page.fire('currententrychange');
    page.location.pathname = '/First';
    page.fire('currententrychange');
    page.time.advance(90);
    await settle(page);
    assert.equal(page.host.sent.at(-1).pinned, false);
    assert.notEqual(page.host.sent.at(-1).session, prior.session);
    assert.notEqual(page.host.sent.at(-1).roomTag, prior.roomTag);
});

test('a toolbar replaced in a background Kontur tab still reports a sixty millisecond mute', async t => {
    const page = tab(t, { href: 'https://team.ktalk.ru/First', snapshot: openMic });
    await settle(page);
    page.document.hidden = true;
    const replace = state => {
        page.snapshot = state;
        const strip = { matches: s => s.includes('conference-toolbar') };
        page.mutate({ type: 'childList', addedNodes: [strip], target: { closest: () => null } });
    };
    replace(call);
    page.time.advance(60);
    replace(openMic);
    await settle(page);
    assert.deepEqual(page.host.sent.map(e => [e.mute, e.sampledAtMs - epoch]),
        [['unmuted', 0], ['muted', 0], ['unmuted', 60]]);
});

test('while resampling times out no unconfirmed observation is sent as a selected tab', async t => {
    const page = tab(t, { href: 'https://team.ktalk.ru/First', snapshot: openMic });
    await settle(page);
    let resume;
    const wait = new Promise(resolve => { resume = resolve; });
    page.host.holdResample(wait);
    const selecting = page.host.click();
    await new Promise(setImmediate);
    page.snapshot = { ...openMic, participants: 5 };
    page.mutate();
    page.time.advance(90);
    await settle(page);
    page.host.time.advance(900);
    assert.equal(await selecting, false);
    assert.equal(page.host.sent.some(e => e.pinned), false);
    resume(true);
    await settle(page);
    assert.equal(page.host.sent.some(e => e.pinned), false);
});

test('a late Kontur content script gets the actual room even when Chrome reports a prior named room', async t => {
    const page = tab(t, { href: 'https://team.ktalk.ru/Second', senderURL: 'https://team.ktalk.ru/First' });
    await settle(page);
    assert.equal(page.host.calls.length, 1);
    assert.deepEqual(page.host.calls[0].body, { confirmStage: session(1) });
    assert.deepEqual(page.host.sent, [frame(page.messages[0], 'team/Second')]);
    assert.equal(await page.host.click(), true);
    await settle(page);
    assert.deepEqual(page.host.sent.at(-1), frame(page.messages.at(-1), 'team/Second', true));
});

test('a fresh mute at resample is delivered before the selection is confirmed', async t => {
    const page = tab(t, { href: 'https://team.ktalk.ru/Room', snapshot: openMic });
    await settle(page);
    page.time.advance(50);
    page.snapshot = call;
    const choice = page.host.click();
    await settle(page);
    assert.equal(await choice, true);
    assert.equal(page.host.sent[1].mute, 'muted');
    assert.equal(page.host.sent[1].pinned, false);
    assert.equal(page.host.sent.at(-1).pinned, true);
    assert.equal(page.host.sent.at(-1).sampledAtMs, epoch + 50);
});

test('a stale selection reply cannot undo a brief competing call or a later mute', async t => {
    for (const conflict of [true, false]) {
        const page = tab(t, { href: 'https://team.ktalk.ru/First', snapshot: openMic });
        await settle(page);
        let finish;
        page.host.holdResample(new Promise(resolve => { finish = resolve; }));
        const selecting = page.host.click();
        await new Promise(setImmediate);
        assert.equal(page.host.calls.at(-1).body.resample, session(1));
        const before = page.host.sent.length;
        if (conflict) {
            const peer = { ...sender, url: 'https://teams.live.com/v2/', tab: { ...sender.tab, id: 991 } };
            for (const [n, state] of [[1, call], [2, empty]]) {
                page.host.deliver({ ...plain(n, state, session(3)), provider: 'microsoft-teams' }, peer);
            }
        } else {
            page.snapshot = call;
            page.mutate();
            page.time.advance(90);
        }
        await settle(page);
        finish({ ...packet(2, openMic), provider: 'kontur-talk' });
        assert.equal(await selecting, false);
        assert.ok(page.host.sent.slice(before).every(v => !v.pinned && v.mute !== 'unmuted'));
        assert.equal((await page.host.panel({ panel: 'read' })).selected, false);
    }
});

test('repeated closes during initial Kontur verification retain the earliest timestamp', async t => {
    const host = worker(t);
    const href = 'https://team.ktalk.ru/Room';
    host.controls.addListener((body, source, reply) => reply('team/Room'));
    for (let i = 1; i <= 5; i++) {
        const changed = { ...call, participants: i };
        const message = { ...packet(i, changed, session(1), host.time.Date.now() - epoch), provider: 'kontur-talk' };
        host.deliver({ navigated: message }, { ...sender, url: href, origin: new URL(href).origin });
        host.time.advance(10);
    }
    await settle({ host });
    assert.deepEqual(host.sent.map(x => [x.sequence, x.sampledAtMs - epoch]), [[1, 0], [5, 40]]);
});

test('a brief loss and return of controls while awaiting an ACK does not erase the first close', async t => {
    for (const gap of [false, true]) {
        const host = worker(t, { autoReply: false });
        const href = 'https://team.ktalk.ru/Verified';
        const send = (n, state) => host.deliver({ ...packet(n, state, session(1), host.time.Date.now() - epoch),
            provider: 'kontur-talk' }, { ...sender, url: href });
        send(1, openMic);
        await host.flush();
        const first = host.ports[0];
        host.time.advance(10);
        send(2, call);
        host.time.advance(20);
        send(3, empty);
        host.time.advance(10);
        send(4, openMic);
        if (gap) {
            host.time.advance(70);
            await host.flush();
        } else first.onMessage.fire({ ok: true });
        const close = host.sent[1];
        assert.equal(close?.mute, 'muted');
        assert.equal(close.sampledAtMs, epoch + 10);
        assert.equal(close.sequence, 2);
        assert.equal(close.pinned, false);
        const later = host.ports.at(-1);
        later.onMessage.fire({ ok: true });
        later.onMessage.fire({ ok: true });
        if (!gap) assert.deepEqual(host.sent.map(x => x.mute), ['unmuted', 'muted', 'unknown', 'unmuted']);
        else assert.deepEqual(host.sent.map(x => x.mute), ['unmuted', 'muted']);
    }
});

test('a competing room still waiting for its live document forbids selection and revokes the old choice', async t => {
    for (const initiallyChosen of [true, false]) {
        const page = tab(t, { href: 'https://team.ktalk.ru/Room', snapshot: call });
        await settle(page);
        if (initiallyChosen) assert.equal(await page.host.click(), true);
        await settle(page);
        const host = page.host;
        const peer = { ...sender, url: 'https://other.ktalk.ru/Room', origin: 'https://other.ktalk.ru',
            documentId: 'peer', tab: { ...sender.tab, id: 991 } };
        let finish;
        host.holdConfirmation(new Promise(resolve => { finish = resolve; }));
        const other = { ...packet(1, call, session(3)), provider: 'kontur-talk' };
        host.deliver({ navigated: other }, peer);
        const conflict = await host.panel({ panel: 'read' });
        assert.equal(conflict.multiple, true);
        assert.equal(conflict.selected, false);
        assert.equal(conflict.selectable, null);
        assert.equal(await host.panel({ select: session(1) }), false);
        page.snapshot = openMic;
        page.mutate();
        page.time.advance(90);
        await settle(page);
        assert.equal(host.sent.at(-1).pinned, false);
        finish('other/Room');
        await settle(page);
        assert.equal(host.sent.at(-1).session, session(3));
        assert.equal(host.sent.at(-1).pinned, false);
        host.deliver({ navigated: { ...other, ...empty, sequence: 2 } }, peer);
        await settle(page);
        assert.equal((await host.panel({ panel: 'read' })).selected, false);
    }
});

test('a synchronous port error has not yet posted the muted boundary before a freeze', async t => {
    for (const resumed of [true, false]) {
        const host = await awaitingOpen(t);
        const port = host.ports[0];
        const close = packet(2, call, session(1), 13);
        host.deliver(close);
        host.time.advance(20);
        host.deliver(packet(3, empty, session(1), 33));
        if (resumed) host.deliver(packet(4, openMic, session(1), 33));
        port.failed = true;
        port.onMessage.fire({ ok: true });
        host.time.advance(29);
        assert.equal(host.sent.length, 1);
        host.time.advance(1);
        assert.deepEqual(host.sent, [frame(packet(1, openMic)), frame(close)]);
        host.ports[1].onMessage.fire({ ok: true });
        host.time.advance(1200);
        assert.equal(host.sent.length, 2);
    }
});
