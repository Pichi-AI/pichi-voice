'use strict';
importScripts('routing.js');

let port = null;
let idleTimer;
function send(event) {
    if (!port) {
        const host = chrome.runtime.connectNative('ai.pichi.voice.meetings');
        port = host;
        host.onMessage.addListener(() => {}); // No commands or responses are forwarded into a page.
        host.onDisconnect.addListener(() => {
            void chrome.runtime.lastError;
            if (port === host) port = null;
        });
    }
    port.postMessage(event);
    clearTimeout(idleTimer);
    idleTimer = setTimeout(() => { port?.disconnect(); port = null; }, 15000);
}

chrome.runtime.onMessage.addListener((message, sender) => {
    const event = PichiMeetingRoutes.checked(message, sender, chrome.runtime.id);
    if (!event) return;
    try { send(event); } catch { port?.disconnect(); port = null; }
});
