// Paste into the Console of the call tab (Google Meet or Telemost). Reads the page only: no clicks, no network.
(() => {
  const names = (prompt('Имена через запятую, точно как на экране (от 2):') || '').split(',').map(s => s.trim()).filter(Boolean).slice(0, 9);
  if (names.length < 2) return 'Нужно хотя бы два имени. Вставь скрипт ещё раз.';
  const fold = s => s.toLowerCase().replaceAll('ё', 'е').replaceAll('\u00a0', ' ');
  const keys = names.map(fold), letter = i => String.fromCharCode(65 + i);
  const order = keys.map((k, i) => i).sort((a, b) => keys[b].length - keys[a].length);
  const mask = (s, person) => { // fold() keeps the length, so positions match
    s = String(s).replaceAll('\u00a0', ' ').replace(/\s/g, ' ');
    for (const i of order) for (let at; (at = fold(s).indexOf(keys[i])) >= 0;) s = s.slice(0, at) + (i === person ? '{имя}' : `{${letter(i)}}`) + s.slice(at + keys[i].length);
    return s.replace(/\d+/g, '#').slice(0, 90);
  };
  const up = e => e.parentElement || (e.getRootNode() instanceof ShadowRoot ? e.getRootNode().host : null);
  const panel = document.createElement('div');
  const all = () => { const out = []; const walk = root => { for (const e of root.querySelectorAll('*')) { if (e === panel || panel.contains(e)) continue; out.push(e); if (e.shadowRoot) walk(e.shadowRoot); } }; walk(document); return out; };
  const tiles = () => {
    const below = new Map(), found = [];
    for (const e of all()) {
      if (['SCRIPT', 'STYLE', 'TITLE'].includes(e.tagName)) continue;
      const own = fold([...e.childNodes].filter(c => c.nodeType === 3).map(c => c.data).join('') + ' ' + (e.getAttribute('aria-label') || ''));
      const who = keys.flatMap((k, i) => own.includes(k) ? [i] : []);
      if (!who.length) continue;
      if (who.length === 1) found.push([who[0], e]);
      for (let q = e; q; q = up(q)) { if (!below.has(q)) below.set(q, new Set()); who.forEach(i => below.get(q).add(i)); }
    }
    const roots = new Map();
    for (const [person, e] of found) {
      let root = e;
      for (let n = 0; n < 14; n++) { const q = up(root); if (!q || q === document.body || below.get(q)?.size !== 1) break; root = q; }
      if (!roots.has(root)) roots.set(root, { person, root, name: e });
    }
    return [...roots.values()];
  };
  const seenBy = new Map(), nameOf = e => e.tagName.toLowerCase();
  const signs = ({ person, root }) => {
    const set = new Set(), list = [root, ...root.querySelectorAll('*')].slice(0, 400);
    for (const e of list) {
      const t = nameOf(e);
      for (const c of e.classList) set.add(`класс .${c} (${t})`);
      for (const a of e.attributes) if (/^(aria-|data-|title$|hidden$|style$)/.test(a.name)) set.add(`атрибут ${a.name}="${mask(a.value, person)}" (${t})`);
      const s = getComputedStyle(e), r = e.getBoundingClientRect(), tag = `${t}${e.classList[0] ? '.' + e.classList[0] : ''}`;
      if (r.width >= 90 && r.height >= 60) {
        if (parseFloat(s.borderTopWidth) > 0) set.add(`рамка border ${s.borderTopWidth} ${s.borderTopColor} (${tag})`);
        if (s.outlineStyle !== 'none') set.add(`рамка outline ${s.outlineWidth} ${s.outlineColor} (${tag})`);
        if (s.boxShadow !== 'none') set.add(`рамка box-shadow ${s.boxShadow.slice(0, 80)} (${tag})`);
      }
      if (s.animationName !== 'none') set.add(`анимация ${s.animationName} (${tag})`);
      if (s.display === 'none' || s.visibility === 'hidden' || s.opacity === '0') set.add(`скрыт (${tag})`);
    }
    return set;
  };
  const samples = [], moved = names.map(() => 0), t0 = Date.now();
  let marked = -3, since = 0, watched = [];
  const observer = new MutationObserver(list => { for (const m of list) for (const w of watched) if (w.root.contains(m.target)) { moved[w.person]++; break; } });
  observer.observe(document.documentElement, { subtree: true, childList: true, attributes: true, characterData: true });
  const tick = () => {
    const now = Date.now(); watched = tiles();
    const people = {};
    for (const w of watched) { const s = people[w.person] ??= new Set(); signs(w).forEach(x => s.add(x)); }
    moved.forEach((n, i) => { if (n && people[i]) people[i].add(n >= 3 ? 'в плитке много изменений (3+ за замер)' : 'в плитке мало изменений (1–2 за замер)'); moved[i] = 0; });
    for (const [i, s] of Object.entries(people)) for (const x of s) { if (!seenBy.has(x)) seenBy.set(x, new Set()); seenBy.get(x).add(i); }
    samples.push({ t: now, marked, ok: marked > -3 && now - since > 1500, people });
  };
  const timer = setInterval(tick, 400);
  // Compare every person only with themselves: tiles differ from each other even in silence.
  const score = list => {
    const sum = new Map(); let people = 0;
    names.forEach((_, i) => {
      const mine = list.filter(s => s.people[i]), yes = mine.filter(s => s.marked === i), no = mine.filter(s => s.marked !== i);
      if (yes.length < 3 || no.length < 3) return;
      people++;
      const share = (part, x) => part.filter(s => s.people[i].has(x)).length / part.length;
      for (const x of new Set(mine.flatMap(s => [...s.people[i]]))) { const r = sum.get(x) || { x, a: 0, b: 0 }; r.a += share(yes, x); r.b += share(no, x); sum.set(x, r); }
    });
    return [...sum.values()].map(r => ({ x: r.x, a: r.a / people, b: r.b / people })).sort((p, q) => Math.abs(q.a - q.b) - Math.abs(p.a - p.b));
  };
  const guess = (s, r) => { const w = Object.entries(s.people).filter(([, set]) => set.has(r.x) === (r.a >= r.b)).map(([i]) => +i); return w.length === 1 ? w[0] : w.length ? -2 : -1; };
  const finish = () => {
    clearInterval(timer); observer.disconnect(); panel.remove();
    const ok = samples.filter(s => s.ok), mid = (t0 + Date.now()) / 2, pc = v => Math.round(v * 100) + '%', out = [];
    out.push(`Звонок ${location.host}, замеров ${samples.length}, годных ${ok.length}`, '', 'Плитки в конце записи:');
    for (const w of tiles()) { const r = w.root.getBoundingClientRect(); out.push(`  ${letter(w.person)}: имя в ${nameOf(w.name)}.${[...w.name.classList].join('.')}, плитка ${nameOf(w.root)}.${[...w.root.classList].join('.')} ${Math.round(r.width)}×${Math.round(r.height)}`); }
    out.push('', 'Что связано с речью (говорит / не говорит; у скольких людей встречается):');
    const top = score(ok).filter(r => Math.abs(r.a - r.b) >= .3).slice(0, 40);
    if (!top.length) out.push('  Ничего заметного.');
    top.forEach(r => out.push(`  ${pc(r.a)} / ${pc(r.b)}  [${seenBy.get(r.x)?.size || 0}]  ${r.x}`));
    const best = score(ok.filter(s => s.t < mid))[0], check = ok.filter(s => s.t >= mid);
    if (best && Math.abs(best.a - best.b) >= .3 && check.length) {
      const talk = check.filter(s => s.marked >= 0), quiet = check.filter(s => s.marked === -1);
      out.push('', 'Проверка: признак выбран по первой половине, проверен на второй.', `  Признак: ${best.a >= best.b ? 'есть' : 'пропадает'} ${best.x}`,
        `  Говорящий угадан верно ${talk.filter(s => guess(s, best) === s.marked).length} из ${talk.length}`, `  В тишине никого не назвал: ${quiet.filter(s => guess(s, best) === -1).length} из ${quiet.length}`);
    }
    const report = out.join('\n'); window.__vksReport = report; console.log(report);
    const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([report], { type: 'text/plain' })); a.download = `vks-devtools-${location.host}-${t0}.txt`; a.click();
  };
  panel.style.cssText = 'position:fixed;left:8px;top:8px;z-index:2147483647;background:#222;padding:6px;border-radius:8px;font:14px sans-serif;color:#fff';
  const add = (label, act) => { const b = document.createElement('button'); b.textContent = label; b.style.cssText = 'margin:2px;padding:6px 10px;background:#555;color:#fff;border:0;border-radius:6px'; b.onclick = e => { e.stopPropagation(); act(b); }; panel.append(b); };
  const mark = i => b => { marked = i; since = Date.now(); for (const x of panel.children) x.style.background = '#555'; b.style.background = '#06f'; };
  names.forEach((n, i) => add(n, mark(i))); add('тишина', mark(-1)); add('Готово', finish);
  document.documentElement.append(panel);
  return 'Нажимай имя того, кто сейчас говорит, в паузах «тишина», в конце «Готово».';
})();
