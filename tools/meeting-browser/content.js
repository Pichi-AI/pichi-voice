(() => {
    'use strict';
    if (window !== window.top || chrome.extension.inIncognitoContext) return;
    let session, route, provider, last, tick, heartbeat, sequence = 0, opened = false;
    const empty = { phase: 'unknown', mute: 'unknown', sharing: 'unknown', participants: null, activeSpeakers: null };
    function emit(snapshot) {
        try {
            chrome.runtime.sendMessage({ provider, session, sequence: ++sequence, ...snapshot }).catch(() => {});
        } catch {
            // Extension was removed or reloaded.
            close();
        }
    }
    function retire() {
        clearTimeout(heartbeat);
        if (last?.phase === 'connected') {
            last = null;
            emit(empty);
        }
        last = null;
        session = null;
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
            if (!provider) return;
            session = crypto.randomUUID();
            sequence = 0;
        }
        const snapshot = PichiMeetingSensors.inspect(document, provider);
        const connected = snapshot.phase === 'connected';
        const changed = !last || Object.keys(snapshot).some(key => snapshot[key] !== last[key]);
        if ((changed && (connected || last?.phase === 'connected')) || (renew && connected)) {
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
    function open() {
        if (opened) return;
        opened = true;
        observer.observe(document, { childList: true, subtree: true, characterData: true, attributes: true,
            attributeFilter: ['aria-label', 'title', 'disabled', 'aria-disabled', 'aria-hidden', 'hidden',
                'inert', 'class', 'style', 'role', 'id', 'data-tid'] });
        refresh();
    }
    function close() {
        opened = false;
        observer.disconnect();
        clearTimeout(tick);
        tick = null;
        retire();
    }
    addEventListener('pagehide', close);
    addEventListener('pageshow', event => { if (event.persisted) open(); });
    addEventListener('popstate', schedule);
    document.addEventListener('visibilitychange', schedule);
    document.addEventListener('freeze', close);
    document.addEventListener('resume', open);
    open();
})();
