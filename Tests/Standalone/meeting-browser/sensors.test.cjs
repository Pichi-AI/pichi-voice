'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const sensors = require('../../../tools/meeting-browser/sensors.js');
const { inspect } = sensors;
const unknown = { phase: 'unknown', mute: 'unknown', sharing: 'unknown', participants: null, activeSpeakers: null };
const connected = { ...unknown, phase: 'connected', mute: 'muted' };

// Minimal DOM substitute for synthetic controls. No browser or remote meeting is required.
function element(tag, attributes = {}, ...children) {
    const node = {
        tag, attributes, children,
        childNodes: children, firstChild: children[0] ?? null, nodeType: 1,
        getAttribute(key) { return this.attributes[key] ?? null; },
        matches(selector) {
            return selector.split(',').some(part => {
                // Simple ancestor and direct-child selectors for the Telemost light DOM.
                const direct = part.lastIndexOf(' > ');
                if (direct >= 0) return this.matches(part.slice(direct + 3)) && this.parentElement?.matches(part.slice(0, direct));
                const space = part.lastIndexOf(' ');
                if (space >= 0) return this.matches(part.slice(space + 1)) && !!this.parentElement?.closest(part.slice(0, space));
                if (part.startsWith('.')) return (this.attributes.class || '').split(/\s+/).includes(part.slice(1));
                if (part.startsWith('#')) return this.attributes.id === part.slice(1);
                if (!part.startsWith('[')) return part === this.tag;
                const [, key, op, value] = /^\[([\w-]+)(?:(\*?=)"(.*?)")?\]$/.exec(part);
                if (!op) return key in this.attributes;
                if (op === '*=') return (this.attributes[key] || '').includes(value);
                return this.attributes[key] === value;
            });
        },
        closest(selector) {
            for (let n = this; n; n = n.parentElement) if (n.matches(selector)) return n;
            return null;
        },
        contains(child) {
            for (let n = child; n; n = n.parentElement) if (n === this) return true;
            return false;
        },
        querySelectorAll(selector) {
            return this.children.flatMap(n => [...(n.matches(selector) ? [n] : []), ...n.querySelectorAll(selector)]);
        },
        checkVisibility() { return !this.closest('[invisible]'); },
        getBoundingClientRect() { return { width: this.attributes.width ?? 20, height: 20 }; }
    };
    for (const child of children) child.parentElement = node;
    return node;
}
function text(tag, label) {
    const node = element(tag);
    node.firstChild = { nodeType: 3, nodeValue: label, length: label.length };
    node.childNodes = [node.firstChild];
    return node;
}
const doc = (...nodes) => element('body', {}, ...nodes);
const button = (label, attrs = {}) => element('button', { 'aria-label': label, ...attrs });
const bar = (...nodes) => element('div', { role: 'toolbar' }, ...nodes);
const wrap = (cls, ...nodes) => element('div', { class: cls }, ...nodes);
const call = (...nodes) => bar(button('Leave call'), button('Turn on microphone'), ...nodes);
const meet = (...nodes) => inspect(doc(...nodes), 'google-meet');
const tele = (...nodes) => inspect(doc(...nodes), 'yandex-telemost');
const teleBar = (sep, exit = 'Выйти из встречи', mic = 'Включить микрофон', ...extra) =>
    wrap('wrapper toolbar' + sep + '123',
        wrap('left', wrap('MicrophoneButton' + sep + 'hash', wrap('container', button(mic)))),
        wrap('right', wrap('endCallButtonWrapper' + sep + 'hash', button(exit))), ...extra);

test('same export in browser and Node, empty or disconnected documents fail closed', () => {
    assert.equal(sensors, globalThis.PichiMeetingSensors);
    assert.deepEqual(meet(), unknown);
    assert.deepEqual(inspect(null, 'zoom'), unknown);
    assert.deepEqual(inspect({ querySelectorAll() { throw Error('frame detached'); } }, 'google-meet'), unknown);
    for (const provider of ['other', 'toString', '__proto__', null]) {
        assert.deepEqual(inspect(doc(call()), provider), unknown);
    }
});

test('a command describes the next action, including title, shortcut and switch controls', () => {
    assert.deepEqual(meet(call()), connected);
    assert.deepEqual(meet(bar(element('span', { role: 'switch', title: ' Turn off  microphone (Ctrl+D)' }),
        button('Покинуть звонок'))), { ...connected, mute: 'unmuted' });
    assert.deepEqual(inspect(doc(wrap('footer__inner', button('Unmute my audio (⌘ + M)'), button('Leave'))), 'zoom'), connected);
    assert.deepEqual(inspect(doc(bar(button('Выйти из конференции'), button('Выключить микрофон'))), 'kontur-talk'),
        { ...connected, mute: 'unmuted' });
    assert.deepEqual(inspect(doc(element('div', { id: 'horizontalMiddleEnd' },
        button('Leave', { id: 'hangup-button' }), button('Unmute mic', { id: 'microphone-button' }))), 'microsoft-teams'), connected);
});

test('prejoin and settings do not expose call metadata', () => {
    for (const [provider, join] of [['zoom', 'Start'], ['microsoft-teams', 'Join now'], ['google-meet', 'Ask to join'],
        ['kontur-talk', 'Присоединиться к встрече'], ['yandex-telemost', 'Подключиться']]) {
        assert.deepEqual(inspect(doc(bar(text('button', join), button('Включить микрофон'), button('Участники 42'))), provider),
            { ...unknown, phase: 'lobby' });
    }
    assert.deepEqual(meet(call(), button('Join now')), unknown);
    assert.deepEqual(meet(bar(button('Turn off microphone'), button('Turn on camera'))), unknown);
    assert.deepEqual(inspect(doc(bar(button('Leave'), button('Audio'))), 'zoom'), unknown);
    assert.deepEqual(inspect(doc(bar(button('Leave'), button('Mute mic'), button('Resume call'))), 'microsoft-teams'), unknown);
});

test('only corroborated end state and no stale controls', () => {
    const ended = () => text('h1', 'You left the meeting');
    assert.deepEqual(meet(ended(), text('button', 'Rejoin')), { ...unknown, phase: 'ended' });
    assert.deepEqual(meet(ended()), unknown);
    assert.deepEqual(meet(button('Rejoin')), unknown);
    assert.deepEqual(meet(ended(), button('Rejoin'), call()), unknown);
});

test('hidden and disabled nodes do not confirm a call or contradict a visible local button', () => {
    for (const attrs of [{ hidden: '' }, { invisible: '' }, { inert: '' }, { 'aria-hidden': 'true' },
        { disabled: '' }, { 'aria-disabled': 'true' }]) {
        assert.deepEqual(meet(element('div', attrs, call())), unknown);
        assert.deepEqual(meet(call(element('span', attrs, button('Turn off microphone')))), connected);
    }
    assert.deepEqual(meet(bar(button('Leave call'), button('Turn on microphone', { width: 0 }))), unknown);
    const background = doc(call());
    background.hidden = true;
    assert.deepEqual(inspect(background, 'google-meet'), connected);
});

test('reject remote mutes, duplicate and conflicting controls, and unrelated toolbars', () => {
    assert.deepEqual(meet(bar(button('Leave call')), bar(button('Turn on microphone'))), unknown);
    assert.deepEqual(meet(bar(button('Leave call'), element('div', { role: 'row' }, button('Turn on microphone')))), unknown);
    assert.deepEqual(meet(call(), wrap('oZRSLe', button('Turn off microphone'))), { ...connected, activeSpeakers: 0 });
    assert.deepEqual(meet(call(button('Turn off microphone'))), unknown);
    assert.deepEqual(meet(call(button('Turn on microphone'))), unknown);
    assert.deepEqual(meet(call(), call()), unknown);
    assert.deepEqual(meet(bar(button('Leave call'), button('Turn on microphone', { title: 'Turn off microphone' }))), unknown);
    assert.deepEqual(inspect(doc(bar(button('Leave'), button('Mute (guest)'))), 'zoom'), unknown);
});

test('unlabelled compact bar requires a camera, and cannot span the page', () => {
    assert.deepEqual(meet(wrap('x', button('Leave call'), button('Turn on microphone'))), unknown);
    assert.deepEqual(meet(button('Leave call'), button('Turn on microphone'), button('Turn off camera')), unknown);
    assert.deepEqual(meet(wrap('x', button('Leave call'), button('Turn on microphone'), button('Turn off camera'))), connected);
});

test('Telemost requires local microphone and leave wrappers in the same toolbar', () => {
    for (const sep of ['_', '-']) {
        assert.deepEqual(tele(teleBar(sep), wrap('selfView' + sep + 'id', button('Выключить микрофон')),
            wrap('participant', button('Выключить микрофон'))), connected);
        assert.deepEqual(tele(teleBar(sep, 'Выйти из встречи', 'Выключить микрофон')), { ...connected, mute: 'unmuted' });
        for (const preview of ['Завершить звонок', 'End call']) assert.deepEqual(tele(teleBar(sep, preview)), unknown);
        assert.deepEqual(tele(teleBar(sep), button('Подключиться')), unknown);
        assert.deepEqual(tele(teleBar(sep, undefined, undefined, wrap('MicrophoneButton' + sep + 'b', button('Выключить микрофон')))), unknown);
    }
    const exit = () => wrap('endCallButtonWrapper_a', button('Выйти из встречи'));
    assert.deepEqual(tele(wrap('toolbar_a', exit()), wrap('toolbar_b', wrap('MicrophoneButton_a', button('Включить микрофон')))), unknown);
    assert.deepEqual(tele(wrap('toolbar_a', exit(), wrap('MicrophoneButtonOutside', button('Включить микрофон')))), unknown);
    assert.deepEqual(tele(wrap('toolbar_a', button('Выйти из встречи'), wrap('MicrophoneButton_a', button('Включить микрофон')))), unknown);
});

test('local share is only an explicit command, and conflicting evidence is unknown', () => {
    assert.equal(meet(call(button('Share screen'))).sharing, 'unknown');
    assert.equal(meet(call(button('Показать экран'))).sharing, 'unknown');
    assert.equal(meet(call(), bar(button('Stop presenting'))).sharing, 'unknown');
    assert.equal(meet(call(button('Stop presenting'))).sharing, 'active');
    assert.equal(meet(call(button('Начать демонстрацию экрана'))).sharing, 'inactive');
    assert.equal(meet(call(button('Stop presenting'), button('Start sharing your screen'))).sharing, 'unknown');
});

test('roster is a bounded unambiguous explicit count, never the tile count', () => {
    assert.equal(meet(call(), text('h2', 'Участники 2')).participants, 2);
    assert.equal(meet(call(button('Contributors 1'))).participants, 1);
    assert.equal(meet(call(button('Show everyone (100000)'))).participants, 100000);
    assert.equal(meet(call(button('People (3)'), button('Participants: 4'))).participants, null);
    assert.equal(meet(call(button('People (0)'), button('Participants 100001'))).participants, null);
    assert.equal(inspect(doc(bar(button('Leave'), button('Unmute'), button('Open the participants list pane, 2 participants'))), 'zoom').participants, 2);
});

test('deduplicate visible Meet speaking cues and match Telemost class tokens exactly', () => {
    const tile = () => wrap('oZRSLe', wrap('kssMZb'), wrap('v5h6Xc'));
    assert.deepEqual(meet(call(), tile(), wrap('oZRSLe'), wrap('oZRSLeNotATile', wrap('kssMZb')),
        element('div', { hidden: '' }, tile())), { ...connected, activeSpeakers: 1 });
    assert.equal(meet(call(), wrap('oZRSLe')).activeSpeakers, 0);
    assert.equal(meet(call(), ...Array.from({ length: 65 }, tile)).activeSpeakers, null);
    assert.equal(tele(teleBar('_'), wrap('rootTeleMessenger_1 rootStroke_1'),
        wrap('rootTeleMessenger-2 rootStroke-2'), wrap('otherrootTeleMessenger_3 rootStroke_3')).activeSpeakers, 2);
});

test('no document text, URLs, chat contents, tile labels or private fields in payload', () => {
    const fail = () => assert.fail('unexpected private read');
    const chat = button('Leave call');
    const name = button('Turn off microphone');
    const page = doc(call(), element('div', { role: 'log' }, chat), wrap('oZRSLe', name));
    let read = false;
    for (const n of [chat, name]) {
        const original = n.getAttribute;
        n.getAttribute = function (key) {
            if (key !== 'class') read = true;
            return original.call(this, key);
        };
    }
    Object.defineProperties(page, { URL: { get: fail }, innerText: { get: fail }, textContent: { get: fail } });
    assert.deepEqual(inspect(page, 'google-meet'), { ...connected, activeSpeakers: 0 });
    assert.equal(read, false);
});

test('a single button cannot provide both camera and mic, or mic and sharing', () => {
    const duplicate = title => button('Turn on microphone', { title });
    assert.deepEqual(meet(wrap('x', button('Leave call'), duplicate('Turn off camera'))), unknown);
    assert.deepEqual(meet(bar(button('Leave call'), duplicate('Stop presenting'))), unknown);
    assert.deepEqual(meet(wrap('x', button('Leave call'), button('Turn on microphone'), bar(button('Turn on camera')))), unknown);
});

test('bounded control scans fail closed on oversized documents', () => {
    assert.deepEqual(meet(call(), ...Array.from({ length: 512 }, () => button('Other'))), unknown);
});

const div = (...children) => element('div', {}, ...children);
const meetingControls = (muted, flag) => div(
    div(div(button('Leave call'))),
    div(button(muted ? 'Turn on microphone' : 'Turn off microphone', { 'data-is-muted': flag }),
        button('Turn off camera'), button('Share screen'), button('People')),
    ...Array.from({ length: 5 }, () => button('Other'))
);
const contributors = (value, props = {}) => element('div', { role: 'button', 'aria-expanded': 'true', ...props },
    div(text('div', 'Contributors'), text('div', value)), element('span'), element('span'));

test('Meet ten-control group three ancestors up corroborates local mute with data-is-muted', () => {
    for (const muted of [true, false]) {
        const controls = meetingControls(muted, String(muted));
        assert.equal(controls.querySelectorAll('button').length, 10);
        assert.deepEqual(meet(controls), { ...connected, mute: muted ? 'muted' : 'unmuted' });
        assert.deepEqual(meet(meetingControls(muted, String(!muted))), unknown);
        assert.deepEqual(meet(meetingControls(muted, 'ambiguous')), unknown);
    }
    assert.deepEqual(meet(bar(button('Leave call'), button('Microphone', { 'data-is-muted': 'true' }))), unknown);
});

test('Meet Contributors count comes from the expanded header only, never participant labels or a generic People button', () => {
    const sample = (...nodes) => meet(meetingControls(true, 'true'), ...nodes);
    assert.deepEqual(sample(element('aside', {}, contributors('1'))), { ...connected, participants: 1 });
    assert.deepEqual(sample(contributors('10'), button('Participants 11')), connected);
    assert.deepEqual(sample(contributors('10'), contributors('12')), connected);
    for (const value of ['0', '100001', '12.5', '1 participant', '-1']) {
        assert.deepEqual(sample(contributors(value)), connected);
    }
    for (const properties of [{ 'aria-expanded': 'false' }, { 'aria-label': 'Other' }, { hidden: '' }]) {
        assert.deepEqual(sample(contributors('4', properties)), connected);
    }
    const chat = contributors('2');
    const nested = contributors('3');
    const row = contributors('4');
    for (const node of [chat, nested, row]) {
        Object.defineProperty(node.children[0].children[0].firstChild, 'nodeValue', {
            get() { assert.fail('unexpected text access outside the expanded header'); }
        });
    }
    assert.deepEqual(sample(element('div', { role: 'log' }, chat), wrap('oZRSLe', nested),
        element('div', { role: 'row' }, row)), { ...connected, activeSpeakers: 0 });
});

const widget = (...markers) => wrap('yamb-call-widget-placement', element('div', { role: 'button' }, div(...markers)));
const lightCount = label => {
    const counter = text('span', label);
    counter.attributes.class = 'generated-style';
    return widget(counter);
};
function shadowCall(...light) {
    const host = div();
    host.ownerDocument = doc(wrap('yamb-windowed-meeting', div(div(host))), ...light);
    const root = element('#shadow-root', {}, teleBar('_'));
    host.shadowRoot = root;
    root.host = host;
    return root;
}
const teleRoot = root => inspect(root, 'yandex-telemost');

test('Telemost binds a light-DOM count to a unique shadow toolbar and accepts all three Russian plural forms', () => {
    for (const [label, count] of [['1 участник', 1], ['2 участника', 2], ['11\u00a0участников', 11]]) {
        assert.deepEqual(teleRoot(shadowCall(lightCount(label))), { ...connected, participants: count });
    }
    const controls = shadowCall(lightCount('2 участника'));
    controls.children.push(button('Участники 3'));
    assert.deepEqual(teleRoot(controls), connected);
});

test('Telemost rejects detached hosts, duplicate widgets or counts, hidden markers and unrelated text', () => {
    const count = () => lightCount('2 участника');
    const detached = shadowCall(count());
    detached.host.shadowRoot = null;
    const other = shadowCall(count());
    other.host.ownerDocument = shadowCall(count()).host.ownerDocument;
    const hidden = text('span', '2 участника');
    hidden.attributes.hidden = '';
    const named = text('span', '3 участника');
    named.attributes.class = 'private';
    named.attributes.role = 'log';
    Object.defineProperty(named.firstChild, 'nodeValue', { get() { assert.fail('unexpected private text access'); } });
    for (const root of [
        detached, other, shadowCall(count(), count()), shadowCall(count(), wrap('yamb-windowed-meeting', div(div(div())))),
        shadowCall(widget(text('span', '1 участник'), text('span', '1 участник'))), shadowCall(widget(hidden, named)),
        shadowCall(text('span', '2 участника')), shadowCall(lightCount('0 участников')),
        shadowCall(lightCount('100001 участников')), shadowCall(lightCount('2 участника в чате'))
    ]) assert.deepEqual(teleRoot(root), connected);
});

function framedCall(...widgets) {
    const frame = element('iframe');
    frame.ownerDocument = doc(wrap('yamb-windowed-meeting', frame), ...widgets);
    const root = doc(teleBar('_'), wrap('participant', button('Выключить микрофон')));
    root.defaultView = { frameElement: frame };
    frame.contentDocument = root;
    return { root, frame };
}

test('Telemost reads only the inner toolbar and a unique outer roster, ignoring the widget microphone and call timer', () => {
    const side = wrap('yamb-call-widget-placement',
        button('Выключить микрофон'), button('Завершить звонок'),
        wrap('yamb-call-widget__time', text('span', '02:27')),
        element('div', { role: 'button' }, div(text('span', '1 участник'))));
    const { root, frame } = framedCall(side);
    assert.deepEqual(teleRoot(root), { ...connected, participants: 1 });
    assert.deepEqual(teleRoot(frame.ownerDocument), unknown);
    assert.deepEqual(teleRoot(framedCall(lightCount('1 участник'), lightCount('2 участника')).root), connected);
    // Even a fully labelled duplicate toolbar in the widget cannot authorize unmute.
    assert.deepEqual(tele(wrap('yamb-call-widget-placement', teleBar('_', 'Выйти из встречи', 'Выключить микрофон'))), unknown);
});

test('a detached or visually hidden Telemost iframe cannot supply mute or participants', () => {
    const { root, frame } = framedCall(lightCount('1 участник'));
    frame.attributes.hidden = '';
    assert.deepEqual(teleRoot(root), unknown);
    delete frame.attributes.hidden;
    frame.contentDocument = doc();
    assert.deepEqual(teleRoot(root), unknown);
});

function konturControls(label = 'Turn on microphone', leave = 'Leave meeting', extra = []) {
    const action = item => element('conference-toolbar-button', {}, wrap('wrapper', wrap('main-button', item)));
    const device = item => element('conference-device-button', {}, action(item));
    const microphone = button(label);
    const center = wrap('toolbar-buttons _center', device(microphone), device(button('Turn off camera')),
        action(button(leave)), ...extra);
    const panel = element('conference-toolbar', {}, center);
    return { panel, center, microphone, device, action };
}

test('Kontur Talk recognizes its nested central controls in either direction', () => {
    const talk = (...items) => inspect(doc(...items), 'kontur-talk');
    const { panel, microphone, center, device } = konturControls();
    assert.deepEqual(talk(panel), connected);
    microphone.attributes['aria-label'] = 'Turn off microphone';
    assert.deepEqual(talk(panel), { ...connected, mute: 'unmuted' });
    // A tile, even with an identical action, must never supply the local microphone.
    assert.deepEqual(talk(panel, wrap('participant-info', button('Turn on microphone'))),
        { ...connected, mute: 'unmuted' });
    assert.deepEqual(talk(panel, button('Join meeting')), unknown);
    assert.deepEqual(talk(panel, konturControls().panel), unknown);
    assert.deepEqual(talk(konturControls('Включить микрофон', 'Покинуть комнату').panel), connected);
    microphone.attributes.disabled = '';
    assert.deepEqual(talk(panel, wrap('participant-info', button('Turn off microphone'))), unknown);
    delete microphone.attributes.disabled;
    center.attributes.class = 'toolbar-buttons _side';
    assert.deepEqual(talk(panel), unknown);
    center.attributes.class = 'toolbar-buttons _center';
    const extra = device(button('Turn off microphone'));
    extra.parentElement = center;
    center.children.push(extra);
    assert.deepEqual(talk(panel), unknown);
});

test('Kontur Talk never pairs Leave meeting with settings, a tile or a second toolbar', () => {
    const talk = (...items) => inspect(doc(...items), 'kontur-talk');
    const { action, device } = konturControls();
    const leave = action(button('Leave meeting'));
    const mic = device(button('Turn on microphone'));
    const settings = action(button('Audio settings…'));
    const group = (...items) => wrap('toolbar-buttons _center', ...items);
    const toolbar = (...items) => element('conference-toolbar', {}, ...items);
    assert.deepEqual(talk(toolbar(group(leave, settings)), wrap('participant-info', mic)), unknown);
    assert.deepEqual(talk(toolbar(group(leave, settings), group(mic))), unknown);
    assert.deepEqual(talk(toolbar(group(leave, button('Turn on microphone')))), unknown);
    assert.deepEqual(talk(toolbar(group(leave, mic)), toolbar(group(button('Turn off microphone')))), unknown);
    assert.deepEqual(talk(toolbar(group(leave, mic, action(button('Leave meeting'))))), unknown);
    assert.deepEqual(talk(bar(button('Leave meeting'), button('Turn off microphone'))), unknown);
});

test('a participant action in an older Kontur toolbar never identifies the local device', () => {
    const page = doc(bar(button('Leave room'), wrap('participant-info', button('Turn off microphone'))));
    assert.deepEqual(inspect(page, 'kontur-talk'), unknown);
});
