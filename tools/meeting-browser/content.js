(() => {
    'use strict';
    if (window !== window.top || chrome.extension.inIncognitoContext) return;
    let session, route, provider, last, tick, heartbeat, sequence = 0, opened = false;
    let shadow, hadCall = false;
    const empty = { phase: 'unknown', mute: 'unknown', sharing: 'unknown', participants: null, activeSpeakers: null };
    function emit(snapshot) {
        try {
            chrome.runtime.sendMessage({ provider, session, sequence: ++sequence, ...snapshot }).catch(() => {});
        } catch {
            // Extension was removed or reloaded.
            close();
        }
    }
    function retire(suspended = false) {
        clearTimeout(heartbeat);
        if (last?.phase === 'connected') {
            last = null;
            emit(empty);
        }
        last = null;
        if (!suspended) {
            session = null;
            hadCall = false;
        }
        if (shadow) {
            shadow = null;
            observer.disconnect();
            if (opened) observer.observe(document, options);
        }
    }
    function meetingRoot() {
        if (provider !== 'yandex-telemost') return document;
        // The call widget on the outer page has its own duplicate mic button.
        // Only the meeting stage hosts the toolbar and participant tiles.
        const hosts = document.querySelectorAll('.yamb-windowed-meeting > div > div > div');
        const roots = [];
        if (hosts.length > 32) return null;
        for (const host of hosts) if (host.shadowRoot) roots.push(host.shadowRoot);
        const next = roots.length === 1 ? roots[0] : null;
        if (shadow !== next) {
            shadow = next;
            observer.disconnect();
            observer.observe(document, options);
            if (shadow) observer.observe(shadow, options);
        }
        return roots.length > 1 ? null : shadow || document;
    }
    function refresh(renew = false) {
        if (!opened) return;
        clearTimeout(tick);
        tick = null;
        // The path stays in the isolated world, including during SPA navigation.
        const current = location.pathname;
        if (current !== route || !session) {
            retire();
            route = current;
            provider = PichiMeetingRoutes.provider(location.href);
            if (!provider) {
                // On Chrome, a navigation event will wake us when entering a
                // call from home, chat or settings. Do not track DOM churn there.
                if (window.navigation) observer.disconnect();
                return;
            }
            observer.observe(document, options);
            session = crypto.randomUUID();
            sequence = 0;
        }
        const root = meetingRoot();
        const snapshot = root ? PichiMeetingSensors.inspect(root, provider) : empty;
        const connected = snapshot.phase === 'connected';
        hadCall ||= connected;
        const changed = !last || Object.keys(snapshot).some(key => snapshot[key] !== last[key]);
        if ((changed && (connected || last?.phase === 'connected' || (hadCall && snapshot.phase === 'ended'))) || (renew && connected)) {
            emit(snapshot);
            clearTimeout(heartbeat);
            if (connected && session) heartbeat = setTimeout(() => refresh(true), 4000);
        }
        last = snapshot;
        if (snapshot.phase === 'ended') retire();
    }
    function schedule() {
        // One leading deadline for a burst. Continuous animation must not postpone the sample.
        if (opened && tick == null) tick = setTimeout(() => refresh(), 90);
    }
    const observer = new MutationObserver(changes => {
        if (tick != null) return;
        for (const change of changes) {
            if (change.type === 'attributes' && ['style', 'class'].includes(change.attributeName) &&
                !change.target.matches('button,[role=button],[role=switch],.oZRSLe,[class*="rootTeleMessenger"]') &&
                !change.target.closest('[role=toolbar],footer,.oZRSLe,[class*="toolbar"],[data-tid=calling-bar],#horizontalMiddleEnd') &&
                !change.target.querySelector?.('button,[role=button],[role=switch]')) continue;
            schedule();
            return;
        }
    });
    const options = { childList: true, subtree: true, characterData: true, attributes: true,
        attributeFilter: ['aria-label', 'title', 'disabled', 'aria-disabled', 'aria-hidden', 'hidden',
            'inert', 'class', 'style', 'role', 'id', 'data-tid', 'data-is-muted', 'aria-expanded'] };
    function open() {
        if (opened) return;
        opened = true;
        observer.observe(document, options);
        refresh();
    }
    function close(event) {
        opened = false;
        observer.disconnect();
        clearTimeout(tick);
        tick = null;
        retire(event?.type === 'freeze' || event?.persisted === true);
    }
    addEventListener('pagehide', close);
    addEventListener('pageshow', event => { if (event.persisted) open(); });
    addEventListener('popstate', schedule);
    window.navigation?.addEventListener('currententrychange', schedule);
    document.addEventListener('visibilitychange', schedule);
    document.addEventListener('freeze', close);
    document.addEventListener('resume', open);
    open();
})();
