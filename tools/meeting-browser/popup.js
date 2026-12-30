(() => {
    'use strict';
    const element = id => document.getElementById(id);
    const text = key => chrome.i18n.getMessage(key);
    const names = {
        'google-meet': 'googleMeet', 'yandex-telemost': 'yandexTelemost',
        'kontur-talk': 'konturTalk', 'microsoft-teams': 'microsoftTeams', zoom: 'zoom'
    };
    const symbols = {
        idle: 'M3 10v4m4-8v12m5-15v18m5-15v12m4-8v4',
        muted: 'M3 3l18 18M9 9v3a3 3 0 0 0 5 2.2M10 3a3 3 0 0 1 5 2.2V9m-10 2v1a7 7 0 0 0 11 5.7M19 12v-1m-7 8v3m-3 0h6',
        unmuted: 'M9 5a3 3 0 0 1 6 0v7a3 3 0 0 1-6 0zM5 11v1a7 7 0 0 0 14 0v-1m-7 8v3m-3 0h6'
    };
    document.documentElement.lang = chrome.i18n.getUILanguage();
    for (const node of document.querySelectorAll('[data-text]')) node.textContent = text(node.dataset.text);
    element('version').textContent = chrome.runtime.getManifest().version;
    const button = element('action');
    let choice, timer, serial = 0, running = true;

    function display(state, checking, stale) {
        const background = state?.background === true;
        const provider = background && !state.delivered ? null : names[state?.provider];
        const connected = !!provider && state.phase === 'connected' && ['muted', 'unmuted'].includes(state.mute);
        const lobby = !!provider && state.phase === 'lobby';
        const timed = provider === 'googleMeet' || provider === 'yandexTelemost' ||
            (provider === 'konturTalk' && !!(state.selectable || state.selected));
        const confirmed = connected && state.delivered;
        const selected = confirmed && state.selected;
        const status = connected ? state.mute : 'idle';
        const link = confirmed ? 'online' : checking ? 'pending' : 'offline';
        let label = connected ? status : lobby ? 'lobbyTitle' : provider ? 'unclearTitle' : 'idleTitle';
        let hint;
        if (background && !confirmed) {
            const multiple = state.phase === 'multiple';
            label = multiple ? 'backgroundMultipleTitle' : 'backgroundUnknownTitle';
            hint = multiple ? 'backgroundMultipleHint' : 'backgroundUnknownHint';
        } else if (background) {
            hint = selected ? 'backgroundSelectedHint' : state.supportsSelection ? 'backgroundChooseHint' : 'basicHint';
        } else if (stale) hint = 'staleHint';
        else if (!connected) hint = lobby ? 'lobbyHint' : provider ? 'unclearHint' : 'idleHint';
        else if (state.multiple) hint = 'multipleHint';
        else if (!confirmed) hint = checking ? 'checking' : 'offlineHint';
        else if (!timed) hint = 'basicHint';
        else if (provider === 'konturTalk') hint = selected ? 'konturSelectedHint' : 'konturChooseHint';
        else if (selected) hint = 'selectedHint';
        else hint = state.selectable ? 'chooseHint' : 'unclearHint';

        element('status').dataset.state = status;
        element('glyph').setAttribute('d', symbols[status]);
        element('service').hidden = !provider;
        element('service').textContent = provider ? text(provider) + (background ? ' · ' + text('otherTab') : '') : '';
        const headline = text(label);
        if (element('headline').textContent !== headline) element('headline').textContent = headline;
        element('metrics').hidden = !connected;
        for (const [row, id, count] of [['roster', 'people', state?.participants], ['activity', 'speaking', state?.activeSpeakers]]) {
            const valid = connected && Number.isInteger(count) && count >= 0;
            element(row).hidden = !valid;
            element(id).textContent = valid ? String(count) : '';
        }
        element('presenting').hidden = !connected || state.sharing !== 'active';
        const connection = element('connection');
        connection.dataset.state = link;
        if (connection.textContent !== text(link)) connection.textContent = text(link);
        element('hint').textContent = text(hint);
        choice = !background && timed && confirmed && !selected && !state.multiple && !stale ? state.selectable : null;
        const action = selected ? 'selected' : choice ? 'choose' : provider ? 'retry' : 'check';
        button.dataset.state = action;
        button.textContent = text(action);
        button.hidden = background;
        button.disabled = background || selected || checking;
    }

    // Never poll the page DOM from the panel. Read the isolated observer's
    // last sample only while the panel is open. A button press requests a
    // fresh observation from the same session, not a replay of its mute state.
    async function update(mode) {
        clearTimeout(timer);
        const request = ++serial;
        let stale = false, state;
        try {
            if (mode === 'select') {
                const session = choice;
                choice = null;
                button.disabled = true;
                stale = await chrome.runtime.sendMessage({ select: session }) !== true;
                if (!running || request !== serial) return;
            }
            state = await chrome.runtime.sendMessage({ panel: mode === 'refresh' ? 'refresh' : 'read' });
        } catch {
            state = null;
        }
        if (!running || request !== serial) return;
        const waiting = !stale && mode !== 'read' && state?.phase === 'connected' && !state.delivered;
        display(state, waiting, stale);
        if (state && !stale) timer = setTimeout(() => update('read'), waiting ? 350 : 1500);
    }

    button.addEventListener('click', () => {
        if (!running || button.disabled) return;
        button.disabled = true;
        void update(choice ? 'select' : 'refresh');
    });
    window.addEventListener('pagehide', () => {
        running = false;
        serial++;
        clearTimeout(timer);
    });
    void update('refresh');
})();
