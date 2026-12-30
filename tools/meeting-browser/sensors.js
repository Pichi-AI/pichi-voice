// Isolated-world, read-only snapshots. The caller selects the provider from the tab origin.
(() => {
    'use strict';

    const labels = (...values) => new Set(values);
    const turnOn = ['turn on microphone', 'включить микрофон'];
    const turnOff = ['turn off microphone', 'выключить микрофон', 'отключить микрофон'];
    const providers = {
        'google-meet': {
            leave: labels('leave call', 'выйти из звонка', 'покинуть звонок'),
            join: labels('join now', 'ask to join', 'присоединиться', 'запросить доступ'),
            muted: labels(...turnOn), unmuted: labels(...turnOff)
        },
        'yandex-telemost': {
            // "Завершить звонок" is already rendered while the connection is pending.
            leave: labels('выйти из встречи', 'покинуть встречу', 'выйти', 'leave meeting', 'leave'),
            join: labels('подключиться', 'присоединиться', 'join meeting', 'join now'),
            muted: labels(...turnOn), unmuted: labels(...turnOff)
        },
        'kontur-talk': {
            leave: labels('leave call', 'leave conference', 'leave room', 'leave meeting', 'выйти из конференции',
                'завершить звонок', 'покинуть конференцию', 'покинуть комнату'),
            join: labels('присоединиться', 'присоединиться к встрече', 'подключиться', 'join now', 'join meeting'),
            muted: labels(...turnOn), unmuted: labels(...turnOff)
        },
        'microsoft-teams': {
            leave: labels('leave', 'leave call', 'hang up', 'покинуть', 'выйти', 'завершить звонок'),
            join: labels('join now', 'присоединиться', 'присоединиться сейчас'),
            muted: labels('unmute mic', 'unmute microphone', 'включить микрофон'),
            unmuted: labels('mute mic', 'mute microphone', 'выключить микрофон', 'отключить микрофон')
        },
        zoom: {
            leave: labels('leave', 'end', 'end meeting', 'leave meeting', 'завершить', 'выйти', 'покинуть конференцию'),
            join: labels('start', 'join meeting', 'join', 'войти в конференцию', 'войти'),
            muted: labels('unmute my audio', 'unmute', 'включить мой звук', 'включить звук', ...turnOn),
            unmuted: labels('mute my audio', 'mute', 'выключить мой звук', 'выключить звук', ...turnOff)
        }
    };
    const ended = labels('you left the meeting', 'you left the call', 'the meeting has ended',
        'вы вышли из встречи', 'вы покинули встречу', 'вы вышли из звонка', 'встреча завершена');
    const rejoin = labels('rejoin', 'join again', 'присоединиться снова', 'войти снова', 'вернуться во встречу');
    const pending = labels('accept call', 'resume call', 'принять звонок', 'возобновить звонок');
    const stopShare = labels('stop presenting', 'stop sharing', 'stop sharing your screen', 'stop share',
        'остановить демонстрацию', 'остановить демонстрацию экрана', 'завершить показ экрана', 'прекратить показ');
    const startShare = labels('start sharing your screen', 'начать демонстрацию экрана', 'начать показ экрана');
    const camera = labels('turn on camera', 'turn off camera', 'включить камеру', 'выключить камеру',
        'отключить камеру', 'start video', 'stop video');
    const excluded = 'nav,[role="listitem"],[role="treeitem"],[role="row"],[role="menu"],' +
        '[role="listbox"],[role="log"],[contenteditable="true"],.oZRSLe,.participants-item';
    const toolbar = '[role="toolbar"],footer,[data-tid="calling-bar"],#horizontalMiddleEnd,' +
        '.toolbar,.call-controls,.meeting-controls,.control-bar,.footer-container,.footer__inner';
    const empty = (phase = 'unknown') => ({
        phase, mute: 'unknown', sharing: 'unknown', participants: null, activeSpeakers: null
    });

    function visible(element) {
        if (element.closest('[hidden],[inert],[aria-hidden="true"],[disabled],[aria-disabled="true"]')) return false;
        if (element.checkVisibility) {
            if (!element.checkVisibility({ opacityProperty: true, visibilityProperty: true,
                checkOpacity: true, checkVisibilityCSS: true })) return false;
        } else {
            for (let node = element; node; node = node.parentElement) {
                const style = element.ownerDocument.defaultView.getComputedStyle(node);
                if (style.display === 'none' || style.visibility !== 'visible' || style.opacity === '0') return false;
            }
        }
        const box = element.getBoundingClientRect();
        return box.width > 0 && box.height > 0;
    }

    function captions(element) {
        const raw = [element.getAttribute('aria-label'), element.getAttribute('title')].filter(Boolean);
        // Only a single text node directly on the control. Never walk descendants for text.
        if (!raw.length && element.childNodes.length === 1 && element.firstChild.nodeType === 3) {
            raw.push(element.firstChild.nodeValue);
        }
        return raw.filter(value => value.length <= 128).map(value => value.trim().toLowerCase()
            .replace(/\s+/g, ' ').replace(/\s*\((?:ctrl|alt|cmd|command|⌘|⌥)[+ ⇧⌥⌘a-z0-9-]*\)$/i, ''));
    }

    function participants(text) {
        const match = /^(?:participants|people|contributors|show everyone|участники|показать всех|показать участников)(?:[ :]+(\d{1,6})| *\((\d{1,6})\))$/.exec(text)
            || /^open the participants list pane, (\d{1,6}) participants?$/.exec(text);
        if (!match) return null;
        const count = Number(match[1] || match[2]);
        return count >= 1 && count <= 100000 ? count : null;
    }

    // Roster markers are plain labels. Read only a short, single text node, never
    // innerText/textContent on a container that could also hold names or messages.
    function marker(node) {
        if (node.childNodes.length !== 1 || node.firstChild.nodeType !== 3 || node.firstChild.length > 32) return '';
        return node.firstChild.nodeValue.trim().toLowerCase();
    }

    function meetRoster(node) {
        if (!node.matches('div') || node.getAttribute('role') !== 'button' ||
            node.getAttribute('aria-expanded') !== 'true' || node.getAttribute('aria-label') ||
            node.children.length > 4) return null;
        // The first div contains the two labels. Sibling spans are decorations.
        const group = node.children[0];
        if (!group?.matches('div') || group.children.length !== 2) return null;
        const [caption, number] = group.children;
        if (!caption.matches('div,span') || !number.matches('div,span') || marker(caption) !== 'contributors') return null;
        const digits = marker(number);
        return /^[1-9]\d{0,5}$/.test(digits) && Number(digits) <= 100000 && visible(caption) && visible(number)
            ? Number(digits) : null;
    }

    // Inspect only a count in the outer widget belonging to this unique stage.
    // Its duplicate microphone and end controls never establish call state.
    function telemostRoster(root, frame) {
        const doc = (frame || root.host).ownerDocument;
        const hosts = doc.querySelectorAll('.yamb-windowed-meeting > div > div > div');
        const frames = doc.querySelectorAll('.yamb-windowed-meeting iframe');
        if (frame) {
            if (frames.length !== 1 || frames[0] !== frame || frame.contentDocument !== root ||
                hosts.length > 32 || Array.from(hosts).some(host => host.shadowRoot)) return null;
        } else if (frames.length || hosts.length !== 1 || hosts[0] !== root.host || root.host.shadowRoot !== root) {
            return null;
        }
        const widgets = doc.querySelectorAll('.yamb-call-widget-placement');
        if (widgets.length !== 1) return null;
        const spans = widgets[0].querySelectorAll('[role="button"] > div > span');
        if (spans.length > 16) return null;
        let count = null;
        for (const span of spans) {
            if (span.closest(excluded) || !visible(span)) continue;
            const match = /^([1-9]\d{0,5})\s+участник(?:а|ов)?$/.exec(marker(span));
            if (!match) continue;
            if (count !== null || Number(match[1]) > 100000) return null;
            count = Number(match[1]);
        }
        return count;
    }

    function wrapper(element, pattern) {
        for (let parent = element; parent; parent = parent.parentElement) {
            if (pattern.test(parent.getAttribute('class') || '')) return parent;
        }
        return null;
    }

    function speakerCount(doc, provider) {
        const meet = provider === 'google-meet';
        if (!meet && provider !== 'yandex-telemost') return null;
        const markers = doc.querySelectorAll(meet ? '.oZRSLe' :
            '[class*="rootTeleMessenger_"],[class*="rootTeleMessenger-"]');
        if (markers.length > 64) return null;
        let total = 0;
        let active = 0;
        for (const tile of markers) {
            const classes = meet ? '' : tile.getAttribute('class');
            if (!meet && !/(?:^|\s)rootTeleMessenger[_-]/.test(classes)) continue;
            if (!visible(tile)) continue;
            total++;
            // One tile may contain several speaking decorations. Count it at most once.
            if (meet ? Array.from(tile.querySelectorAll('.kssMZb,.v5h6Xc')).some(visible)
                     : /(?:^|\s)rootStroke[_-]/.test(classes)) active++;
        }
        return total ? active : null;
    }

    // Kontur Talk's web client uses custom elements, without a toolbar role.
    // Its split buttons have a separate settings toggle. Only the main device
    // action in the central strip can describe our microphone.
    function konturGroup(doc, exit) {
        const panels = doc.querySelectorAll('conference-toolbar');
        if (!panels.length) return null;
        if (panels.length !== 1) return false;
        const bar = exit.closest('.toolbar-buttons');
        const centers = panels[0].querySelectorAll('.toolbar-buttons');
        if (!bar || centers.length > 16 || Array.from(centers).filter(n => n.matches('._center')).length !== 1 ||
            !bar.matches('._center') || bar.parentElement !== panels[0] ||
            !exit.matches('button') || !exit.parentElement?.matches('.main-button') ||
            exit.closest('conference-toolbar-button')?.parentElement !== bar) return false;
        return bar;
    }

    function konturMicrophone(node, bar) {
        const device = node.closest('conference-device-button');
        return node.matches('button') && node.parentElement?.matches('.main-button') &&
            device?.parentElement === bar && node.closest('conference-toolbar-button')?.parentElement === device;
    }

    function read(doc, provider, profile) {
        const telemost = provider === 'yandex-telemost';
        const frame = telemost && doc.defaultView?.frameElement;
        if (frame && (frame.contentDocument !== doc || !visible(frame))) return empty();
        const controls = doc.querySelectorAll('button,[role="button"],[role="switch"],h1,h2,h3,[role="heading"]');
        if (controls.length > 512) return empty();
        const exits = [], mics = [], shares = [], cameras = [];
        const counts = new Set();
        let inLobby = false, hasEnded = false, canRejoin = false, paused = false;
        for (const node of controls) {
            if (provider === 'kontur-talk' && node.closest('.participant-info,.participant-icon,.participant-info-content')) continue;
            if (node.closest(excluded) || (telemost && (node.closest('.yamb-call-widget-placement') ||
                wrapper(node, /(?:^|\s)selfView[_-]/)))) continue;
            if (provider === 'google-meet') {
                const roster = meetRoster(node);
                if (roster !== null && visible(node)) counts.add(roster);
            }
            if (node.closest('aside')) continue;
            const text = captions(node);
            if (!text.length) continue;
            const has = set => text.some(value => set.has(value));
            const heading = node.matches('h1,h2,h3,[role="heading"]');
            const numbers = text.map(participants).filter(count => count !== null);
            const exit = !heading && has(profile.leave);
            const muted = !heading && has(profile.muted);
            const unmuted = !heading && has(profile.unmuted);
            const stop = !heading && has(stopShare), start = !heading && has(startShare);
            const join = !heading && has(profile.join), again = !heading && has(rejoin);
            const end = heading && has(ended), hold = !heading && has(pending);
            const hasCamera = !heading && has(camera);
            if (!(exit || muted || unmuted || stop || start || join || again || end || hold || hasCamera || numbers.length)) continue;
            if (!visible(node)) continue;
            // Never use one button for two different actions, even during a DOM transition.
            if ([exit, muted || unmuted, stop || start, join, again, hold, hasCamera].filter(Boolean).length > 1) {
                return empty();
            }
            for (const count of numbers) counts.add(count);
            if (exit) exits.push(node);
            if (muted || unmuted) mics.push({ node, muted, unmuted });
            if (stop || start) shares.push({ node, stop, start });
            if (hasCamera) cameras.push(node);
            inLobby ||= join;
            hasEnded ||= end;
            canRejoin ||= again;
            paused ||= hold;
        }

        if (paused || exits.length > 1 || (exits.length && (inLobby || hasEnded || canRejoin))) return empty();
        if (!exits.length) {
            if (hasEnded || canRejoin) return empty(hasEnded && canRejoin && !inLobby ? 'ended' : 'unknown');
            return empty(inLobby ? 'lobby' : 'unknown');
        }

        const exit = exits[0];
        const kontur = provider === 'kontur-talk' ? konturGroup(doc, exit) : null;
        // The new command is also used by other conferencing clients. Accept it
        // only on the verified web toolbar. Keep earlier controls compatible.
        if (kontur === false || (provider === 'kontur-talk' && !kontur && captions(exit).includes('leave meeting'))) return empty();
        const bar = kontur || (telemost ? wrapper(exit, /(?:^|\s)toolbar[_-]/) : exit.closest(toolbar));
        if (provider === 'kontur-talk' && !bar) return empty();
        if (telemost && (!bar || !bar.contains(wrapper(exit, /(?:^|\s)endCallButtonWrapper[_-]/)))) return empty();
        // Some Meet builds have an unlabelled controls strip. Limit the fallback to a
        // compact group with its own camera and exit, never the meeting stage or body.
        let group = bar;
        if (!bar) {
            for (let p = exit.parentElement, depth = 0; p && depth < 5; p = p.parentElement, depth++) {
                if (p.matches('body,html,main,[role="main"]')) break;
                if (p.querySelectorAll('button,[role="button"],[role="switch"]').length > 18) break;
                if (cameras.some(n => !n.closest(toolbar) && p.contains(n)) && mics.some(m => p.contains(m.node))) {
                    group = p;
                    break;
                }
            }
        }
        if (!group) return empty();
        const local = node => node !== exit && (kontur ? node.closest('.toolbar-buttons') === kontur :
            telemost ? wrapper(node, /(?:^|\s)toolbar[_-]/) === group :
            bar ? node.closest(toolbar) === group : !node.closest(toolbar) && group.contains(node));
        const microphones = mics.filter(m => local(m.node) &&
            (!telemost || group.contains(wrapper(m.node, /(?:^|\s)MicrophoneButton[_-]/))));
        if (microphones.length !== 1 || microphones[0].muted === microphones[0].unmuted) return empty();
        const mic = microphones[0];
        if (kontur && !konturMicrophone(mic.node, kontur)) return empty();
        if (provider === 'kontur-talk' && !kontur &&
            (exit.parentElement !== group || mic.node.parentElement !== group)) return empty();
        if (provider === 'google-meet') {
            const flag = mic.node.getAttribute('data-is-muted');
            if (flag !== null && flag !== String(mic.muted)) return empty();
        }
        if (telemost && (doc.host || frame)) {
            const roster = telemostRoster(doc, frame);
            if (roster !== null) counts.add(roster);
        }
        const ownShares = shares.filter(s => local(s.node));
        const share = ownShares.length === 1 ? ownShares[0] : null;
        return {
            phase: 'connected',
            mute: mic.muted ? 'muted' : 'unmuted',
            sharing: share && share.stop !== share.start ? (share.stop ? 'active' : 'inactive') : 'unknown',
            participants: counts.size === 1 ? counts.values().next().value : null,
            activeSpeakers: speakerCount(doc, provider)
        };
    }

    function inspect(doc, provider) {
        if (typeof provider !== 'string' || !Object.hasOwn(providers, provider)) return empty();
        try {
            return read(doc, provider, providers[provider]);
        } catch {
            // A detached frame or a partially replaced subtree is not evidence of hangup.
            return empty();
        }
    }

    // A scheduling hint only. The actual reading must still validate the
    // current toolbar, visibility, competitors and the local leave button.
    function isToolbarMicrophone(node, provider, added = false) {
        if ((provider !== 'microsoft-teams' && provider !== 'zoom') || !node?.closest?.(toolbar)) return false;
        const profile = providers[provider];
        // A local toolbar can replace a wrapper and its button together.
        // Never walk a full meeting subtree or read a wrapper's text.
        const nodes = [node];
        for (const item of nodes) {
            if (item.matches?.('button,[role=button],[role=switch]') &&
                !item.closest(excluded) && !item.closest('aside') &&
                captions(item).some(value => profile.muted.has(value) || profile.unmuted.has(value))) return true;
            if (!added || nodes.length >= 24) continue;
            for (let child = item.firstElementChild; child && nodes.length < 24; child = child.nextElementSibling) {
                nodes.push(child);
            }
        }
        return false;
    }

    const api = Object.freeze({ inspect, isToolbarMicrophone });
    globalThis.PichiMeetingSensors = api;
    if (typeof module !== 'undefined' && module.exports) module.exports = api;
})();
