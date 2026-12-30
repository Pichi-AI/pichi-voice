'use strict';
importScripts('routing.js');

const rooms = new Map();
const checks = new Map();
const receipts = new Map();
// Swift counts both protocols by session, including older documents on
// the same tab. A tab closing does not prove its final frame arrived.
const activeSessions = new Map();
// Display only. A neutral v1 ACK removes its competition fence, but the
// panel still has to reject a late, lower sequence from that same session.
const basicPanelSequences = new Map();
let saturatedUntil = 0;
const pending = [];
const maximumAge = 1500;
// Leave room inside the one-second PCM quarantine for host launch and local IPC.
// Native admission independently rejects positive observations aged 600 ms.
const boundaryAge = 750;
const retryDelays = [0, 30, 90];
let port = null, timer, urgent, awaitingReply = false;
let recheck;

// Swift gives the native window two seconds to contradict an unconfirmed
// page. A quick unmute otherwise waits another four seconds for a heartbeat.
// Only one uncontested document can need this extra read.
function cancelRecheck() {
    if (recheck) clearTimeout(recheck.timer);
    recheck = null;
}

function delivered(item) {
    const check = recheck;
    if (!check || check.room !== item.room) return;
    const now = Date.now();
    if (item.event.sequence === check.close) check.due = now + 2100;
    if (item.event.mute !== 'unmuted' || !check.due) return;
    if (now >= check.due) return cancelRecheck();
    if (check.timer == null) check.timer = setTimeout(() => checkOpen(check), check.due - now);
}

async function checkOpen(check) {
    const { room, tab } = check;
    const sequence = room.sequence;
    const valid = () => recheck === check && current(check) && room.sequence === sequence &&
        room.mute === 'unmuted' && !room.pinned && !room.selecting && !otherRoom(room.session) &&
        port && !pending.length;
    try {
        const requested = Date.now();
        if (!valid() || requested < check.due || requested - check.due >= 600) return;
        const sample = await bounded(chrome.tabs.sendMessage(tab, { recheck: { session: room.session, sequence } },
            { frameId: 0, documentId: room.documentId }));
        if (!valid() || sample?.mute !== 'unmuted' || sample.sampledAtMs < requested) return;
        const checked = freshObservation(room, sample);
        if (checked) enqueue(checked, tab, room.documentId, room.verifiedOrigin);
    } catch {
        // The normal heartbeat remains scheduled even if the tab disappeared.
    } finally {
        if (recheck === check) cancelRecheck();
    }
}

async function tag(event, code) {
    const value = [event.session.toLowerCase(), event.provider, code].join('\n');
    const bytes = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value));
    return Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, '0')).join('');
}

// Only one native frame can be in flight. A failed host cannot accumulate
// stale unmute events to replay when the application becomes available again.
function drop() {
    cancelRecheck();
    clearTimeout(timer);
    clearTimeout(urgent);
    urgent = null;
    pending.length = 0;
    receipts.clear();
    awaitingReply = false;
    const old = port;
    port = null;
    old?.disconnect();
}

function current(item) {
    const { room, tab, generation } = item;
    return rooms.get(tab) === room && room.generation === generation && room.phase === 'connected';
}

function liveBoundary(item) {
    // A duplicate muted sample (for example, a participant count update)
    // cannot cancel an unacknowledged initial close. An actual open can.
    if (!item.boundary && !(item.initial && item.attempts > 0 && !item.room.opened)) return false;
    const age = Date.now() - item.event.sampledAtMs;
    // A neutral frame after a mute may be a tab freeze. Send the queued close
    // once in order, but never retry it after retirement or on another document.
    const closing = item.boundary && !item.posted && rooms.get(item.tab) === item.room &&
        item.room.phase !== 'ended' && item.room.retiredAt === item.retiredAt;
    return (current(item) || closing) && age >= -2 && age < boundaryAge;
}

// Preserve the original close timestamp, even for a short mute/unmute pair.
// Never replay an opening after a failed write, or transfer the close to a
// different document. A lost ACK may duplicate a sequence, which Swift rejects.
function failed() {
    const retained = new Map();
    for (const item of pending) {
        if (item.attempts < retryDelays.length && liveBoundary(item) && !retained.has(item.room)) {
            // Old async completions must not claim the next attempt.
            retained.set(item.room, { ...item });
        }
    }
    drop();
    pending.push(...retained.values());
    if (pending.length) timer = setTimeout(drain, retryDelays[pending[0].attempts]);
}

function connect() {
    const host = chrome.runtime.connectNative('ai.pichi.voice.meetings');
    port = host;
    host.onMessage.addListener(reply => {
        if (port !== host || !awaitingReply) return;
        if (reply?.ok !== true) return failed();
        awaitingReply = false;
        const item = pending.shift();
        if (item) {
            const { session, phase, sequence } = item.event;
            const previous = activeSessions.get(session);
            if (phase !== 'connected' && previous && previous.sequence < sequence) activeSessions.delete(session);
            if (phase === 'connected' && previous?.sequence === sequence) previous.expires = Date.now() + 10000;
        }
        // A native ACK is confirmation of local delivery, not proof that
        // the Mac is recording or that a particular audio gate opened.
        if (item && item.event.phase === 'connected' && (!item.room || current(item))) {
            if (receipts.size >= 24) receipts.delete(receipts.keys().next().value);
            const { session, sequence, pinned } = item.event;
            receipts.set(item.tab, { session, sequence, pinned, seen: Date.now() });
            delivered(item);
        }
        drain();
    });
    host.onDisconnect.addListener(() => {
        void chrome.runtime.lastError;
        if (port === host) failed();
    });
}

async function drain() {
    clearTimeout(timer);
    while ((pending[0]?.boundary || (pending[0]?.initial && pending[0].attempts)) && !liveBoundary(pending[0])) pending.shift();
    const next = pending[0];
    if (!next) {
        timer = setTimeout(() => {
            rooms.clear();
            activeSessions.clear();
            basicPanelSequences.clear();
            drop();
        }, 15000);
        return;
    }
    next.attempts++;
    timer = setTimeout(failed, next.boundary || next.initial ? 140 : maximumAge);
    const { event, room } = next;
    try {
        if (!port) connect();
        if (room) {
            if (!room.tag) room.tag = await tag(event, room.code);
            if (pending[0] !== next) return;
            event.roomTag = room.tag;
        }
        if (next.boundary && !liveBoundary(next)) return failed();
        const age = Date.now() - (event.sampledAtMs ?? next.started);
        if (age > maximumAge || (room && event.mute === 'unmuted' && (age >= 600 || !current(next)))) return failed();
        if (event.pinned && (!current(next) || !room.pinned || room.choice !== next.choice || otherRoom(event.session))) {
            event.pinned = false;
        }
        awaitingReply = true;
        port.postMessage(event);
        // A synchronous exception means this boundary has never left the worker.
        next.posted = true;
    } catch {
        if (pending[0] === next) failed();
    }
}

// Resolve same-document Meet, Telemost and Kontur navigation once per document
// and session. A URL from the page, an outer widget or a reply from another
// document must never be enough to authorize a microphone transition.
async function confirmStage(message, sender) {
    const { documentId, tab: { id } } = sender;
    const existing = rooms.get(id);
    if (existing?.session === message.session && existing.documentId === documentId &&
        existing.verifiedOrigin === sender.origin) {
        accept(message, sender, existing.code);
        return;
    }
    if (message.phase !== 'connected' || typeof message.session !== 'string' || message.session.length !== 36 ||
        !Number.isSafeInteger(message.sequence) || message.sequence <= 0) return;
    const previous = checks.get(id);
    if (previous?.documentId === documentId && previous.latest.session === message.session) {
        if (previous.latest.sequence < message.sequence) {
            if (!previous.close && message.mute === 'muted') previous.close = message;
            previous.latest = message;
        }
        return;
    }
    if (checks.size >= 24) return;
    const check = { documentId, latest: message, close: message.mute === 'muted' ? message : null };
    checks.set(id, check);
    // A pending room is not a confirmed call, but the current selection
    // cannot be trusted while a competing document is being resolved.
    revokeContestedChoices();
    const expiry = setTimeout(() => {
        if (checks.get(id) === check) checks.delete(id);
    }, 600);
    try {
        const code = await chrome.tabs.sendMessage(id, { confirmStage: message.session }, { documentId, frameId: 0 });
        if (checks.get(id) !== check || typeof code !== 'string') return;
        // Until the document answers, keep the earliest close and the latest
        // observation. Coalescing two closes must not move the first boundary.
        if (check.close && check.close !== check.latest) accept(check.close, sender, code);
        accept(check.latest, sender, code);
    } catch {
        // The document may close or be replaced before the first sample.
    } finally {
        clearTimeout(expiry);
        if (checks.get(id) === check) checks.delete(id);
    }
}

chrome.runtime.onMessage.addListener((message, sender, reply) => {
    if (sender?.id === chrome.runtime.id && !sender.tab && sender.url === chrome.runtime.getURL('popup.html')) {
        if (message && Object.keys(message).length === 1 &&
            (message.panel === 'read' || message.panel === 'refresh' || typeof message.select === 'string')) {
            panel(message).then(reply, () => reply(null));
            return true;
        }
        return;
    }
    // At document_idle Chrome may have created the messaging context before
    // navigation, but the content script may first run after it.
    const late = message?.provider && !PichiMeetingRoutes.provider(sender?.url);
    const navigated = late ? message : Object.keys(message ?? {}).length === 1 && message?.navigated;
    if (navigated?.provider &&
        PichiMeetingRoutes.stageSource(sender, chrome.runtime.id) === navigated.provider) {
        if (navigated.phase !== 'connected') checks.delete(sender.tab.id);
        void confirmStage(navigated, sender);
        return;
    }
    accept(message, sender);
});

function accept(message, sender, verifiedRoom) {
    const checked = PichiMeetingRoutes.checked(message, sender, chrome.runtime.id, verifiedRoom);
    if (!checked) {
        // A final neutral frame from home/settings is correctly refused by the
        // allowlist. It still invalidates retries for the former document.
        const previous = rooms.get(sender?.tab?.id);
        if (previous && sender.id === chrome.runtime.id && sender.frameId === 0 &&
            sender.documentId === previous.documentId && PichiMeetingRoutes.room(sender.url) !== previous.code) {
            forgetRoom(sender.tab.id);
        }
        return;
    }
    enqueue(checked, sender.tab.id, sender.documentId, verifiedRoom ? sender.origin : null);
}

function newerBasicStatus(event, now) {
    const previous = basicPanelSequences.get(event.session);
    if (previous && previous.expires > now && (previous.ended || previous.sequence >= event.sequence)) return false;
    if (basicPanelSequences.size >= 24) {
        for (const [key, entry] of basicPanelSequences) if (entry.expires <= now) basicPanelSequences.delete(key);
        if (basicPanelSequences.size >= 24 && !basicPanelSequences.has(event.session)) return false;
    }
    basicPanelSequences.set(event.session, {
        sequence: event.sequence, ended: event.phase === 'ended', expires: now + 10000
    });
    return true;
}

function enqueue(checked, tab, documentId, verifiedOrigin) {
    const { event, code } = checked;
    checks.delete(tab);
    const started = Date.now();
    let room, boundary = false, initial = false;
    if (code) {
        const age = started - event.sampledAtMs;
        if (age < -2 || age > maximumAge || (event.mute === 'unmuted' && age >= 600)) return;
        room = rooms.get(tab);
        if (room?.session === event.session) {
            if (room.sequence >= event.sequence || room.phase === 'ended') return;
            // SPA navigation can retire the old session after the sender URL has
            // changed. Never retry across a document change, even if the stale
            // sender still uses the previous session.
            if (room.documentId !== documentId || room.provider !== event.provider ||
                (room.code !== code && event.phase !== 'unknown')) {
                room.generation++;
                room.retiredAt = room.generation;
                room.pinned = false;
                if (recheck?.tab === tab) cancelRecheck();
                return;
            }
        } else {
            forgetRoom(tab);
            if (rooms.size >= 24) forgetRoom(rooms.keys().next().value);
            room = { code, session: event.session, provider: event.provider, documentId, verifiedOrigin,
                generation: 0, choice: 0, pinned: false };
            rooms.set(tab, room);
        }
        if (event.phase !== 'connected' || (room.seen && started - room.seen > 10000)) room.pinned = false;
        if (event.phase !== 'connected') room.generation++;
        if (event.phase === 'lobby' || event.phase === 'ended' || room.code !== code) room.retiredAt = room.generation;
        if (recheck?.room === room && (event.phase !== 'connected' || (event.mute === 'muted' && room.mute === 'unmuted'))) {
            cancelRecheck();
        }
        if (typeof room.documentId === 'string' && room.documentId && event.mute === 'muted' && age < boundaryAge) {
            boundary = room.mute === 'unmuted';
            initial = !room.mute;
        }
        if (event.phase === 'connected') {
            room.mute = event.mute;
            if (event.mute === 'unmuted') room.opened = true;
        }
        room.seen = started;
        room.sequence = event.sequence;
        room.phase = event.phase;
        event.pinned = room.pinned;
    } else {
        forgetRoom(tab);
    }
    const displayable = !!room || newerBasicStatus(event, started);
    if (event.phase === 'connected') {
        for (const [id, entry] of activeSessions) if (entry.expires <= started) activeSessions.delete(id);
        if (activeSessions.size === 24 && !activeSessions.has(event.session)) saturatedUntil = started + 10000;
        else {
            activeSessions.set(event.session, {
                sequence: event.sequence, expires: started + 10000,
                tab: displayable && typeof documentId === 'string' && documentId ? tab : null,
                provider: event.provider, mute: event.mute, generation: room?.generation,
                sampled: event.sampledAtMs ?? started
            });
        }
        revokeContestedChoices();
        if (room) event.pinned = room.pinned;
    }
    if (pending.length >= 24) {
        failed();
        if (pending.length >= 24) return;
    }
    if ((initial || boundary) && !room.pinned && !room.selecting && !otherRoom(event.session)) {
        recheck = { room, tab, generation: room.generation, close: event.sequence };
    }
    // A newer sample takes precedence over an initial mute waiting for a
    // retry. A true closing edge remains in the queue with its original time.
    if (!port && pending[0]?.initial && pending[0].room === room && pending[0].attempts) pending.shift();
    pending.push({ event, room, tab, started, generation: room?.generation, choice: room?.choice,
        retiredAt: room?.retiredAt, initial, boundary, attempts: 0 });
    if (pending.length === 1) drain();
    else if (boundary && urgent == null) {
        // Never wait a full ordinary ACK timeout behind a blocked native port.
        urgent = setTimeout(() => {
            urgent = null;
            if (pending.slice(1).some(liveBoundary)) failed();
        }, Math.max(0, Math.min(80, event.sampledAtMs + boundaryAge - started - 20)));
    }
}

function forgetRoom(tab) {
    if (recheck?.tab === tab) cancelRecheck();
    rooms.delete(tab);
}

function forget(tab) {
    checks.delete(tab);
    receipts.delete(tab);
    forgetRoom(tab);
    // Keep the existing competition fence, but a late ACK cannot make
    // a closed or replaced tab visible in the panel again.
    for (const entry of activeSessions.values()) if (entry.tab === tab) entry.tab = null;
}
chrome.tabs.onRemoved.addListener(forget);
chrome.tabs.onReplaced.addListener((added, removed) => forget(removed));
chrome.tabs.onUpdated.addListener((tab, changes) => {
    if (changes.status === 'loading') forget(tab);
});

// A brief overlap also invalidates a selection in flight. Removing the
// competitor must not silently reselect a tab on the next heartbeat.
function revokeContestedChoices() {
    if (recheck && otherRoom(recheck.room.session)) cancelRecheck();
    for (const room of rooms.values()) {
        if ((room.pinned || room.selecting) && otherRoom(room.session)) {
            room.choice++;
            room.pinned = false;
        }
    }
}

function otherRoom(session) {
    const now = Date.now();
    if (saturatedUntil > now) return true;
    for (const check of checks.values()) if (check.latest.session !== session) return true;
    for (const [id, entry] of activeSessions) {
        if (id !== session && entry.expires > now) return true;
    }
    return false;
}

async function bounded(operation) {
    let timeout;
    const deadline = new Promise(resolve => { timeout = setTimeout(() => resolve(null), 900); });
    try {
        return await Promise.race([operation, deadline]);
    } finally { clearTimeout(timeout); }
}

// No queries to meeting tabs. A receipt describes local delivery only.
// The popup must never get a room code, session ID or a selection capability here.
function backgroundPanel(currentTab) {
    const now = Date.now();
    const uncertain = { background: true, phase: 'unconfirmed' };
    if (checks.size || pending.length || saturatedUntil > now) return uncertain;
    let result = null;
    for (const [session, entry] of activeSessions) {
        if (entry.expires <= now) continue;
        const { tab, provider, mute, sequence, sampled } = entry;
        // The current tab can time out or change route during its own read.
        if (tab === currentTab) return null;
        const receipt = receipts.get(tab);
        const room = rooms.get(tab);
        if (tab == null || sampled > now + 2 || now - sampled >= 10000 ||
            receipt?.session !== session || receipt.sequence !== sequence || receipt.seen > now ||
            now - receipt.seen >= 10000 || room?.generation !== entry.generation ||
            (room && (room.session !== session || room.sequence !== sequence || room.phase !== 'connected'))) {
            return uncertain;
        }
        if (result) return { background: true, phase: 'multiple' };
        result = {
            background: true, provider, phase: 'connected', mute, delivered: true,
            supportsSelection: !!room?.documentId, selected: !!(room?.pinned && receipt.pinned)
        };
    }
    return result;
}

async function panelTab() {
    const active = await bounded(chrome.tabs.query({ active: true, currentWindow: true }));
    if (active?.length !== 1) return null;
    const [tab] = active;
    if (!tab?.active || tab.incognito !== false || !Number.isSafeInteger(tab.id) || tab.id < 0) return null;
    return tab;
}

async function panel(message) {
    const tab = await panelTab();
    if (!tab) return null;
    if (message.select) return select(tab, message.select);
    let state;
    try {
        state = await bounded(chrome.tabs.sendMessage(tab.id, message, { frameId: 0 }));
    } catch {
        // Ordinary tabs have no content script to answer the panel.
    }
    // Both successful reads and missing receivers may finish after a tab
    // switch. No detail or action from an earlier tab belongs on the new one.
    if ((await panelTab())?.id !== tab.id) return null;
    if (!state) return backgroundPanel(tab.id);
    const room = rooms.get(tab.id);
    const receipt = receipts.get(tab.id);
    const connected = state.phase === 'connected';
    const basic = !room && basicPanelSequences.get(state.session);
    if (connected && basic && basic.expires > Date.now() &&
        (basic.ended || state.sequence < basic.sequence)) return null;
    const available = connected && room?.session === state.session && room.phase === 'connected' &&
        !!room.documentId && Date.now() - room.seen < 10000;
    const multiple = !!available && otherRoom(room.session);
    const delivered = connected && receipt?.session === state.session &&
        receipt.sequence === state.sequence && Date.now() - receipt.seen < 10000;
    return {
        provider: state.provider, phase: state.phase, mute: state.mute, sharing: state.sharing,
        participants: state.participants, activeSpeakers: state.activeSpeakers,
        selectable: available && !multiple ? room.session : null, multiple,
        delivered, selected: !!(delivered && available && room.pinned && receipt.pinned && !multiple)
    };
}

function freshObservation(room, sample) {
    if (sample?.session !== room.session || sample.phase !== 'connected' || sample.sequence <= room.sequence) return;
    const checked = PichiMeetingRoutes.observation(sample, room.provider, room.code);
    const age = Date.now() - sample.sampledAtMs;
    if (checked && age >= -2 && age < 600) return checked;
}

async function select(tab, expected) {
    const room = rooms.get(tab.id);
    if (!room || room.session !== expected || !room.documentId || room.phase !== 'connected' ||
        room.selecting || Date.now() - room.seen >= 10000 || otherRoom(expected)) return false;
    // Pin only this document/session. Ask it to sample again, never replay the
    // worker's previous observation or grant a pin to a future navigation.
    cancelRecheck();
    room.selecting = true;
    const target = { frameId: 0, documentId: room.documentId };
    const generation = room.generation, choice = ++room.choice;
    room.pinned = false;
    const valid = () => rooms.get(tab.id) === room && room.phase === 'connected' &&
        generation === room.generation && room.choice === choice && Date.now() - room.seen < 10000 && !otherRoom(expected);
    try {
        const ready = await bounded(chrome.tabs.sendMessage(tab.id, { canSelect: expected }, target));
        if (ready !== true || !valid()) return false;
        const sample = await bounded(chrome.tabs.sendMessage(tab.id, { resample: expected }, target));
        if (!valid()) return false;
        const checked = freshObservation(room, sample);
        if (!checked) return false;
        room.pinned = true;
        enqueue(checked, tab.id, room.documentId, room.verifiedOrigin);
    } catch {
        room.pinned = false;
    } finally {
        room.selecting = false;
    }
    return room.pinned;
}
