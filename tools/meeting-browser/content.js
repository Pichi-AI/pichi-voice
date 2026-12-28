(() => {
    'use strict';
    if (window !== window.top || chrome.extension.inIncognitoContext) return;
    let session, route, provider, last, tick, heartbeat, sequence = 0, opened = false;
    let shadow, hadCall = false, timed = false;
    const empty = { phase: 'unknown', mute: 'unknown', sharing: 'unknown', participants: null, activeSpeakers: null };
    function emit(snapshot, sampledAtMs = Date.now()) {
        try {
            const message = { provider, session, sequence: ++sequence, ...snapshot };
            if (timed) message.sampledAtMs = sampledAtMs;
            chrome.runtime.sendMessage(message).catch(() => {});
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
            timed = PichiMeetingRoutes.room(location.href) !== null;
            session = crypto.randomUUID();
            sequence = 0;
        }
        const root = meetingRoot();
        const sampledAtMs = Date.now();
        const snapshot = root ? PichiMeetingSensors.inspect(root, provider) : empty;
        const connected = snapshot.phase === 'connected';
        hadCall ||= connected;
        const changed = !last || Object.keys(snapshot).some(key => snapshot[key] !== last[key]);
        if ((changed && (connected || last?.phase === 'connected' || (hadCall && snapshot.phase === 'ended'))) || (renew && connected)) {
            emit(snapshot, sampledAtMs);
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
    // A candidate only bypasses batching. The sensor still verifies visibility,
    // conflicting controls and ownership of the local toolbar on every transition.
    function microphoneChange({ type, attributeName, target }) {
        if (type !== 'attributes' || !['aria-label', 'title', 'data-is-muted'].includes(attributeName) ||
            !target?.matches('button,[role=button],[role=switch]') ||
            target.closest('aside,[role=row],[role=listitem],[role=log],.oZRSLe')) return false;
        if (provider === 'yandex-telemost') {
            return target.getRootNode() === (shadow || document) &&
                !!target.closest('[class*="MicrophoneButton_"],[class*="MicrophoneButton-"]');
        }
        if (provider !== 'google-meet') return false;
        const label = target.getAttribute('aria-label') || target.getAttribute('title') || '';
        return label.length <= 128 &&
            /^(?:turn (?:on|off) microphone|(?:включить|выключить|отключить) микрофон)(?:\s*\(|$)/i.test(label.trim());
    }
    const observer = new MutationObserver(changes => {
        if ((provider === 'google-meet' || provider === 'yandex-telemost') && changes.some(microphoneChange)) {
            refresh();
            return;
        }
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
    chrome.runtime.onMessage.addListener((request, sender, reply) => {
        // Only the extension worker may ask for a fresh observation of this exact
        // session. The page cannot request a pin or issue a command.
        if (sender.id !== chrome.runtime.id || sender.tab || !opened || !timed ||
            !request || Object.keys(request).length !== 1 || request.resample !== session ||
            !session || location.pathname !== route || last?.phase !== 'connected') return;
        refresh(true);
        reply(last?.phase === 'connected' && session === request.resample);
    });
    addEventListener('pagehide', close);
    addEventListener('pageshow', event => { if (event.persisted) open(); });
    addEventListener('popstate', schedule);
    window.navigation?.addEventListener('currententrychange', schedule);
    document.addEventListener('visibilitychange', schedule);
    document.addEventListener('freeze', close);
    document.addEventListener('resume', open);
    open();
})();
