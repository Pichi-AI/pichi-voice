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
        childNodes: children,
        getAttribute(key) { return this.attributes[key] ?? null; },
        matches(selector) {
            return selector.split(',').some(part => {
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
    node.firstChild = { nodeType: 3, nodeValue: label };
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
