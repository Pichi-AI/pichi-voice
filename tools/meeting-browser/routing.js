(() => {
    'use strict';
    function provider(raw) {
        let url;
        try { url = new URL(raw); } catch { return null; }
        if (url.protocol !== 'https:' || url.username || url.password || url.port) return null;
        const { hostname: host, pathname: path } = url;
        if (host === 'meet.google.com' && /^\/[a-z]{3}-[a-z]{4}-[a-z]{3}\/?$/i.test(path)) return 'google-meet';
        if (/^telemost\.yandex\.(ru|com)$/.test(host) && /^\/j\/[\w-]+\/?$/.test(path)) return 'yandex-telemost';
        if (/^(?:[\da-z-]+\.)?ktalk\.ru$/.test(host) &&
            !/^(?:admin|login|auth|support|help|id)\./.test(host) &&
            !/^\/(?:admin|settings|auth|login|account|profile|register|help|support|test|diagnostics|test-webrtc)\/?$/i.test(path) &&
            /^\/[\w-]+\/?$/.test(path)) return 'kontur-talk';
        if (/^teams\.(microsoft|live)\.com$/.test(host) &&
            /^\/(?:v2\/?$|(?:meet|l\/meetup-join|light-meetings|meetup-join)\/[^/]+)/i.test(path)) return 'microsoft-teams';
        if (/^(?:[\da-z-]+\.)*zoom\.us$/.test(host) &&
            /^\/wc\/(?:join\/\d+|\d+\/(?:join|start|meeting))\/?$/.test(path)) return 'zoom';
        return null;
    }
    const fields = ['phase', 'mute', 'sharing', 'participants', 'activeSpeakers'];
    function checked(message, sender, id) {
        if (!sender || sender.id !== id || sender.frameId !== 0 || sender.tab?.incognito !== false ||
            !Number.isSafeInteger(sender.tab.id) || sender.tab.id < 0 ||
            (sender.documentLifecycle && sender.documentLifecycle !== 'active')) return null;
        const service = provider(sender.url);
        if (!service || !message || typeof message !== 'object' ||
            Object.keys(message).length !== 8 || message.provider !== service ||
            !fields.every(key => Object.hasOwn(message, key)) ||
            typeof message.session !== 'string' ||
            !/^[a-f\d]{8}-[a-f\d]{4}-4[a-f\d]{3}-[89ab][a-f\d]{3}-[a-f\d]{12}$/i.test(message.session) ||
            !Number.isSafeInteger(message.sequence) || message.sequence <= 0) return null;
        const { session, sequence, phase, mute, sharing, participants, activeSpeakers } = message;
        const count = (n, min, max) => n === null || (Number.isInteger(n) && n >= min && n <= max);
        if (!['unknown', 'lobby', 'connected', 'ended'].includes(phase) ||
            !['unknown', 'muted', 'unmuted'].includes(mute) ||
            !['unknown', 'active', 'inactive'].includes(sharing) ||
            !count(participants, 1, 100000) || !count(activeSpeakers, 0, 64) ||
            (phase !== 'connected' && (mute !== 'unknown' || sharing !== 'unknown' ||
                                      participants !== null || activeSpeakers !== null))) return null;
        return { version: 1, provider: service, session, sequence, phase, mute, sharing, participants, activeSpeakers };
    }
    globalThis.PichiMeetingRoutes = Object.freeze({ provider, checked });
})();
