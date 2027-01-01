'use strict';
// The page: keeps what was typed in localStorage and asks web_api.py for plans.
const $ = (id) => document.getElementById(id);
const PY_FILES = ['web_api', 'pkgsync', '_pkgsync_read', '_pkgsync_install', '_pkgsync_refused', '_home_tidy_manifest',
  '_home_tidy_scan', '_home_tidy_freshness', '_home_tidy_check', '_home_tidy_sweep'];
const UNITS = ['home-tidy', 'pkgsync', 'auto-system-update'].flatMap((n) => [`${n}.service`, `${n}.timer`])
  .concat('auto-system-update.sh');
const DEFAULTS = {
  allow: 'src Downloads Documents media games archive inbox', git_only: 'src',
  grace_minutes: '60', max_megabytes: '1024', max_entries: '500', inbox_nag_days: '14',
};
const MANAGERS = {
  pacman: { cmd: 'pacman -Qqen', installed: 'base\nfirefox\ngit\nhtop\nneovim\nnvidia\ntmux', listed: 'base\nfd\ngit\nneovim\nripgrep\ntmux', last: { local: ['base', 'git', 'htop', 'neovim', 'tmux'], listed: ['base', 'git', 'htop', 'neovim', 'tmux'] } },
  aur: { cmd: 'pacman -Qqem', installed: 'yay\nvisual-studio-code-bin', listed: 'yay' },
  flatpak: { cmd: 'flatpak list --app --columns=application,origin', installed: 'org.videolan.VLC\tflathub', listed: 'org.videolan.VLC flathub\norg.gimp.GIMP flathub' },
  pipx: { cmd: 'pipx list --json', installed: '{"venvs":{"httpie":{"metadata":{"main_package":{"package_or_url":"httpie"}}}}}', listed: 'httpie\nblack' },
  cargo: { cmd: 'cargo install --list', installed: 'bat v0.24.0:\n    bat', listed: 'bat\nhyperfine' },
};
const PATTERNS = 'nvidia*\nlib32-nvidia*\n*-ucode\nlinux\nlinux-headers\nlinux-lts*\nlinux-firmware*\n*-dkms';

const sampleBoxes = () => Object.fromEntries(Object.entries(MANAGERS).map(
  ([n, m]) => [n, { installed: m.installed, listed: m.listed, last: m.last || null }]));
let state = { tab: 'tidy', listing: null, settings: { ...DEFAULTS }, manager: 'pacman', boxes: sampleBoxes(),
  patterns: PATTERNS, units: ['home-tidy'], repo: '', user: '', withLists: false };
try { state = { ...state, ...JSON.parse(localStorage.getItem('state') || '{}') }; } catch { /* start fresh */ }
const save = () => {
  try { localStorage.setItem('state', JSON.stringify(state)); }
  catch { $('status').textContent = '⚠ Unsaved'; }
};

let call = null;
let sample = '';
const listingText = () => state.listing ?? sample;
let lastPlan = null;
const units = {};

function node(tag, text) {
  const el = document.createElement(tag);
  el.textContent = text;
  return el;
}
function listing(out, title, items) {
  if (!items.length) return;
  const ul = document.createElement('ul');
  ul.append(...items.slice(0, 500).map((t) => node('li', t)));
  if (items.length > 500) ul.append(node('li', `… +${items.length - 500}`));
  out.append(node('h3', `${title} (${items.length})`), ul);
}

function showTidy() {
  const out = $('tidy-out');
  out.replaceChildren();
  if (!call) return;
  if (!listingText().trim()) { out.append(node('p', '📭 Empty')); return; }
  const r = call('tidy', listingText(), state.settings, Date.now() / 1000);
  if (r.bad) out.append(node('p', `⚠ Unreadable: ${r.bad}`));
  listing(out, '➡ Moves', r.moves.map((m) => m.dst ? `${m.src} → ${m.dst}` : `${m.src} → 🗑 ∅`));
  if (!r.moves.length) out.append(node('p', '✓ Tidy'));
  listing(out, '⏸ Skipped', r.skipped);
  listing(out, '📌 Stays', r.stays.map((n) => `~/${n}`));
  if (r.report) out.append(node('h3', '🔍 home-tidy'), node('pre', r.report));
}

function showPackages() {
  const name = state.manager;
  const box = state.boxes[name];
  $('pkg-cmd').textContent = MANAGERS[name].cmd;
  $('list-name').textContent = `packages/${name}.txt`;
  const out = $('pkg-out');
  out.replaceChildren();
  lastPlan = null;
  $('remember').disabled = true;
  if (!call) return;
  if (!box.installed.trim()) { out.append(node('p', box.last ? '✓ Remembered' : '📭 Empty')); return; }
  const r = call('packages', name, box.installed, box.listed, state.patterns, box.last);
  lastPlan = r;
  $('remember').disabled = false;
  // A first sync only installs: nothing is removed or added to the list.
  if (r.first) out.append(node('p', '🆕 First'));
  listing(out, '⬇ Install', r.install);
  listing(out, '🗑 Remove', r.remove);
  listing(out, '➕ Shared', r.added);
  listing(out, '➖ Shared', r.dropped);
  listing(out, '💻 Extra', r.extra);
  if (r.commands.length) out.append(node('h3', '⌨ Commands'), node('pre', r.commands.join('\n')));
  else out.append(node('p', '✓ Synced'));
}

function showToml() {
  if (call) $('toml').textContent = call('toml', state.settings);
  $('download').disabled = !call;
}
// A pressed "Sample" says that what is on the page is invented.
function markSample() {
  const box = state.boxes[state.manager];
  const made = sampleBoxes()[state.manager];
  $('sample').setAttribute('aria-pressed', state.listing === null);
  $('pkg-sample').setAttribute('aria-pressed', box.installed === made.installed && box.listed === made.listed);
}
const views = { tidy: showTidy, pkg: showPackages, timers: showToml };
const refresh = () => {
  markSample();
  try { views[state.tab](); }
  catch (e) { $('status').textContent = `⚠ Error: ${String(e.message).trim().split('\n').pop()}`; return; }
  if (call) $('status').textContent = '';
};
let timer = 0;
const changed = () => { save(); clearTimeout(timer); timer = setTimeout(refresh, 300); };

function fill() {
  for (const b of document.querySelectorAll('[data-tab]')) b.setAttribute('aria-selected', b.dataset.tab === state.tab);
  for (const s of document.querySelectorAll('main > section')) s.hidden = s.id !== state.tab;
  for (const i of document.querySelectorAll('[data-setting]')) i.value = state.settings[i.dataset.setting];
  for (const i of document.querySelectorAll('[data-unit]')) i.checked = state.units.includes(i.dataset.unit);
  $('listing').value = listingText();
  $('manager').value = state.manager;
  $('installed').value = state.boxes[state.manager].installed;
  $('listed').value = state.boxes[state.manager].listed;
  $('patterns').value = state.patterns;
  $('repo').value = state.repo;
  $('user').value = state.user;
  $('with-lists').checked = state.withLists;
}
const redraw = () => { save(); fill(); refresh(); };

function wire() {
  $('manager').append(...Object.keys(MANAGERS).map((n) => new Option(n, n)));
  if (!('webkitdirectory' in $('folder'))) $('folder-label').hidden = true;
  for (const b of document.querySelectorAll('[data-tab]')) b.onclick = () => { state.tab = b.dataset.tab; redraw(); };
  for (const b of document.querySelectorAll('[data-copy]')) b.onclick = () => navigator.clipboard?.writeText($(b.dataset.copy).textContent);
  for (const i of document.querySelectorAll('[data-setting]')) i.oninput = () => { state.settings[i.dataset.setting] = i.value; changed(); };
  for (const i of document.querySelectorAll('[data-unit]')) i.onchange = () => {
    state.units = [...document.querySelectorAll('[data-unit]:checked')].map((c) => c.dataset.unit); save();
  };
  $('listing').oninput = () => { state.listing = $('listing').value; changed(); };
  $('listing-file').onchange = async (e) => {
    const file = e.target.files[0];
    if (!file) return;
    state.listing = await file.text();
    e.target.value = '';
    redraw();
  };
  $('folder').onchange = (e) => {
    // Only names, sizes and dates are read; a folder's date is its newest file's.
    const rows = new Map();
    for (const f of e.target.files) {
      // Some phones have no folder picker and hand over plain files, with no path.
      const parts = f.webkitRelativePath ? f.webkitRelativePath.split('/').slice(1) : [f.name];
      const t = Math.floor(f.lastModified / 1000);
      for (let i = 0; i < parts.length; i += 1) {
        const path = parts.slice(0, i + 1).join('/');
        const dir = i < parts.length - 1;
        if (parts[i].startsWith('.') && parts[i] !== '.git') break;
        const old = rows.get(path);
        rows.set(path, { kind: dir ? 'd' : 'f', size: dir ? 0 : f.size, time: Math.max(t, old?.time || 0) });
        if (parts[i] === '.git') break;
      }
    }
    state.listing = [...rows].map(([p, r]) => `${r.kind}\t${r.size}\t${r.time}\t${p}`).join('\n');
    e.target.value = '';
    redraw();
  };
  $('sample').onclick = () => { state.listing = null; redraw(); };
  $('clear-listing').onclick = () => { state.listing = ''; redraw(); };
  $('manager').onchange = () => { state.manager = $('manager').value; redraw(); };
  for (const k of ['installed', 'listed']) $(k).oninput = () => { state.boxes[state.manager][k] = $(k).value; changed(); };
  $('patterns').oninput = () => { state.patterns = $('patterns').value; changed(); };
  $('remember').onclick = () => {
    if (!lastPlan) return;
    const box = state.boxes[state.manager];
    box.last = lastPlan.state;
    box.listed = lastPlan.list;
    box.installed = '';
    redraw();
  };
  $('forget').onclick = () => { state.boxes[state.manager].last = null; redraw(); };
  $('pkg-clear').onclick = () => { state.boxes[state.manager] = { installed: '', listed: '', last: null }; redraw(); };
  $('pkg-sample').onclick = () => { state.boxes[state.manager] = sampleBoxes()[state.manager]; redraw(); };
  for (const k of ['repo', 'user']) $(k).oninput = () => { state[k] = $(k).value; save(); };
  $('with-lists').onchange = () => { state.withLists = $('with-lists').checked; save(); };
  $('download').onclick = () => {
    const lists = state.withLists ? Object.fromEntries(Object.entries(state.boxes)
      .filter(([, b]) => b.listed.trim()).map(([n, b]) => [n, b.listed.trimEnd() + '\n'])) : {};
    const data = call('bundle', { settings: state.settings, chosen: state.units, repo: state.repo, user: state.user, lists }, units);
    const a = document.createElement('a');
    a.href = `data:application/zip;base64,${data}`;
    a.download = 'system-maintenance.zip';
    a.click();
  };
}

async function boot() {
  const text = async (url) => {
    const r = await fetch(url);
    if (!r.ok) throw new Error(`${url}: ${r.status}`);
    return r.text();
  };
  const py = await loadPyodide({ indexURL: '/apps/shared/pyodide/' });
  py.FS.mkdirTree('/app');
  await Promise.all(PY_FILES.map(async (n) => py.FS.writeFile(`/app/${n}.py`, await text(`py/${n}.py`))));
  await Promise.all(UNITS.map(async (n) => { units[n] = await text(`units/${n}`); }));
  py.runPython('import sys; sys.path.insert(0, "/app")');
  const api = py.pyimport('web_api');
  call = (name, ...args) => JSON.parse(api.call(name, JSON.stringify(args)));
  sample = call('sample', Date.now() / 1000);
  fill();
  refresh();
}

wire();
fill();
boot().catch((e) => { $('status').textContent = `⚠ Python: ${e.message} ↻`; });

// A file button is a label: Enter and Space open it too (WCAG 2.1.3).
for (const label of document.querySelectorAll("label.btn")) {
  label.onkeydown = (event) => {
    if (event.key !== "Enter" && event.key !== " ") return;
    event.preventDefault();
    label.control.click();
  };
}
