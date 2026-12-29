(() => {
    'use strict';
    // Match the native calendar identity. Two tenants can have the same case-sensitive room.
    const konturServicePaths = new Set(['account', 'admin', 'api', 'auth', 'calendar', 'conference', 'diagnostics', 'download',
        'help', 'home', 'join', 'login', 'logout', 'meet', 'meetings', 'new', 'oauth', 'placeholder', 'profile', 'redirect',
        'register', 'rooms', 'settings', 'signin', 'signup', 'support', 'test', 'test-webrtc', 'webinar']);
    function tenant(host) {
        const name = /^([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)\.ktalk\.ru$/.exec(host)?.[1];
        return name && !['admin', 'api', 'app', 'auth', 'help', 'id', 'login', 'support', 'www'].includes(name) ? name : null;
    }
    function konturRoom(host, path) {
        const name = tenant(host);
        if (!name) return null;
        const id = /^\/([a-zA-Z0-9][a-zA-Z0-9_.-]{0,126}[a-zA-Z0-9])\/?$/.exec(path)?.[1];
        return id && !id.includes('..') && !konturServicePaths.has(id.toLowerCase()) ? name + '/' + id : null;
    }
    function provider(raw) {
        let url;
        try { url = new URL(raw); } catch { return null; }
        if (url.protocol !== 'https:' || url.username || url.password || url.port) return null;
        const { hostname: host, pathname: path } = url;
        if (host === 'meet.google.com' && /^\/[a-z]{3}-[a-z]{4}-[a-z]{3}\/?$/i.test(path)) return 'google-meet';
        if (/^telemost\.yandex\.(ru|com)$/.test(host) && /^\/j\/[\w-]+\/?$/.test(path)) return 'yandex-telemost';
        if (konturRoom(host, path) || (/^(?:app\.)?ktalk\.ru$/.test(host) &&
            /^\/[\w-]+\/?$/.test(path) && !konturServicePaths.has(path.split('/')[1].toLowerCase()))) return 'kontur-talk';
        if (/^teams\.(microsoft|live)\.com$/.test(host) &&
            /^\/(?:v2\/?$|(?:meet|l\/meetup-join|light-meetings|meetup-join)\/[^/]+)/i.test(path)) return 'microsoft-teams';
        if (/^(?:[\da-z-]+\.)*zoom\.us$/.test(host) &&
            /^\/wc\/(?:join\/\d+|\d+\/(?:join|start|meeting))\/?$/.test(path)) return 'zoom';
        return null;
    }
    function room(raw) {
        const service = provider(raw);
        if (service === 'kontur-talk') {
            const url = new URL(raw);
            return konturRoom(url.hostname, url.pathname);
        }
        if (service === 'google-meet') return new URL(raw).pathname.split('/')[1].toLowerCase();
        if (service === 'yandex-telemost') return /^\/j\/(\d{8,16})\/?$/.exec(new URL(raw).pathname)?.[1] ?? null;
        return null;
    }
    const fields = ['provider', 'session', 'sequence', 'phase', 'mute', 'sharing', 'participants', 'activeSpeakers'];
    // A same-document navigation can leave the messaging context at the URL
    // where it was created. The home page alone is never room evidence.
    function stageSource(sender, id) {
        if (!sender || sender.id !== id || sender.frameId !== 0 || sender.documentLifecycle !== 'active' ||
            typeof sender.documentId !== 'string' || !sender.documentId || sender.tab?.incognito !== false ||
            !Number.isSafeInteger(sender.tab.id) || sender.tab.id < 0) return false;
        try {
            const url = new URL(sender.url);
            if (url.origin !== sender.origin || url.protocol !== 'https:' || url.port || url.username || url.password) return false;
            // Chrome can retain /new as the messaging URL after Meet replaces the
            // address. This permits a probe only. The live document must still
            // confirm its exact, canonical room and a connected call.
            const creation = url.hostname === 'meet.google.com' && /^\/new\/?$/.test(url.pathname);
            if (!creation && url.pathname !== '/' && !room(sender.url)) return false;
            if (tenant(url.hostname)) return 'kontur-talk';
            if (url.hostname === 'meet.google.com') return 'google-meet';
            return /^telemost\.yandex\.(ru|com)$/.test(url.hostname) ? 'yandex-telemost' : false;
        } catch { return false; }
    }
    function checked(message, sender, id, verifiedRoom) {
        if (!sender || sender.id !== id || sender.frameId !== 0 || sender.tab?.incognito !== false ||
            !Number.isSafeInteger(sender.tab.id) || sender.tab.id < 0 ||
            (sender.documentLifecycle && sender.documentLifecycle !== 'active')) return null;
        let service = provider(sender.url);
        let code = room(sender.url);
        if (verifiedRoom !== undefined) {
            service = stageSource(sender, id);
            if (!service || typeof verifiedRoom !== 'string') return null;
            const pattern = service === 'google-meet' ? /^[a-z]{3}-[a-z]{4}-[a-z]{3}$/ : /^\d{8,16}$/;
            if (service === 'kontur-talk') {
                const host = new URL(sender.url).hostname;
                if (verifiedRoom.length > 192 || !verifiedRoom.includes('/')) return null;
                const path = verifiedRoom.slice(verifiedRoom.indexOf('/'));
                if (verifiedRoom !== konturRoom(host, path)) return null;
            } else if (!pattern.test(verifiedRoom)) return null;
            code = verifiedRoom;
        }
        return observation(message, service, code);
    }
    function observation(message, service, code) {
        if (!service || !message || typeof message !== 'object' || Array.isArray(message) ||
            Object.keys(message).length !== fields.length + (code ? 1 : 0) || message.provider !== service ||
            (code && (!Object.hasOwn(message, 'sampledAtMs') || !Number.isSafeInteger(message.sampledAtMs) ||
                message.sampledAtMs <= 0)) ||
            !fields.every(key => Object.hasOwn(message, key)) ||
            typeof message.session !== 'string' ||
            !/^[a-f\d]{8}-[a-f\d]{4}-4[a-f\d]{3}-[89ab][a-f\d]{3}-[a-f\d]{12}$/i.test(message.session) ||
            !Number.isSafeInteger(message.sequence) || message.sequence <= 0) return null;
        const { session, sequence, phase, mute, sharing, participants, activeSpeakers } = message;
        const count = (n, min, max) => n === null || (Number.isInteger(n) && n >= min && n <= max);
        if (!['unknown', 'lobby', 'connected', 'ended'].includes(phase) ||
            !['unknown', 'muted', 'unmuted'].includes(mute) || (phase === 'connected' && mute === 'unknown') ||
            !['unknown', 'active', 'inactive'].includes(sharing) ||
            !count(participants, 1, 100000) || !count(activeSpeakers, 0, 64) ||
            (phase !== 'connected' && (mute !== 'unknown' || sharing !== 'unknown' ||
                                      participants !== null || activeSpeakers !== null))) return null;
        const event = { version: code ? 2 : 1, provider: service, session, sequence, phase, mute, sharing, participants, activeSpeakers };
        if (code) event.sampledAtMs = message.sampledAtMs;
        // The exact room remains inside the extension. Only its session-specific tag crosses the bridge.
        return { event, code };
    }
    globalThis.PichiMeetingRoutes = Object.freeze({ provider, room, checked, stageSource, observation });
})();
