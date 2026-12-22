// Browser chat runs through the host. Each local session owns its conversations,
// drafts and files. Model access and configuration stay on the server.

'use strict';

/* ============================================================ state */

const S = {
  me: null,             // {id,email,plan} once authed
  openReg: false,
  openTool: -1,         // index of the expanded tool chip, -1 = none
  convs: [],
  dashboard: [],
  historyState: 'loading',
  conv: null,           // active conversation id
  loadingConv: false,
  convLoadError: '',
  posting: false,
  onThread: false,      // phone layout
  subsOpen: {},         // primary conv id -> its sub-chat drop-down is expanded (session-local)
  msgs: [],             // [{role,content,kind,ts}]
  live: false,          // a turn is running for the active conv
  stream: { text: '', reasoning: '', tools: [], status: '' },
  cursor: 0,            // events.jsonl byte offset
  poll: null,
};

const LS = {
  get(k, d) { try { const v = localStorage.getItem(k); return v === null ? d : v; } catch (e) { return d; } },
  set(k, v) { try { localStorage.setItem(k, v); } catch (e) {} },
};

/* ============================================================ dom helpers */

const $  = (sel, root) => (root || document).querySelector(sel);
const $$ = (sel, root) => Array.from((root || document).querySelectorAll(sel));
const el = (id) => document.getElementById(id);

function esc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => (
    { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
  ));
}

function fmtWhen(ts) {
  if (!ts) return '';
  const d = new Date(ts * 1000);
  const now = new Date();
  if (d.toDateString() === now.toDateString()) {
    return d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  }
  if ((now - d) / 86400000 < 7) return d.toLocaleDateString([], { weekday: 'short' });
  return d.toLocaleDateString([], { month: 'short', day: 'numeric' });
}

/** The heading a conversation belongs under in the rail. Deliberately the SAME
    three tiers fmtWhen draws above (today / inside the last week / older) so a
    row's own stamp can never contradict the heading it sits beneath; "Yesterday"
    is only that tier's first day named, because "Wed" directly under "This week"
    tells a reader nothing they could not already see. */
function convGroup(ts) {
  if (!ts) return 'Earlier';
  const d = new Date(ts * 1000);
  const now = new Date();
  if (d.toDateString() === now.toDateString()) return 'Today';
  const y = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1);
  if (d.toDateString() === y.toDateString()) return 'Yesterday';
  if ((now - d) / 86400000 < 7) return 'This week';
  return 'Earlier';
}

// Match the Desk history and order ties consistently.
function convByRecent(a, b) {
  return (b.updated || 0) - (a.updated || 0) || String(a.id || '').localeCompare(String(b.id || ''));
}

// Older local servers mixed copies into convs. Browser-created web-date-time
// conversations remain writable, including their sub-chats.
function dashboardId(id) {
  return /^web-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}(?:__s[1-5])*$/i.test(id);
}
function chatConvs(list) {
  return (list || []).filter(c => !String(c.id || '').startsWith('scheduled_') && !dashboardId(c.id) && !c.read_only);
}

function toast(title, body, cls) {
  const host = el('toasts');
  if (!host) return;
  const n = document.createElement('div');
  n.className = 'toast ' + (cls || '');
  n.innerHTML = '<b>' + esc(title) + '</b>' + (body ? '<span>' + esc(body) + '</span>' : '');
  host.appendChild(n);
  setTimeout(() => { if (n.parentNode) n.parentNode.removeChild(n); }, 5000);
  // The desk caps the visible stack at 4 (main.zig:7443); match it.
  while (host.children.length > 4) host.removeChild(host.firstChild);
}

/* ============================================================ api */

async function req(path, opts, ms) {
  const account = S.me;
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), ms || 15000);
  try {
    const request = { credentials: 'same-origin', signal: ctl.signal, ...opts };
    // A tab can resume with another login's browser cookie before its first
    // focus event. Bind local requests to the workspace the user actually saw.
    const expected = account?.id ?? (path === '/api/v1/auth/logout' ? retryLogoutId : null);
    if (expected != null && (path.startsWith('/api/v1/') || path.startsWith(location.origin + '/api/v1/'))) {
      request.headers = { ...request.headers, 'X-Garrett-Workspace': String(expected) };
    }
    const response = await fetch(path, request);
    if (account && S.me !== account) throw new DOMException('Workspace closed', 'AbortError');
    // A refused login has no session to expire. A delayed reply from a previous
    // session must not sign the user out after they have already signed back in.
    if (response.status === 401 && account && S.me === account && !signingOut) {
      onSignedOut('expired');
    } else if (response.status === 409 && response.headers.get('X-Garrett-Workspace-Changed') && !signingOut) {
      onSignedOut('changed');
    }
    return response;
  } finally {
    clearTimeout(timer);
  }
}

async function jget(path, ms) {
  const r = await req(path, null, ms);
  const j = await r.json().catch(() => ({}));
  if (!r.ok) { const e = new Error(j.err || ('HTTP ' + r.status)); e.status = r.status; throw e; }
  return j;
}

async function jpost(path, body, ms) {
  const r = await req(path, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body || {}),
  }, ms);
  const j = await r.json().catch(() => ({}));
  if (!r.ok) { const e = new Error(j.err || ('HTTP ' + r.status)); e.status = r.status; e.body = j; throw e; }
  return j;
}

async function jdel(path) {
  const r = await req(path, { method: 'DELETE' });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) { const e = new Error(j.err || ('HTTP ' + r.status)); e.status = r.status; throw e; }
  return j;
}

const api = {
  me:       ()      => jget('/api/v1/auth/me'),
  login:    (e, p)  => jpost('/api/v1/auth/login', { email: e, password: p }),
  register: (e, p)  => jpost('/api/v1/auth/register', { email: e, password: p }),
  logout:   ()      => jpost('/api/v1/auth/logout', {}),
  themes:   ()      => jget('/api/v1/themes'),
  convs:    ()      => jget('/api/v1/chat/convs'),
  conv:     (id)    => jget('/api/v1/chat/convs/' + encodeURIComponent(id)),
  convDel:  (id)    => jdel('/api/v1/chat/convs/' + encodeURIComponent(id)),
  send:     (id, b) => jpost('/api/v1/chat/convs/' + encodeURIComponent(id) + '/messages', b, 30000),
  control:  (id, b) => jpost('/api/v1/chat/convs/' + encodeURIComponent(id) + '/control', b),
  convFiles:(id)    => jget('/api/v1/chat/convs/' + encodeURIComponent(id) + '/files'),
};

/* ============================================================ theme
   The server supplies the desk's pair before the first screen is rendered.
   The public catalog also contains legacy palettes and workspace themes. */

const STARTUP_THEMES = typeof GARRETT_STARTUP_THEMES === 'undefined' ? [] : GARRETT_STARTUP_THEMES;
let THEMES = STARTUP_THEMES;
let selectedThemeId = LS.get('veil.themeId', '');

// The 16 base palette custom properties, keyed as the endpoint returns them.
// '_' → '-' turns each key into its CSS var (bg_dark → --bg-dark).
const THEME_KEYS = ['bg', 'bg_dark', 'bg_hl', 'bg_sel', 'fg', 'fg_dim', 'comment',
  'border', 'blue', 'cyan', 'green', 'magenta', 'orange', 'red', 'yellow', 'teal'];

function currentTheme() { return document.documentElement.getAttribute('data-theme') || 'light'; }

/** The fetched theme currently selected, or null before the fetch / on a miss. */
function activeThemeObj() {
  return THEMES.find((x) => x.id === selectedThemeId) || null;
}

function setTheme(t) {
  document.documentElement.setAttribute('data-theme', t);
  LS.set('veil.theme', t);
  $$('meta[name=theme-color]').forEach((m) => m.remove());
  const meta = document.createElement('meta');
  meta.name = 'theme-color';
  // Prefer the active theme's own chrome colour; fall back to the built-in pair
  // so this still does the right thing before the fetch or when it failed.
  const active = activeThemeObj();
  meta.content = (active && active.colors && active.colors.bg_dark)
    ? active.colors.bg_dark
    : (t === 'dark' ? '#080808' : '#f7f7f7');
  document.head.appendChild(meta);
  const b = el('themeBtn');
  if (b) {
    b.innerHTML = themeButton();
    b.title = themeTitle();
    b.setAttribute('aria-label', b.title);
  }
  // digital-storm.js is the site's file: it reads the mode here and listens for this event.
  document.documentElement.setAttribute('data-color-mode', t);
  rain();
  document.dispatchEvent(new CustomEvent('garrett:color-mode', { detail: { mode: t } }));
}

/** The site's 3D rain, behind the sign-in screen only and only in Agent Garrett's own themes. */
function rain() {
  let storm = el('digital-storm');
  const on = !!el('authForm') && /^garrett-/.test(selectedThemeId || '');
  if (on && !storm) {
    storm = document.createElement('div');
    storm.id = 'digital-storm';
    storm.setAttribute('aria-hidden', 'true');
    storm.innerHTML = '<canvas id="storm-canvas"></canvas><div class="storm-reading-shade"></div>';
    document.body.append(storm);
    import('/digital-storm.js').catch(() => {});
  }
  if (!storm || storm.hidden === !on) return;
  storm.hidden = !on;
  document.dispatchEvent(new CustomEvent('garrett:storm'));
}

/** Paint a fetched theme: its 16 palette vars inline (they override the CSS
    base), the mono-ui flag, and data-theme so color-scheme, the derived aliases
    and any remaining [data-theme=dark] rules still resolve. Persists the id. */
function applyTheme(t) {
  if (!t || !t.colors) return;
  const root = document.documentElement;
  THEME_KEYS.forEach((k) => {
    const v = t.colors[k];
    if (typeof v === 'string' && v) root.style.setProperty('--' + k.replace(/_/g, '-'), v);
  });
  // mono_ui: render the whole UI in the mono face, not just code. The CSS rule
  // `.mono-ui { --font-ui: var(--font-mono) }` does the work; we only toggle it.
  root.classList.toggle('mono-ui', !!t.mono_ui);
  // the theme's id, for the few rules one theme has beyond its palette (styles.css: Matrix)
  root.setAttribute('data-theme-id', t.id || '');
  LS.set('veil.themeId', t.id || '');
  selectedThemeId = t.id;
  setTheme(t.dark ? 'dark' : 'light');
}

/** Match the desktop's initThemes and legacy ID migration. A saved custom
    choice must survive until its workspace entry arrives. */
function applySavedTheme(starting = false) {
  if (!THEMES.length) return;
  const id = selectedThemeId;
  const old = ['light', 'dark', 'matrix'].includes(id);
  if (starting && id && !old && !activeThemeObj()) return;
  const dark = id ? (id === 'dark' || id === 'matrix' || id === 'garrett-dark') : LS.get('veil.theme', '') === 'dark';
  const t = activeThemeObj() || THEMES.find(x => x.id === (dark ? 'garrett-dark' : 'garrett-light'))
    || THEMES.find(x => x.builtin && !!x.dark === dark) || THEMES[0];
  if (t) applyTheme(t);
}

/** Advance to the next theme in the fetched list, wrapping. Before the fetch (or
    if it failed) there is nothing to cycle, so fall back to the light/dark flip. */
function cycleTheme() {
  if (!THEMES.length) { setTheme(currentTheme() === 'dark' ? 'light' : 'dark'); return null; }
  const i = THEMES.findIndex((x) => x.id === selectedThemeId);
  const next = THEMES[(i + 1) % THEMES.length];   // i === -1 → 0; last → 0
  applyTheme(next);
  return next;
}

const MOON = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M20.5 13.2A8.6 8.6 0 0 1 10.8 3.5 8.7 8.7 0 1 0 20.5 13.2Z"/></svg>';
const SUN = '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5"/></svg>';

/** The mode a press switches to when it only flips Light and Dark, or '' when workspace themes are in the cycle. */
function otherMode() {
  const i = THEMES.findIndex((x) => x.id === selectedThemeId);
  const next = i < 0 ? '' : THEMES[(i + 1) % THEMES.length].id;
  if (selectedThemeId === 'garrett-light' && next === 'garrett-dark') return 'dark';
  if (selectedThemeId === 'garrett-dark' && next === 'garrett-light') return 'light';
  return '';
}

/** The site's button: an icon and the mode it switches to. With workspace themes it names the current one. */
function themeButton() {
  const next = otherMode();
  return next ? (next === 'dark' ? MOON + 'Dark' : SUN + 'Light') : esc(currentThemeLabel());
}

function currentThemeLabel() {
  const theme = activeThemeObj();
  if (theme?.id === 'garrett-light') return 'Light';
  if (theme?.id === 'garrett-dark') return 'Dark';
  return theme?.name || theme?.id || (currentTheme() === 'dark' ? 'Dark' : 'Light');
}

function themeTitle() {
  const next = otherMode();
  return next ? 'Switch to ' + next + ' mode' : 'Change theme (currently ' + currentThemeLabel() + ')';
}

async function loadThemes() {
  applySavedTheme(true);
  try {
    const j = await api.themes();
    if (!Array.isArray(j?.themes) || !j.themes.length) return;
    // Older servers still return Light, Tokyo Night and Matrix first.
    const pair = ['garrett-dark', 'garrett-light'].map(id =>
      j.themes.find(t => t.id === id) || STARTUP_THEMES.find(t => t.id === id));
    THEMES = pair.every(Boolean) ? pair.concat(j.themes.filter(t => !t.builtin && !pair.includes(t))) : j.themes;
    applySavedTheme();
  } catch (_) { /* Keep the bundled pair if the catalog is unavailable. */ }
}

/* ============================================================ boot */

async function boot() {
  const check = ++sessionCheck;
  if ('serviceWorker' in navigator && window.isSecureContext) {
    navigator.serviceWorker.register('/sw.js', { scope: '/' }).catch(() => {});
  }
  loadThemes();   // public endpoint; paints the saved/custom palette once it lands
  // /auth/me never 401s: it answers {authed:false, open_registration} when
  // signed out and {authed:true, email, admin, plan, id, entitlements, …}
  // when signed in (auth_api.zig:55-59). There is no `user` wrapper.
  try {
    const me = await api.me();
    if (check !== sessionCheck) return;
    S.openReg = !!me.open_registration;
    if (me.authed) return enterApp(me);
  } catch (e) { /* the server is not up yet */ }
  if (check === sessionCheck) renderAuth();
}

// Drafts survive an expired session only in this page's memory, until the
// next successful login. A deliberate sign-out always discards them.
let expiredSession = null;
let signingOut = false;
let retryLogoutId = null;
let sessionCheck = 0;

// Only signal an event. No identity, cookie, form value or draft travels
// between tabs. The server remains the source of the current account.
const sessionChannel = (() => {
  try { return new BroadcastChannel('garrett.session'); } catch (_) { return null; }
})();
function announceSession(event) {
  if (sessionChannel) sessionChannel.postMessage(event);
  else LS.set('garrett.sessionNotice', event + ':' + Date.now());
}
function otherSession(event) {
  if (signingOut) return;
  // The cookie can change while the first page load, a sign-in or a resume
  // is waiting for /auth/me. Invalidate that response before it can paint.
  const form = el('authForm');
  const opening = !S.me && (!form || form.dataset.signingIn || el('auResume')?.disabled);
  if (event === 'login') {
    if (opening) renderAuth();
    checkSession();
  }
  if (event === 'logout' || event === 'unconfirmed') {
    if (S.me || opening || expiredSession || el('auResume') || el('auRetryOut')) {
      onSignedOut(event === 'logout' ? 'anotherTab' : 'unconfirmed');
    }
  }
}
if (sessionChannel) sessionChannel.onmessage = e => otherSession(e.data);
else window.addEventListener('storage', e => {
  if (e.key === 'garrett.sessionNotice' && e.newValue) otherSession(e.newValue.split(':')[0]);
});

async function signOut() {
  const account = S.me;
  const actions = [el('outBtn'), el('auRetryOut'), el('auLogin'), el('auReg')].filter(Boolean);
  if (signingOut || actions.some(b => b.disabled)) return;
  signingOut = true;
  actions.forEach(b => { b.disabled = true; });
  let reason = 'logout';
  try {
    await api.logout();
  } catch (e) {
    reason = e.status === 409 ? 'changed' : 'unconfirmed';
  } finally {
    signingOut = false;
  }
  if (account === S.me) {
    onSignedOut(reason);
    if (reason !== 'changed') announceSession(reason);
  }
}

function onSignedOut(reason) {
  el('dashboardDialog')?.close();
  sessionCheck++;
  retryLogoutId = reason === 'unconfirmed' ? (S.me?.id ?? expiredSession?.account.id ?? retryLogoutId) : null;
  expiredSession = reason === 'expired' && S.me?.id != null && S.me.email
    ? { account: S.me, conv: S.conv, onThread: S.onThread, drafts: new Map(chatDrafts) }
    : null;
  stopPoll();
  pausedChats.clear();
  el('transcript')?.follow.dispose();
  el('chatRoot')?.layoutObserver?.disconnect();
  chatViewEpoch++;
  chatDrafts.clear();
  el('toasts')?.replaceChildren();
  S.me = null;
  S.subsOpen = {};
  S.conv = null;
  S.loadingConv = false;
  S.convLoadError = '';
  S.posting = false;
  S.onThread = false;
  S.live = false;
  S.msgs = [];
  resetStream();
  S.convs = [];
  S.dashboard = [];
  S.historyState = 'loading';
  if (reason === 'expired') {
    renderAuth('Your session expired. Sign in again with the same account in this tab to recover unsent chat drafts.', 'err');
  } else if (reason === 'unconfirmed' && retryLogoutId == null) {
    renderAuth('Another tab could not confirm sign-out. Reconnect and retry there before leaving.', 'err');
  } else if (reason === 'unconfirmed') {
    renderAuth('Sign-out could not be confirmed. Your session may still be active. Reconnect and retry before leaving.', 'err', true);
  } else if (reason === 'anotherTab') {
    renderAuth('Signed out in another tab.', 'ok');
  } else if (reason === 'changed') {
    renderAuth();
    offerWorkspace();
  } else renderAuth();
}

/* ============================================================ auth screen */

// The title bar owns the one shared mask. A separate inline SVG before
// #app would add an empty line above the full-height phone viewport.
function garrettMark(size = 18, titleBar = false) {
  return `<svg width="${size}" height="${size}" aria-hidden="true" focusable="false">
    ${titleBar ? '<defs><mask id="garrett-mark" maskContentUnits="objectBoundingBox"><image href="/garrett-mark.png" width="1" height="1"/></mask></defs>' : ''}
    <rect width="100%" height="100%" fill="currentColor" mask="url(#garrett-mark)"/>
  </svg>`;
}

function showRegistration(open) {
  S.openReg = open;
  const actions = el('auActions');
  if (!actions) return;
  const current = el('auReg');
  if (open && !current) {
    const reg = document.createElement('button');
    reg.id = 'auReg';
    reg.className = 'btn';
    reg.type = 'button';
    reg.textContent = 'Register';
    reg.addEventListener('click', () => doAuth('register'));
    actions.appendChild(reg);
  } else if (!open && current) current.remove();
}

function offerWorkspace() {
  if (el('auResume')) return;
  authMsg('Another tab is signed in. Open the current workspace or sign in here to switch accounts across tabs.', 'ok');
  const resume = document.createElement('button');
  resume.type = 'button';
  resume.className = 'btn';
  resume.id = 'auResume';
  resume.textContent = 'Open current workspace';
  resume.setAttribute('aria-describedby', 'auMsg');
  resume.addEventListener('click', () => checkSession(true));
  el('auMsg').after(resume);
}

// Recheck on return from Desk and after a suspended page wakes up. A late
// response must not replace a newer login or wipe a partially filled form.
async function checkSession(resume = false) {
  const account = S.me;
  const form = el('authForm');
  if (signingOut || (!account && (!form || el('auLogin').disabled))) return;
  const button = el('auResume');
  if (button?.disabled) return;
  const check = ++sessionCheck;
  if (resume && button) button.disabled = true;
  try {
    const me = await api.me();
    if (check !== sessionCheck || signingOut || S.me !== account) return;
    if (typeof me.authed !== 'boolean' || (me.authed && (me.id == null || !me.email))) throw new Error('Incomplete session');
    if (account) {
      if (!me.authed) onSignedOut('expired');
      else if (me.id !== account.id || me.email !== account.email) onSignedOut('changed');
      return;
    }
    if (!form.isConnected || el('auLogin').disabled) return;
    if (!me.authed) {
      if (button || el('auRetryOut')) onSignedOut('anotherTab');
      showRegistration(!!me.open_registration);
    } else if (resume) enterApp(me, true);
    else if (el('auRetryOut')) {
      if (retryLogoutId !== me.id) onSignedOut('changed');
    } else offerWorkspace();
  } catch (_) {
    if (resume && form?.isConnected && check === sessionCheck) authMsg('Could not open the workspace. Check your connection and try again.');
  } finally {
    if (resume && button) {
      button.disabled = false;
      if (button.isConnected && document.activeElement === document.body) button.focus();
    }
  }
}
window.addEventListener('focus', () => checkSession());
window.addEventListener('pageshow', e => { if (e.persisted) checkSession(); });

function renderAuth(msg, msgCls, retryOut = false) {
  el('app').innerHTML = `
    <header class="topbar">
      <div class="brand">${garrettMark(18, true)} Garrett</div>
      <button type="button" class="btn btn-ghost btn-sm" id="themeBtn" title="${esc(themeTitle())}" aria-label="${esc(themeTitle())}">${themeButton()}</button>
    </header>
    <main class="scroller auth-wrap">
      <div class="auth-content">
      <div class="auth-brand row field" role="heading" aria-level="1" aria-label="Sign in to Agent Garrett">${garrettMark(44)} Agent Garrett</div>
      <form id="authForm" autocomplete="on" aria-label="Local sign-in">
        <div class="field">
          <label class="row" for="auEmail">Email</label>
          <input id="auEmail" name="email" type="email" autocomplete="username"
                 required autocapitalize="none" spellcheck="false">
        </div>
        <div class="field">
          <label class="row" for="auPass">Password</label>
          <input id="auPass" name="password" type="password" autocomplete="current-password" required>
        </div>

        <div class="row" id="auActions">
          <button class="btn btn-solid" type="submit" id="auLogin">Sign in</button>
        </div>
        <div id="auMsg" class="auth-msg ${msg ? (msgCls || 'ok') : 'hide'}" role="status" aria-atomic="true">${esc(msg || '')}</div>
        ${retryOut ? '<button type="button" class="btn" id="auRetryOut" aria-describedby="auMsg">Retry sign out</button>' : ''}
      </form>
      </div>
    </main>`;

  rain();
  el('themeBtn').addEventListener('click', cycleTheme);
  el('authForm').addEventListener('submit', (ev) => { ev.preventDefault(); doAuth('login'); });
  showRegistration(S.openReg);
  const retry = el('auRetryOut');
  if (retry) {
    retry.addEventListener('click', signOut);
    retry.focus();
  } else {
    if (msg) el('auEmail').setAttribute('aria-describedby', 'auMsg');
    el('auEmail').focus();
  }
}

function authMsg(text, cls) {
  const m = el('auMsg');
  if (!m) return;
  m.textContent = text;
  m.className = 'auth-msg ' + (cls || 'err');
  // With larger text the last line can fall below the phone viewport.
  m.scrollIntoView({ block: 'nearest' });
}

async function doAuth(mode) {
  const form = el('authForm');
  if (el('auLogin').disabled || !form.reportValidity()) return;
  sessionCheck++;
  const address = el('auEmail'), secret = el('auPass');
  const email = address.value.trim(), pass = secret.value;
  const actions = form.querySelectorAll('button');
  actions.forEach(b => { b.disabled = true; });
  address.readOnly = secret.readOnly = true;
  authMsg(mode === 'login' ? 'Signing in…' : 'Creating your account…', 'ok');
  try {
    if (mode === 'register') {
      await api.register(email, pass);
      if (!form.isConnected) return;
      authMsg('Account created. Sign in to continue.', 'ok');
    } else {
      form.dataset.signingIn = 'true';
      await api.login(email, pass);
      if (!form.isConnected) return;
      // /auth/me answers {authed, email, admin, plan, id, …} — there is no
      // `user` wrapper. Reading one gave enterApp(undefined) and a login that
      // failed with "Cannot read properties of undefined" AFTER the cookie was
      // already set, so the session existed but the app never opened.
      const me = await api.me();
      if (!form.isConnected) return;
      if (!me.authed) return authMsg('Could not keep you signed in. Allow cookies for this console and try again.');
      if (me.email !== email) return onSignedOut('changed');
      announceSession('login');
      return enterApp(me, true);
    }
  } catch (e) {
    if (!form.isConnected) return;
    if (mode === 'login' && e.status === 401) {
      authMsg('Check your email and password and try again.');
      secret.value = '';
      secret.setAttribute('aria-describedby', 'auMsg');
      secret.focus();
    } else if (mode === 'register' && e.status === 403) {
      showRegistration(false);
      authMsg('Registration closed. Ask the administrator for a login.');
      address.focus();
    } else if (e.status === 429) {
      authMsg('Too many attempts. Wait a moment before trying again.');
    } else if (!e.status) {
      authMsg('Could not reach the local console. Check your connection and try again.');
    } else authMsg(e.message || 'Please try again.');
  } finally {
    delete form.dataset.signingIn;
    actions.forEach(b => { b.disabled = false; });
    address.readOnly = secret.readOnly = false;
    if (form.isConnected && document.activeElement === document.body) el('auLogin').focus();
  }
}

/* ============================================================ shell */

function enterApp(user, fromLogin = false) {
  // Defensive: every caller has already checked `authed`, but a shape surprise
  // here used to throw INSIDE the click handler and leave the user staring at a
  // login form that had, in fact, just logged them in.
  if (!user || typeof user !== 'object') {
    renderAuth('The server sent an unexpected sign-in response.', 'err');
    return;
  }
  const previous = expiredSession;
  sessionCheck++;
  retryLogoutId = null;
  S.openReg = !!user.open_registration;
  expiredSession = null;
  S.onThread = true;
  if (previous && previous.account.id === user.id && previous.account.email === user.email) {
    for (const [id, draft] of previous.drafts) chatDrafts.set(id, draft);
    S.conv = previous.conv;
    S.onThread = previous.onThread;
  }
  S.me = user;
  el('app').innerHTML = `
    <header class="topbar">
      <div class="brand">${garrettMark(18, true)} Garrett <small>${esc(user.email || '')}</small></div>
      <button type="button" class="btn btn-ghost btn-sm" id="themeBtn" title="${esc(themeTitle())}" aria-label="${esc(themeTitle())}">${themeButton()}</button>
      <button class="icon-btn" id="outBtn" title="Sign out" aria-label="Sign out">
        <svg viewBox="0 0 24 24"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4M16 17l5-5-5-5M21 12H9"/></svg>
      </button>
    </header>
    <main class="view" id="view"></main>`;
  rain();
  el('themeBtn').addEventListener('click', cycleTheme);
  el('outBtn').addEventListener('click', signOut);
  renderChat(el('view'));
  if (fromLogin && matchMedia('(pointer: fine)').matches) el('input').focus({ preventScroll: true });
}

/* ============================================================ chat */

/** Conversation ids must satisfy safeSeg: 1-64 bytes of [A-Za-z0-9_-]
    (service.zig:47-55). There is no create route — the directory springs into
    existence on the first postMessage — so the client mints the id. */
function newConvId() {
  const d = new Date();
  const p = (n) => String(n).padStart(2, '0');
  return 'web-' + d.getFullYear() + p(d.getMonth() + 1) + p(d.getDate())
       + '-' + p(d.getHours()) + p(d.getMinutes()) + p(d.getSeconds())
       + '-' + Math.random().toString(36).slice(2, 6);
}

function renderChat(host) {
  host.innerHTML = `
    <div class="chat${S.onThread ? ' on-thread' : ''}" id="chatRoot">
      <aside class="chat-list" aria-label="Conversations">
        <div class="chat-list-head">
          <button class="btn btn-solid btn-sm grow" id="newConv">+ New chat</button>
          <button class="icon-btn rail-toggle" id="railToggle" title="Collapse the list" aria-label="Collapse the conversation list">
            <svg viewBox="0 0 24 24"><path d="M15 18l-6-6 6-6"/></svg>
          </button>
        </div>
        <div class="view" id="chatHistory">
          <div class="scroller" id="convScroll"><div class="empty">Loading chats…</div></div>
        </div>
      </aside>

      <div class="rail-grip" id="railGrip" role="separator" aria-orientation="vertical"
           aria-label="Resize the conversation list" tabindex="0"></div>

      <section class="chat-main workspace" aria-label="Chat">
        <div class="workspace-heading">
          <button class="icon-btn rail-restore hide" id="railRestore" title="Show the conversation list" aria-label="Show the conversation list">
            <svg viewBox="0 0 24 24"><path d="M9 18l6-6-6-6"/></svg>
          </button>
          <button class="icon-btn chat-back" id="backBtn" aria-label="Back to conversations">
            <svg viewBox="0 0 24 24"><path d="M15 18l-6-6 6-6"/></svg>
          </button>
          <div class="workspace-title" id="convTitle">New chat</div>
          <button class="icon-btn" id="delConv" title="Delete conversation" aria-label="Delete conversation" disabled>
            <svg viewBox="0 0 24 24"><path d="M3 6h18M8 6V4h8v2M19 6l-1 14H6L5 6M10 11v6M14 11v6"/></svg>
          </button>
        </div>
        <div class="chat-list-head field-row hide" id="chatViews" role="group" aria-label="Chat views">
          <button class="btn btn-sm" id="threadBtn" aria-controls="transcript" aria-pressed="true">Chat</button>
          <button class="btn btn-sm btn-ghost" id="filesBtn" title="Files built in this chat" aria-controls="filesPane" aria-pressed="false" aria-expanded="false" disabled>Files</button>
          <div class="field-row hide" id="chatFamily" role="group" aria-label="Related chats"></div>
          <button class="btn btn-sm btn-ghost hide" id="addBranch" title="Start a sub-chat with shared files and its own messages">+ Sub-chat</button>
        </div>

        <div class="scroller transcript workspace-transcript" id="transcript" role="region" aria-label="Conversation messages" tabindex="0"></div>
        <div class="view hide" id="filesPane" role="region" aria-label="Conversation files" tabindex="-1"></div>

        <div class="workspace-composer" id="composer">
          <button class="workspace-latest" id="jumpLatest" aria-label="Jump to latest message" hidden>↓ Latest</button>
          <div class="workspace-panel">
            <div class="composer-chips hide" id="chips"></div>
            <textarea id="input" rows="1" aria-label="Message" placeholder="Message Agent Garrett…"></textarea>
            <div class="workspace-controls">
              <button class="icon-btn" id="attachBtn" title="Attach an image" aria-label="Attach an image">
                ${VeilWorkspace.attachIcon}
              </button>
              <input type="file" id="fileInput" accept="image/*" hidden>
              <span class="workspace-spacer"></span>
              <button class="btn btn-solid" id="sendBtn">Send</button>
              <button class="btn btn-steer hide" id="steerBtn" title="Send an instruction to the running turn">Post</button>
              <button class="btn btn-danger hide" id="stopBtn">Stop</button>
            </div>
          </div>
          <div class="workspace-meta">
            <span id="turnStatus" role="status"></span>
            <span id="charCount"></span>
          </div>
        </div>
      </section>
    </div>`;

  const transcript = el('transcript');
  transcript.follow = VeilWorkspace.followTranscript(transcript, el('jumpLatest'));
  el('threadBtn').addEventListener('click', () => closeFiles());
  el('addBranch').addEventListener('click', () => startSubChat(branchOf(S.conv)?.parent || S.conv));
  el('newConv').addEventListener('click', () => {
    openConv(newConvId(), true, true);
    if (matchMedia('(pointer: fine)').matches) el('input').focus({ preventScroll: true });
  });
  el('backBtn').addEventListener('click', () => {
    showThread(false);
    ($('#convScroll .conv-row.active') || el('newConv')).focus();
  });
  el('delConv').addEventListener('click', deleteActiveConv);
  el('filesBtn').addEventListener('click', toggleFiles);
  el('filesPane').addEventListener('keydown', e => {
    if (e.key !== 'Escape') return;
    e.preventDefault();
    const back = el('filesBack');
    if (back) back.click();
    else closeFiles(true);
  });
  el('railToggle').addEventListener('click', toggleRail);
  el('railRestore').addEventListener('click', toggleRail);
  const input = el('input');
  const root = el('chatRoot');
  root.layoutObserver = new ResizeObserver(() => {
    if (!root.isConnected) return;
    fitFileList();
    if (input.clientWidth) VeilWorkspace.growPrompt(input);
    transcript.follow.afterPaint();
  });
  root.layoutObserver.observe(root.querySelector('.chat-main'));
  wireRailGrip();
  setRailCollapsed(LS.get('veil.railCollapsed', '0') === '1');
  el('sendBtn').addEventListener('click', () => sendTurn());
  el('steerBtn').addEventListener('click', () => steerTurn());
  el('stopBtn').addEventListener('click', stopTurn);
  el('attachBtn').addEventListener('click', () => el('fileInput').click());
  el('fileInput').addEventListener('change', (e) => { if (e.target.files[0]) attachImage(e.target.files[0]); });

  input.addEventListener('input', () => {
    const draft = draftFor(S.conv);
    draft.text = input.value;
    saveChatDraft(S.conv, draft);
    VeilWorkspace.growPrompt(input);
    updateCharCount();
    transcript.follow.afterPaint();
  });
  input.addEventListener('keydown', (e) => {
    // Enter sends on a real keyboard. On touch it must insert a newline, or the
    // on-screen return key becomes send-and-lose-your-draft.
    if (VeilWorkspace.shouldSend(e)) {
      e.preventDefault();
      // MID-TURN, Enter steers instead of starting a turn. Posting to /messages
      // while a turn runs can only 409 (service.zig refuses a second turn for the
      // same conversation), so the old routing spent the user's line on a request
      // that was guaranteed to fail — which is what "I can't steer the chat" was.
      if (S.live) steerTurn();
      else sendTurn();
    }
  });
  input.addEventListener('paste', (e) => {
    const items = (e.clipboardData && e.clipboardData.items) || [];
    for (const it of items) {
      if (it.type && it.type.indexOf('image/') === 0) {
        const f = it.getAsFile();
        if (f) { e.preventDefault(); attachImage(f); return; }
      }
    }
  });

  const drop = el('composer');
  drop.addEventListener('dragover', (e) => {
    if (!e.dataTransfer.types.includes('Files')) return;
    e.preventDefault();
    drop.classList.add('drag');
  });
  drop.addEventListener('dragleave', (e) => { if (!drop.contains(e.relatedTarget)) drop.classList.remove('drag'); });
  drop.addEventListener('drop', (e) => {
    e.preventDefault();
    drop.classList.remove('drag');
    const f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
    if (f && f.type.indexOf('image/') === 0) attachImage(f);
  });

  if (S.conv) openConv(S.conv, false);
  else {
    loadChatDraft();
    syncConvHeading();
    drawTranscript();
  }
  refreshConvs();
}

function showThread(open) {
  S.onThread = open;
  el('chatRoot')?.classList.toggle('on-thread', open);
  if (open) {
    const input = el('input');
    if (input) VeilWorkspace.growPrompt(input);
    el('transcript')?.follow.afterPaint();
  }
}

function setChatControl(id, active) {
  const button = el(id);
  button.setAttribute('aria-pressed', String(active));
  button.classList.toggle('btn-ghost', !active);
}

function updateCharCount() {
  const input = el('input');
  const c = el('charCount');
  if (!input || !c) return;
  const n = input.value.length;
  c.textContent = n ? String(n) : '';
  const hasText = !!input.value.trim();
  el('sendBtn').disabled = S.loadingConv || !!S.convLoadError || !hasText;
  el('steerBtn').disabled = S.posting || !!S.poll?.stop || !hasText;
  el('stopBtn').disabled = S.posting || !!S.poll?.stop;
}

const chatDrafts = new Map();
let chatViewEpoch = 0;
// A reply and its event offset must travel together. Keep enough slots for
// Main and all five sub-chats, without polling them in the background.
const pausedChats = new Map();
const pausedChatLimit = 6;

function draftFor(id) {
  return chatDrafts.get(id) || { text: '', attach: null };
}
function saveChatDraft(id, draft) {
  if (draft.text || draft.attach) chatDrafts.set(id, draft);
  else chatDrafts.delete(id);
}
function loadChatDraft() {
  const input = el('input');
  if (!input) return;
  input.value = draftFor(S.conv).text;
  VeilWorkspace.growPrompt(input);
  drawAttachment();
  updateCharCount();
}
function attachImage(file) {
  const id = S.conv, account = S.me;
  const rd = new FileReader();
  rd.onload = () => {
    if (account !== S.me) return;
    const url = String(rd.result);
    const draft = draftFor(id);
    draft.attach = { b64: url.slice(url.indexOf(',') + 1), name: file.name || 'image', url };
    saveChatDraft(id, draft);
    if (S.conv === id) drawAttachment();
  };
  rd.onerror = () => toast('Could not read image', file.name, 'err');
  rd.readAsDataURL(file);
}

function clearAttach() {
  const draft = draftFor(S.conv);
  draft.attach = null;
  saveChatDraft(S.conv, draft);
  if (el('fileInput')) el('fileInput').value = '';
  drawAttachment();
}

function drawAttachment() {
  const chips = el('chips');
  if (!chips) return;
  const attachment = draftFor(S.conv).attach;
  chips.classList.toggle('hide', !attachment);
  chips.innerHTML = attachment ? `<div class="chip">
    <img src="${esc(attachment.url)}" alt="">
    <span class="ellip">${esc(attachment.name)}</span>
    <button class="chip-x" id="chipX" aria-label="Remove attachment">&times;</button>
  </div>` : '';
  el('chipX')?.addEventListener('click', clearAttach);
  el('transcript').follow.afterPaint();
}

let historyRequest = 0;
async function refreshConvs() {
  const account = S.me;
  const request = ++historyRequest;
  if (S.historyState === 'failed') {
    S.historyState = 'retrying';
    drawConvRail();
  }
  try {
    const j = await api.convs();
    if (S.me !== account || request !== historyRequest) return;
    if (!Array.isArray(j.convs)) throw new Error('Missing chat list');
    S.convs = chatConvs(j.convs).sort(convByRecent);
    const copies = Array.isArray(j.dashboard) ? j.dashboard : j.convs;
    S.dashboard = copies.filter(c => dashboardId(c.id)).sort(convByRecent);
    S.historyState = 'ready';
  } catch (e) {
    if (S.me !== account || request !== historyRequest) return;
    S.historyState = 'failed';
  }
  syncConvHeading();
  drawConvRail();
}

/* SUB-CHAT id convention (twin of the desk/server "<primary>__sN", N 1..5): the id IS the metadata.
   Sub-chats render as an inner drop-down under their primary row — one rail entry per line of work. */
const BRANCH_RE = /^(.+)__s([1-5])$/;
function branchOf(id) { const m = BRANCH_RE.exec(id || ''); return m ? { parent: m[1], n: +m[2] } : null; }

// Unsent sub-chats keep their slots when the user returns to Main.
function familyOf(parent) {
  const ids = new Set([...S.convs.map(c => c.id), ...chatDrafts.keys(), ...pausedChats.keys(), S.conv]);
  return Array.from({ length: 5 }, (_, i) => parent + '__s' + (i + 1)).filter(id => ids.has(id));
}

function startSubChat(parent) {
  if (!parent || parent.length > 60 || branchOf(parent)) return;
  const taken = familyOf(parent);
  for (let n = 1; n <= 5; n++) {
    const id = parent + '__s' + n;
    if (taken.includes(id)) continue;
    S.subsOpen[parent] = true;
    openConv(id, true, true);
    el('input').focus();
    return;
  }
  toast('Five sub-chats already open', 'Select an existing sub-chat to continue.', 'warn');
}

function syncChatFamily(hasHistory) {
  const host = el('chatFamily');
  const parent = branchOf(S.conv)?.parent || S.conv;
  const primary = parent && S.convs.some(c => c.id === parent);
  const children = primary ? familyOf(parent) : [];
  const allow = primary && parent.length <= 60 && hasHistory && children.length < 5;
  el('addBranch').classList.toggle('hide', !allow);
  host.classList.toggle('hide', !children.length);
  const ids = children.length ? [parent, ...children] : [];
  const html = ids.map(id => {
    const part = branchOf(id);
    const name = part ? 's' + part.n : 'Main';
    const title = S.convs.find(c => c.id === id)?.title || 'New sub-chat';
    return `<button class="btn btn-sm${id === S.conv ? '' : ' btn-ghost'}" aria-pressed="${id === S.conv}"
      title="${esc(title)}" aria-label="${name} — ${esc(title)}" data-family="${esc(id)}">${name}</button>`;
  }).join('');
  if (html === host._familyHtml) return;
  const focus = document.activeElement?.dataset.family;
  host._familyHtml = html;
  host.innerHTML = html;
  $$('[data-family]', host).forEach(b => {
    if (focus === b.dataset.family) b.focus({ preventScroll: true });
    b.addEventListener('click', () => {
      const id = b.dataset.family;
      if (id !== S.conv) openConv(id, true, !pausedChats.has(id) && !S.convs.some(c => c.id === id));
    });
  });
}

function messageCount(count) {
  return count === 1 ? '1 message' : (Number(count) || 0) + ' messages';
}

// A local snapshot has no composer, family, live event poll or cloud actions.
// Keep S.conv, its unsent draft and any streaming reply intact underneath.
async function previewDashboard(id) {
  const row = S.dashboard.find(c => c.id === id);
  if (!row || el('dashboardDialog')) return;
  const account = S.me;
  const dialog = document.createElement('dialog');
  dialog.id = 'dashboardDialog';
  dialog.setAttribute('aria-labelledby', 'dashboardTitle');
  dialog.innerHTML = `
    <header><strong id="dashboardTitle" class="ellip">${esc(row.title && row.title !== id ? row.title : 'Dashboard chat')}</strong>
      <button type="button" class="btn btn-sm btn-ghost" autofocus>Close</button>
    </header>
    <p>Read-only local copy. Open the dashboard to reply.</p>
    <div role="log" aria-label="Dashboard messages" tabindex="0">Loading copy…</div>`;
  const log = $('[role=log]', dialog);
  $('button', dialog).onclick = () => dialog.close();
  const clear = () => {
    dialog.remove();
    window.removeEventListener('pagehide', clear);
  };
  dialog.addEventListener('close', clear, {once:true});
  window.addEventListener('pagehide', clear, {once:true});
  el('app').append(dialog);
  dialog.showModal();
  try {
    const result = await api.conv(id);
    if (!dialog.open || !dialog.isConnected || account !== S.me) return;
    log.replaceChildren();
    for (const m of result.messages) {
      const line = document.createElement('div');
      const label = document.createElement('strong');
      label.textContent = m.role === 'user' ? 'You' : 'Agent';
      line.append(label, document.createTextNode(m.content));
      log.append(line);
    }
    if (!log.childElementCount) log.textContent = 'No saved messages in this copy.';
    log.scrollTop = log.scrollHeight;
  } catch {
    log.textContent = 'Could not read the local copy. Close and try again.';
  }
}

function drawConvRail() {
  const host = el('convScroll');
  if (!host) return;
  const retrying = S.historyState === 'retrying';
  let notice = '';
  if (S.historyState === 'failed' || retrying) {
    const message = S.convs.length ? 'Could not refresh chats. Showing the last list.' : 'Could not load chats. Check your connection.';
    notice = `<div class="empty"><div role="status">${retrying ? 'Loading chats…' : message}</div>
      <button type="button" class="btn btn-sm" id="retryChats" aria-disabled="${retrying}">Retry loading chats</button></div>`;
  } else if (S.historyState === 'loading') notice = '<div class="empty">Loading chats…</div>';
  // Group sub-chats under their primary; an ORPHANED branch (its primary gone) stays a plain row so
  // it never becomes unreachable. Primaries keep the newest-first order and the date tiers.
  const ids = new Set(S.convs.map((c) => c.id));
  // Before a first successful send there is no server row to navigate back
  // to. Keep New chat available for a separate draft. Sub-chats already have
  // a return path through their parent.
  const drafts = Array.from(chatDrafts, ([id, draft]) => {
    if (id === S.conv || ids.has(id) || branchOf(id) || pausedChats.has(id)) return '';
    if (id && S.historyState === 'loading') return '';
    const preview = draft.text.trim().split('\n', 1)[0].slice(0, 80) || draft.attach?.name || 'New chat';
    return `<button class="conv-row" type="button" data-draft="${esc(id || '')}"
        title="This draft stays in this tab until you reload, close it or sign out.">
      <span class="conv-title ellip">Resume draft</span>
      <span class="conv-meta"><span class="ellip">${esc(preview)}</span></span>
    </button>`;
  }).join('');
  if (!drafts && !notice && !S.convs.length && !S.dashboard.length) notice = '<div class="empty">Your conversations will appear here.</div>';
  const subs = Object.create(null);
  const tops = [];
  for (const c of S.convs) {
    const b = branchOf(c.id);
    if (b && ids.has(b.parent)) (subs[b.parent] = subs[b.parent] || []).push(c);
    else tops.push(c);
  }
  for (const k in subs) subs[k].sort((a, b) => branchOf(a.id).n - branchOf(b.id).n);
  const activeBranch = branchOf(S.conv || '');
  // Date tiers. The list is already sorted newest-first, so a heading is emitted
  // wherever the tier CHANGES — no grouping pass, no second sort, and the order
  // inside a tier stays exactly the order above.
  let tier = '';
  const copies = S.dashboard.length ? `<details class="dashboard-copies">
    <summary>Dashboard chats (${S.dashboard.length})</summary>
    ${S.dashboard.map(c => `<button class="conv-row" type="button" data-dashboard="${esc(c.id)}" aria-haspopup="dialog">
      <div class="conv-title ellip">${esc(c.title && c.title !== c.id ? c.title : 'Dashboard chat')}</div>
      <div class="conv-meta"><span>Read only</span><span>${esc(fmtWhen(c.updated))}</span></div>
    </button>`).join('')}</details>` : '';
  const html = notice + copies + drafts + tops.map((c) => {
    const g = convGroup(c.updated);
    const head = g === tier ? '' : `<div class="conv-group">${esc(g)}</div>`;
    tier = g;
    const kids = subs[c.id] || [];
    const open = kids.length && (S.subsOpen[c.id] ?? (activeBranch?.parent === c.id));
    const chev = kids.length ? `
      <button class="conv-sub-toggle ${open ? 'open' : ''}" data-subs="${esc(c.id)}"
              title="${kids.length} sub-chat${kids.length > 1 ? 's' : ''}" aria-label="Sub-chats for ${esc(c.title || c.id)}" aria-expanded="${!!open}">
        <svg viewBox="0 0 24 24"><path d="M9 6l6 6-6 6"/></svg>${kids.length}
      </button>` : '';
    const inner = open ? `<div class="conv-subs">` + kids.map((k) => `
      <button class="conv-row conv-sub ${k.id === S.conv ? 'active' : ''}" aria-current="${k.id === S.conv}" data-conv="${esc(k.id)}">
        <div class="conv-title ellip">${esc(k.title || ('sub-chat ' + branchOf(k.id).n))}</div>
        <div class="conv-meta"><span>${esc(fmtWhen(k.updated))}</span><span>${messageCount(k.msgs)}</span></div>
      </button>`).join('') +
      (kids.length < 5 ? `<button class="conv-row conv-sub conv-sub-add" data-subadd="${esc(c.id)}">+ sub-chat</button>` : '') +
      `</div>` : '';
    return head + `
    <div class="conv-wrap">
      <button class="conv-row ${c.id === S.conv ? 'active' : ''} ${kids.length ? 'has-subs' : ''}" aria-current="${c.id === S.conv}" data-conv="${esc(c.id)}">
        <div class="conv-title ellip">${esc(c.title || c.id)}</div>
        <div class="conv-meta"><span>${esc(fmtWhen(c.updated))}</span><span>${messageCount(c.msgs)}</span></div>
      </button>${chev}${inner}
    </div>`;
  }).join('');
  if (host._railHtml === html) return;
  const retryFocused = document.activeElement?.id === 'retryChats';
  const focused = document.activeElement?.dataset;
  const focusConv = focused?.conv, focusSubs = focused?.subs;
  const copiesOpen = $('.dashboard-copies', host)?.open;
  host._railHtml = html;
  host.innerHTML = html;
  if (copies && copiesOpen) $('.dashboard-copies', host).open = true;
  $$('[data-dashboard]', host).forEach(b => b.addEventListener('click', () => previewDashboard(b.dataset.dashboard)));
  el('retryChats')?.addEventListener('click', () => {
    if (S.historyState === 'failed') refreshConvs();
  });
  if (retryFocused) (el('retryChats') || $('[data-conv]', host) || $('[data-draft]', host) || el('newConv')).focus();
  $$('[data-draft]', host).forEach(b => b.addEventListener('click', () => {
    const id = b.dataset.draft || null;
    // When the list failed, check for an existing conversation before sending.
    openConv(id, true, !id || S.historyState === 'ready');
    el('input').focus();
  }));
  $$('[data-conv], [data-subs], [data-draft]', host).find((b) =>
    (focusConv && b.dataset.conv === focusConv) || (focusSubs && b.dataset.subs === focusSubs) ||
    (focused?.draft != null && b.dataset.draft === focused.draft)
  )?.focus({ preventScroll: true });
  // Still every row: the headings are siblings of the wrappers, not parents, so
  // this selector reaches the same set it always did.
  $$('[data-conv]', host).forEach((b) => b.addEventListener('click', () => openConv(b.dataset.conv, true)));
  $$('[data-subs]', host).forEach((b) => b.addEventListener('click', () => {
    S.subsOpen[b.dataset.subs] = b.getAttribute('aria-expanded') !== 'true';
    drawConvRail(); // pure re-render from the list already in memory — no refetch
  }));
  $$('[data-subadd]', host).forEach(b => b.addEventListener('click', () => startSubChat(b.dataset.subadd)));
}

function syncConvHeading() {
  const heading = el('convTitle');
  if (!heading) return;
  const row = S.convs.find((c) => c.id === S.conv);
  const firstPrompt = S.msgs.find((m) => m.role === 'user')?.content;
  const title = row?.title || (firstPrompt ? String(firstPrompt).trim().replace(/\s+/g, ' ').slice(0, 95) : '') || (branchOf(S.conv) ? 'New sub-chat' : 'New chat');
  heading.textContent = title;
  heading.title = title;
  const hasHistory = !!(row || S.msgs.length) && !S.loadingConv;
  const branch = branchOf(S.conv);
  const shared = branch && S.convs.some(c => c.id === branch.parent);
  el('chatViews').classList.toggle('hide', !hasHistory && !shared);
  el('filesBtn').disabled = !hasHistory && !shared;
  el('delConv').hidden = !hasHistory;
  el('delConv').disabled = !hasHistory;
  syncChatFamily(hasHistory);
}

async function openConv(id, focus, fresh = false) {
  if (dashboardId(id)) return previewDashboard(id);
  if (focus) {
    showThread(true);
    if (matchMedia('(max-width: 720px)').matches) el('backBtn').focus({ preventScroll: true });
  }
  if (S.poll && S.conv === id && !fresh) return;
  const epoch = ++chatViewEpoch;
  const resume = !fresh && pausedChats.get(id);
  pausedChats.delete(id);
  stopPoll(true);
  S.conv = id;
  S.msgs = resume ? resume.messages : [];
  S.cursor = resume ? resume.cursor : 0;
  S.loadingConv = !fresh && !resume;
  S.convLoadError = '';
  S.posting = false;
  if (resume) {
    S.stream = resume.stream;
    S.openTool = resume.openTool;
  } else resetStream();
  setTurnUi(!!resume);
  closeFiles();
  loadChatDraft();
  syncConvHeading();
  drawConvRail();
  drawTranscript();
  if (fresh) return;
  if (resume) {
    scheduleType();
    startPoll(true, resume.stop);
    return;
  }

  let result;
  try {
    result = await api.conv(id);
  } catch (e) {
    if (epoch !== chatViewEpoch) return;
    if (e.status !== 404 || S.convs.some((c) => c.id === id)) S.convLoadError = e.message;
  }
  if (epoch !== chatViewEpoch) return;
  S.loadingConv = false;
  S.msgs = result?.messages || [];
  setTurnUi(!!result?.live);
  syncConvHeading();
  drawTranscript();
  if (S.live) {
    S.cursor = null;
    startPoll(true);
  }
}

async function deleteActiveConv() {
  if (!S.conv) return;
  const id = S.conv, epoch = chatViewEpoch;
  const wasBranch = branchOf(id);
  const question = wasBranch ? 'Remove local history for this sub-chat? The main chat will remain.'
    : 'Remove local chat history, including all its sub-chats?';
  if (!confirm(question + ' Work files, saved memories, recordings, backups and hosted records can remain.')) return;
  // DELETE STOPS FIRST: a live server turn must not keep streaming into a removed tree.
  // Best-effort — an idle conversation ignores the op.
  try { await api.control(id, { op: 'stop' }); } catch (e) {}
  try {
    await api.convDel(id);
    toast('Local history removed', 'Work files, memories and remote copies were left in place.', 'ok');
  } catch (e) {
    toast('Could not delete', e.message, 'err');
    return;
  }
  chatDrafts.delete(id);
  if (!wasBranch) {
    for (const child of familyOf(id)) chatDrafts.delete(child);
    delete S.subsOpen[id];
  }
  for (const key of pausedChats.keys()) {
    if (key === id || branchOf(key)?.parent === id) pausedChats.delete(key);
  }
  if (epoch !== chatViewEpoch) { refreshConvs(); return; }
  chatViewEpoch++;
  stopPoll();
  S.conv = null;
  S.msgs = [];
  resetStream();
  setTurnUi(false);
  loadChatDraft();
  closeFiles();
  syncConvHeading();
  drawTranscript();
  showThread(false);
  await refreshConvs();
  // a deleted SUB-CHAT lands back on its primary, matching the desk
  if (wasBranch && S.convs.some((c) => c.id === wasBranch.parent)) openConv(wasBranch.parent, true);
}

function resetStream() {
  S.openTool = -1; // indices point into the tools array; a new turn invalidates them
  S.stream = { text: '', shown: 0, reasoning: '', tools: [], status: '', started: 0 };
}

/* ---------------- what the turn built ----------------
   The desk browses the build tree straight off disk. A browser cannot, so
   without these routes a web user had nowhere to look: the AI would report
   having built something and there was no way to see it. */

/* DRAG-RESIZE the conversation rail, the way the desk does it. Two things the
   desk learned the hard way, copied here:
     - commit the width DURING the drag, not on release, or a repaint mid-drag
       snaps the pane back to where it started;
     - use pointer capture, so a fast drag that outruns the cursor keeps
       delivering events to the grip instead of dropping them on whatever it
       flew over. */
/* The floor that actually bit was never this constant — it was flexbox's
   min-width:auto refusing to draw the pane narrower than its content (see
   .chat-list in styles.css). With that fixed, 110px is a real floor: narrow
   enough to be a strip of titles, wide enough to still be a list. Dragging
   past it collapses rather than refusing, because pulling a divider to the edge
   means "get this out of my way". */
const RAIL_MIN = 110, RAIL_MAX = 560;
const RAIL_COLLAPSE_AT = 76;   // drag narrower than this and it snaps shut

function applyRailWidth(px) {
  const w = Math.max(RAIL_MIN, Math.min(RAIL_MAX, Math.round(px)));
  // Set the basis ON THE ELEMENT rather than driving a custom property from the
  // root. Going through a var meant the width depended on the cascade resolving
  // it, and it did not — the variable read back correctly while the computed
  // flex-basis stayed at the fallback, so the pane never moved. An inline
  // longhand has no such ambiguity.
  const list = document.querySelector('.chat-list');
  if (list) list.style.flexBasis = w + 'px';
  return w;
}

function wireRailGrip() {
  const grip = el('railGrip');
  const list = document.querySelector('.chat-list');
  if (!grip || !list) return;

  applyRailWidth(parseInt(LS.get('veil.railW', '260'), 10) || 260);

  grip.addEventListener('pointerdown', (e) => {
    // Collapsed is its own state; dragging out from zero width would surprise.
    if (el('chatRoot').classList.contains('rail-collapsed')) return;
    e.preventDefault();
    // Capture is an OPTIMISATION, not the mechanism, and it must not be able to
    // abort the drag: setPointerCapture throws for a pointer id the browser does
    // not consider active, and an uncaught throw here skipped the listener
    // registration below — leaving a grip that highlighted on hover and then did
    // nothing at all.
    try { grip.setPointerCapture(e.pointerId); } catch (err) {}
    grip.classList.add('dragging');
    const startX = e.clientX;
    const startW = list.getBoundingClientRect().width;

    // Listen on the WINDOW, not the grip: a drag that outruns the pointer leaves
    // the 6px element, and without capture those moves would land elsewhere.
    const root = el('chatRoot');
    const move = (ev) => {
      const want = startW + (ev.clientX - startX);
      // Past the floor, preview the collapse rather than sticking at the minimum —
      // the rail should follow the pointer all the way to the edge.
      const shut = want < RAIL_COLLAPSE_AT;
      if (shut) {
        // Same reason as setRailCollapsed: the inline basis has to go to zero,
        // because a stylesheet rule cannot override it.
        root.classList.add('rail-collapsed');
        list.style.flexBasis = '0px';
      } else {
        root.classList.remove('rail-collapsed');
        LS.set('veil.railW', String(applyRailWidth(want)));
      }
    };
    const up = (ev) => {
      try { grip.releasePointerCapture(ev.pointerId); } catch (err) {}
      grip.classList.remove('dragging');
      // Persist whichever state the drag ended in, so it survives a reload.
      setRailCollapsed(root.classList.contains('rail-collapsed'));
      window.removeEventListener('pointermove', move);
      window.removeEventListener('pointerup', up);
      window.removeEventListener('pointercancel', up);
    };
    window.addEventListener('pointermove', move);
    window.addEventListener('pointerup', up);
    window.addEventListener('pointercancel', up);
  });

  // A separator that can only be dragged is unusable without a pointer.
  grip.addEventListener('keydown', (e) => {
    const cur = list.getBoundingClientRect().width;
    if (e.key === 'ArrowLeft') { LS.set('veil.railW', String(applyRailWidth(cur - 24))); e.preventDefault(); }
    if (e.key === 'ArrowRight') { LS.set('veil.railW', String(applyRailWidth(cur + 24))); e.preventDefault(); }
  });

  grip.addEventListener('dblclick', toggleRail);
}

/** Collapse and restore the rail.
 *
 *  The width MUST be driven from here, not from a stylesheet rule. applyRailWidth
 *  writes an INLINE flex-basis, and inline always beats a stylesheet declaration —
 *  so `.rail-collapsed .chat-list { flex-basis: 0 }` never applied. The rail hid
 *  its contents and kept its width, leaving a blank column and no way back. */
function setRailCollapsed(collapsed) {
  const root = el('chatRoot');
  const list = document.querySelector('.chat-list');
  if (!root || !list) return;
  root.classList.toggle('rail-collapsed', collapsed);
  if (collapsed) {
    list.style.flexBasis = '0px';
  } else {
    applyRailWidth(parseInt(LS.get('veil.railW', '260'), 10) || 260);
  }
  LS.set('veil.railCollapsed', collapsed ? '1' : '0');
  const b = el('railToggle');
  if (b) b.title = collapsed ? 'Show the list' : 'Collapse the list';
  const r = el('railRestore');
  if (r) r.classList.toggle('hide', !collapsed);
}

function toggleRail() {
  const collapsed = !el('chatRoot').classList.contains('rail-collapsed');
  setRailCollapsed(collapsed);
  el(collapsed ? 'railRestore' : 'railToggle').focus({ preventScroll: true });
}

// Switching views keeps the composer, reply stream and transcript mounted.
function showChatView(id) {
  const chat = id === 'threadBtn';
  setChatControl('threadBtn', chat);
  setChatControl('filesBtn', !chat);
  el('filesBtn').setAttribute('aria-expanded', String(!chat));
  el('filesPane').classList.toggle('hide', chat);
  el('filesPane').replaceChildren();
  el('transcript').classList.toggle('hide', !chat);
  el('composer').classList.toggle('hide', !chat && !S.live);
  if (chat) VeilWorkspace.growPrompt(el('input'));
  el('transcript').follow.afterPaint();
}

function closeFiles(returnFocus = false) {
  showChatView('threadBtn');
  if (returnFocus) el('filesBtn').focus();
}

// Same per-file limit as convFile in src/worker/chat/service.zig.
const CHAT_FILE_MAX = 2 << 20;

function toggleFiles() {
  const pane = el('filesPane');
  if (!pane) return;
  if (!pane.classList.contains('hide')) return closeFiles(true);
  if (!S.conv) return toast('No conversation', 'Open one first.', 'err');
  showChatView('filesBtn');
  loadFileList(pane, S.conv);
}

async function loadFileList(pane, id) {
  pane.innerHTML = '<div class="files-head"><b>Files</b><span class="muted" role="status">Reading files…</span></div>';
  const loading = pane.firstElementChild;
  pane.focus({ preventScroll: true });
  el('transcript').follow.afterPaint();
  let listing;
  try {
    listing = await api.convFiles(id);
    if (!Array.isArray(listing.files)) throw new Error('Missing file list');
  } catch (_) {
    if (!loading.isConnected) return;
    pane.innerHTML = '<div class="files-head"><b>Files</b><span class="muted grow" role="alert">Could not load files.</span>'
      + '<button class="linkbtn" id="filesRetry">Try again</button></div>';
    const retry = el('filesRetry');
    retry.addEventListener('click', () => loadFileList(pane, id));
    if (document.activeElement === pane) retry.focus();
    return;
  }
  // Each request owns its loading element. A close, reopen or conversation
  // switch detaches it, so a late reply cannot replace the next file list.
  if (!loading.isConnected) return;
  const files = listing.files;
  const count = files.length + ' file' + (files.length === 1 ? '' : 's');
  const summary = listing.truncated ? 'First ' + count + ' shown' : count + ' · ' + fmtBytes(listing.bytes || 0);
  pane.innerHTML = '<div class="files-head"><b>Files</b><span class="muted grow" role="status">'
    + (files.length ? summary : 'No files yet.') + '</span>'
    + (files.length ? '<button class="linkbtn" id="dlAll">' + (listing.truncated ? 'Download shown' : 'Download all') + '</button>'
      : '<button class="linkbtn" id="filesRefresh">Refresh</button>') + '</div>'
    + (files.length ? '<div class="files-list scroller">' + files.map(f =>
        '<div class="file-row">'
        + '<button class="file-open ellip mono" data-file="' + esc(f.path) + '" title="' + esc(f.path) + '">' + esc(f.path) + '</button>'
        + '<span class="muted">' + fmtBytes(f.size || 0) + '</span>'
        + (f.size > CHAT_FILE_MAX ? '<span class="muted">Over limit</span>' : fileDownloadLink(id, f.path))
        + '</div>').join('') + '</div>' : '');
  $$('[data-file]', pane).forEach((button, i) => {
    button.addEventListener('click', () => openConvFile(pane, id, files[i], button));
  });
  $$('a[download]', pane).forEach(link => wireDownload(link));
  el('filesRefresh')?.addEventListener('click', () => loadFileList(pane, id));
  const zip = el('dlAll');
  if (zip) zip.addEventListener('click', () => downloadAllFiles(id, files, zip));
  if (document.activeElement === pane) pane.querySelector('[data-file], #filesRefresh')?.focus({ preventScroll: true });
  el('transcript').follow.afterPaint();
}

function convFileUrl(id, path) {
  return '/api/v1/chat/convs/' + encodeURIComponent(id) + '/file?path=' + encodeURIComponent(path);
}

function fileDownloadLink(id, path) {
  return '<a class="linkbtn" aria-label="Download ' + esc(path) + '" download="' + esc(path.split('/').pop())
    + '" href="' + esc(convFileUrl(id, path)) + '">Download</a>';
}

function saveBlob(blob, filename) {
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  // Give the browser time to begin reading the URL before releasing it.
  setTimeout(() => URL.revokeObjectURL(url), 10000);
}

async function readFileBytes(url) {
  const response = await req(url, null, 30000);
  if (!response.ok) throw new Error('File unavailable');
  return new Uint8Array(await response.arrayBuffer());
}

function wireDownload(link, preview) {
  link.addEventListener('click', async e => {
    e.preventDefault();
    if (signingOut || link.hasAttribute('aria-busy')) return;
    const account = S.me;
    link.setAttribute('aria-busy', 'true');
    try {
      const bytes = preview || await readFileBytes(link.href);
      if (S.me === account && !signingOut) saveBlob(new Blob([bytes], { type: 'application/octet-stream' }), link.download);
    } catch (_) {
      if (S.me === account && !signingOut) toast('Could not download ' + link.download, 'Check your connection and reopen Files to refresh the list.', 'err');
    } finally {
      link.removeAttribute('aria-busy');
    }
  });
}

/* ---------------- download all ----------------
   A conversation's files are a tree, and handing someone eight separate
   downloads is not the same thing as handing them what the AI built. This zips
   them in the browser: no new server route, and no tar — Explorer and Finder
   both open a zip by double-clicking, which a .tar is not.

   STORED, not deflated. Zip's method 0 writes bytes verbatim, so there is no
   compressor to implement or get subtly wrong; these are small text files where
   compression would save little and cost a dependency the no-build-step rule
   does not allow. */

const ZIP_MAX_BYTES = 32 << 20; // refuse rather than wedge the tab on a huge tree

let _crcTable = null;
function crc32(bytes) {
  if (!_crcTable) {
    _crcTable = new Uint32Array(256);
    for (let i = 0; i < 256; i++) {
      let c = i;
      for (let k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      _crcTable[i] = c >>> 0;
    }
  }
  let c = 0xFFFFFFFF;
  for (let i = 0; i < bytes.length; i++) c = _crcTable[(c ^ bytes[i]) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}

/** Build a ZIP from [{path, bytes}] and return a Blob.
    Entries are stored uncompressed; names are UTF-8 with the language-encoding
    flag set (bit 11), which is what makes a non-ASCII filename survive. */
function zipStore(entries) {
  const enc = new TextEncoder();
  const chunks = [];
  const central = [];
  let offset = 0;

  const u16 = (v) => [v & 0xFF, (v >>> 8) & 0xFF];
  const u32 = (v) => [v & 0xFF, (v >>> 8) & 0xFF, (v >>> 16) & 0xFF, (v >>> 24) & 0xFF];

  for (const e of entries) {
    const name = enc.encode(e.path);
    const crc = crc32(e.bytes);
    const n = e.bytes.length;
    // Local file header. Zero date/time: these files have no meaningful mtime
    // here (the listing does not carry one), and a fabricated one is worse than
    // an obviously empty one.
    const local = [].concat(
      [0x50, 0x4B, 0x03, 0x04], u16(20), u16(0x0800), u16(0),
      u16(0), u16(0), u32(crc), u32(n), u32(n), u16(name.length), u16(0)
    );
    chunks.push(new Uint8Array(local), name, e.bytes);

    central.push({ name: name, crc: crc, size: n, offset: offset });
    offset += local.length + name.length + n;
  }

  const cdStart = offset;
  for (const c of central) {
    const hdr = [].concat(
      [0x50, 0x4B, 0x01, 0x02], u16(20), u16(20), u16(0x0800), u16(0),
      u16(0), u16(0), u32(c.crc), u32(c.size), u32(c.size),
      u16(c.name.length), u16(0), u16(0), u16(0), u16(0), u32(0), u32(c.offset)
    );
    chunks.push(new Uint8Array(hdr), c.name);
    offset += hdr.length + c.name.length;
  }

  const eocd = [].concat(
    [0x50, 0x4B, 0x05, 0x06], u16(0), u16(0),
    u16(central.length), u16(central.length), u32(offset - cdStart), u32(cdStart), u16(0)
  );
  chunks.push(new Uint8Array(eocd));
  return new Blob(chunks, { type: 'application/zip' });
}

async function downloadAllFiles(id, files, btn) {
  if (signingOut || btn.disabled || !files.length) return;
  const account = S.me;
  const oversized = files.find(f => f.size > CHAT_FILE_MAX);
  if (oversized) return toast('Cannot include ' + oversized.path, 'The console supports files up to 2 MB. Download smaller files individually.', 'err');
  const total = files.reduce((a, f) => a + (f.size || 0), 0);
  if (total > ZIP_MAX_BYTES) return toast('Too much to zip', 'Download the files individually. The ZIP limit is 32 MB.', 'err');

  const label = btn.textContent;
  btn.disabled = true;
  let current;
  try {
    // Finish an intentional download if the user switches chats. Every request
    // and the archive name belong to the original list and login.
    const entries = [];
    let size = 0;
    for (const file of files) {
      current = file.path;
      btn.textContent = 'Zipping ' + (entries.length + 1) + '/' + files.length + '…';
      const bytes = await readFileBytes(convFileUrl(id, file.path));
      if (S.me !== account || signingOut) return;
      size += bytes.length;
      if (size > ZIP_MAX_BYTES) return toast('Too much to zip', 'The files now exceed 32 MB. Download them individually.', 'err');
      entries.push({ path: file.path, bytes });
    }
    current = null;
    const blob = zipStore(entries);
    saveBlob(blob, id + '.zip');
    toast('Download started', id + '.zip · ' + fmtBytes(blob.size), 'ok');
  } catch (_) {
    if (S.me === account && !signingOut) toast('Could not build the ZIP', current ? 'Could not read ' + current + '. Reopen Files and try again.' : 'Try downloading the files individually.', 'err');
  } finally {
    btn.disabled = false;
    btn.textContent = label;
  }
}

function filePreview(bytes, name) {
  if (!bytes.length) return '<span class="muted">This file is empty.</span>';
  let text;
  try {
    text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  } catch (_) {}
  if (text == null || /[\x00-\x08\x0e-\x1f]/.test(text) || /\.(pdf|zip|png|gif|jpe?g|webp)$/i.test(name)) {
    return '<span class="muted">No text preview available. Download this file to open it.</span>';
  }
  // The file itself may contain Markdown fences. Present it as one source
  // block without interpreting any of its contents as a chat message.
  const ext = /\.([a-z0-9_+-]+)$/i.exec(name)?.[1].toLowerCase() || 'text';
  return codeBlockHtml(text, ext, 0, bytes.length <= 128 * 1024);
}

async function openConvFile(pane, id, file, opener) {
  // A wide view keeps the list beside the preview. Restore its original
  // controls before switching so each preview has just one Back step.
  el('filesBack')?.click();
  const list = Array.from(pane.children);
  const scroller = pane.querySelector('.files-list');
  const scrollTop = scroller.scrollTop;
  const path = file.path;
  pane.innerHTML = '<div class="chat"><div class="view grow">'
    + '<div class="files-head"><b class="ellip mono" title="' + esc(path) + '">' + esc(path) + '</b>'
    + '<button class="linkbtn" id="filesBack" aria-label="Back to files">Back</button></div>'
    + '<div class="files-view msg-body" tabindex="0" role="region" aria-label="Preview of ' + esc(path) + '">'
    + '<span role="status">Opening file…</span></div></div></div>';
  const preview = pane.querySelector('.files-view');
  const back = el('filesBack');
  const side = document.createElement('div');
  side.id = 'previewList';
  side.appendChild(scroller);
  pane.firstElementChild.prepend(side);
  fitFileList();
  scroller.scrollTop = scrollTop;
  const download = opener.parentElement.querySelector('a');
  download?.classList.add('hide');
  opener.setAttribute('aria-current', 'true');
  opener.parentElement.classList.add('active', 'conv-row');
  back.addEventListener('click', () => {
    opener.parentElement.classList.remove('active', 'conv-row');
    opener.removeAttribute('aria-current');
    download?.classList.remove('hide');
    pane.replaceChildren(...list);
    scroller.scrollTop = scrollTop;
    opener.focus({ preventScroll: true });
    el('transcript').follow.afterPaint();
  });
  back.focus({ preventScroll: true });
  if (file.size > CHAT_FILE_MAX) {
    preview.textContent = 'This file exceeds the 2 MB per-file limit for previews and downloads in the console.';
    return;
  }
  const read = async () => {
    preview.innerHTML = '<span role="status">Opening file…</span>';
    try {
      const bytes = await readFileBytes(convFileUrl(id, path));
      if (!preview.isConnected) return;
      preview.innerHTML = filePreview(bytes, path);
      wireCodeCopy(preview);
      back.insertAdjacentHTML('beforebegin', fileDownloadLink(id, path));
      wireDownload(back.previousElementSibling, bytes);
    } catch (_) {
      if (!preview.isConnected) return;
      preview.innerHTML = '<span role="alert">Could not open this file. </span>'
        + '<button class="linkbtn" type="button">Try again</button>';
      const retry = preview.querySelector('button');
      retry.addEventListener('click', () => { back.focus(); read(); });
      if (document.activeElement === back) retry.focus();
    }
    el('transcript').follow.afterPaint();
  };
  await read();
}

function fitFileList() {
  const side = el('previewList');
  if (!side) return;
  // A collapsed rail hides nested chat lists, too. Use the ordinary view
  // container in that case so expanding a file still leaves its siblings.
  side.className = el('chatRoot').classList.contains('rail-collapsed') ? 'view' : 'chat-list';
  side.classList.toggle('hide', el('filesPane').clientWidth < 600 || matchMedia('(max-width: 720px)').matches);
}

/* ---------------- transcript ----------------
   Rendering is INCREMENTAL. The old version rebuilt every message's markdown on
   each poll tick, which threw away the reader's text selection, re-ran the
   highlighter over the whole history, and made a long conversation heavier with
   every turn. Committed messages are now rendered once and appended; only the
   live block is touched while a turn runs. */

function drawTranscript() {
  const host = el('transcript');
  if (!host) return;
  host.follow.beforePaint();
  // A different chat can have the same number of messages as the old one.
  if (host._chatId !== S.conv || host._chatEpoch !== chatViewEpoch || S.msgs.length < host._rendered) {
    host.replaceChildren();
    host._chatId = S.conv;
    host._chatEpoch = chatViewEpoch;
    host._rendered = 0;
    host.follow.jump();
  }
  if (S.loadingConv) {
    if (!host.firstChild) host.innerHTML = '<div class="workspace-notice" role="status">Loading conversation…</div>';
    return;
  }
  host.querySelector('.workspace-notice')?.remove();
  if (S.convLoadError) {
    const notice = document.createElement('div');
    notice.className = 'workspace-notice';
    notice.innerHTML = '<span role="status">Could not open this conversation. ' + esc(S.convLoadError) + '</span>'
      + '<button type="button" class="btn btn-sm">Try again</button>';
    notice.lastElementChild.addEventListener('click', () => openConv(S.conv, true));
    host.replaceChildren(notice);
    return;
  }
  if (!S.msgs.length && !S.live && !S.stream.status) {
    if (!host.querySelector('.chat-welcome')) {
      host.innerHTML = `<section class="chat-welcome">
        <h1>What would you like to make?</h1>
        <p>Start with an idea, a question, or one thing you want to improve.</p>
      </section>`;
    }
    return;
  }
  host.querySelector('.chat-welcome')?.remove();

  const added = document.createDocumentFragment();
  for (let i = host._rendered; i < S.msgs.length; i++) {
    const node = document.createElement('div');
    node.innerHTML = renderMsg(S.msgs[i]);
    const msg = node.firstElementChild;
    if (msg) { added.append(msg); wireCodeCopy(msg); }
  }
  host.insertBefore(added, liveNode(host));
  host._rendered = S.msgs.length;

  renderLive(host);
  host.follow.afterPaint();
}

/** The live block always sits last; committed messages insert before it. */
function liveNode(host) {
  return host.querySelector('.msg.live');
}

function renderLive(host) {
  const want = S.live || S.stream.text || S.stream.tools.length || S.stream.status;
  let live = liveNode(host);
  if (!want) {
    if (live) live.remove();
    return;
  }
  if (!live) {
    live = document.createElement('div');
    live.className = 'msg workspace-message assistant live';
    // Status and tools sit BELOW the answer, not above it. Above, they scroll out
    // of view the moment a reply runs long — the reader is pinned to the bottom
    // watching text arrive, and the one thing they want to know ("is it still
    // working, and on what?") had drifted off the top of the screen.
    live.innerHTML = '<div class="msg-role workspace-role">' + garrettMark() + ' Agent Garrett</div>'
      + '<div class="msg-body workspace-body"></div>'
      + '<div class="tools"></div>'
      + '<div class="host-activity"></div>';
    host.appendChild(live);
  }

  live.classList.toggle('error', !S.live && !!S.stream.status);
  updateHostActivity(live);

  const tools = live.querySelector('.tools');
  const th = S.stream.tools.map(toolChip).join('') + toolDetail();
  if (tools._html !== th) {
    tools._html = th;
    tools.innerHTML = th;
    $$('[data-tool-idx]', tools).forEach((b) => b.addEventListener('click', () => {
      const i = Number(b.dataset.toolIdx);
      S.openTool = (S.openTool === i) ? -1 : i;   // clicking the open one closes it
      drawTranscript();
    }));
    const c = el('toolClose');
    if (c) c.addEventListener('click', () => { S.openTool = -1; drawTranscript(); });
  }
  tools.classList.toggle('hide', !S.stream.tools.length);

  paintTyped(live.querySelector('.msg-body'));
}

/** What the host machine is doing right now, in the engine's own words: the
    latest status frame, plus the tool currently executing and how long it has
    been going. The desk shows this constantly; a web user staring at silence
    has no idea whether the machine is working or wedged. */
function hostActivityHtml() {
  const running = S.stream.tools.filter((t) => t.state !== 'done' && t.state !== 'error');
  const bits = [];
  if (running.length) {
    const t = running[running.length - 1];
    const secs = t.started ? Math.round((Date.now() - t.started) / 1000) : 0;
    bits.push('<span class="spin"></span>' + '<b>' + esc(t.tool) + '</b>'
      + (cleanPreview(t.preview) ? ' <span class="muted ellip">' + esc(cleanPreview(t.preview)) + '</span>' : '')
      + (secs > 1 ? ' <span class="muted">' + secs + 's</span>' : ''));
  } else if (S.stream.status) {
    bits.push((S.live ? '<span class="spin" aria-hidden="true"></span>' : '') + esc(S.stream.status));
  } else if (S.live && !S.stream.text) {
    bits.push('<span class="spin"></span>Preparing your reply…');
  }
  return bits.join('');
}

/* ---------------- the typewriter ----------------
   Frames arrive in ~900ms polls, so painting them as they land makes the reply
   jump in blocks. We keep the received text and reveal it on a rAF loop, which
   turns bursty transport into steady output. The rate is proportional to the
   backlog, so it always catches up rather than falling behind a fast model —
   what it smooths is the arrival pattern, not the model's actual speed. */

let _typeRaf = 0;
let _typeLastPaint = 0;
let _toolClock = 0;
const reducedChatMotion = matchMedia('(prefers-reduced-motion: reduce)');

function scheduleType() {
  if (_typeRaf) return;
  _typeRaf = requestAnimationFrame(typeTick);
}

function typeTick() {
  _typeRaf = 0;
  const host = el('transcript');
  const live = host && liveNode(host);
  if (!live) return;

  const total = S.stream.text.length;
  if (S.stream.shown < total) {
    // Drain the backlog over roughly a dozen frames (~200ms): fast enough that a
    // long paste does not crawl, slow enough that a short sentence still types.
    const backlog = total - S.stream.shown;
    S.stream.shown = reducedChatMotion.matches ? total : Math.min(total, S.stream.shown + Math.max(2, Math.ceil(backlog / 12)));
    const next = S.stream.text.charCodeAt(S.stream.shown);
    if (next >= 0xDC00 && next <= 0xDFFF) S.stream.shown++;
  }

  const now = performance.now();
  // Markdown + highlighting on every frame is wasted work; the eye cannot tell
  // 60fps from ~25fps here, and this keeps a long code block from stuttering.
  if (now - _typeLastPaint > 40 || S.stream.shown >= total) {
    _typeLastPaint = now;
    host.follow.beforePaint();
    paintTyped(live.querySelector('.msg-body'));
    updateHostActivity(live);
    host.follow.afterPaint();
  }

  if (S.stream.shown < total) scheduleType();
}

function updateHostActivity(live) {
  const act = live.querySelector('.host-activity');
  const html = hostActivityHtml();
  if (act._html !== html) { act._html = html; act.innerHTML = html; }
  if (!_toolClock && S.live && S.stream.tools.some((t) => t.state !== 'done' && t.state !== 'error')) {
    _toolClock = setTimeout(() => {
      _toolClock = 0;
      const host = el('transcript');
      const current = host && liveNode(host);
      if (current && S.live) updateHostActivity(current);
    }, 1000);
  }
}

function paintTyped(body) {
  if (!body) return;
  const typing = S.stream.shown < S.stream.text.length;
  if (body._stream === S.stream && body._shown === S.stream.shown && body._typing === typing) return;
  body._stream = S.stream;
  body._shown = S.stream.shown;
  body._typing = typing;
  if (!S.stream.text) {
    body.innerHTML = S.live ? '<span class="shimmer-line" aria-hidden="true"></span>' : '';
    return;
  }
  const revealed = S.stream.text.slice(0, S.stream.shown);
  // Render the revealed prefix as markdown so fences, lists and tables form as
  // they arrive — mdRender tolerates a half-finished fence by design, which is
  // exactly the streaming case. renderBody adds the same tolerance for a <think>
  // block whose closing tag has not arrived yet: it stays open and keeps filling.
  body.innerHTML = renderBody(revealed, true) + (typing && !reducedChatMotion.matches ? '<span class="caret" aria-hidden="true"></span>' : '');
  wireCodeCopy(body);
}

/* ---------------- inline reasoning ----------------
   A hosted reasoning model (qwen, deepseek-style) often puts its thinking INSIDE the answer as
   <think>…</think> rather than in the separate `reasoning` stream field that onFrame deliberately
   keeps out of the transcript. Rendered as prose that is a literal "<think>" line followed by pages
   of deliberation sitting on top of the reply — which is what the chat was showing. Lift each
   reasoning run into a quiet block of its own so the ANSWER is what the transcript reads as.
   Same robustness contract as mdRender: this runs against a growing string on every frame, so
   half-arrived input (an opener whose closer has not streamed yet) degrades to "the rest is still
   thinking" and never throws. */

const THINK_TAG = /<\s*(\/?)\s*think(?:ing)?\s*>/gi;

/** Split content into alternating answer/thinking runs, in order. */
function splitThinking(src) {
  const s = String(src == null ? '' : src);
  if (s.indexOf('<') < 0) return [{ think: false, text: s }];   // the overwhelming majority of messages
  const segs = [];
  const push = (think, text) => {
    if (!text) return;
    const prev = segs[segs.length - 1];
    if (prev && prev.think === think) prev.text += text;        // merge runs the tags split apart
    else segs.push({ think, text });
  };
  let last = 0, inThink = false, sawOpen = false, m;
  THINK_TAG.lastIndex = 0;   // a /g regex carries state between calls; this one is shared
  while ((m = THINK_TAG.exec(s)) !== null) {
    const closer = !!m[1];
    // A closer with no opener before it: the provider put the opening tag in the prompt rather than
    // the completion, so everything up to here WAS reasoning. Reclassify it instead of letting a
    // whole thinking pass masquerade as the answer.
    const stray = closer && !inThink && !sawOpen;
    if (stray) segs.forEach((g) => { g.think = true; });
    push(stray ? true : inThink, s.slice(last, m.index));
    last = THINK_TAG.lastIndex;
    inThink = !closer;
    if (!closer) sawOpen = true;
  }
  push(inThink, s.slice(last));
  return segs.length ? segs : [{ think: false, text: '' }];
}

/** One reasoning run, as a native <details> — no JS to wire, and the summary is keyboard-operable.
    Open while the turn streams (a model that is still only thinking must not look like dead air),
    collapsed once the message lands, because by then the answer is what you came for. */
function thinkHtml(text, live) {
  const body = text.trim();
  if (!body) return '';
  const words = (body.match(/\S+/g) || []).length;
  return '<details class="think"' + (live ? ' open' : '') + '>'
    + '<summary>thinking<span class="muted"> · ' + words + (words === 1 ? ' word' : ' words') + '</span></summary>'
    + '<div class="think-body">' + mdRender(body) + '</div>'
    + '</details>';
}

/** A message body: answer runs as markdown, reasoning runs as their own blocks. */
function renderBody(src, live) {
  const segs = splitThinking(src);
  if (segs.length === 1 && !segs[0].think) return mdRender(segs[0].text);
  return segs.map((g) => (g.think ? thinkHtml(g.text, live) : mdRender(g.text))).join('');
}

function renderMsg(m) {
  const role = m.role === 'user' ? 'user' : 'assistant';
  return `<div class="msg workspace-message ${role}">
    <div class="msg-role workspace-role">${role === 'user' ? 'You' : garrettMark() + ' Agent Garrett'}${m.ts ? ' <span class="muted">· ' + esc(fmtWhen(m.ts)) + '</span>' : ''}</div>
    <div class="msg-body workspace-body">${renderBody(m.content || '', false)}</div>
  </div>`;
}

/** Tool previews arrive as a raw slice of the result, so a web_fetch that landed
    on an unrendered page shows "<!DOCTYPE html><html lang=..." — technically the
    truth and useless to read. Strip markup, unescape the handful of entities
    that survive, collapse whitespace, and fall back to naming the shape when
    there is no prose left. The full result is still in the transcript; this is
    a glance, and a glance should be legible. */
function cleanPreview(s) {
    let t = String(s || '');
    if (/^\s*<(!doctype|html|\?xml)/i.test(t)) {
      // Drop the parts that never contain readable page text before anything else.
      t = t.replace(/<(script|style|head)[\s\S]*?<\/\1>/gi, ' ');
    }
    t = t.replace(/<[^>]*>/g, ' ')
         .replace(/&(nbsp|amp|lt|gt|quot|#39);/g, (m) => (
           { '&nbsp;': ' ', '&amp;': '&', '&lt;': '<', '&gt;': '>', '&quot;': '"', '&#39;': "'" }[m] || ' '
         ))
         .replace(/\s+/g, ' ')
         .trim();
    if (!t) return '';
    // A JSON body reduces to nothing readable; say what it is rather than showing braces.
    if (/^[[{]/.test(String(s).trim()) && t.length > 60) return 'JSON · ' + t.slice(0, 40) + '…';
    return t;
}

/** A tool chip carries its own state and elapsed time — the point is that the
    user can see the host working, not just that something is happening. */
function toolChip(t, idx) {
  const cls = t.state === 'done' ? 'done' : (t.state === 'error' ? 'err' : 'run');
  const mark = t.state === 'done' ? '✓' : (t.state === 'error' ? '✗' : '');
  const secs = t.started && t.ended ? Math.round((t.ended - t.started) / 1000) : 0;
  const open = S.openTool === idx;
  // A button, not a div: this is clickable, so it should be reachable by keyboard
  // and announced as an action rather than as decoration.
  return '<button class="tool-chip ' + cls + (open ? ' open' : '') + '" data-tool-idx="' + idx + '"'
    + ' aria-expanded="' + (open ? 'true' : 'false') + '" title="Show what this returned">'
    + (mark ? '<i class="tool-mark">' + mark + '</i>' : '<i class="tool-mark spin"></i>')
    + '<b>' + esc(t.tool) + '</b>'
    + (cleanPreview(t.preview) ? '<span class="ellip">' + esc(cleanPreview(t.preview)) + '</span>' : '')
    + (secs > 1 ? '<span class="muted">' + secs + 's</span>' : '')
    + '</button>';
}

/** The opened tool's output, under the strip. The event frame carries a bounded
    slice of the result (TOOL_PREVIEW_BYTES server-side), not the whole thing —
    so this says "clipped" when it is at the cap rather than implying the tool
    returned exactly this much. */
function toolDetail() {
  const t = S.stream.tools[S.openTool];
  if (!t) return '';
  const raw = String(t.preview || '');
  if (!raw) return '<div class="tool-detail"><span class="muted">this call returned nothing</span></div>';
  const clipped = raw.length >= 1990; // the server clips at 2000 bytes
  return '<div class="tool-detail">'
    + '<div class="tool-detail-head"><b class="mono">' + esc(t.tool) + '</b>'
    + '<span class="muted">' + esc(t.state || '') + (clipped ? ' · output clipped' : '') + '</span>'
    + '<button class="linkbtn" id="toolClose">close</button></div>'
    + '<pre class="tool-detail-body">' + esc(raw) + '</pre>'
    + '</div>';
}

function wireCodeCopy(host) {
  $$('.code-copy', host).forEach((b) => {
    b.addEventListener('click', () => {
      const code = b.closest('.code-block').querySelector('code');
      let raw = code.textContent;
      if (b.dataset.raw) {
        try { raw = decodeURIComponent(escape(atob(b.dataset.raw))); } catch (e) { /* fall back to textContent */ }
      }
      if (!navigator.clipboard?.writeText) return toast('Clipboard unavailable', 'Select the text and copy it manually.', 'err');
      navigator.clipboard.writeText(raw).then(
        () => { b.textContent = 'copied'; setTimeout(() => { b.textContent = 'copy'; }, 1200); },
        () => toast('Clipboard blocked', 'Select and copy by hand.', 'err')
      );
    });
  });
}

// Only the host can resolve account, model or billing errors.
function explainFailure(detail) {
  const s = String(detail || '');
  if (/allowance|quota|billing|credits?|paid subscription|active plan/i.test(s)) {
    return 'Ask the host to check the available usage in Desk.';
  }
  if (/failed to fetch|networkerror|load failed|aborted/i.test(s)) {
    return 'Check your connection and try again.';
  }
  if (/chat backend disabled|provider error|local model call|invalid api key|server env unavailable/i.test(s)) {
    return 'Ask the host to check the chat connection in Desk.';
  }
  return '';
}

/** Report a failure as: what to DO, then what actually came back. The remedy is
    ADDED to the server's own words, never substituted for them — a reader who
    knows more than we do still needs the real string, and so does a bug report.

    The toast is 340px wide and gone in five seconds, so the detail is clipped for
    it and the untouched string goes to console.error. That console line is the one
    durable copy: the transcript is NOT, because the engine emits {error} and then
    {done}, and `done` calls resetStream() — which clears S.stream.status a moment
    after it is set. Anything that leaned on the status line to hold the detail
    would be describing a message that has already been wiped. */
function failToast(title, detail) {
  const raw = String(detail || 'unknown error');
  const fix = explainFailure(raw);
  console.error('[Agent Garrett] ' + title + ': ' + raw);
  const shown = raw.length > 300 ? raw.slice(0, 300) + '…' : raw;
  toast(title, fix ? fix + '  ·  ' + shown : shown, 'err');
}

/* ---------------- sending a turn ---------------- */

function setTurnUi(live) {
  S.live = live;
  el('composer')?.classList.toggle('hide', !live && el('threadBtn')?.getAttribute('aria-pressed') === 'false');
  const send = el('sendBtn'), steer = el('steerBtn'), stop = el('stopBtn'), st = el('turnStatus');
  if (!send) return;
  send.classList.toggle('hide', live);
  // Send is replaced by the two things a running turn accepts: Post (steer it) and
  // Stop (end it). The composer is never left with no action on it.
  if (steer) steer.classList.toggle('hide', !live);
  stop.classList.toggle('hide', !live);
  const input = el('input');
  input.placeholder = live ? 'Steer the running turn…' : 'Message Agent Garrett…';
  st.textContent = live ? (S.posting ? 'Sending…' : 'In progress') : '';
  updateCharCount();
}

/** Start a turn.
 *
 *  `opts.text`  — send THIS line instead of the composer's. Used by the steer
 *                 fallback, which is re-sending a line the composer no longer
 *                 holds; taking it from the input there would send whatever the
 *                 user has typed since and lose the original.
 *  `opts.noSteer` — do not convert a 409 into a steer. Set by the steer path, so
 *                 the two recoveries can never bounce a line back and forth.
 */
async function sendTurn(opts) {
  const input = el('input');
  if (!input || S.loadingConv || S.convLoadError || S.posting || dashboardId(S.conv)) return;
  const given = opts && opts.text ? String(opts.text).trim() : '';
  const text = given || input.value.trim();
  if (!text) return;
  const draft = draftFor(S.conv);
  const submitted = given || input.value;
  if (!S.conv) {
    chatDrafts.delete(null);
    S.conv = newConvId();
    saveChatDraft(S.conv, draft);
  }
  const id = S.conv, epoch = chatViewEpoch, account = S.me;
  const exists = !!S.msgs.length || S.convs.some((c) => c.id === id);

  const body = { text };
  const attachment = draft.attach;
  if (attachment) body.image_b64 = attachment.b64;

  // Optimistic echo: show the line immediately, then let the stream's own
  // `message` frame become the source of truth.
  const echo = { role: 'user', content: text, ts: Math.floor(Date.now() / 1000) };
  S.msgs.push(echo);
  // Sending is an explicit act: resume following even if they had scrolled up to read
  // history. Without this the reply would stream in off-screen, below the fold.
  el('transcript').follow.jump();
  // Only when the line CAME from the composer. A re-send carries its own text and
  // must leave whatever the user has typed since exactly where it is.
  if (!given) {
    input.value = '';
    draft.text = '';
    saveChatDraft(id, draft);
    VeilWorkspace.growPrompt(input);
  }
  clearAttach();
  // What the client currently knows about a turn. The next three lines throw it
  // away on the ASSUMPTION that this POST starts a fresh turn — but the POST can
  // come back 409 "already running", and then the assumption was wrong and the
  // reply that IS on screen was just erased. Snapshot before, rewind after: see
  // rewindStream.
  const snap = { stream: S.stream, openTool: S.openTool, cursor: S.cursor, rebased: 0 };
  resetStream();
  S.posting = true;
  setTurnUi(true);
  syncConvHeading();
  drawTranscript();

  const cursor = exists ? await readEventCursor(id) : 0;
  if (S.me !== account) return restoreDraft(submitted, id, attachment, account);
  snap.rebased = cursor;
  if (epoch === chatViewEpoch) S.cursor = cursor;

  try {
    await api.send(id, body);
    if (S.me !== account) return;
    if (epoch === chatViewEpoch) {
      S.posting = false;
      setTurnUi(true);
      startPoll();
    } else if (S.conv === id && !S.live) {
      openConv(id, false);
    }
    refreshConvs();
  } catch (e) {
    if (S.me !== account || epoch !== chatViewEpoch) return restoreDraft(submitted, id, attachment, account);
    S.posting = false;
    // 409 is its own thing and must NOT fall through to setTurnUi(false) — see onSendBusy.
    if (e.status === 409) return onSendBusy(e, text, opts, snap, attachment);
    setTurnUi(false);
    if (S.msgs.at(-1) === echo) S.msgs.pop();
    restoreDraft(submitted, id, attachment);
    syncConvHeading();
    // The 403 here is NOT "chat is admin-only" — that gate is gone (service.zig:292
    // opened postMessage to every authed user). The only 403 this route can still
    // produce is a banned account (http.zig:62,66), so the old label sent a
    // suspended user hunting for an admin setting that does not exist.
    failToast(e.status === 403 ? 'Account suspended' : 'Could not send', e.message);
    S.stream.status = 'Could not send. ' + (e.message || '');
    drawTranscript();
  }
}

/** THE bug that made the web client unsteerable.
 *
 *  A 409 means something is already running, and for the common case
 *  (service.zig:366-368) that something is THIS conversation's turn. The old
 *  handler answered it with setTurnUi(false) — the client then believed no turn
 *  was live while the server ran one, so every later attempt routed back into
 *  sendTurn, 409'd again, and no steer path was ever reachable. One Enter during
 *  a turn was enough to strand the conversation for its whole duration.
 *
 *  So: keep the live UI up, resume the poll, and hand the line to the running
 *  turn instead of throwing it away. The ONE 409 that does not mean "this
 *  conversation is busy" is the local-model budget (service.zig:431-435), where a
 *  DIFFERENT chat holds the machine's only local slot and this conversation is
 *  genuinely idle — steering there would write to a control file nobody reads. */
async function onSendBusy(e, text, opts, snap, attachment) {
  const id = S.conv, epoch = chatViewEpoch, account = S.me;
  const msg = String(e.message || '');
  const otherChat = /local model busy/i.test(msg);

  if (!otherChat) {
    // The turn we just erased is the turn the server says is running. Put its
    // partial reply, its tool chips and its read position back BEFORE anything
    // repaints, or steering reads as "the answer restarted mid-sentence".
    rewindStream(snap);
    setTurnUi(true);          // the server just said the turn IS running; believe it
    if (!S.poll) startPoll();  // and go back to watching it
    if (!attachment && !opts?.noSteer) {
      // Reuse the echo already in the transcript: the same words, delivered the
      // way a running turn accepts them. postSteer re-checks liveness itself, so
      // a stale 409 cannot strand the text here either.
      if (await postSteer(text, { echoed: true })) return;
    }
  } else {
    setTurnUi(false);
  }
  // Undeliverable: take the optimistic echo back out and give the words to the
  // person who typed them, rather than leaving a message in the transcript that
  // the model never saw.
  restoreDraft(text, id, attachment, account);
  if (epoch !== chatViewEpoch) return;
  dropEcho(text);
  toast('Busy', msg, 'err');
  drawTranscript();
}

/** Undo sendTurn's speculative stream and cursor reset after the POST turned
    out to be a 409 against a turn that is STILL RUNNING.
 *
 *  Stream and cursor are rewound TOGETHER, and that is what makes it safe: the
 *  snapshot's cursor is the byte offset the snapshot's stream already accounts
 *  for, so the next poll re-reads exactly the frames that were dropped — no gap,
 *  no double-application.
 *
 *  The one case it declines: if something polled while the POST was in flight it
 *  has already applied frames past `rebased` into the CURRENT stream, and those
 *  frames include `message` ones that append to S.msgs. Replaying those would
 *  duplicate messages, so the newer state wins and the old partial stays lost —
 *  strictly better than the alternative, and it is the rare path. */
function rewindStream(snap) {
  if (!snap) return;
  if (S.cursor !== snap.rebased) return;
  S.stream = snap.stream;
  S.openTool = snap.openTool;
  S.cursor = snap.cursor;
  if (S.stream.text) scheduleType();   // the reveal loop stopped when the text vanished
}

/** Remove the optimistic echo of `text` — only if it is still the last message,
    so a frame that arrived in between is never eaten. drawTranscript rebuilds
    from scratch whenever S.msgs shrinks below what it drew, so the node goes too. */
function dropEcho(text) {
  const last = S.msgs[S.msgs.length - 1];
  if (last && last.role === 'user' && last.content === text) S.msgs.pop();
}

/** Give an undelivered line back to the composer, without clobbering a newer draft. */
function restoreDraft(text, id = S.conv, attachment = null, account = S.me) {
  // A 401 can arrive after the optimistic echo emptied the composer. Only
  // restore that text to the session which actually submitted it.
  const drafts = account === S.me ? chatDrafts :
    expiredSession?.account === account ? expiredSession.drafts : null;
  if (!drafts) return;
  const draft = drafts.get(id) || { text: '', attach: null };
  // If typing continued while the request was in flight, keep both drafts.
  if (draft.text.trim() !== text.trim()) draft.text = draft.text.trim() ? text + '\n\n' + draft.text : text;
  if (!draft.attach) draft.attach = attachment;
  drafts.set(id, draft);
  if (account === S.me && id === S.conv) loadChatDraft();
  else if (account === S.me) drawConvRail();
}

/** Is a turn still running for the open conversation? Only asked when the
    /control answer did not say. null = could not find out. */
async function convIsLive() {
  if (!S.conv) return false;
  try {
    const j = await api.conv(S.conv);
    return !!j.live;
  } catch (e) {
    return null;
  }
}

/* ---------------- steering a live turn ----------------
   The engine drains control.jsonl between drive steps and folds a `steer` op in
   as a mid-turn user message (engine.zig:1160-1168, 5044-5053). The whole server
   half of this already worked; there was simply no way to reach it from here. */

/** Post the composer's line to the RUNNING turn. Falls back to an ordinary turn
    whenever there turns out to be nothing running to steer. */
async function steerTurn() {
  const input = el('input');
  if (!input || S.posting || S.poll?.stop) return;
  const submitted = input.value;
  const text = submitted.trim();
  if (!text) return;
  if (!S.conv || !S.live) return sendTurn();   // nothing in flight — this is just a message
  const conv = S.conv, epoch = chatViewEpoch, account = S.me;

  // An image cannot ride a control op (the route takes op + text only), so say so
  // rather than dropping it. The attachment stays put for the next real turn.
  const draft = draftFor(conv);
  if (draft.attach) toast('Image kept for your next message', 'The running turn accepts text instructions.', '');

  // THE ECHO, and it is not cosmetic: the engine persists a folded steer to
  // messages.jsonl (engine.zig:5051) but emits no `message` frame for it, and
  // applyFrame calls resetStream() on every assistant frame and on done — so
  // without this the user's line would be invisible until the conversation was
  // reloaded, which reads exactly like the steer was ignored.
  S.msgs.push({ role: 'user', content: text, ts: Math.floor(Date.now() / 1000) });
  input.value = '';
  draft.text = '';
  saveChatDraft(conv, draft);
  VeilWorkspace.growPrompt(input);
  updateCharCount();
  el('transcript').follow.jump();
  drawTranscript();

  // postSteer returns false for exactly one thing: the control POST itself failed
  // (server restarted mid-turn, session expired, connection dropped). Nothing was
  // delivered — so the same recovery onSendBusy already performs for the same
  // failure has to happen here too. Without it the composer stays empty and the
  // transcript keeps drawing a line the model was never given, which is precisely
  // the silent text-loss this whole path exists to remove.
  if (await postSteer(text, { echoed: true })) return;
  restoreDraft(submitted, conv, null, account);
  if (epoch !== chatViewEpoch) return;
  dropEcho(text);
  drawTranscript();
}

/** Deliver `text` to a running turn. Returns true when the words are on their way
    to the model — by steer OR by the ordinary-message fallback. */
async function postSteer(text, opts) {
  const conv = S.conv, epoch = chatViewEpoch, account = S.me;
  let live = null;                    // tri-state: true / false / unknown
  try {
    const j = await api.control(conv, { op: 'steer', text: text });
    if (j && typeof j.live === 'boolean') live = j.live;
  } catch (e) {
    if (account === S.me) failToast('Could not steer', e.message);
    return false;
  }
  if (epoch !== chatViewEpoch) return true;

  // The silent-loss window: a steer appended AFTER the turn ended sits in
  // control.jsonl, and the next turn snapshots its cursor past it — the words are
  // on disk, read by nobody, with no error anywhere. The server's `live` flag
  // closes it; an older server omits the field, so ask outright instead of hoping.
  if (live === null) live = await convIsLive();
  if (epoch !== chatViewEpoch) return true;

  if (live === false) {
    if (opts && opts.echoed) dropEcho(text);
    setTurnUi(false);
    stopPoll();
    // Same words, ordinary route. noSteer so a 409 here cannot send us back.
    await sendTurn({ text: text, noSteer: true });
    return true;
  }

  setTurnUi(true);
  if (!S.poll) startPoll();
  if (live === null) {
    // Neither the control answer nor the conversation could tell us. The steer is
    // written; say plainly that we could not confirm it will be read.
    toast('Posted', 'Could not confirm the turn is still running — re-send if nothing changes.', '');
  }
  drawTranscript();
  return true;
}

async function stopTurn() {
  const watch = S.poll;
  if (!S.conv || !watch || watch.stop) return;
  // Carry this one pending action with the reply across tab changes. A late
  // result must never change the buttons for a different conversation.
  const stop = { verifyAt: Infinity };
  watch.stop = stop;
  if (document.activeElement === el('stopBtn')) el('input')?.focus({ preventScroll: true });
  updateCharCount();
  el('turnStatus').textContent = 'Stopping…';
  try {
    const reply = await api.control(S.conv, { op: 'stop' });
    // live:false means the command won't be read. Check the saved conversation
    // immediately. Otherwise allow the server time to finish before checking
    // for a missing final event and offering another attempt.
    stop.verifyAt = reply.live === false ? 0 : Date.now() + 5000;
    if (S.poll?.stop !== stop) return;
    S.poll.checkIdle = true;
    pollEvents();
  } catch (_) {
    stop.verifyAt = 0;
    if (S.poll?.stop !== stop) return;
    S.poll.stop = null;
    S.poll.checkIdle = true;
    updateCharCount();
    el('turnStatus').textContent = 'Could not confirm Stop. Try again.';
  }
}

/* ---------------- the event poll ----------------
   Chat has NO server-sent events: the transport is a byte-cursor poll over
   events.jsonl (service.zig:171-225). `from=2^64-1` is a size probe that
   answers {ok,len} without shipping the backlog — that is how a client starts
   at the tail instead of replaying an old conversation's whole history. */

const CURSOR_PROBE = '18446744073709551615';

async function readEventCursor(id, watch) {
  try {
    const r = await req('/api/v1/chat/convs/' + encodeURIComponent(id) + '/events?from=' + CURSOR_PROBE, null, 8000);
    if (r.ok) {
      const j = await r.json();
      if (Number.isSafeInteger(j.len) && j.len >= 0) return j.len;
    } else if (watch) retryPoll(watch, r.status);
  } catch (_) {}
  // A failed size request is different from a brand new conversation.
  // Reading from zero would append the entire history a second time.
  return null;
}

function startPoll(checkIdle = false, stop = null) {
  stopPoll();
  S.poll = { timer: setInterval(pollEvents, 900), checkIdle, busy: false, retrying: false, stop };
  if (stop) {
    el('turnStatus').textContent = 'Stopping…';
    updateCharCount();
  }
  pollEvents();
}

function stopPoll(remember = false) {
  if (!S.poll) return;
  if (remember && S.conv && S.live && !S.posting) {
    pausedChats.set(S.conv, { cursor: S.cursor, messages: S.msgs, stream: S.stream, openTool: S.openTool, stop: S.poll.stop });
    if (pausedChats.size > pausedChatLimit) pausedChats.delete(pausedChats.keys().next().value);
  }
  clearInterval(S.poll.timer);
  S.poll = null;
}

function retryPoll(watch, status) {
  if (watch !== S.poll) return;
  // Deletion and loss of access need a user decision, not an endless retry.
  // Reuse the conversation's retry action and leave the composer intact.
  if (status === 403 || status === 404) {
    stopPoll();
    S.msgs = [];
    resetStream();
    S.convLoadError = status === 403 ? 'Access denied.' : 'This chat is no longer available.';
    setTurnUi(false);
    syncConvHeading();
    drawTranscript();
    return;
  }
  if (watch.retrying) return;
  watch.retrying = true;
  watch.checkIdle = true;
  el('turnStatus').textContent = 'Connection interrupted. Retrying…';
}

// A turn can finish during a disconnect or between loading history and
// attaching to the event log. Only read history when catching up or stopping.
async function checkIdleTurn(watch) {
  watch.checkIdle = false;
  let result;
  try {
    result = await api.conv(S.conv);
  } catch (e) {
    watch.checkIdle = true;
    retryPoll(watch, e.status);
    return;
  }
  if (watch !== S.poll) return;
  if (result.live === false && Array.isArray(result.messages)) {
    stopPoll();
    S.msgs = result.messages;
    resetStream();
    setTurnUi(false);
    syncConvHeading();
    el('transcript')._chatEpoch = null;
    drawTranscript();
    refreshConvs();
    return;
  }
  if (watch.stop?.verifyAt <= Date.now()) {
    watch.stop = null;
    watch.retrying = false;
    updateCharCount();
    el('turnStatus').textContent = 'Still running. Try Stop again.';
  }
}

async function pollEvents() {
  const watch = S.poll;
  if (!watch || watch.busy || !S.conv) return;
  if (document.hidden) return;   // a backgrounded tab must not poll
  watch.busy = true;
  try {
    if (S.cursor === null) {
      const tail = await readEventCursor(S.conv, watch);
      if (watch !== S.poll) return;
      if (tail === null) return retryPoll(watch);
      S.cursor = tail;
      watch.checkIdle = true;
    }
    const from = S.cursor;
    const r = await req('/api/v1/chat/convs/' + encodeURIComponent(S.conv) + '/events?from=' + from, null, 12000);
    if (!r.ok) return retryPoll(watch, r.status);
    const bytes = new Uint8Array(await r.arrayBuffer());
    if (watch !== S.poll) return;
    if (!bytes.length) {
      if (watch.checkIdle || watch.stop?.verifyAt <= Date.now()) await checkIdleTurn(watch);
      if (watch !== S.poll || watch.checkIdle) return;
    }
    if (watch.retrying) {
      watch.retrying = false;
      el('turnStatus').textContent = watch.stop ? 'Stopping…' : 'In progress';
    }
    if (!bytes.length) return;
    // Split before decoding. A page can end partway through a UTF-8 character,
    // and re-encoding the replacement character would move the byte cursor.
    const end = bytes.lastIndexOf(10) + 1;
    if (!end) {
      // A single frame larger than the service's page cap cannot be re-read
      // whole. Advance to avoid a permanent loop and check the saved reply.
      if (bytes.length >= (512 << 10)) {
        S.cursor = from + bytes.length;
        watch.checkIdle = true;
      }
      return;
    }
    S.cursor = from + end;
    const lines = new TextDecoder().decode(bytes.subarray(0, end)).split('\n');
    let touched = false;
    for (const line of lines) {
      const s = line.trim();
      if (!s) continue;
      let f;
      try { f = JSON.parse(s); } catch (e) { continue; }  // a complete line that is not JSON — skip it
      if (applyFrame(f)) touched = true;
      if (watch !== S.poll) break;
    }
    if (touched) drawTranscript();
    if (watch === S.poll && watch.stop?.verifyAt <= Date.now()) await checkIdleTurn(watch);
  } catch (_) {
    retryPoll(watch);
  } finally {
    watch.busy = false;
  }
}

function applyFrame(f) {
  switch (f.kind) {
    case 'token':
      S.stream.text += f.delta || '';
      scheduleType();           // reveal it smoothly rather than in poll-sized blocks
      return false;             // the rAF loop paints; a full redraw here would fight it
    case 'reasoning':
      S.stream.reasoning += f.delta || '';
      return false;             // thinking stays out of the transcript
    case 'status':
      S.stream.status = f.text || '';
      return true;
    case 'tool': {
      const prev = S.stream.tools.find((t) => t.tool === f.tool && t.state !== 'done' && t.state !== 'error');
      if (prev) {
        prev.state = f.state;
        prev.preview = f.preview || prev.preview;
        if (f.state === 'done' || f.state === 'error') prev.ended = Date.now();
      } else {
        S.stream.tools.push({ tool: f.tool, state: f.state, preview: f.preview || '', started: Date.now(), ended: 0 });
      }
      return true;
    }
    case 'message':
      // The committed message. Drop the optimistic echo of the same user text
      // so it does not appear twice.
      if (f.role === 'user') {
        const last = S.msgs[S.msgs.length - 1];
        if (last && last.role === 'user' && last.content === f.content) return false;
      }
      S.msgs.push({ role: f.role, content: f.content, ts: Math.floor(Date.now() / 1000) });
      if (f.role === 'assistant') resetStream();
      return true;
    case 'usage': {
      const st = el('turnStatus');
      if (st && f.text) st.textContent = f.text;
      return false;
    }
    case 'error':
      // Where a model/key/backend failure actually surfaces most of the time: the
      // POST returns 202 the moment the turn is spawned, so anything that goes
      // wrong DURING inference arrives here, not in sendTurn's catch.
      failToast('Turn error', f.err);
      S.stream.status = f.err || 'error';
      return true;
    case 'done':
      setTurnUi(false);
      stopPoll();
      resetStream();
      refreshConvs();
      return true;
    default:
      return false;
  }
}

/* A phone locks its screen mid-turn constantly. The byte cursor makes recovery
   exact: on resume we poll from where we stopped, replaying nothing and losing
   nothing. */
document.addEventListener('visibilitychange', () => {
  if (document.hidden) return;
  if (S.poll) {
    S.poll.checkIdle = true;
    pollEvents();
  }
});

function fmtBytes(n) {
  if (n < 1024) return n + ' B';
  if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
  return (n / 1048576).toFixed(1) + ' MB';
}

/* ============================================================ markdown
   mdRender() and highlightCode() are defined below this line. */

// ---- chat markdown ------------------------------------------------------------------------------
// A port of the desktop client's hand-written renderer (desk/src/mdutil.zig + renderMsg in main.zig) to
// the browser, so a transcript reads the same in both surfaces: same pragmatic GFM subset, same
// robustness contract — hostile or half-arrived input degrades to readable literals and NEVER throws
// (this runs on every poll tick against a growing string).
// SECURITY: the input is model output and tool results, i.e. untrusted. Every byte of user text goes
// through mdEsc; the only unescaped markup is what this file emits itself, and hrefs are scheme-checked.

const MD_ESC = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' };

function mdEsc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => MD_ESC[c]);
}

// btoa is latin1-only; percent-encode first so any code point round-trips through the copy button.
function mdB64(s) {
  return btoa(unescape(encodeURIComponent(String(s == null ? '' : s))));
}

// Only http/https/mailto (or a scheme-less relative ref) may become an href; null rejects the link.
// Control characters are dropped BEFORE the scheme test because "java\tscript:" still executes.
function mdSafeUrl(u) {
  let clean = '';
  for (const ch of String(u == null ? '' : u).trim()) {
    const cc = ch.charCodeAt(0);
    if (cc > 32 && cc !== 127) clean += ch;
  }
  const scheme = /^([a-z][a-z0-9+.\-]*):/.exec(clean.toLowerCase());
  if (!scheme) return clean; // relative / fragment / protocol-relative
  return scheme[1] === 'http' || scheme[1] === 'https' || scheme[1] === 'mailto' ? clean : null;
}

const mdIsAlnum = (c) => !!c && /[0-9A-Za-z]/.test(c);
// horizontal rule: 3+ of '-', '*' or '_', spaces allowed, nothing else
const mdIsHr = (tl) => /^(?:-\s*){3,}$|^(?:\*\s*){3,}$|^(?:_\s*){3,}$/.test(tl);
// the |---|:--:|---| row under a table header: only | - : and spaces, with at least one '-'
const mdIsTableSep = (tl) => tl.indexOf('-') >= 0 && /^[|\-: ]+$/.test(tl);
// strip the outer pipes so a plain '|' split yields exactly the cells
const mdCells = (tl) => tl.replace(/^\|/, '').replace(/\|$/, '').split('|').map((c) => c.trim());

// ---- inline grammar ------------------------------------------------------------------------------
// Phase A lifts `code` spans out verbatim into a masked buffer; phase B scans emphasis and links over
// that buffer. The mask is why markers inside inline code stay literal — phase B skips masked bytes.

function mdFenceRun(s, from, fence) {
  for (let i = from; i + fence <= s.length; i++) {
    if (s[i] === '`' && (fence === 1 || s[i + 1] === '`')) return i;
  }
  return -1;
}

function mdLiftCode(src) {
  const w = [];
  const m = [];
  let i = 0;
  while (i < src.length) {
    if (src[i] !== '`') { w.push(src[i]); m.push(false); i++; continue; }
    const fence = src[i + 1] === '`' ? 2 : 1;
    const close = mdFenceRun(src, i + fence, fence);
    if (close < 0) { // no closer — the backticks are literal text
      for (let k = 0; k < fence; k++) { w.push('`'); m.push(false); }
      i += fence;
      continue;
    }
    let body = src.slice(i + fence, close);
    // the `` ` `` convention: a symmetric pad space inside a doubled fence is trimmed
    if (fence === 2 && body.length >= 2 && body[0] === ' ' && body[body.length - 1] === ' ') body = body.slice(1, -1);
    for (const ch of body) { w.push(ch === '\n' || ch === '\t' ? ' ' : ch); m.push(true); }
    i = close + fence;
  }
  return { w, m };
}

// Is a viable CLOSING marker (outside code, non-space before it) ahead? An opener only activates when
// its pair exists — an unmatched ** stays literal instead of restyling the rest of the line.
function mdFindPair(w, m, from, marker, count) {
  for (let i = from; i + count <= w.length; i++) {
    if (m[i] || w[i] !== marker) continue;
    if (count === 2 && (w[i + 1] !== marker || m[i + 1])) continue;
    const prv = i > 0 ? w[i - 1] : ' ';
    if (prv !== ' ' && prv !== marker) return true;
  }
  return false;
}

// A well-formed "[label](url)" starting at `open`; null means the '[' is a literal.
function mdLinkAt(w, open) {
  let rb = open + 1;
  while (rb < w.length && w[rb] !== ']') {
    if (w[rb] === '[') return null; // nested bracket — the whole thing is literal
    rb++;
  }
  if (rb >= w.length || rb === open + 1 || w[rb + 1] !== '(') return null;
  // balanced-paren scan, so a link like .../X_(disambiguation) keeps its closing paren
  let rp = rb + 2;
  let depth = 1;
  while (rp < w.length) {
    if (w[rp] === '(') depth++;
    else if (w[rp] === ')' && --depth === 0) break;
    rp++;
  }
  if (rp >= w.length) return null;
  return { labelEnd: rb, next: rp + 1, url: w.slice(rb + 2, rp).join('') };
}

// Wrap one styled run. Nesting order is fixed (link outermost, code innermost) so every run is
// independently well-formed html no matter which flags are combined.
function mdWrap(text, st) {
  let h = mdEsc(text);
  if (st.code) h = '<code>' + h + '</code>';
  if (st.italic) h = '<em>' + h + '</em>';
  if (st.bold) h = '<strong>' + h + '</strong>';
  if (st.strike) h = '<del>' + h + '</del>';
  if (st.href) h = '<a href="' + mdEsc(st.href) + '" target="_blank" rel="noopener noreferrer nofollow">' + h + '</a>';
  return h;
}

const mdSameStyle = (a, b) =>
  a.bold === b.bold && a.italic === b.italic && a.code === b.code && a.strike === b.strike && a.href === b.href;

// Parse one source line's inline markup to html: `code`/``code`` (verbatim), **bold**/__bold__,
// *italic*/_italic_ (word-flanked, so snake_case and "a * b" survive), ~~strike~~, [label](url),
// ![alt](url) -> alt, bare http(s) autolinks, <br> -> a hard break. Unpaired markers stay literal.
function mdInline(src) {
  const { w, m } = mdLiftCode(String(src == null ? '' : src).replace(/\r/g, '').trim());
  const n = w.length;
  let out = '';
  let buf = '';
  let cur = { bold: false, italic: false, code: false, strike: false, href: null };
  const st = { bold: false, italic: false, code: false, strike: false, href: null };
  const flush = () => { if (buf) { out += mdWrap(buf, cur); buf = ''; } };
  const put = (ch, want) => {
    if (!mdSameStyle(cur, want)) { flush(); cur = Object.assign({}, want); }
    buf += ch;
  };
  const lastCh = () => (buf ? buf[buf.length - 1] : ' ');
  const codeOf = (over) => ({ bold: st.bold, italic: st.italic, code: !!over, strike: st.strike, href: st.href });

  let linkEnd = -1;    // index where an open link's label ends
  let linkResume = -1; // index to continue from (skips the "(url)" tail)
  let i = 0;
  while (i < n) {
    if (st.href && i === linkEnd) { st.href = null; i = linkResume; continue; }
    const c = w[i];
    if (m[i]) { put(c, codeOf(true)); i++; continue; } // inline code: verbatim, emphasis rides along
    // <br> family -> a real hard break
    if (c === '<' && /^<br\s*\/?>/i.test(w.slice(i, i + 8).join(''))) {
      while (buf && buf[buf.length - 1] === ' ') buf = buf.slice(0, -1);
      flush();
      out += '<br>';
      const gt = w.indexOf('>', i);
      i = gt < 0 ? n : gt + 1;
      continue;
    }
    // doubled markers: **bold** __bold__ ~~strike~~
    if ((c === '*' || c === '_' || c === '~') && i + 1 < n && w[i + 1] === c && !m[i + 1]) {
      const strike = c === '~';
      if (!(strike ? st.strike : st.bold)) {
        if ((i + 2 < n ? w[i + 2] : ' ') !== ' ' && mdFindPair(w, m, i + 2, c, 2)) {
          if (strike) st.strike = true; else st.bold = true;
          i += 2;
          continue;
        }
      } else if (lastCh() !== ' ') {
        if (strike) st.strike = false; else st.bold = false;
        i += 2;
        continue;
      }
      put(c, codeOf(false)); // literal marker — the loop revisits the second character
      i++;
      continue;
    }
    // single * / _ -> italic (word-flanked; snake_case underscores survive)
    if (c === '*' || c === '_') {
      const prv = lastCh();
      const nxt = i + 1 < n ? w[i + 1] : ' ';
      if (!st.italic) {
        if (!(c === '_' && mdIsAlnum(prv)) && nxt !== ' ' && nxt !== c && mdFindPair(w, m, i + 1, c, 1)) {
          st.italic = true;
          i++;
          continue;
        }
      } else if (!(c === '_' && mdIsAlnum(nxt)) && prv !== ' ') {
        st.italic = false;
        i++;
        continue;
      }
      put(c, codeOf(false));
      i++;
      continue;
    }
    // [label](url) and ![alt](url) — an image degrades to its alt text, matching the desk
    if (!st.href && (c === '[' || (c === '!' && w[i + 1] === '[' && !m[i + 1]))) {
      const open = c === '!' ? i + 1 : i;
      const lk = mdLinkAt(w, open);
      if (lk) {
        const sp = lk.url.trim().indexOf(' ');
        const u = sp >= 0 ? lk.url.trim().slice(0, sp) : lk.url.trim(); // drop a `"title"` tail
        const safe = u ? mdSafeUrl(u) : null;
        if (safe !== null) {
          flush();
          st.href = safe;
          linkEnd = lk.labelEnd;
          linkResume = lk.next;
          i = open + 1;
          continue;
        }
        // rejected scheme: keep the LABEL as plain text, swallow the url so no href is ever emitted
        for (let k = open + 1; k < lk.labelEnd; k++) put(w[k], codeOf(false));
        i = lk.next;
        continue;
      }
    }
    // bare autolink
    if (!st.href && c === 'h' && /^https?:\/\//.test(w.slice(i, i + 8).join(''))) {
      let end = i;
      while (end < n && w[end] !== ' ' && !m[end]) end++;
      while (end > i && '.,;:!?)"\''.indexOf(w[end - 1]) >= 0) end--; // trailing sentence punctuation isn't url
      const safe = mdSafeUrl(w.slice(i, end).join(''));
      if (end > i + 8 && safe !== null) {
        const want = { bold: st.bold, italic: st.italic, code: st.code, strike: st.strike, href: safe };
        for (let k = i; k < end; k++) put(w[k], want); // one run: the url's _ and * are literal bytes
        i = end;
        continue;
      }
    }
    if (c === ' ' && lastCh() === ' ') { i++; continue; } // collapse space runs outside code
    put(c, codeOf(false));
    i++;
  }
  while (buf && buf[buf.length - 1] === ' ') buf = buf.slice(0, -1);
  flush();
  return out;
}

// ---- block grammar -------------------------------------------------------------------------------

// Nesting depth from leading whitespace: 2 spaces (or one tab) per level, capped at 3 like the desk.
function mdListDepth(raw) {
  let sp = 0;
  for (const c of raw) {
    if (c === ' ') sp++;
    else if (c === '\t') sp += 2;
    else break;
  }
  return Math.min(sp >> 1, 3);
}

// "N. " / "N) " with up to 3 digits -> the marker length, else 0.
function mdOrdLen(tl) {
  const m = /^(\d{1,3})[.)] /.exec(tl);
  return m ? m[0].length : 0;
}

const mdIsItem = (tl) => tl.startsWith('- ') || tl.startsWith('* ') || tl.startsWith('+ ') || mdOrdLen(tl) > 0;

function codeBlockHtml(code, lang, index, highlight = true) {
  return '<div class="code-block"><div class="code-head"><span class="code-lang">' + mdEsc(lang || 'text') +
    '</span><button class="code-copy" data-code-idx="' + index + '" data-raw="' + mdEsc(mdB64(code)) +
    '">copy</button></div><pre><code>' + (highlight ? highlightCode(code, lang) : mdEsc(code)) + '</code></pre></div>';
}

/// Render a whole markdown message to html. Line-oriented like the desk renderer: every source line is a
/// block candidate, so a single newline inside a paragraph is a real line break (<br>) — chat text relies
/// on that — and a blank line separates paragraphs.
function mdRender(src) {
  const lines = String(src == null ? '' : src).replace(/\r/g, '').split('\n');
  const out = [];
  const stack = []; // open lists: { depth, ordered, li }
  let codeIdx = 0;
  const closeTop = () => {
    const top = stack.pop();
    if (top.li) out.push('</li>');
    out.push(top.ordered ? '</ol>' : '</ul>');
  };
  const closeLists = () => { while (stack.length) closeTop(); };

  let i = 0;
  while (i < lines.length) {
    const raw = lines[i];
    const tl = raw.trim();

    // fenced code block, grouped by lookahead to the closing fence. An UNCLOSED fence still renders to
    // the end of input: while streaming, the last fence is usually incomplete, and dropping it would
    // make the tail of every reply flicker in and out as tokens arrive.
    if (tl.startsWith('```')) {
      closeLists();
      let j = i + 1;
      while (j < lines.length && !lines[j].trim().startsWith('```')) j++;
      const lang = tl.slice(3).replace(/[`\s]/g, '').toLowerCase();
      const code = lines.slice(i + 1, j).join('\n');
      out.push(codeBlockHtml(code, lang, codeIdx++));
      i = j + 1;
      continue;
    }
    if (mdIsHr(tl)) { closeLists(); out.push('<hr>'); i++; continue; }
    // GFM table: a pipe row whose NEXT line is the |---|---| separator. Wrapped so css can give the
    // table its own horizontal scroll — the desk pans wide tables rather than amputating cells.
    if (tl.indexOf('|') >= 0 && i + 1 < lines.length && mdIsTableSep(lines[i + 1].trim())) {
      closeLists();
      const align = mdCells(lines[i + 1].trim()).map((c) => {
        const l = c.startsWith(':');
        const r = c.endsWith(':');
        return l && r ? 'center' : r ? 'right' : l ? 'left' : '';
      });
      const sty = (k) => (align[k] ? ' style="text-align:' + align[k] + '"' : '');
      const head = mdCells(tl);
      let h = '<div class="table-wrap"><table><thead><tr>';
      for (let k = 0; k < head.length; k++) h += '<th' + sty(k) + '>' + mdInline(head[k]) + '</th>';
      h += '</tr></thead><tbody>';
      let j = i + 2;
      while (j < lines.length && lines[j].trim().indexOf('|') >= 0) {
        const row = lines[j].trim();
        if (!mdIsTableSep(row)) {
          const cells = mdCells(row);
          h += '<tr>';
          for (let k = 0; k < head.length; k++) h += '<td' + sty(k) + '>' + mdInline(cells[k] || '') + '</td>';
          h += '</tr>';
        }
        j++;
      }
      out.push(h + '</tbody></table></div>');
      i = j;
      continue;
    }
    const hm = /^(#{1,6})\s*(.*)$/.exec(tl); // ATX heading
    if (hm) {
      closeLists();
      out.push('<h' + hm[1].length + '>' + mdInline(hm[2]) + '</h' + hm[1].length + '>');
      i++;
      continue;
    }
    // blockquote — consecutive '>' lines fold into one quote, hard-broken like a paragraph
    if (tl.startsWith('>')) {
      closeLists();
      const parts = [];
      while (i < lines.length && lines[i].trim().startsWith('>')) {
        parts.push(mdInline(lines[i].trim().slice(1).replace(/^ /, '')));
        i++;
      }
      out.push('<blockquote>' + parts.join('<br>') + '</blockquote>');
      continue;
    }
    if (!tl) {
      // A blank line ends a PARAGRAPH, but between two list items it does not end
      // the LIST — that is a "loose" list, and it is what a model writes when the
      // items are more than a few words. Closing on the blank line started a fresh
      // <ol> per item, so "1. 2. 3." rendered as "1. 1. 1.". Only close when what
      // follows is genuinely not another item.
      var k = i + 1;
      while (k < lines.length && !lines[k].trim()) k++;
      const continues = k < lines.length && stack.length > 0 && mdIsItem(lines[k].trim());
      if (!continues) closeLists();
      i++;
      continue;
    }

    // list item: bullet, task or ordered, with indent-based nesting
    if (mdIsItem(tl)) {
      const ordLen = mdOrdLen(tl);
      const ordered = ordLen > 0;
      const depth = mdListDepth(raw);
      while (stack.length && stack[stack.length - 1].depth > depth) closeTop();
      let top = stack[stack.length - 1];
      if (top && top.depth === depth && top.ordered !== ordered) { closeTop(); top = stack[stack.length - 1]; }
      if (!top || top.depth < depth) {
        // a deeper list opens INSIDE the parent's still-open <li> — that is what makes nesting valid html
        out.push(ordered ? '<ol>' : '<ul>');
        stack.push({ depth, ordered, li: false });
      } else if (top.li) {
        out.push('</li>');
        top.li = false;
      }
      let body = ordered ? tl.slice(ordLen) : tl.slice(2);
      let box = '';
      const tm = !ordered && /^\[([ xX])\](\s|$)/.exec(body);
      if (tm) {
        box = '<input type="checkbox" disabled' + (tm[1] === ' ' ? '' : ' checked') + '> ';
        body = body.slice(3).replace(/^\s+/, '');
      }
      out.push('<li' + (box ? ' class="task"' : '') + '>' + box + mdInline(body));
      stack[stack.length - 1].li = true;
      i++;
      continue;
    }
    // plain prose — consecutive lines join into one paragraph with hard breaks between them
    closeLists();
    const para = [];
    while (i < lines.length) {
      const t2 = lines[i].trim();
      if (!t2 || t2.startsWith('```') || t2.startsWith('>') || t2.startsWith('#') || mdIsHr(t2) || mdIsItem(t2)) break;
      if (t2.indexOf('|') >= 0 && i + 1 < lines.length && mdIsTableSep(lines[i + 1].trim())) break;
      para.push(mdInline(t2));
      i++;
    }
    if (para.length) out.push('<p>' + para.join('<br>') + '</p>');
    else i++; // defensive: never let the outer loop stall on a line no branch consumed
  }
  closeLists();
  return out.join('');
}

// ---- syntax highlighting -------------------------------------------------------------------------
// CONTRACT: `code` is RAW text, never pre-escaped. This function escapes internally, so there is exactly
// one escaping layer — mdRender hands it the fence body verbatim.
//
// Regex-based, not a real tokenizer. The one correctness property that matters: comment and string rules
// come FIRST in the alternation, and a combined alternation matches leftmost-first, so a keyword inside a
// string literal is never re-coloured.

const SYN_WORDS = {
  js: { kw: 'const let var function return if else for while do break continue new class extends super this typeof instanceof in of delete void yield async await try catch finally throw switch case default import export from as static get set with debugger interface type enum namespace declare implements readonly public private protected abstract satisfies keyof infer', ty: 'string number boolean any unknown never object symbol bigint true false null undefined Array Object Promise Map Set JSON Math Date RegExp Error String Number Boolean console window document' },
  python: { kw: 'def class return if elif else for while break continue pass import from as with try except finally raise lambda yield global nonlocal assert del in is not and or async await match case', ty: 'int float str bool list dict set tuple bytes object type self cls None True False Exception ValueError TypeError KeyError print len range enumerate zip open super property staticmethod classmethod' },
  zig: { kw: 'const var fn pub return if else while for switch break continue defer errdefer try catch orelse comptime inline struct enum union error test unreachable and or usingnamespace async await suspend resume export extern packed align threadlocal noalias volatile allowzero anytype linksection callconv opaque nosuspend', ty: 'u1 u8 u16 u32 u64 u128 usize i8 i16 i32 i64 i128 isize f16 f32 f64 f80 f128 bool void type noreturn anyerror anyopaque anyframe c_int c_uint c_long c_ulong c_char null true false undefined std' },
  rust: { kw: 'fn let mut const static struct enum impl trait for while loop if else match return break continue use mod pub crate super as ref move where type dyn unsafe async await extern in yield', ty: 'i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 usize isize f32 f64 bool char str String Vec Option Result Box Rc Arc RefCell HashMap HashSet Some None Ok Err Self self true false' },
  go: { kw: 'func var const type struct interface package import return if else for range switch case default break continue go defer chan map select fallthrough goto', ty: 'int int8 int16 int32 int64 uint uint8 uint16 uint32 uint64 uintptr float32 float64 complex64 complex128 string bool byte rune error any nil true false make new len cap append copy delete panic recover' },
  c: { kw: 'if else for while do switch case default break continue return goto sizeof typedef struct union enum static const volatile extern register inline auto restrict class public private protected virtual override final template typename namespace using new delete this operator try catch throw constexpr explicit friend mutable noexcept', ty: 'void char short int long float double signed unsigned bool size_t ssize_t ptrdiff_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t FILE NULL nullptr true false std string vector map' },
  sql: { ci: true, kw: 'select from where insert into values update set delete create table drop alter add index view join left right inner outer full cross on group by order having limit offset union all distinct as and or not null is like ilike between exists case when then else end primary foreign key references default unique constraint begin commit rollback with returning asc desc count sum avg min max coalesce cast', ty: 'int integer bigint smallint serial bigserial varchar char text boolean date timestamp timestamptz time interval numeric decimal real double precision json jsonb uuid blob bytea array' },
  bash: { kw: 'if then else elif fi for while until do done case esac function return in select break continue local export readonly declare typeset shift eval exec source alias unalias unset trap set let time', ty: 'echo printf read cd pwd ls cat grep sed awk cut sort uniq head tail wc cp mv rm mkdir rmdir touch chmod chown ln find xargs tar gzip curl wget ssh scp git npm npx node python python3 pip cargo zig go make docker kubectl systemctl sudo test true false' },
  yaml: { kw: 'true false null yes no on off', ty: '' },
  json: { kw: 'true false null', ty: '' },
  css: { kw: '', ty: '' },
  html: { kw: '', ty: '' },
  text: { kw: '', ty: '' },
};

const SYN_ALIAS = {
  javascript: 'js', typescript: 'js', ts: 'js', jsx: 'js', tsx: 'js', mjs: 'js', node: 'js',
  py: 'python', python3: 'python', rs: 'rust', golang: 'go',
  cpp: 'c', 'c++': 'c', cc: 'c', h: 'c', hpp: 'c', java: 'c', cs: 'c', csharp: 'c', kotlin: 'c', swift: 'c',
  shell: 'bash', sh: 'bash', zsh: 'bash', console: 'bash', terminal: 'bash', powershell: 'bash', ps1: 'bash',
  yml: 'yaml', toml: 'yaml', ini: 'yaml', conf: 'yaml', scss: 'css', less: 'css',
  xml: 'html', svg: 'html', vue: 'html', postgres: 'sql', postgresql: 'sql', mysql: 'sql', sqlite: 'sql',
  md: 'text', markdown: 'text', diff: 'text', log: 'text', plaintext: 'text', txt: 'text', '': 'text',
};

const SYN_SETS = {};
function synSet(lang, which) {
  const key = lang + ':' + which;
  if (!SYN_SETS[key]) SYN_SETS[key] = new Set((SYN_WORDS[lang][which] || '').split(' ').filter(Boolean));
  return SYN_SETS[key];
}

// Rule sources. Every sub-group MUST be non-capturing: the tokenizer maps capture-group index to rule.
const SYN_STR_D = '"(?:\\\\.|[^"\\\\\\n])*"?';   // double quotes may stay open (streaming / wrapped lines)
const SYN_STR_S = "'(?:\\\\.|[^'\\\\\\n])*'";    // single quotes must close, so prose apostrophes don't run
const SYN_CHR = "'(?:\\\\[^\\n]|[^'\\\\\\n])'";  // a CHAR literal is exactly one char — a rust lifetime
                                                 // (&'a str) then can't swallow up to the next quote
const SYN_TPL = '`(?:\\\\.|[^`\\\\])*`?';
const SYN_NUM = '\\b(?:0[xXbBoO][0-9a-fA-F_]+|\\d[\\d_]*(?:\\.[\\d_]+)?(?:[eE][+-]?\\d+)?)\\b';
const SYN_FN = '[A-Za-z_$][\\w$]*(?=\\s*\\()';
const SYN_ID = '[A-Za-z_$][\\w$]*';
const SYN_BLOCK_C = '\\/\\*[\\s\\S]*?(?:\\*\\/|$)';

// ORDER IS THE CONTRACT: comments, then strings, then numbers, then words.
function synRules(lang) {
  const rules = [];
  if (lang === 'html') {
    rules.push({ src: '<!--[\\s\\S]*?(?:-->|$)', cls: 'syn-comment' });
    rules.push({ src: SYN_STR_D, cls: 'syn-string' }, { src: SYN_STR_S, cls: 'syn-string' });
    rules.push({ src: '(?:<\\/?)[A-Za-z][\\w:-]*', cls: 'syn-keyword' });
    rules.push({ src: '[A-Za-z-]+(?=\\s*=)', cls: 'syn-type' });
    return rules;
  }
  if (lang === 'css') {
    rules.push({ src: SYN_BLOCK_C, cls: 'syn-comment' });
    rules.push({ src: SYN_STR_D, cls: 'syn-string' }, { src: SYN_STR_S, cls: 'syn-string' });
    rules.push({ src: '@[A-Za-z-]+', cls: 'syn-keyword' });
    rules.push({ src: '[.#][A-Za-z_-][\\w-]*', cls: 'syn-function' });
    rules.push({ src: '[A-Za-z-]+(?=\\s*:)', cls: 'syn-type' });
    rules.push({ src: '(?:#[0-9a-fA-F]{3,8}|' + SYN_NUM + '(?:px|em|rem|%|vh|vw|s|ms|deg|fr)?)', cls: 'syn-number' });
    return rules;
  }
  const hash = lang === 'python' || lang === 'yaml' || lang === 'bash';
  if (lang === 'python') rules.push({ src: '(?:"""|\'\'\')[\\s\\S]*?(?:"""|\'\'\'|$)', cls: 'syn-string' });
  rules.push({ src: (hash ? '#' : lang === 'sql' ? '\\-\\-' : '\\/\\/') + '[^\\n]*', cls: 'syn-comment' });
  if (!hash && lang !== 'zig') rules.push({ src: SYN_BLOCK_C, cls: 'syn-comment' });
  if (lang === 'zig') rules.push({ src: '\\\\\\\\[^\\n]*', cls: 'syn-string' }); // zig \\ multiline string
  const charLit = lang === 'rust' || lang === 'c' || lang === 'zig' || lang === 'go';
  rules.push({ src: SYN_STR_D, cls: 'syn-string' }, { src: charLit ? SYN_CHR : SYN_STR_S, cls: 'syn-string' });
  if (lang === 'js' || lang === 'bash') rules.push({ src: SYN_TPL, cls: 'syn-string' });
  if (lang === 'yaml') rules.push({ src: '^[ \\t-]*[A-Za-z_][\\w.-]*(?=\\s*:)', cls: 'syn-type' });
  if (lang === 'bash') rules.push({ src: '\\$(?:\\{[^}\\n]*\\}|[A-Za-z_]\\w*|[0-9@*#?])', cls: 'syn-type' });
  rules.push({ src: SYN_NUM, cls: 'syn-number' });
  const kw = synSet(lang, 'kw');
  const ty = synSet(lang, 'ty');
  const ci = !!SYN_WORDS[lang].ci; // sql keywords are conventionally upper-case
  const word = (t) => {
    const k = ci ? t.toLowerCase() : t;
    return kw.has(k) ? 'syn-keyword' : ty.has(k) ? 'syn-type' : null;
  };
  rules.push({ src: SYN_FN, cls: (t) => word(t) || 'syn-function' });
  rules.push({ src: SYN_ID, cls: (t) => word(t) || 'syn-default' });
  return rules;
}

const SYN_RE = {};
function synRe(lang) {
  if (!SYN_RE[lang]) {
    const rules = synRules(lang);
    SYN_RE[lang] = { re: new RegExp(rules.map((r) => '(' + r.src + ')').join('|'), 'gm'), rules };
  }
  return SYN_RE[lang];
}

function synSpan(cls, text) {
  if (!text) return '';
  if (cls === 'syn-default' && !text.trim()) return mdEsc(text); // don't wrap bare whitespace
  return '<span class="' + cls + '">' + mdEsc(text) + '</span>';
}

/// Highlight RAW source `code` for `lang`, returning html with syn-* spans. An unrecognised language
/// falls back to the generic c-like pass, so comments/strings/numbers still read correctly.
function highlightCode(code, lang) {
  const src = String(code == null ? '' : code);
  let key = String(lang == null ? '' : lang).trim().toLowerCase();
  key = SYN_ALIAS[key] || key;
  if (!SYN_WORDS[key]) key = 'js';
  const { re, rules } = synRe(key);
  re.lastIndex = 0;
  let out = '';
  let last = 0;
  let pend = ''; // run of unclassified text, merged into ONE span instead of one per word
  const flushPend = () => { out += synSpan('syn-default', pend); pend = ''; };
  let m;
  while ((m = re.exec(src)) !== null) {
    if (m[0] === '') { re.lastIndex++; continue; } // a zero-width match would spin forever
    if (m.index > last) pend += src.slice(last, m.index);
    let gi = 1;
    while (gi <= rules.length && m[gi] === undefined) gi++;
    const rule = rules[gi - 1];
    const cls = typeof rule.cls === 'function' ? rule.cls(m[gi]) : rule.cls;
    if (cls === 'syn-default') pend += m[gi];
    else { flushPend(); out += synSpan(cls, m[gi]); }
    last = re.lastIndex;
  }
  pend += src.slice(last);
  flushPend();
  return out;
}

boot();
