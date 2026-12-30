(() => {
    'use strict';
    if (window !== window.top || chrome.extension.inIncognitoContext) return;
    let session, route, provider, last, tick, heartbeat, sequence = 0, opened = false;
    let stage = null, frame = null, frameListeners, confirmedFrame;
    // A freeze or a temporary second frame can detach our listeners. Neither
    // makes controls from a departed document trustworthy again.
    const awaitingLoad = new WeakSet();
    let pendingChild = null;
    const initialBlank = Symbol('initial blank document');
    let hadCall = false, timed = false, canRecheck = false;
    const empty = { phase: 'unknown', mute: 'unknown', sharing: 'unknown', participants: null, activeSpeakers: null };
    const initialPath = location.pathname;
    function observation(snapshot, sampledAtMs) {
        const message = { provider, session, sequence: ++sequence, ...snapshot };
        if (timed) message.sampledAtMs = sampledAtMs;
        return message;
    }
    function emit(snapshot, sampledAtMs = Date.now()) {
        try {
            const message = observation(snapshot, sampledAtMs);
            canRecheck = timed && snapshot.mute === 'unmuted';
            // The original Chrome sender can already name a different room by
            // document_idle. Bind the first workspace event to the live document.
            const navigated = timed && (provider === 'kontur-talk' || route !== initialPath);
            chrome.runtime.sendMessage(navigated ? { navigated: message } : message).catch(() => {});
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
            confirmedFrame = null;
            hadCall = false;
        }
        watchStage(null, null);
    }
    function watchStage(nextFrame, nextStage, pending = null) {
        if (frame === nextFrame && stage === nextStage && pendingChild === pending) return;
        if ((frame || nextFrame) && stage && last?.phase === 'connected') {
            // A new child document may show identical controls. Retire the old
            // evidence before sampling any replacement, even in the same room.
            clearTimeout(heartbeat);
            last = empty;
            emit(empty);
        }
        // URL equality does not imply the child document survived. A genuinely
        // replaced meeting document must never inherit an earlier selection.
        if (confirmedFrame && nextStage && confirmedFrame.deref() !== nextStage) {
            confirmedFrame = null;
            session = crypto.randomUUID();
            sequence = 0;
            hadCall = false;
            last = null;
        }
        frameListeners?.abort();
        frameListeners = null;
        frame = nextFrame;
        stage = nextStage;
        pendingChild = pending;
        observer.disconnect();
        if (!opened) return;
        observer.observe(document, options);
        if (stage) observer.observe(stage, options);
        if (!frame) return;
        observer.observe(frame, { attributes: true, attributeFilter: ['src', 'srcdoc', 'sandbox'] });
        frameListeners = new AbortController();
        const { signal } = frameListeners;
        frame.addEventListener('load', () => {
            awaitingLoad.delete(nextFrame);
            refresh();
        }, { signal });
        if (pending === initialBlank) {
            // A newly mounted iframe may still have no room document to
            // subscribe to. One retry per blank stage, then rely on load.
            const retry = setTimeout(() => {
                if (!signal.aborted && location.pathname === route && !awaitingLoad.has(nextFrame)) refresh();
            }, 250);
            signal.addEventListener('abort', () => clearTimeout(retry), { once: true });
            return;
        }
        if (pending) {
            // Interactive can precede frame load by seconds. Only wake the
            // normal reader for the same document. It rechecks all owners.
            const ready = () => {
                if (!signal.aborted && location.pathname === route && telemostDocument(nextFrame) === pending) refresh();
            };
            pending.addEventListener('readystatechange', ready, { signal });
            pending.addEventListener('DOMContentLoaded', ready, { signal });
        }
        if (stage || pending) {
            const view = (stage || pending).defaultView;
            view.addEventListener('pagehide', () => {
                awaitingLoad.add(nextFrame);
                watchStage(nextFrame, null);
            }, { signal });
            view.navigation?.addEventListener('currententrychange', () => refresh(), { signal });
        }
    }
    function telemostDocument(candidate, includePending = false) {
        // Inspect only the ordinary same-origin document of this direct child.
        // Neither an iframe src nor the outer call widget proves which room loaded.
        try {
            const code = PichiMeetingRoutes.room(location.href);
            const containers = document.querySelectorAll('.yamb-windowed-meeting');
            if (containers.length !== 1 || candidate.closest('.yamb-windowed-meeting') !== containers[0]) return null;
            if (!code || !candidate.isConnected || candidate.ownerDocument !== document ||
                candidate.hasAttribute('srcdoc') || awaitingLoad.has(candidate)) return null;
            const matches = raw => {
                const url = new URL(raw);
                return !url.username && !url.password && url.origin === location.origin &&
                    url.pathname === '/private-join/' + code;
            };
            if (!matches(candidate.src)) return null;
            const child = candidate.contentDocument;
            if (!child) return null;
            const view = child.defaultView;
            if (!view || view.parent !== window || view.top !== window || view.frameElement !== candidate ||
                candidate.contentWindow !== view || view.document !== child) return null;
            if (includePending && !confirmedFrame && child.URL === 'about:blank' &&
                view.location.href === 'about:blank') return initialBlank;
            if (!matches(child.URL) || !matches(view.location.href) ||
                (!includePending && child.readyState === 'loading')) return null;
            return child;
        } catch {
            // A cross-origin redirect or a detached document is unavailable.
            return null;
        }
    }
    // The worker can ask after the first sample but before the next DOM
    // notification. Recheck ownership without changing observers or emitting.
    function telemostSource() {
        const hosts = document.querySelectorAll('.yamb-windowed-meeting > div > div > div');
        const frames = document.querySelectorAll('.yamb-windowed-meeting iframe');
        if (hosts.length > 32 || frames.length > 1) return null;
        let root = null;
        for (const host of hosts) {
            if (!host.shadowRoot) continue;
            if (root || frames.length) return null;
            root = host.shadowRoot;
        }
        return { frame: frames[0], root };
    }
    function meetingRoot() {
        if (provider !== 'yandex-telemost') return document;
        const source = telemostSource();
        if (!source) {
            watchStage(null, null);
            return null;
        }
        if (source.frame) {
            const child = telemostDocument(source.frame, true);
            const pending = child === initialBlank || child?.readyState === 'loading';
            watchStage(source.frame, pending ? null : child, pending ? child : null);
            return stage;
        }
        watchStage(null, source.root);
        return stage || (confirmedFrame ? null : document);
    }
    function refresh(renew = false, request) {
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
        const previous = request === 'recheck' ? { session, frame, stage } : null;
        const root = meetingRoot();
        const sampledAtMs = Date.now();
        const snapshot = root ? PichiMeetingSensors.inspect(root, provider) : empty;
        const connected = snapshot.phase === 'connected';
        if (connected && frame && stage && !confirmedFrame) confirmedFrame = new WeakRef(stage);
        hadCall ||= connected;
        const changed = !last || Object.keys(snapshot).some(key => snapshot[key] !== last[key]);
        // Keep the ordinary heartbeat on its original deadline. If the controls
        // now say muted, the regular channel must deliver that change immediately.
        // meetingRoot can retire a Telemost stage and its heartbeat during this
        // read. Its replacement needs the ordinary initial update and timer.
        if (previous && previous.session === session && previous.frame === frame && previous.stage === stage &&
            connected && snapshot.mute === 'unmuted') return observation(snapshot, sampledAtMs);
        // A selection response goes back to its requesting worker, never to the
        // normal delivery queue before the worker rechecks the active choice.
        if (request === 'select' && connected) {
            // A delayed or abandoned click must not consume a newly observed
            // mute. The ordinary channel always carries that boundary first.
            if (changed && snapshot.mute === 'muted') emit(snapshot, sampledAtMs);
            last = snapshot;
            clearTimeout(heartbeat);
            heartbeat = setTimeout(() => refresh(true), 4000);
            return observation(snapshot, sampledAtMs);
        }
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
    const unrelated = 'aside,[role=row],[role=listitem],[role=log],.oZRSLe';
    const micGroup = '[class*="MicrophoneButton_"],[class*="MicrophoneButton-"]';
    function candidate(target, added = false) {
        if (provider === 'microsoft-teams' || provider === 'zoom') {
            return PichiMeetingSensors.isToolbarMicrophone(target, provider, added);
        }
        if (!target?.matches?.('button,[role=button],[role=switch]') || target.closest(unrelated)) return false;
        if (provider === 'yandex-telemost') {
            return target.getRootNode() === (stage || document) && !!target.closest(micGroup);
        }
        if (provider === 'kontur-talk') {
            if (!target.closest('conference-device-button') || !target.closest('conference-toolbar')) return false;
        } else if (provider !== 'google-meet') return false;
        const label = target.getAttribute('aria-label') || target.getAttribute('title') || '';
        return label.length <= 128 &&
            /^(?:turn (?:on|off) microphone|(?:включить|выключить|отключить) микрофон)(?:\s*\(|$)/i.test(label.trim());
    }
    function microphoneChange({ type, attributeName, target, addedNodes }) {
        if (provider === 'microsoft-teams' || provider === 'zoom') {
            // Some toolbars swap two pre-rendered actions instead of changing
            // their names. A visibility change can also belong to a wrapper.
            if (type === 'attributes' &&
                ['hidden', 'aria-hidden', 'inert', 'disabled', 'aria-disabled'].includes(attributeName)) {
                return candidate(target, true);
            }
            if (type === 'characterData') return candidate(target?.parentElement);
            if (type === 'childList' && candidate(target)) return true;
        }
        if (type === 'attributes') {
            return ['aria-label', 'title', 'data-is-muted'].includes(attributeName) && candidate(target);
        }
        if (type !== 'childList' || !target?.closest || target.closest(unrelated)) return false;
        // A call can replace the button rather than changing its label. In
        // a background tab the next timer may be later than a whole mute.
        if (provider === 'yandex-telemost' && target.getRootNode() === (stage || document) &&
            target.closest(micGroup)) return true;
        if (provider === 'kontur-talk' && (target.closest('conference-device-button') ||
            target.matches?.('.toolbar-buttons,conference-toolbar'))) return true;
        if (!addedNodes) return false;
        for (let i = 0; i < Math.min(addedNodes.length, 16); i++) {
            const node = addedNodes[i];
            if (provider === 'kontur-talk' && (node?.matches?.('conference-toolbar,.toolbar-buttons,conference-device-button') ||
                node?.querySelector?.('conference-toolbar'))) return true;
            if (candidate(node, true) || (provider === 'yandex-telemost' && node?.matches?.(micGroup) &&
                node.getRootNode() === (stage || document))) return true;
        }
        return false;
    }
    const observer = new MutationObserver(changes => {
        if (frame && (!frame.isConnected || changes.some(change => change.target === frame &&
            ['src', 'srcdoc', 'sandbox'].includes(change.attributeName)))) {
            refresh();
            return;
        }
        if (provider && changes.some(microphoneChange)) {
            refresh();
            return;
        }
        if (tick != null) return;
        for (const change of changes) {
            if (change.type === 'attributes' && ['style', 'class'].includes(change.attributeName) &&
                !(frame && change.target.ownerDocument === document && change.target.contains(frame)) &&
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
        if (sender.id !== chrome.runtime.id || sender.tab || !opened ||
            !request || Object.keys(request).length !== 1) return;
        if (request.panel === 'refresh' || request.panel === 'read') {
            // The popup never receives a URL, title or participant identity.
            // An explicit refresh can also wake an unloaded home-page sensor.
            if (request.panel === 'refresh' || route !== location.pathname) refresh(true);
            if (!provider || !session || !last) return;
            reply({ provider, session, sequence, ...last });
            return;
        }
        if (request.confirmStage === session && session && timed) {
            // Recheck this exact document after same-origin navigation. Telemost
            // additionally needs a verified child. No address is sent to the Mac.
            if (location.pathname !== route || last?.phase !== 'connected') return;
            if (provider === 'google-meet' || provider === 'kontur-talk' || (provider === 'yandex-telemost' && stage && frame &&
                confirmedFrame?.deref() === stage && telemostSource()?.frame === frame && telemostDocument(frame) === stage)) {
                reply(PichiMeetingRoutes.room(location.href));
            }
            return;
        }
        if (request.canSelect === session && session && timed) {
            reply(location.pathname === route && last?.phase === 'connected');
            return;
        }
        if (request.recheck && timed && session && request.recheck.session === session) {
            if (!canRecheck || request.recheck.sequence !== sequence || location.pathname !== route ||
                last?.phase !== 'connected' || last.mute !== 'unmuted' ||
                (frame && telemostDocument(frame) !== stage)) return;
            const sample = refresh(false, 'recheck');
            reply(session === request.recheck.session ? sample : null);
            return;
        }
        // Only the extension worker may ask for a fresh observation of this exact
        // session. The page cannot request a pin or issue a command.
        if (!timed || request.resample !== session ||
            !session || location.pathname !== route || last?.phase !== 'connected') return;
        const sample = refresh(true, 'select');
        reply(session === request.resample ? sample : null);
    });
    addEventListener('pagehide', close);
    addEventListener('pageshow', event => { if (event.persisted) open(); });
    function navigationChanged() {
        if (location.pathname !== route) canRecheck = false;
        // A -> B -> A within the batching interval is still a new visit.
        if (opened && provider === 'kontur-talk' && location.pathname !== route) retire();
        schedule();
    }
    addEventListener('popstate', navigationChanged);
    // Creating a Telemost room mounts its iframe in the existing home
    // document. A captured load also wakes the sensor if History events were
    // missed. Never attach an idle mutation observer to the chat page.
    addEventListener('load', event => {
        // A real load may arrive while two competing frames prevent direct
        // observation. It only clears the barrier for that exact element.
        awaitingLoad.delete(event.target);
        if (opened && !provider && route !== location.pathname &&
            event.target?.matches?.('.yamb-windowed-meeting iframe') &&
            PichiMeetingRoutes.provider(location.href) === 'yandex-telemost') schedule();
    }, true);
    window.navigation?.addEventListener('currententrychange', navigationChanged);
    document.addEventListener('visibilitychange', schedule);
    document.addEventListener('freeze', close);
    document.addEventListener('resume', open);
    open();
})();
