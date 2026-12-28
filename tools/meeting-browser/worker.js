'use strict';
importScripts('routing.js');

const rooms = new Map();
const pending = [];
const maximumAge = 1500;
let port = null, timer, awaitingReply = false;

async function tag(event, code) {
    const value = [event.session.toLowerCase(), event.provider, code].join('\n');
    const bytes = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value));
    return Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, '0')).join('');
}

// Only one native frame can be in flight. A failed host cannot accumulate
// stale unmute events to replay when the application becomes available again.
function drop() {
    clearTimeout(timer);
    pending.length = 0;
    awaitingReply = false;
    const old = port;
    port = null;
    old?.disconnect();
}

function connect() {
    const host = chrome.runtime.connectNative('ai.pichi.voice.meetings');
    port = host;
    host.onMessage.addListener(reply => {
        if (port !== host || !awaitingReply) return;
        if (reply?.ok !== true) return drop();
        awaitingReply = false;
        pending.shift();
        drain();
    });
    host.onDisconnect.addListener(() => {
        void chrome.runtime.lastError;
        if (port === host) drop();
    });
}

async function drain() {
    clearTimeout(timer);
    const next = pending[0];
    if (!next) {
        timer = setTimeout(() => {
            rooms.clear();
            drop();
        }, 15000);
        return;
    }
    timer = setTimeout(drop, maximumAge);
    const { event, room } = next;
    try {
        if (!port) connect();
        if (room) {
            if (!room.tag) room.tag = await tag(event, room.code);
            if (pending[0] !== next) return;
            event.roomTag = room.tag;
        }
        if (Date.now() - (event.sampledAtMs ?? next.started) > maximumAge) return drop();
        awaitingReply = true;
        port.postMessage(event);
    } catch {
        if (pending[0] === next) drop();
    }
}

chrome.runtime.onMessage.addListener((message, sender) => {
    const checked = PichiMeetingRoutes.checked(message, sender, chrome.runtime.id);
    if (!checked) return;
    const { event, code } = checked;
    const tab = sender.tab.id;
    const started = Date.now();
    let room;
    if (code) {
        if (Math.abs(started - event.sampledAtMs) > maximumAge) return;
        room = rooms.get(tab);
        if (room?.session === event.session) {
            if (room.documentId !== sender.documentId || room.provider !== event.provider ||
                room.sequence >= event.sequence || room.phase === 'ended') return;
            // SPA navigation can retire the old session after the sender URL has
            // changed. Never attach a connected state to the previous room.
            if (room.code !== code && event.phase !== 'unknown') return;
        } else {
            rooms.delete(tab);
            if (rooms.size >= 24) rooms.delete(rooms.keys().next().value);
            room = { code, session: event.session, provider: event.provider, documentId: sender.documentId, pinned: false };
            rooms.set(tab, room);
        }
        if (event.phase !== 'connected' || (room.seen && started - room.seen > 10000)) room.pinned = false;
        room.seen = started;
        room.sequence = event.sequence;
        room.phase = event.phase;
        event.pinned = room.pinned;
    } else {
        rooms.delete(tab);
    }
    if (pending.length >= 24) drop();
    pending.push({ event, room, started });
    if (pending.length === 1) drain();
});

chrome.action.onClicked.addListener(async tab => {
    if (!tab?.active || tab.incognito !== false || !Number.isSafeInteger(tab.id)) return;
    const room = rooms.get(tab.id);
    if (!room || !room.documentId || room.phase !== 'connected' || room.selecting || Date.now() - room.seen > 10000) return;
    // Pin only this document/session. Ask it to sample again, never replay the
    // worker's previous observation or grant a pin to a future navigation.
    room.selecting = true;
    room.pinned = true;
    try {
        const confirmed = await chrome.tabs.sendMessage(tab.id, { resample: room.session },
            { frameId: 0, documentId: room.documentId });
        if (confirmed !== true) room.pinned = false;
    } catch {
        room.pinned = false;
    } finally {
        room.selecting = false;
    }
});
