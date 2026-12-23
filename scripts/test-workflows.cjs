// Run against a freshly built server, e.g. node --test scripts/test-workflows.cjs
// Requires playwright-core. GARRETT_TEST_BROWSER selects chrome (default), msedge,
// chromium, firefox or webkit. GARRETT_TEST_EXE overrides zig-out/bin/garrett.
const { before, after, test } = require('node:test');
const assert = require('node:assert/strict');
const { spawn, execFile } = require('node:child_process');
const exec = require('node:util').promisify(execFile);
const { randomUUID } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs/promises');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { chromium, firefox, webkit } = require('playwright-core');

const root = path.resolve(__dirname, '..');
const suffix = process.platform === 'win32' ? '.exe' : '';
const admin = 'workflows@example.invalid';
const password = randomUUID();
const registrationOpen = process.env.GARRETT_TEST_REGISTRATION === '1';
let dir, server, browser, origin, env;

// Keep OAuth and hosted inference inside this disposable test environment.
const modelCalls = [];
let dashboardService;
const clockQuestion = 'Calendar date?';
const clockCalls = [];
const testAccess = 'gto_' + 'ab'.repeat(32);
// The signed-in account's hosted security tools, listed only while a test sets them.
let hostedTools;
const hostedLists = [];
const hostedBelts = [];
const hostedPrompt = 'Check the hosted lookup for example.invalid';
const service = require('node:http').createServer(async (req, res) => {
  const json = data => {
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify(data));
  };
  let body = '';
  for await (const chunk of req) body += chunk;
  if (req.url === '/register') return json({ client_id: 'gpc_' + randomUUID() });
  if (req.url === '/token') return json({
    access_token: testAccess, refresh_token: 'gtr_' + 'cd'.repeat(32), expires_in: 3600,
  });
  if (req.url === '/revoke') return json({ ok: true });
  if (req.headers.authorization !== 'Bearer ' + testAccess) {
    res.statusCode = 401;
    return json({ error: 'Unexpected test identity' });
  }
  if (hostedTools && req.url === '/mcp' && JSON.parse(body).method === 'tools/list') {
    hostedLists.push(req.url);
    return json({jsonrpc:'2.0', id: JSON.parse(body).id, result:{tools: hostedTools}});
  }
  if (dashboardService && req.url === '/mcp') {
    const {id, params} = JSON.parse(body);
    if (params?.name?.startsWith('garrett_chat_')) {
      const structuredContent = dashboardService(params.name, params.arguments);
      return json({jsonrpc:'2.0', id, result:{structuredContent}});
    }
  }
  if (req.url === '/v1/models') return json({
    data: [{ id: 'cyber-general-1', context_window: 131072, max_output_tokens: 4096 }],
  });
  if (req.url !== '/v1/chat/completions') {
    res.statusCode = 404;
    return json({ error: 'Unknown test route' });
  }
  const { model, stream, messages, tools } = JSON.parse(body);
  modelCalls.push(model);
  const message = { role: 'assistant', content: 'The host answered.' };
  if (messages.some(m => m.role === 'user' && m.content === clockQuestion)) {
    const stamp = messages.filter(m => m.role === 'system').map(m => m.content).join('\n')
      .match(/Host date and time at turn start: (.+)\./)?.[1];
    if (messages.at(-1).content?.includes('ALREADY been sent')) {
      clockCalls.push({ phase: 'review', stamp });
      message.content = 'The answer claims the entry is dated December 12, 2020, which is a future date.';
    } else if (tools?.length && !messages.some(m => m.role === 'tool')) {
      // The reviewer runs only for substantial replies that used a tool.
      clockCalls.push({ phase: 'request', stamp });
      message.content = '';
      message.tool_calls = [{ index: 0, id: 'call_list', type: 'function',
        function: { name: 'list_dir', arguments: '{"path":"."}' } }];
    } else if (!tools?.length) {
      message.content = 'DONE';
    } else {
      clockCalls.push({ phase: 'answer', stamp });
      message.content = 'The entry is dated December 12, 2020. ' + 'This example uses the date printed on the calendar entry. '.repeat(4);
    }
  }
  if (messages.some(m => m.role === 'user' && typeof m.content === 'string' && m.content.includes(hostedPrompt))) {
    hostedBelts.push((tools || []).map(tool => tool.function?.name).filter(name => name?.startsWith('security_')));
    if (!tools?.length) message.content = 'DONE';
  }
  const finish_reason = message.tool_calls ? 'tool_calls' : 'stop';
  if (!stream) return json({ choices: [{ message, finish_reason }] });
  res.setHeader('Content-Type', 'text/event-stream');
  res.end('data: ' + JSON.stringify({ choices: [{ index: 0, delta: message, finish_reason }] }) + '\n\ndata: [DONE]\n\n');
});

before(async () => {
  // Copy the pair to a private install so even executable-relative state is isolated.
  dir = await fs.mkdtemp(path.join(os.tmpdir(), 'garrett-test-'));
  const exe = path.join(dir, 'garrett' + suffix);
  await fs.mkdir(path.join(dir, 'bin'));
  await fs.copyFile(process.env.GARRETT_TEST_EXE || path.join(root, 'zig-out', 'bin', 'garrett' + suffix), exe);
  await fs.copyFile(path.join(root, 'bin', 'neuron' + suffix), path.join(dir, 'bin', 'neuron' + suffix));
  const socket = net.createServer().listen(0, '127.0.0.1');
  await once(socket, 'listening');
  const port = socket.address().port;
  socket.close();
  await once(socket, 'close');
  origin = 'http://127.0.0.1:' + port;
  env = {
    HOME: dir, USERPROFILE: dir, LOCALAPPDATA: dir, APPDATA: dir,
    NL_PORT: String(port), NL_BIND: '127.0.0.1', NEURON_LOOPS_DATA: path.join(dir, 'data'),
    NL_ADMIN_EMAIL: admin, NL_ADMIN_PASSWORD: password, NL_TUNNEL: '0', NL_NO_OLLAMA_TUNE: '1',
    NL_OPEN_REGISTRATION: registrationOpen ? '1' : '0',
  };
  for (const key of ['PATH', 'SystemRoot', 'WINDIR', 'TEMP', 'TMP', 'ComSpec', 'PATHEXT']) {
    if (process.env[key]) env[key] = process.env[key];
  }
  service.listen(0, '127.0.0.1');
  await once(service, 'listening');
  const provider = 'http://127.0.0.1:' + service.address().port;
  env.NL_GARRETT_OAUTH_ISSUER = provider;
  env.NL_GARRETT_MCP_URL = provider + '/mcp';
  server = spawn(exe, ['--server-only'], { cwd: dir, env, windowsHide: true, stdio: ['ignore', 'ignore', 'pipe'] });
  let log = '';
  server.stderr.on('data', chunk => { log = (log + chunk).slice(-1800); });
  await once(server, 'spawn');
  for (let i = 0; ; i++) {
    if (server.exitCode != null || i === 100) throw new Error('Server did not start. ' + log);
    const res = await fetch(origin + '/api/v1/health', { signal: AbortSignal.timeout(1000) }).catch(() => null);
    if (res?.ok) break;
    await delay(100);
  }
  const channel = process.env.GARRETT_TEST_BROWSER || 'chrome';
  if (channel === 'firefox') browser = await firefox.launch();
  else if (channel === 'webkit') browser = await webkit.launch();
  else browser = await chromium.launch({ channel });
});

after(async () => {
  service.close();
  await browser?.close();
  if (server?.pid && server.exitCode == null && server.signalCode == null) {
    const closed = once(server, 'exit');
    server.kill();
    await closed;
  }
  if (dir && path.dirname(dir) === path.resolve(os.tmpdir()) && path.basename(dir).startsWith('garrett-test-')) {
    await fs.rm(dir, { recursive: true, maxRetries: 5 });
  }
});

async function openConsole(t, width = 1280, height = 800, hasTouch = false, context = null) {
  const page = context ? await context.newPage()
    : await browser.newPage({ viewport: { width, height }, hasTouch, serviceWorkers: 'block' });
  if (context) await page.setViewportSize({ width, height });
  const errors = [];
  page.on('pageerror', e => errors.push(e.stack || e.message));
  t.after(async () => {
    await page.close();
    assert.deepEqual(errors, []);
  });
  page.setDefaultTimeout(5000);
  await page.route('**/*', route => new URL(route.request().url()).origin === origin ? route.continue() : route.abort());
  await page.goto(origin);
  await page.waitForSelector(context ? '#auEmail, #outBtn' : '#auEmail');
  return page;
}

async function login(page, email = admin, pass = password) {
  await page.fill('#auEmail', email);
  await page.fill('#auPass', pass);
  await page.press('#auPass', 'Enter');
  await page.waitForSelector('#outBtn');
}

async function reloadAfterLogin(page) {
  // Let the initial conversation request finish before navigating away.
  const listing = (await page.requests()).findLast(r => r.url() === origin + '/api/v1/chat/convs');
  if (listing) await (await listing.response())?.finished();
  await page.reload();
}

async function signIn(t, width, height) {
  const page = await openConsole(t, width, height);
  await login(page);
  return page;
}

async function createMember(page, email, pass) {
  const response = await page.request.post(origin + '/api/v1/admin/users', { data: { email, password: pass } });
  assert.equal(response.status(), 201);
}

async function largeText(page) {
  await page.evaluate(() => document.documentElement.style.setProperty('--text-scale', '1.25'));
}

async function checkSessionOnFocus(page) {
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
}

async function switchAway(page) {
  if (await page.isVisible('#backBtn')) await page.click('#backBtn');
  await page.click('#newConv');
}

async function returnToChat(page, id) {
  await page.waitForSelector('#chatRoot');
  if (await page.isVisible('#backBtn')) await page.click('#backBtn');
  await page.click('[data-conv="' + id + '"]');
}

test('browser link stays disconnected after a wake-up or restart and respects a chosen port', async t => {
  // Run the popup and worker in a disposable page. Stub the extension-only APIs
  // and every network call so discovery cannot pair with a real local browser.
  const page = await browser.newPage({ viewport: { width: 320, height: 540 }, serviceWorkers: 'block' });
  const errors = [];
  page.on('pageerror', err => errors.push(err.message));
  t.after(async () => {
    await page.close();
    assert.deepEqual(errors, []);
  });
  page.setDefaultTimeout(4000);
  const files = new Set(['popup.html', 'popup.js', 'background.js']);
  await page.route('**/*', route => {
    const url = new URL(route.request().url());
    const file = url.pathname.slice(1);
    if (url.origin !== origin || !files.has(file)) return route.abort();
    return route.fulfill({ path: path.join(root, 'extension', file) });
  });
  await page.addInitScript(() => {
    const ignore = { addListener() {} };
    const storage = {
      async get() { return JSON.parse(localStorage.link || '{"disconnected":true}'); },
      async set(change) { localStorage.link = JSON.stringify({ ...await this.get(), ...change }); },
      async remove(keys) {
        const saved = await this.get();
        for (const key of [keys].flat()) delete saved[key];
        localStorage.link = JSON.stringify(saved);
      },
    };
    let handle;
    const sender = { id: 'fixture', url: location.href };
    window.chrome = {
      runtime: {
        id: sender.id, getURL: () => location.origin + '/', getManifest: () => ({ version: 'test' }),
        onMessage: { addListener(fn) { handle = fn; } }, onStartup: ignore, onInstalled: ignore,
        sendMessage: msg => new Promise(resolve => handle(msg, sender, resolve)),
      },
      debugger: { onEvent: ignore, onDetach: ignore }, tabs: { onRemoved: ignore },
      storage: { local: storage, session: { get: async () => ({}) } },
      alarms: { create() {}, onAlarm: { addListener(fn) { window.wake = fn; } } },
    };
    window.calls = [];
    window.fetch = async (address, options) => {
      const url = new URL(address);
      window.calls.push([url.port, url.pathname.split('/').pop(), url.searchParams.get('paused')]);
      if (url.port !== '41234') throw new Error('Port closed');
      if (url.pathname.endsWith('/poll')) {
        return new Promise((_, reject) => options.signal.addEventListener('abort', () => reject(new Error('Stopped'))));
      }
      return Response.json({ app: 'agent-garrett', protocol: 1, token: 'fixture' });
    };
  });
  // Load the worker before the popup asks for status.
  const html = await fs.readFile(path.join(root, 'extension', 'popup.html'), 'utf8');
  await page.route(origin + '/popup.html', route => route.fulfill({
    contentType: 'text/html', body: html.replace('<script src="popup.js">', '<script src="background.js"></script><script src="popup.js">'),
  }));
  await page.goto(origin + '/popup.html');
  await page.waitForSelector('#connect:enabled');
  for (const port of ['-1', '12.5', '65536']) {
    await page.fill('#port', port);
    await page.click('#connect');
    assert.match(await page.textContent('#error'), /65535/);
  }
  await page.fill('#port', '41235');
  await page.click('#connect');
  await page.waitForSelector('#error:has-text("did not answer")');
  assert.deepEqual(await page.evaluate(() => window.calls), [['41235', 'hello', null]]);
  await page.fill('#port', '41234');
  await page.click('#connect');
  await page.waitForSelector('#label:has-text("linked to port 41234")');
  await page.click('#pause');
  await page.waitForSelector('#pause:has-text("Resume")');
  await page.click('#pause');
  await page.waitForSelector('#pause:has-text("Pause")');
  await page.click('#disconnect');
  await page.waitForSelector('#connect:enabled');
  await page.evaluate(() => window.wake());
  const calls = await page.evaluate(() => window.calls);
  assert.deepEqual(calls.filter(([, op]) => op === 'poll').map(([, , paused]) => paused), ['0', '1', '0']);
  assert.equal(calls.at(-1)[1], 'bye');
  await page.reload();
  await page.waitForSelector('#connect:enabled');
  await page.evaluate(() => window.wake());
  assert.deepEqual(await page.evaluate(() => window.calls), []);
});

test('local sign-in, reload and sign-out', async t => {
  const page = await signIn(t);
  await reloadAfterLogin(page);
  await page.waitForSelector('#newConv');
  await page.click('#outBtn');
  await page.waitForSelector('#authForm');
  await page.reload();
  await page.waitForSelector('#authForm');
});

test('sign-in opens only chat and ignores old browser configuration', async t => {
  const page = await openConsole(t);
  await page.evaluate(() => {
    localStorage.setItem('veil.tab', 'settings');
    localStorage.setItem('veil.settings', JSON.stringify({ api_key: 'obsolete', model: 'old', loop: 2 }));
    localStorage.setItem('veil.cfPending', '1');
  });
  // Finish loading the public palette before counting requests made by sign-in.
  await Promise.all([page.waitForResponse(origin + '/api/v1/themes'), page.reload()]);
  const requests = [];
  page.on('request', r => {
    const path = new URL(r.url()).pathname;
    if (path.startsWith('/api/') || path === '/models.json') requests.push(path);
  });
  await Promise.all([page.waitForResponse('**/chat/convs'), login(page)]);
  await page.waitForSelector('#input');
  assert.deepEqual([...new Set(requests)].sort(), ['/api/v1/auth/login', '/api/v1/auth/me', '/api/v1/chat/convs']);
  assert.equal(await page.locator('#privateChat, .private-chat, [data-family-model]').count(), 0);
  assert.equal(await page.locator('[data-tab], #serverStatus, #chatModel, #cfChip, #rolePanels, #hostedDetails').count(), 0);
  assert.equal(await page.locator('#transcript :is(svg, img, button, a)').count(), 0);
  assert.equal(await page.textContent('#transcript h1'), 'What would you like to make?');
  assert.equal(await page.textContent('#transcript p'), 'Start with an idea, a question, or one thing you want to improve.');
  await page.route('**/chat/convs/*/messages', route => route.fulfill({ status: 503, json: { err: 'Host unavailable' } }));
  await page.fill('#input', 'Hello');
  const [sent] = await Promise.all([page.waitForRequest('**/messages'), page.click('#sendBtn')]);
  assert.deepEqual(sent.postDataJSON(), { text: 'Hello' });
  await page.waitForSelector('#toasts:has-text("Host unavailable")');
  assert.equal(await page.inputValue('#input'), 'Hello');
});

test('local registration follows the server setting and opens the new user account', async t => {
  const page = await openConsole(t, 360, 640);
  if (!registrationOpen) {
    assert.equal(await page.locator('#auReg').count(), 0);
    assert.equal(await page.locator('.auth-note, #auInfo, #auMsg:visible').count(), 0);
    return;
  }
  const email = 'join@example.invalid';
  const pass = randomUUID();
  await page.fill('#auEmail', 'mistyped');
  await page.fill('#auPass', pass);
  await page.click('#auReg');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'auEmail');
  await page.fill('#auEmail', email);
  await page.click('#auReg');
  await page.waitForSelector('#auMsg:has-text("Account created")');
  assert.equal(await page.inputValue('#auEmail'), email);
  await page.keyboard.press('Enter');
  await page.waitForSelector('#outBtn');
  assert.equal(await page.locator('[data-tab="admin"]').count(), 0);
  await reloadAfterLogin(page);
  await page.waitForSelector('#input');
  assert.ok((await page.textContent('.brand')).includes(email));
  await page.click('#outBtn');
  await page.waitForSelector('#auReg');
});

test('phone keyboard sign-in keeps the email after a mistake and focuses chat', async t => {
  const page = await openConsole(t, 360, 640);
  const field = () => page.evaluate(() => document.activeElement.id);
  assert.equal(await field(), 'auEmail');
  await page.keyboard.type(admin);
  await page.keyboard.press('Tab');
  assert.equal(await field(), 'auPass');
  await page.keyboard.type('incorrect');
  await page.keyboard.press('Enter');
  await page.getByRole('status').filter({ hasText: 'Check your email and password' }).waitFor();
  assert.equal(await page.inputValue('#auEmail'), admin);
  assert.equal(await page.inputValue('#auPass'), '');
  assert.equal(await field(), 'auPass');
  assert.equal(await page.getAttribute('#auPass', 'aria-describedby'), 'auMsg');
  await page.keyboard.type(password);
  await page.keyboard.press('Enter');
  await page.waitForSelector('#outBtn');
  assert.equal(await field(), 'input');
});

test('sign-in recovers from an unavailable server and submits only once while waiting', async t => {
  const page = await openConsole(t);
  await page.route('**/auth/login', route => route.abort(), { times: 1 });
  await page.fill('#auEmail', admin);
  await page.fill('#auPass', password);
  await page.click('#auLogin');
  await page.waitForSelector('#auMsg:has-text("connection")');
  assert.equal(await page.inputValue('#auEmail'), admin);
  assert.equal(await page.inputValue('#auPass'), password);
  let attempts = 0;
  let release;
  const paused = new Promise(resolve => { release = resolve; });
  await page.route('**/auth/login', async route => {
    attempts++;
    await paused;
    await route.continue();
  });
  const login = page.waitForRequest('**/auth/login');
  await page.press('#auPass', 'Enter');
  await login;
  try {
    assert.ok(await page.isDisabled('#auLogin'));
    assert.match(await page.textContent('#auMsg'), /Signing in/);
    await page.keyboard.press('Enter');
  } finally { release(); }
  await page.waitForSelector('#outBtn');
  assert.equal(attempts, 1);
});

test('large text keeps login guidance in view after throttling and a missing session cookie', async t => {
  const page = await signIn(t, 320, 568);
  await largeText(page);
  await page.click('#outBtn');
  await page.waitForSelector('#authForm');
  await page.route('**/auth/login', route => route.fulfill({ status: 429, json: {} }), { times: 1 });
  await page.route('**/auth/me', route => route.fulfill({ json: { authed: false } }), { times: 1 });
  await page.fill('#auEmail', admin);
  await page.fill('#auPass', password);
  for (const message of ['Too many attempts', 'Allow cookies']) {
    await page.press('#auPass', 'Enter');
    await page.waitForSelector('#auMsg:has-text("' + message + '")');
    const rect = await page.locator('#auMsg').boundingBox();
    assert.ok(rect.y >= 0 && rect.y + rect.height <= 569);
    assert.ok(await page.isEnabled('#auLogin'));
  }
  await page.click('#auLogin');
  await page.waitForSelector('#outBtn');
});

async function sharedConsole(t, useStorage = false) {
  const context = await browser.newContext({ viewport: { width: 1024, height: 720 }, serviceWorkers: 'block' });
  if (useStorage) await context.addInitScript(() => { window.BroadcastChannel = undefined; });
  t.after(() => context.close());
  const first = await openConsole(t, 1024, 720, false, context);
  await login(first);
  const second = await openConsole(t, 360, 640, false, context);
  await second.waitForSelector('#input');
  return { first, second, context };
}

test('signing out clears the other tab before a different user opens the Web App', async t => {
  const { first, second } = await sharedConsole(t);
  const email = 'second-tab@example.invalid', pass = randomUUID();
  await createMember(first, email, pass);
  await second.fill('#input', 'Discard this tab’s unsent text');
  await attachPixel(second);
  await first.click('#outBtn');
  await second.waitForSelector('#auMsg:has-text("Signed out in another tab")');
  assert.equal(await second.locator('#input, #chipX, [data-tab="admin"]').count(), 0);
  assert.equal(await second.evaluate(() => document.activeElement.id), 'auEmail');
  await login(first, email, pass);
  const resume = second.getByRole('button', { name: 'Open current workspace' });
  await resume.waitFor();
  assert.equal(await second.locator('#view').count(), 0);
  await resume.press('Enter');
  await second.waitForSelector('#input');
  assert.ok((await second.textContent('.brand')).includes(email));
  assert.equal(await second.inputValue('#input'), '');
  assert.equal(await second.locator('#chipX, [data-tab="admin"]').count(), 0);
  await second.click('#outBtn');
  await first.waitForSelector('#authForm');
  await login(second);
  assert.equal(await second.inputValue('#input'), '');
  assert.equal(await second.locator('#chipX').count(), 0);
});

test('large text on a small phone keeps the action to reopen a workspace reachable', async t => {
  const { first, second } = await sharedConsole(t);
  await second.setViewportSize({ width: 320, height: 568 });
  await largeText(second);
  await first.click('#outBtn');
  await second.waitForSelector('#auEmail');
  await login(first);
  const action = second.getByRole('button', { name: 'Open current workspace' });
  await action.waitFor();
  const rect = await action.boundingBox();
  const message = await second.locator('#auMsg').boundingBox();
  assert.ok(rect.y >= 0 && rect.y + rect.height <= 569 && rect.x >= 0 && rect.x + rect.width <= 321);
  assert.ok(message.y >= 0 && message.y + message.height <= 569);
  assert.equal(await second.evaluate(() => document.activeElement.id), 'auEmail');
  for (const id of ['auPass', 'auLogin', ...(registrationOpen ? ['auReg'] : []), 'auResume']) {
    await second.keyboard.press('Tab');
    assert.equal(await second.evaluate(() => document.activeElement.id), id);
  }
  await second.keyboard.press('Enter');
  await second.waitForSelector('#input');
});

for (const stage of ['startup', 'sign-in']) {
  test('a delayed account check during ' + stage + ' cannot reopen a signed-out workspace', async t => {
    const { first, second } = await sharedConsole(t);
    if (stage === 'sign-in') {
      await first.click('#outBtn');
      await second.waitForSelector('#authForm');
    }
    const ready = Promise.withResolvers(), release = Promise.withResolvers();
    await second.route('**/auth/me', async route => {
      const response = await route.fetch();
      ready.resolve();
      await release.promise;
      await route.fulfill({ response });
    }, { times: 1 });
    try {
      if (stage === 'startup') await second.reload();
      else {
        await second.fill('#auEmail', admin);
        await second.fill('#auPass', password);
        await second.press('#auPass', 'Enter');
      }
      await ready.promise;
      // The first page can already use the session cookie while the second
      // hasn't received the identity. End that session before releasing it.
      if (stage === 'sign-in') await first.reload();
      await first.click('#outBtn');
      await second.waitForSelector('#auMsg:has-text("Signed out in another tab")');
      const reply = second.waitForResponse('**/auth/me');
      release.resolve();
      await (await reply).finished();
      await second.evaluate(() => new Promise(requestAnimationFrame));
      assert.match(await second.textContent('#auMsg'), /Signed out in another tab/);
      assert.equal(await second.locator('#view, #outBtn, #auResume').count(), 0);
    } finally { release.resolve(); }
  });
}

test('a returning tab recovers its own draft after expiry and another tab signing back in', async t => {
  const { first, second, context } = await sharedConsole(t);
  await second.fill('#input', 'Only in this page');
  await attachPixel(second);
  await context.clearCookies();
  for (const page of [first, second]) {
    await page.evaluate(() => window.dispatchEvent(new Event('focus')));
    await page.waitForSelector('#auMsg:has-text("session expired")');
  }
  await login(first);
  assert.equal(await first.inputValue('#input'), '');
  await second.waitForSelector('#auResume');
  await second.route('**/auth/me', route => route.abort(), { times: 1 });
  await second.press('#auResume', 'Enter');
  await second.waitForSelector('#auMsg:has-text("Could not open")');
  assert.ok(await second.isEnabled('#auResume'));
  await second.press('#auResume', 'Enter');
  await second.waitForSelector('#chipX');
  assert.equal(await second.inputValue('#input'), 'Only in this page');
  assert.ok(!(await second.evaluate(() => JSON.stringify([localStorage, sessionStorage]))).includes('Only in this page'));
});

test('another tab can retry an unconfirmed sign-out with the storage fallback', async t => {
  const { first, second } = await sharedConsole(t, true);
  await second.fill('#input', 'Discard this draft');
  await first.route('**/auth/logout', route => route.abort(), { times: 1 });
  await first.click('#outBtn');
  await second.waitForSelector('#auRetryOut');
  assert.equal(await second.locator('#view').count(), 0);
  assert.match(await second.textContent('#auMsg'), /session may still be active/);
  await second.press('#auRetryOut', 'Enter');
  await first.waitForSelector('#auMsg:has-text("Signed out in another tab")');
  assert.equal(await first.locator('#auRetryOut').count(), 0);
  await login(second);
  assert.equal(await second.inputValue('#input'), '');
});

test('a page restored with a different login cannot end the new user’s session', async t => {
  const page = await signIn(t);
  const email = 'resumed@example.invalid', pass = randomUUID();
  const credentials = { email, password: pass };
  const readSession = async () => (await page.request.get(origin + '/api/v1/auth/me')).json();
  const original = await readSession();
  assert.equal((await page.request.post(origin + '/api/v1/admin/users', { data: credentials })).status(), 201);
  // Simulate an older client that shares cookies but sends no tab events.
  const switchLogin = async data => {
    assert.ok((await page.request.post(origin + '/api/v1/auth/login', { data })).ok());
  };
  await switchLogin(credentials);
  const [logout] = await Promise.all([page.waitForResponse('**/auth/logout'), page.click('#outBtn')]);
  assert.equal(logout.request().headers()['x-garrett-workspace'], String(original.id));
  assert.equal(logout.status(), 409);
  assert.equal((await readSession()).email, email);
  await page.click('#auResume');
  await page.waitForSelector('#input');
  assert.equal(await page.locator('[data-tab="admin"]').count(), 0);
  await switchLogin({ email: admin, password });
  await page.fill('#input', 'Draft in the old workspace');
  const [list] = await Promise.all([page.waitForResponse('**/messages'), page.click('#sendBtn')]);
  assert.equal(list.status(), 409);
  await page.waitForSelector('#auResume');
  await page.click('#auResume');
  await page.waitForSelector('#input');
  assert.equal(await page.inputValue('#input'), '');
  assert.ok((await page.textContent('.brand')).includes(admin));
  await switchLogin(credentials);
  await page.evaluate(() => window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true })));
  await page.waitForSelector('#auResume');
  assert.equal(await page.locator('#view').count(), 0);
});

test('a tab with an old login cannot save a message in a different account', async t => {
  const page = await signIn(t);
  const data = { email: 'chat-owner@example.invalid', password: randomUUID() };
  await createMember(page, data.email, data.password);
  await page.fill('#input', 'For the original account only');
  assert.ok((await page.request.post(origin + '/api/v1/auth/login', { data })).ok());
  const [save] = await Promise.all([page.waitForResponse('**/messages'), page.click('#sendBtn')]);
  assert.equal(save.status(), 409);
  await page.click('#auResume');
  await page.waitForSelector('#input');
  assert.equal(await page.inputValue('#input'), '');
  assert.ok((await page.textContent('.brand')).includes(data.email));
  assert.deepEqual((await (await page.request.get(origin + '/api/v1/chat/convs')).json()).convs, []);
});


test('session expiry keeps an unsent draft for the same account in this tab', async t => {
  const page = await signIn(t, 360, 640);
  const draft = 'A private draft\nwith a second line';
  await page.fill('#input', draft);
  await attachPixel(page);
  await page.context().clearCookies();
  await checkSessionOnFocus(page);
  await page.waitForSelector('#auMsg:has-text("session expired")');
  assert.equal(await page.inputValue('#auEmail'), '');
  assert.ok(!(await page.textContent('body')).includes('private draft'));
  assert.ok(!(await page.evaluate(() => JSON.stringify([localStorage, sessionStorage]))).includes('private draft'));
  await login(page);
  await page.waitForSelector('#input');
  assert.equal(await page.inputValue('#input'), draft);
  await page.waitForSelector('#chipX');
  await page.click('#outBtn');
  await page.waitForSelector('#authForm');
  await login(page);
  await page.waitForSelector('#input');
  assert.equal(await page.inputValue('#input'), '');
  assert.equal(await page.locator('#chipX').count(), 0);
});

test('a 401 during send restores text and image after login without automatically sending again', async t => {
  const page = await openConsole(t, 390, 700);
  let attempts = 0;
  await page.route('**/chat/convs/*/messages', async route => {
    attempts++;
    await route.fulfill({ status: 401, json: { err: 'unauthorized' } });
  });
  await login(page);
  await page.waitForSelector('#input');
  const draft = '  Keep my indentation\nwhen I sign in again\n';
  await page.fill('#input', draft);
  await attachPixel(page);
  await page.click('#sendBtn');
  await page.waitForSelector('#auMsg:has-text("session expired")');
  await login(page);
  await page.waitForSelector('#chipX');
  assert.equal(await page.inputValue('#input'), draft);
  assert.equal(attempts, 1);
});

test('a session interruption during a live reply returns to the right chat with the unsent follow-up', async t => {
  const page = await openConsole(t, 390, 700);
  const conv = { id: 'draft-1', title: 'A draft', msgs: 1, updated: 1700000000 };
  const messages = [{ role: 'user', content: 'Start a draft' }];
  let live = true;
  const submissions = [];
  let expire;
  const drafted = new Promise(resolve => { expire = resolve; });
  await page.route('**/chat/convs**', async route => {
    const req = route.request();
    const url = new URL(req.url());
    if (req.method() !== 'GET') {
      submissions.push(req.method());
      return route.abort();
    }
    if (url.pathname.endsWith('/convs')) return route.fulfill({ json: { convs: [conv] } });
    if (!url.pathname.endsWith('/events')) return route.fulfill({ json: { live, messages } });
    if (url.searchParams.get('from') !== '0') return route.fulfill({ json: { len: 0 } });
    await drafted;
    return route.fulfill({ status: 401, json: { err: 'unauthorized' } });
  });
  await login(page);
  await returnToChat(page, 'draft-1');
  await page.waitForSelector('#stopBtn');
  try { await page.fill('#input', 'Continue with the conclusion'); }
  finally { expire(); }
  await page.waitForSelector('#auMsg:has-text("session expired")');
  live = false;
  messages.push({ role: 'assistant', content: 'First paragraph' });
  await login(page);
  await page.waitForSelector('.msg.assistant:has-text("First paragraph")');
  assert.equal(await page.textContent('#convTitle'), conv.title);
  assert.equal(await page.inputValue('#input'), 'Continue with the conclusion');
  assert.equal(await page.isVisible('#stopBtn'), false);
  assert.deepEqual(submissions, []);
});

test('a failed sign-out warns the user and supports a keyboard retry before reload', async t => {
  const page = await signIn(t);
  await page.route('**/auth/logout', r => r.abort(), { times: 1 });
  await page.click('#outBtn');
  await page.waitForSelector('#auRetryOut');
  assert.match(await page.textContent('#auMsg'), /session may still be active/);
  assert.equal(await page.evaluate(() => document.activeElement.id), 'auRetryOut');
  assert.equal(await page.locator('#view').count(), 0);
  await page.keyboard.press('Enter');
  await page.waitForSelector('#auRetryOut', { state: 'detached' });
  await page.reload();
  await page.waitForSelector('#authForm');
  assert.equal(await page.locator('#outBtn').count(), 0);
});

async function delayAccountExpiry(page) {
  const url = '**/api/v1/auth/me';
  let release;
  const paused = new Promise(resolve => { release = resolve; });
  await page.route(url, async route => {
    await paused;
    await route.fulfill({ status: 401, json: { err: 'unauthorized' } });
  }, { times: 1 });
  const request = page.waitForRequest(url);
  await checkSessionOnFocus(page);
  await request;
  return async () => {
    const expiry = page.waitForResponse(url);
    release();
    await (await expiry).finished();
  };
}

test('an old 401 cannot end a newer session', async t => {
  const page = await signIn(t);
  const expire = await delayAccountExpiry(page);
  try {
    await page.click('#outBtn');
    await page.waitForSelector('#authForm');
    await login(page);
  } finally { await expire(); }
  await page.waitForSelector('#input');
  assert.equal(await page.locator('#authForm').count(), 0);
});

test('explicit sign-out discards drafts even if the session expires at the same time', async t => {
  const page = await signIn(t);
  await page.fill('#input', 'Discard when leaving');
  const expire = await delayAccountExpiry(page);
  let finish;
  const logout = new Promise(resolve => { finish = resolve; });
  await page.route('**/auth/logout', async route => {
    await logout;
    await route.continue();
  });
  try {
    await Promise.all([page.waitForRequest('**/auth/logout'), page.click('#outBtn')]);
    await expire();
  } finally { finish(); }
  await page.waitForSelector('#authForm');
  assert.equal(await page.isVisible('#auMsg'), false);
  await login(page);
  assert.equal(await page.inputValue('#input'), '');
});

test('local session without a hosted sign-in cannot start checkout', async t => {
  const { request } = await signIn(t);
  const account = await (await request.get(origin + '/api/v1/garrett/account')).json();
  assert.equal(account.signed_in, false);
  assert.equal(account.known, false);
  for (const data of [{ intent: 'manage' }, { intent: 'credits' }, { intent: 'plan', plan: 'max' }]) {
    const reply = await (await request.post(origin + '/api/v1/garrett/billing', { data })).json();
    assert.equal(reply.ok, false);
    assert.match(reply.err, /Sign in/);
    assert.equal(reply.url, undefined);
  }
  for (const data of [{ intent: 'plan' }, { intent: 'plan', plan: 'unknown' }, { intent: 'unknown' }]) {
    assert.equal((await request.post(origin + '/api/v1/garrett/billing', { data })).status(), 400);
  }
});

test('a member can send text and an image without a personal connection and recover from a signed-out host', async t => {
  const page = await signIn(t);
  const email = 'hosted-chat@example.invalid', pass = randomUUID();
  await createMember(page, email, pass);
  await page.click('#outBtn');
  await login(page, email, pass);
  const prompt = 'Review this draft';
  await page.fill('#input', prompt);
  await attachPixel(page);
  const [response] = await Promise.all([page.waitForResponse('**/messages'), page.click('#sendBtn')]);
  assert.equal(response.status(), 503);
  const sent = response.request().postDataJSON();
  assert.deepEqual(Object.keys(sent).sort(), ['image_b64', 'text']);
  assert.equal(sent.text, prompt);
  assert.ok(sent.image_b64.length > 0);
  await page.waitForSelector('#toasts:has-text("host to sign in")');
  assert.equal(await page.inputValue('#input'), prompt);
  assert.ok(await page.isVisible('#chipX'));
  const stale = await page.request.post(origin + '/api/v1/chat/convs/old-settings/messages', {
    // The existing session still owns the request when another header is present.
    headers: { authorization: 'Bearer nlk_obsolete' },
    data: { text: prompt, model: 'ignored', api_key: 'obsolete', base_url: 'https://example.invalid', loop: 2 },
  });
  assert.equal(stale.status(), 503);
  assert.deepEqual((await (await page.request.get(origin + '/api/v1/chat/convs')).json()).convs, []);
});


const sched = () => origin + '/api/v1/sched';
async function tasks(page) {
  return (await (await page.request.get(sched())).json()).tasks;
}

test('CLI schedules a future run, lists the entire ID, and removes it from the same local account', async t => {
  const page = await signIn(t);
  const cli = async (...args) => {
    assert.equal(server.exitCode, null);
    const result = await exec(server.spawnfile, args, { cwd: dir, env, windowsHide: true });
    return result.stdout;
  };
  const version = await cli('--version');
  assert.match(version, /garrett \d+\.\d+\.\d+/);
  assert.match(await cli('doctor'), new RegExp('UP on :' + env.NL_PORT, 'i'));
  const create = ['sched', 'add', '--name', 'A weekly review with a long name', '--prompt', 'Count drafts'];
  for (const invalid of [['--kind', 'once'], ['--kind', 'once', '--at', '24:71'], ['--kind', 'every', '--every', '0']]) {
    await assert.rejects(cli(...create, ...invalid), { code: 1 });
  }
  const now = Date.now();
  const date = new Date(now + 3600000);
  const hhmm = (process.platform === 'win32' ? [date.getHours(), date.getMinutes()] : [date.getUTCHours(), date.getUTCMinutes()])
    .map(n => String(n).padStart(2, '0')).join(':');
  for (const flags of [['once', '--at', hhmm], ['every', '--every', '0010080'], ['daily', '--at', hhmm]]) {
    const output = await cli(...create, '--kind', ...flags);
    const id = output.match(/scheduled task created: (\S+)/)?.[1];
    assert.ok(id && id.length > 28, output);
    assert.ok((await cli('sched', 'list')).includes(id));
    const saved = (await tasks(page)).find(task => task.id === id);
    assert.equal(saved.kind, flags[0]);
    if (saved.kind === 'every') assert.equal(saved.every_min, 10080);
    else {
      // A daily task keeps the minute it was given and takes a second of its own inside it; a one-shot starts at :00.
      const late = saved.next_due - Math.floor(date.getTime() / 60000) * 60;
      assert.ok(saved.kind === 'daily' ? late >= 0 && late < 60 : late === 0, saved.kind + ' ' + late);
    }
    await cli('sched', 'rm', id);
    assert.ok(!(await tasks(page)).some(task => task.id === id));
  }
});

test('editing a paused task preserves its schedule and pause across reload', async t => {
  const page = await signIn(t, 390, 844);
  const data = { name: 'Weekly', prompt: 'List local drafts', kind: 'every', every_min: 10080, enabled: false };
  const created = await (await page.request.post(sched(), { data })).json();
  const find = async () => (await tasks(page)).find(task => task.id === created.id);
  const before = await find();
  assert.ok(before);
  const change = await page.request.post(sched() + '/' + created.id, { data: { prompt: 'Count local drafts' } });
  assert.equal(change.status(), 200);
  await page.reload();
  const updated = await find();
  assert.equal(updated.prompt, 'Count local drafts');
  assert.equal(updated.enabled, false);
  assert.equal(updated.next_due, before.next_due);
  assert.ok((await page.request.delete(sched() + '/' + created.id)).ok());
});

test('Desk schedules can change cadence without putting task controls or transcripts in chat', async t => {
  const page = await signIn(t);
  const data = { name: 'Scheduled report', prompt: 'Report', enabled: false, kind: 'daily', hm: '23:07' };
  const created = await (await page.request.post(sched(), { data })).json();
  assert.ok(created.id);
  const url = sched() + '/' + created.id;
  const find = async () => (await tasks(page)).find(task => task.id === created.id);
  const conv = 'scheduled_' + created.id + '_09081045';
  await seedFileChat(page, conv, {});
  await reloadAfterLogin(page);
  await page.waitForSelector('#newConv');
  assert.equal(await page.locator('#showChatTasks, #makeTask, [data-conv="' + conv + '"]').count(), 0);
  assert.ok((await page.request.post(url, { data: { kind: 'every', every_min: 10080 } })).ok());
  assert.equal((await find()).every_min, 10080);
  for (const enabled of [true, false]) {
    assert.ok((await page.request.post(url, { data: { enabled } })).ok());
    assert.equal((await find()).enabled, enabled);
  }
  assert.ok((await page.request.delete(url)).ok());
  assert.equal(await find(), undefined);
});

async function attachPixel(page) {
  await page.setInputFiles('#fileInput', {
    name: 'pixel.png', mimeType: 'image/png',
    buffer: Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64'),
  });
  await page.waitForSelector('#chipX');
}

test('draft, multiline input and attachment survive a theme change and clear on sign-out', async t => {
  const page = await signIn(t);
  await page.click('#newConv');
  await page.fill('#input', 'A draft');
  await page.press('#input', 'Shift+Enter');
  await page.keyboard.type('Second line');
  await attachPixel(page);
  await page.press('#themeBtn', 'Enter');
  assert.equal(await page.inputValue('#input'), 'A draft\nSecond line');
  await page.click('#chipX');
  assert.equal(await page.isVisible('#chipX'), false);
  await page.click('#outBtn');
  await page.fill('#auEmail', admin);
  await page.fill('#auPass', password);
  await page.click('#auLogin');
  await page.waitForSelector('#input');
  assert.equal(await page.inputValue('#input'), '');
});

test('hosted chat sends, streams, accepts a follow-up, stops, reopens and deletes', async t => {
  const page = await signIn(t);
  const messages = [];
  const controls = [];
  let id, ended = false, deleted = false;
  const events = [];
  await page.route('**/chat/convs**', route => {
    const request = route.request();
    const url = new URL(request.url());
    const [, conv, action] = url.pathname.split('/convs').pop().split('/');
    if (!conv) {
      const convs = !id || deleted ? [] : [{ id, title: 'Local draft', updated: 1700000000, msgs: messages.length }];
      return route.fulfill({ json: { convs } });
    }
    if (action === 'messages') {
      id = conv;
      messages.push({ role: 'user', content: request.postDataJSON().text });
      events.push({ kind: 'message', ...messages[0] }, { kind: 'token', delta: 'Starting a draft' });
      return route.fulfill({ status: 202, json: { ok: true } });
    }
    if (action === 'control') {
      const { op, text } = request.postDataJSON();
      controls.push(op);
      if (op === 'steer') messages.push({ role: 'user', content: text });
      if (op === 'stop' && !ended) {
        ended = true;
        const last = { role: 'assistant', content: 'Draft stopped.' };
        messages.push(last);
        events.push({ kind: 'message', ...last }, { kind: 'done' });
      }
      return route.fulfill({ json: { ok: true, live: !ended } });
    }
    if (action === 'events') {
      const body = events.map(frame => JSON.stringify(frame) + '\n').join('');
      const from = Number(url.searchParams.get('from'));
      if (from > body.length) return route.fulfill({ json: { len: body.length } });
      return route.fulfill({ body: body.slice(from), headers: { 'X-Next-Offset': String(body.length) } });
    }
    if (request.method() === 'DELETE') {
      deleted = true;
      return route.fulfill({ json: { ok: true } });
    }
    return route.fulfill({ json: { messages, live: !ended } });
  });
  await reloadAfterLogin(page);
  await page.waitForSelector('.chat-welcome');
  await page.click('#newConv');
  await page.fill('#input', 'Make a draft');
  await page.click('#sendBtn');
  await page.waitForSelector('#transcript:has-text("Starting a draft")');
  await page.fill('#input', 'Keep it short');
  await page.click('#steerBtn');
  await page.waitForSelector('#transcript:has-text("Keep it short")');
  await page.click('#stopBtn');
  await page.waitForSelector('.msg.assistant:has-text("Draft stopped.")');
  assert.deepEqual(controls, ['steer', 'stop']);
  assert.equal(await page.locator('.msg.user').count(), 2);
  await page.reload();
  await page.click('[data-conv="' + id + '"]');
  await page.waitForSelector('.msg.assistant:has-text("Draft stopped.")');
  page.once('dialog', dialog => dialog.dismiss());
  await page.click('#delConv');
  assert.equal(deleted, false);
  page.once('dialog', dialog => dialog.accept());
  await page.click('#delConv');
  await page.waitForSelector('[data-conv="' + id + '"]', { state: 'detached' });
  assert.equal(deleted, true);
});

// Model traffic stays in the browser. Use the server's UTF-8 byte offsets,
// including pages split in the middle of a character.
async function liveChat(t, { history = false, width = 390 } = {}) {
  const page = await openConsole(t, width, 720);
  const state = {
    page, id: history ? 'draft-a' : '', live: history, messages: [], events: [],
    posts: [], controls: [], offsets: [], offline: false, disconnected: false,
  };
  state.append = frame => {
    if (frame.kind === 'message') state.messages.push({ role: frame.role, content: frame.content });
    state.events.push(JSON.stringify(frame) + '\n');
  };
  state.finish = (content, notify = true) => {
    state.live = false;
    if (notify) {
      state.append({ kind: 'message', role: 'assistant', content });
      state.append({ kind: 'done' });
    } else state.messages.push({ role: 'assistant', content });
  };
  if (history) {
    state.append({ kind: 'message', role: 'user', content: 'Earlier request' });
    state.finish('Earlier answer');
    state.live = true;
    state.append({ kind: 'message', role: 'user', content: 'Current request' });
  }
  await page.route('**/chat/convs**', async route => {
    const req = route.request();
    const url = new URL(req.url());
    const [, conv, action] = url.pathname.split('/convs').pop().split('/');
    const reply = json => route.fulfill({ json });
    if (!conv) return reply({ convs: state.id ? [{ id: state.id, title: 'A draft', updated: 1700000000, msgs: state.messages.length }] : [] });
    if (action === 'messages') {
      state.id = conv;
      state.live = true;
      state.posts.push(req.postDataJSON().text);
      state.append({ kind: 'message', role: 'user', content: state.posts.at(-1) });
      state.append({ kind: 'token', delta: 'Café' });
      return route.fulfill({ status: 202, json: { ok: true } });
    }
    if (action === 'control') {
      state.controls.push(req.postDataJSON().op);
      if (state.control) return state.control(route);
      return reply({ ok: true, live: state.live });
    }
    if (state.offline) return route.abort();
    if (action !== 'events') return reply({ messages: state.messages, live: state.live });
    const bytes = Buffer.from(state.events.join(''));
    if (url.searchParams.get('from') === '18446744073709551615') {
      if (state.probe) return state.probe(route, bytes.length);
      return reply({ ok: true, len: bytes.length });
    }
    const from = Number(url.searchParams.get('from'));
    state.offsets.push(from);
    if (state.disconnected) return route.fulfill({ status: 503 });
    const end = state.cut || bytes.length;
    state.cut = 0;
    return route.fulfill({ body: bytes.subarray(from, end), contentType: 'text/plain', headers: { 'X-Next-Offset': String(end) } });
  });
  await login(page);
  if (history && width <= 720) await page.click('#backBtn');
  if (!history) {
    await page.waitForSelector('#input');
    await page.fill('#input', 'Write a scene');
    await page.click('#sendBtn');
    await page.waitForSelector('.msg.live:has-text("Café")');
  }
  return state;
}

test('an interrupted reply resumes across chats with its first words and unsent follow-up', async t => {
  const s = await liveChat(t);
  const { page } = s;
  await page.press('#backBtn', 'Enter');
  await page.waitForSelector('.conv-row.active');
  assert.ok(await page.locator('.conv-row.active').evaluate(b => b === document.activeElement));
  await page.keyboard.press('Enter');
  await page.waitForSelector('#input');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'backBtn');
  const sentBytes = Buffer.byteLength(s.events.join(''));
  s.disconnected = true;
  await page.waitForSelector('#turnStatus:has-text("Retrying")');
  assert.equal(await page.getAttribute('#turnStatus', 'role'), 'status');
  const draft = 'Add a second paragraph';
  await page.fill('#input', draft);
  await switchAway(page);
  s.append({ kind: 'token', delta: ' morning' });
  s.offline = true;
  await returnToChat(page, s.id);
  await page.waitForSelector('#turnStatus:has-text("Retrying")');
  await page.waitForSelector('.msg.live:has-text("Café")');
  assert.equal(await page.inputValue('#input'), draft);
  s.offline = s.disconnected = false;
  await page.waitForSelector('.msg.live:has-text("Café morning")');
  assert.equal(s.offsets.filter(from => from === 0).length, 1);
  assert.ok(s.offsets.slice(1).includes(sentBytes));
  assert.equal(await page.textContent('#turnStatus'), 'In progress');
  s.finish('Café morning in May');
  await page.waitForSelector('.msg.assistant:not(.live):has-text("Café morning in May")');
  assert.equal(await page.locator('.msg').count(), 2);
  assert.equal(await page.inputValue('#input'), draft);
  assert.deepEqual(s.posts, ['Write a scene']);
  assert.deepEqual(s.controls, []);
  await page.reload();
  await returnToChat(page, s.id);
  await page.waitForSelector('.msg.assistant:has-text("Café morning in May")');
  assert.equal(await page.locator('.msg').count(), 2);
});

test('a failed event offset lookup does not replay old answers into an active conversation', async t => {
  const s = await liveChat(t, { history: true });
  const { page } = s;
  s.probe = async route => {
    s.probe = null;
    await route.abort();
  };
  await page.click('[data-conv="draft-a"]');
  await page.waitForSelector('#turnStatus:has-text("Retrying")');
  await page.waitForSelector('#turnStatus:has-text("In progress")');
  assert.equal(s.offsets[0], Buffer.byteLength(s.events.join('')));
  assert.equal(await page.locator('.msg:not(.live)').count(), 3);
  s.finish('Current answer');
  await page.waitForSelector('.msg.assistant:has-text("Current answer")');
  assert.equal(await page.locator('.msg.user').count(), 2);
  assert.equal(await page.locator('.msg.assistant').count(), 2);
});

test('a reply that finishes during opening appears without waiting for another event', async t => {
  const s = await liveChat(t, { history: true });
  const { page } = s;
  s.probe = route => {
    s.finish('Done while opening');
    return route.fulfill({ json: { len: Buffer.byteLength(s.events.join('')) } });
  };
  await page.click('[data-conv="draft-a"]');
  await page.waitForSelector('.msg.assistant:has-text("Done while opening")');
  assert.equal(await page.isVisible('#stopBtn'), false);
  assert.equal(await page.locator('.msg').count(), 4);
});

test('polling resumes on a JSON line boundary after a split UTF-8 character', async t => {
  const s = await liveChat(t, { width: 1100 });
  const { page } = s;
  s.append({ kind: 'token', delta: ' at' });
  const next = Buffer.byteLength(s.events.join(''));
  s.append({ kind: 'token', delta: ' 🐝 Square' });
  s.cut = Buffer.from(s.events.join('')).indexOf('🐝') + 1;
  await page.waitForSelector('.msg.live:has-text("Café at 🐝 Square")');
  assert.ok(s.offsets.includes(next));
  assert.equal(await page.locator('.msg.user').count(), 1);
});

test('Stop waits for confirmation, leaves the follow-up untouched and handles a missing final event', async t => {
  const s = await liveChat(t);
  const { page } = s;
  const draft = 'Save this for another turn';
  await page.fill('#input', draft);
  let release;
  const hold = new Promise(resolve => { release = resolve; });
  s.control = async route => {
    await hold;
    s.finish('Saved partial answer', false);
    await route.fulfill({ json: { ok: true, live: false } });
  };
  await page.focus('#stopBtn');
  try {
    await Promise.all([page.waitForRequest('**/control'), page.keyboard.press('Enter')]);
    assert.ok(await page.isDisabled('#stopBtn'));
    assert.ok(await page.isDisabled('#steerBtn'));
    assert.equal(await page.evaluate(() => document.activeElement.id), 'input');
    await page.keyboard.press('Enter');
    assert.equal(await page.textContent('#turnStatus'), 'Stopping…');
  await switchAway(page);
  await returnToChat(page, s.id);
    await page.waitForSelector('.msg.live:has-text("Café")');
    assert.ok(await page.isDisabled('#stopBtn'));
    await page.press('#input', 'Enter');
    assert.equal(await page.inputValue('#input'), draft);
  } finally { release(); }
  await page.waitForSelector('.msg.assistant:has-text("Saved partial answer")');
  assert.equal(await page.inputValue('#input'), draft);
  assert.ok(await page.isEnabled('#sendBtn'));
  assert.equal(await page.isVisible('#stopBtn'), false);
  assert.deepEqual(s.controls, ['stop']);
  assert.deepEqual(s.posts, ['Write a scene']);
});

test('an unconfirmed stop keeps the turn usable and lets the user retry', async t => {
  const s = await liveChat(t);
  const { page } = s;
  s.control = async route => {
    if (s.controls.length === 1) return route.abort();
    if (s.controls.length === 2) return route.fulfill({ json: { ok: true, live: false } });
    s.finish('Stopped after retry');
    return route.fulfill({ json: { ok: true, live: true } });
  };
  await page.click('#stopBtn');
  await page.waitForSelector('#turnStatus:has-text("Could not confirm")');
  await page.click('#stopBtn');
  await page.waitForSelector('#turnStatus:has-text("Still running")');
  await page.click('#stopBtn');
  await page.waitForSelector('.msg.assistant:has-text("Stopped after retry")');
  assert.deepEqual(s.controls, ['stop', 'stop', 'stop']);
  assert.equal(await page.isVisible('#stopBtn'), false);
});

test('a failed follow-up restores the original multiline text without a second echo', async t => {
  const s = await liveChat(t, { width: 1100 });
  const { page } = s;
  s.control = route => route.abort();
  const draft = '  Add a line\n    under this one\n';
  await page.fill('#input', draft);
  await page.click('#steerBtn');
  await page.waitForSelector('#toasts:has-text("Could not steer")');
  assert.equal(await page.inputValue('#input'), draft);
  assert.equal(await page.locator('.msg.user').count(), 1);
  assert.equal(await page.textContent('.msg.live .msg-body'), 'Café');
  assert.deepEqual(s.controls, ['steer']);
});

test('a delayed stop recovers the saved answer even when the final event is lost', async t => {
  const s = await liveChat(t);
  const { page } = s;
  await Promise.all([page.waitForResponse('**/chat/convs/' + s.id), page.click('#stopBtn')]);
  assert.ok(await page.isDisabled('#stopBtn'));
  s.finish('Last saved reply', false);
  await page.waitForSelector('.msg.assistant:has-text("Last saved reply")', { timeout: 9000 });
  assert.ok(await page.isVisible('#sendBtn'));
  assert.deepEqual(s.controls, ['stop']);
});

test('when a chat disappears the user can keep their draft and retry from the keyboard', async t => {
  const s = await liveChat(t);
  const { page } = s;
  await page.fill('#input', 'A note worth keeping');
  await page.route('**/chat/convs/' + s.id + '/events*', route =>
    route.fulfill({ status: 404, json: { err: 'not found' } }), { times: 1 });
  await page.waitForSelector('.workspace-notice:has-text("no longer available")');
  assert.equal(await page.isVisible('#stopBtn'), false);
  assert.ok(await page.isDisabled('#sendBtn'));
  assert.equal(await page.inputValue('#input'), 'A note worth keeping');
  s.finish('Back after retry', false);
  await page.getByRole('button', { name: 'Try again' }).press('Enter');
  await page.waitForSelector('.msg.assistant:has-text("Back after retry")');
  assert.equal(await page.inputValue('#input'), 'A note worth keeping');
  assert.ok(await page.isEnabled('#sendBtn'));
  assert.deepEqual(s.posts, ['Write a scene']);
});

test('a new user after expiry cannot see the previous account’s draft or admin actions', async t => {
  const page = await signIn(t);
  const email = 'guest@example.invalid';
  const pass = randomUUID();
  await createMember(page, email, pass);
  await page.fill('#input', 'Belongs to the previous account');
  await attachPixel(page);
  await page.context().clearCookies();
  await checkSessionOnFocus(page);
  await page.waitForSelector('#auMsg:has-text("session expired")');
  await login(page, email, pass);
  await page.waitForSelector('#input');
  assert.equal(await page.locator('[data-tab="admin"], #newTask').count(), 0);
  assert.equal(await page.inputValue('#input'), '');
  assert.equal(await page.locator('#chipX').count(), 0);
  await page.click('#outBtn');
  await login(page);
  assert.equal(await page.inputValue('#input'), '');
});

test('chat fits phone, tablet and desktop widths with larger text and both themes', async t => {
  const page = await signIn(t);
  await largeText(page);
  for (const width of [320, 390, 720, 721, 980, 1440]) {
    await page.setViewportSize({ width, height: width <= 720 ? 568 : 800 });
    await page.click('#themeBtn');
    await page.waitForSelector('.chat-welcome');
    const clipped = await page.evaluate(() => [...document.querySelectorAll(
      '.topbar, #themeBtn, #outBtn, .workspace-heading, #transcript, .chat-welcome, #composer, #input, #sendBtn'
    )].filter(el => {
      const r = el.getBoundingClientRect();
      return r.left < 0 || r.right > innerWidth + 1 || r.bottom > innerHeight + 1 || el.scrollWidth > el.clientWidth + 1;
    }).map(el => el.id || el.className));
    assert.deepEqual(clipped, [], String(width) + 'px');
  }
});

// Create harmless output in the disposable server's own data directory.
// The console still discovers the chats and reads the files over the real API.
async function seedFileChat(page, id, files) {
  const account = await (await page.request.get(origin + '/api/v1/auth/me')).json();
  assert.ok(Number.isSafeInteger(account.id));
  assert.match(id, /^[a-zA-Z0-9_-]{1,64}$/);
  const base = path.join(dir, 'data', 'u' + account.id, '_chat');
  const conv = path.join(base, 'convs', id);
  const work = path.join(base, 'builds', id, 'work');
  await fs.mkdir(conv, { recursive: true });
  const message = { role: 'user', content: 'Make a draft for ' + id, ts: 1700000000 };
  await fs.writeFile(path.join(conv, 'messages.jsonl'), JSON.stringify(message) + '\n');
  for (const [name, bytes] of Object.entries(files)) {
    const target = path.resolve(work, name);
    assert.ok(target.startsWith(work + path.sep));
    await fs.mkdir(path.dirname(target), { recursive: true });
    await fs.writeFile(target, bytes);
  }
}
async function fileChat(t, id, files, width = 1280) {
  const page = await signIn(t, width, width <= 390 ? 640 : 800);
  await seedFileChat(page, id, files);
  await reloadAfterLogin(page);
  await returnToChat(page, id);
  await page.waitForSelector('#filesBtn:enabled');
  return page;
}

async function holdFirstFile(page, id) {
  const url = '**/chat/convs/' + id + '/file?*';
  let release;
  const paused = new Promise(resolve => { release = resolve; });
  await page.route(url, async route => {
    const response = await route.fetch();
    await paused;
    await route.fulfill({ response });
  }, { times: 1 });
  return {
    started: page.waitForRequest(url),
    async resume() {
      const done = page.waitForResponse(url);
      release();
      await (await done).finished();
    },
  };
}

async function downloadedBytes(download, expectedName) {
  assert.equal(download.suggestedFilename(), expectedName);
  assert.equal(await download.failure(), null);
  const filename = await download.path();
  assert.ok((await fs.stat(filename)).size <= 64 * 1024);
  return fs.readFile(filename);
}

// Check the contents of a small, stored ZIP directly in memory. No extraction.
function checkArchive(zip, expected) {
  const end = zip.length - 22;
  assert.equal(zip.readUInt32LE(end), 0x06054b50);
  const count = zip.readUInt16LE(end + 10);
  const remaining = new Map(Object.entries(expected));
  assert.equal(count, remaining.size);
  let p = zip.readUInt32LE(end + 16);
  for (let i = 0; i < count; i++) {
    assert.equal(zip.readUInt32LE(p), 0x02014b50);
    assert.equal(zip.readUInt16LE(p + 10), 0);
    const len = zip.readUInt16LE(p + 28);
    const name = zip.toString('utf8', p + 46, p + 46 + len);
    assert.ok(remaining.has(name), 'Unexpected archive entry ' + name);
    const local = zip.readUInt32LE(p + 42);
    assert.equal(zip.readUInt32LE(local), 0x04034b50);
    const data = local + 30 + zip.readUInt16LE(local + 26) + zip.readUInt16LE(local + 28);
    const payload = zip.subarray(data, data + zip.readUInt32LE(p + 24));
    assert.deepEqual(payload, Buffer.from(remaining.get(name)));
    assert.equal(zip.readUInt32LE(p + 16), require('node:zlib').crc32(payload));
    remaining.delete(name);
    p += 46 + len + zip.readUInt16LE(p + 30) + zip.readUInt16LE(p + 32);
  }
  assert.equal(p, end);
  assert.equal(remaining.size, 0);
}

test('empty conversation files can be refreshed without leaving the chat or losing a draft', async t => {
  const page = await fileChat(t, 'files-empty', {});
  await page.fill('#input', 'Unsent note');
  await page.press('#filesBtn', 'Enter');
  await page.waitForSelector('#filesPane:has-text("No files yet")');
  assert.equal(await page.getAttribute('#filesBtn', 'aria-expanded'), 'true');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'filesRefresh');
  await seedFileChat(page, 'files-empty', { 'notes.txt': '' });
  await page.keyboard.press('Enter');
  await page.waitForSelector('[data-file="notes.txt"]');
  await page.keyboard.press('Enter');
  await page.waitForSelector('.files-view:has-text("file is empty")');
  await page.keyboard.press('Escape');
  assert.equal(await page.evaluate(() => document.activeElement.dataset.file), 'notes.txt');
  await page.keyboard.press('Escape');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'filesBtn');
  assert.equal(await page.getAttribute('#filesBtn', 'aria-expanded'), 'false');
  assert.equal(await page.inputValue('#input'), 'Unsent note');
});

test('phone file preview preserves Markdown fences, nested names and keyboard return', async t => {
  const name = 'reports/Résumé + draft.md';
  const text = '# Café\n\n```js\nlet answer = 42;\n```\nFinal <line> & notes.\n';
  const page = await fileChat(t, 'files-source', { [name]: text }, 320);
  await largeText(page);
  // Stub copying in this disposable page. Never modify the system clipboard.
  await page.evaluate(() => Object.defineProperty(navigator, 'clipboard', {
    value: { async writeText(value) { window.copiedSource = value; } },
  }));
  // Returning to Chat reloads the conversation. A keypress on the disabled
  // toolbar button is lost even though the button is already visible.
  await page.press('#filesBtn:enabled', 'Enter');
  await page.getByRole('link', { name: 'Download ' + name }).waitFor();
  assert.equal(await page.evaluate(() => document.activeElement.dataset.file), name);
  await page.keyboard.press('Enter');
  await page.waitForSelector('.files-view code');
  assert.equal(await page.locator('.files-view code').count(), 1);
  assert.equal(await page.textContent('.files-view code'), text);
  assert.equal(await page.evaluate(() => document.activeElement.id), 'filesBack');
  assert.ok(await page.locator('.files-head').evaluate(e => e.scrollWidth <= e.clientWidth + 1));
  await page.getByRole('button', { name: 'copy', exact: true }).press('Enter');
  assert.equal(await page.evaluate(() => window.copiedSource), text);
  await page.keyboard.press('Escape');
  assert.equal(await page.evaluate(() => document.activeElement.dataset.file), name);
  const [file] = await Promise.all([page.waitForEvent('download'),
    page.getByRole('link', { name: 'Download ' + name }).press('Enter')]);
  assert.deepEqual(await downloadedBytes(file, 'Résumé + draft.md'), Buffer.from(text));
  await page.press('#threadBtn', 'Enter');
  assert.equal(await page.isVisible('#filesPane'), false);
  await page.click('#filesBtn');
  await page.getByRole('button', { name, exact: true }).waitFor();
});

test('binary output downloads intact without a garbled preview', async t => {
  const data = Buffer.from([0, 255, 254, 10, 2, 4, 8, 16, 32]);
  const page = await fileChat(t, 'files-binary', { 'sample.bin': data });
  await page.click('#filesBtn');
  await page.click('[data-file="sample.bin"]');
  await page.waitForSelector('.files-view:has-text("No text preview")');
  assert.equal(await page.locator('.files-view code').count(), 0);
  const [file] = await Promise.all([page.waitForEvent('download'),
    page.getByRole('link', { name: 'Download sample.bin' }).click()]);
  assert.deepEqual(await downloadedBytes(file, 'sample.bin'), data);
});

test('file list, preview and download recover from failed reads', async t => {
  const page = await fileChat(t, 'files-retry', { 'summary.txt': 'The finished report' });
  const fileUrl = '**/chat/convs/files-retry/file?*';
  const unavailable = route => route.fulfill({ status: 503, body: 'unavailable' });
  await page.route('**/chat/convs/files-retry/files', unavailable, { times: 1 });
  await page.click('#filesBtn');
  await page.waitForSelector('#filesRetry');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'filesRetry');
  await page.keyboard.press('Enter');
  await page.route(fileUrl, unavailable, { times: 1 });
  await page.click('[data-file="summary.txt"]');
  await page.waitForSelector('.files-view [role="alert"]');
  await page.keyboard.press('Enter');
  await page.waitForSelector('.files-view code:has-text("The finished report")');
  await page.click('#filesBack');
  const downloads = [];
  page.on('download', file => downloads.push(file));
  await page.route(fileUrl, unavailable, { times: 2 });
  await page.getByRole('link', { name: 'Download summary.txt' }).click();
  await page.waitForSelector('#toasts:has-text("Could not download")');
  await page.click('#dlAll');
  await page.waitForSelector('#toasts:has-text("Could not build the ZIP")');
  assert.ok(await page.isEnabled('#dlAll'));
  assert.equal(downloads.length, 0);
  const [zip] = await Promise.all([page.waitForEvent('download'), page.click('#dlAll')]);
  checkArchive(await downloadedBytes(zip, 'files-retry.zip'), { 'summary.txt': 'The finished report' });
});

test('a delayed preview cannot replace a newer file or the next conversation', async t => {
  const page = await fileChat(t, 'files-slow', { 'one.txt': 'From the first chat', 'two.txt': 'Second preview' });
  await seedFileChat(page, 'files-next', { 'one.txt': 'From the second chat' });
  await page.reload();
  await page.click('[data-conv="files-slow"]');
  await page.click('#filesBtn:enabled');
  const first = await holdFirstFile(page, 'files-slow');
  await page.click('[data-file="one.txt"]');
  await first.started;
  await page.keyboard.press('Escape');
  await page.click('[data-file="two.txt"]');
  await page.waitForSelector('.files-view code:has-text("Second preview")');
  await first.resume();
  await page.click('#filesBack');
  const second = await holdFirstFile(page, 'files-slow');
  await page.click('[data-file="one.txt"]');
  await second.started;
  await page.click('[data-conv="files-next"]');
  await page.click('#filesBtn:enabled');
  await page.click('[data-file="one.txt"]');
  await page.waitForSelector('.files-view code:has-text("From the second chat")');
  await second.resume();
  const [file] = await Promise.all([page.waitForEvent('download'),
    page.getByRole('link', { name: 'Download one.txt' }).click()]);
  assert.equal((await downloadedBytes(file, 'one.txt')).toString(), 'From the second chat');
  assert.equal(await page.textContent('.files-view code'), 'From the second chat');
});

test('Download all keeps the original conversation and file bytes when switching chats', async t => {
  const files = { 'summary.txt': 'First chat', 'notes/résumé + plan.md': 'Café notes\n', 'data.bin': Buffer.from([0, 13, 255]) };
  const page = await fileChat(t, 'files-original', files);
  await seedFileChat(page, 'files-other', { 'summary.txt': 'Other chat', 'notes/résumé + plan.md': 'Wrong file', 'data.bin': 'Other data' });
  await page.reload();
  await page.click('[data-conv="files-original"]');
  await page.click('#filesBtn');
  const first = await holdFirstFile(page, 'files-original');
  const requests = [];
  page.on('request', r => {
    if (r.url().includes('/file?')) requests.push(new URL(r.url()).pathname);
  });
  await page.click('#dlAll');
  await first.started;
  assert.ok(await page.isDisabled('#dlAll'));
  await page.click('[data-conv="files-other"]');
  await page.click('#filesBtn');
  await page.waitForSelector('#dlAll');
  const [zip] = await Promise.all([page.waitForEvent('download'), first.resume()]);
  checkArchive(await downloadedBytes(zip, 'files-original.zip'), files);
  assert.deepEqual(requests, Array(3).fill('/api/v1/chat/convs/files-original/file'));
  assert.ok(await page.isEnabled('#dlAll'));
});

test('signing out during Download all discards the unfinished bundle', async t => {
  const page = await fileChat(t, 'files-exit', { 'notes.txt': 'Draft', 'part.txt': 'Part two' });
  const downloads = [];
  const reads = [];
  page.on('download', file => downloads.push(file));
  page.on('request', r => { if (r.url().includes('/file?')) reads.push(r.url()); });
  await page.click('#filesBtn');
  const first = await holdFirstFile(page, 'files-exit');
  await page.click('#dlAll');
  await first.started;
  await page.click('#outBtn');
  await page.waitForSelector('#authForm');
  await first.resume();
  await login(page);
  await page.waitForSelector('[data-conv="files-exit"]');
  assert.equal(reads.length, 1);
  assert.equal(downloads.length, 0);
  assert.equal(await page.isVisible('#filesPane'), false);
});

test('oversized files explain the console limit while smaller downloads stay available', async t => {
  const page = await fileChat(t, 'files-limit', { 'large.txt': Buffer.alloc((2 << 20) + 1, 65), 'small.txt': 'Hello' }, 360);
  await page.click('#filesBtn');
  await page.click('[data-file="large.txt"]');
  await page.waitForSelector('.files-view:has-text("2 MB")');
  assert.equal(await page.locator('#filesPane a[download="large.txt"]').count(), 0);
  assert.equal(await page.locator('#filesPane a[download]:visible').count(), 0);
  await page.click('#filesBack');
  await page.click('#dlAll');
  await page.waitForSelector('#toasts:has-text("Cannot include large.txt")');
  const [file] = await Promise.all([page.waitForEvent('download'),
    page.getByRole('link', { name: 'Download small.txt' }).click()]);
  assert.equal((await downloadedBytes(file, 'small.txt')).toString(), 'Hello');
});

test('touch navigation keeps the selected file in view in a long, partial file list', async t => {
  const page = await openConsole(t, 320, 640, true);
  await login(page);
  const files = Object.fromEntries(Array.from({ length: 18 }, (_, i) =>
    ['output/document-' + i + '.txt', 'Notes ' + i]));
  await seedFileChat(page, 'files-touch', files);
  await reloadAfterLogin(page);
  await page.tap('#backBtn');
  await page.tap('[data-conv="files-touch"]');
  await page.waitForSelector('#filesBtn:enabled');
  const listUrl = '**/chat/convs/files-touch/files';
  await page.route(listUrl, async route => {
    const response = await route.fetch();
    const listing = await response.json();
    listing.truncated = true;
    listing.files.pop();
    await route.fulfill({ response, json: listing });
  }, { times: 1 });
  await page.tap('#filesBtn');
  await page.waitForSelector('#dlAll:has-text("Download shown")');
  const rows = page.locator('#filesPane [data-file]');
  assert.equal(await rows.count(), 17);
  const shown = await rows.evaluateAll(items => items.map(item => item.dataset.file));
  const selected = shown.at(-1);
  await rows.last().scrollIntoViewIfNeeded();
  const position = await page.locator('.files-list').evaluate(e => e.scrollTop);
  assert.ok(position > 0);
  await rows.last().tap();
  await page.waitForSelector('.files-view code');
  assert.equal(await page.textContent('.files-view code'), files[selected]);
  await page.tap('#filesBack');
  assert.equal(await page.evaluate(() => document.activeElement.dataset.file), selected);
  assert.equal(await page.locator('.files-list').evaluate(e => e.scrollTop), position);
  const [zip] = await Promise.all([page.waitForEvent('download'), page.tap('#dlAll')]);
  checkArchive(await downloadedBytes(zip, 'files-touch.zip'),
    Object.fromEntries(shown.map(name => [name, files[name]])));
  await page.tap('#filesBtn');
  await page.tap('#filesBtn');
  await page.waitForSelector('#dlAll:has-text("Download all")');
  assert.equal(await rows.count(), 18);
});

test('reopening Files ignores an older list and checks the ZIP size before reading', async t => {
  const page = await fileChat(t, 'files-refresh', { 'note.txt': 'Current' });
  const url = '**/chat/convs/files-refresh/files';
  let release;
  const paused = new Promise(resolve => { release = resolve; });
  const started = page.waitForRequest(url);
  await page.route(url, async route => {
    await paused;
    await route.fulfill({ json: { files: [], bytes: 0 } });
  }, { times: 1 });
  await page.click('#filesBtn');
  await started;
  await page.keyboard.press('Escape');
  await page.click('#filesBtn');
  await page.waitForSelector('[data-file="note.txt"]');
  const oldList = page.waitForResponse(url);
  release();
  await (await oldList).finished();
  await page.click('[data-file="note.txt"]');
  await page.waitForSelector('.files-view code:has-text("Current")');
  await page.click('#filesBtn');
  const largeListing = Array.from({ length: 17 }, (_, i) => ({ path: 'part-' + i + '.bin', size: 2 << 20 }));
  await page.route(url, route => route.fulfill({ json: { files: largeListing, bytes: 34 << 20 } }), { times: 1 });
  const requests = [];
  page.on('request', r => { if (r.url().includes('/file?')) requests.push(r.url()); });
  await page.click('#filesBtn');
  await page.click('#dlAll');
  await page.waitForSelector('#toasts:has-text("32 MB")');
  assert.equal(requests.length, 0);
  assert.ok(await page.isEnabled('#dlAll'));
});

test('an old install cache is replaced by the Garrett login and title', async t => {
  const page = await browser.newPage({ serviceWorkers: 'allow' });
  t.after(() => page.close());
  page.setDefaultTimeout(8000);
  // Drop loopback connections to exercise the offline cache. Browser
  // offline emulation can reject navigation before the service worker runs.
  let disconnected = false;
  const mirror = require('node:http').createServer(async (req, res) => {
    if (disconnected) return req.socket.destroy();
    try {
      const url = new URL(req.url, origin);
      if (url.origin !== origin || req.method !== 'GET') return res.writeHead(403).end();
      const upstream = await fetch(url, { redirect: 'error', signal: AbortSignal.timeout(5000) });
      const body = Buffer.from(await upstream.arrayBuffer());
      res.writeHead(upstream.status, {
        'Content-Type': upstream.headers.get('content-type') || 'application/octet-stream',
        'Cache-Control': 'no-store',
      });
      res.end(body);
    } catch {
      res.writeHead(502).end();
    }
  });
  mirror.listen(0, '127.0.0.1');
  await once(mirror, 'listening');
  const local = 'http://127.0.0.1:' + mirror.address().port;
  t.after(async () => {
    const closed = once(mirror, 'close');
    mirror.close();
    mirror.closeAllConnections();
    await closed;
  });
  await page.route('**/*', route => new URL(route.request().url()).origin === local ? route.continue() : route.abort());
  await page.goto(local + '/api/v1/health');
  if (!await page.evaluate(() => !!navigator.serviceWorker && !!window.caches)) return t.skip('No service worker support');
  await page.evaluate(async () => {
    const old = await caches.open('veil-shell-old');
    await old.put('/', new Response('<title>the veil</title>', { headers: { 'Content-Type': 'text/html' } }));
    await caches.open('unrelated-cache');
  });
  await page.goto(local);
  await page.waitForSelector('#auEmail');
  // The worker removes old caches before it claims the page. Keep this check
  // synchronous: waitForFunction treats the promise from an async one as true.
  await page.waitForFunction(() => !!navigator.serviceWorker.controller);
  const cacheNames = await page.evaluate(() => caches.keys());
  assert.ok(!cacheNames.includes('veil-shell-old'));
  assert.ok(cacheNames.includes('unrelated-cache'));
  assert.equal(await page.title(), 'Agent Garrett');
  disconnected = true;
  await assert.rejects(fetch(local + '/api/v1/health', { signal: AbortSignal.timeout(2000) }));
  await page.reload();
  await page.waitForSelector('#auEmail');
  assert.equal(await page.title(), 'Agent Garrett');
  assert.equal(await page.locator('#garrett-mark image').getAttribute('href'), '/garrett-mark.png');
});

test('Garrett names and login controls stay visible at phone width with larger text', async t => {
  const page = await openConsole(t, 320, 568, true);
  await largeText(page);
  const checkName = async () => {
    assert.equal(await page.title(), 'Agent Garrett');
    const visible = await page.evaluate(() => [document.body.innerText, ...Array.from(
      document.querySelectorAll('[aria-label],[title],[placeholder]'),
      el => ['title', 'aria-label', 'placeholder'].map(key => el.getAttribute(key)).join(' '),
    )].join('\n'));
    assert.doesNotMatch(visible, /(?<![\w.-])(?:the )?veil(?![\w.-])/i);
  };
  for (const other of ['Dark', 'Light']) { // the button names the mode it switches to
    assert.equal(await page.textContent('#themeBtn'), other);
    await checkName();
    assert.ok(await page.evaluate(() => {
      const main = document.querySelector('main');
      return main.scrollWidth <= main.clientWidth && main.getBoundingClientRect().bottom <= innerHeight
        && ['themeBtn', 'auEmail', 'auPass', 'auLogin'].every(id => {
          const r = document.getElementById(id).getBoundingClientRect();
          return r.left >= 0 && r.right <= innerWidth;
        });
    }));
    await page.tap('#themeBtn');
  }
  await login(page);
  await checkName();
});

test('Desk manages local Web App logins, access and registration on this computer', async t => {
  const key = (await fs.readFile(path.join(dir, 'data', '.desktop_key'), 'utf8')).trim();
  const headers = { authorization: 'Bearer ' + key };
  const page = await openConsole(t, 360, 640);
  const api = origin + '/api/v1/';
  const view = api + 'admin/web';
  const desktop = (url, data) => page.request.post(url, { headers, data });
  const overview = async (query = '') => {
    const res = await page.request.get(view + query, { headers });
    assert.equal(res.status(), 200);
    return res.json();
  };
  assert.equal((await page.request.get(view)).status(), 401);
  const before = await overview();
  assert.equal(before.hosted_model, 'cyber-general-1');
  assert.equal(before.open_registration, registrationOpen);
  assert.equal(before.managed, registrationOpen);
  assert.ok(before.users.some(u => u.email === admin && u.admin && !u.banned));
  assert.equal((await page.request.get(view + '?size=0', { headers })).status(), 400);
  const setOpen = open => desktop(view + '/registration', { open });
  if (registrationOpen) {
    assert.equal((await setOpen(false)).status(), 400);
    assert.equal((await overview()).open_registration, true);
    return;
  }
  const email = 'desk-managed@example.invalid';
  const secret = randomUUID() + ' " \\';
  const users = api + 'admin/users';
  assert.equal((await desktop(users, { email, password: secret })).status(), 201);
  const top = await overview('?size=1&page=0');
  assert.equal(top.total, before.total + 1);
  assert.equal(top.users.length, 1);
  assert.equal(top.users[0].email, email);
  assert.equal(top.host_connected, false);
  assert.deepEqual(Object.keys(top.users[0]).sort(), ['admin', 'banned', 'email', 'id']);
  assert.equal((await overview('?size=1&page=99999')).page, top.total - 1);
  assert.equal((await desktop(users, { email, password: secret })).status(), 400);
  assert.equal((await desktop(users + '/moderate', { email: admin, action: 'ban' })).status(), 400);

  await login(page, email, secret);
  assert.equal((await page.request.get(view)).status(), 401);
  assert.equal((await page.request.post(view + '/registration', { data: { open: true } })).status(), 401);
  // Desk uses the local API key and has no browser session cookie.
  const desk = await browser.newContext();
  t.after(() => desk.close());
  const change = action => desk.request.post(users + '/moderate', { headers, data: { email, action } });
  assert.equal((await change('ban')).status(), 200);
  await page.reload();
  await page.waitForSelector('#authForm');
  assert.equal((await overview()).users.find(u => u.email === email).banned, true);
  assert.equal((await change('unban')).status(), 200);
  await login(page, email, secret);
  await page.click('#outBtn');
  await page.waitForSelector('#auEmail');

  const reg = 'registered@example.invalid';
  await page.fill('#auEmail', reg);
  await page.fill('#auPass', secret);
  try {
    assert.equal((await setOpen(true)).status(), 200);
    await page.evaluate(() => window.dispatchEvent(new Event('focus')));
    await page.waitForSelector('#auReg');
    assert.equal(await page.inputValue('#auEmail'), reg);
    assert.equal(await page.inputValue('#auPass'), secret);
    for (const name of ['x-forwarded-for', 'cf-connecting-ip', 'forwarded']) {
      const proxy = { [name]: '192.0.2.5' };
      assert.equal((await (await page.request.get(api + 'auth/me', { headers: proxy })).json()).open_registration, false);
      assert.equal((await page.request.post(api + 'auth/register', { headers: proxy, data: { email: reg, password: secret } })).status(), 403);
      assert.equal((await page.request.post(view + '/registration', { headers: { ...headers, ...proxy }, data: { open: false } })).status(), 401);
    }
    await page.click('#auReg');
    await page.waitForSelector('#auMsg:has-text("Account created")');
  } finally {
    assert.equal((await setOpen(false)).status(), 200);
  }
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await page.waitForSelector('#auReg', { state: 'detached' });
  assert.equal((await page.request.post(api + 'auth/register', { data: { email: reg, password: secret } })).status(), 403);
  await page.press('#auPass', 'Enter');
  await page.waitForSelector('#outBtn');
  assert.equal((await (await page.request.get(api + 'auth/me')).json()).email, reg);
});

test('the fonts are served by the app, and the rain runs on sign-in but never behind the chat', async t => {
  const page = await openConsole(t);
  await page.waitForSelector('#digital-storm[data-renderer]', { state: 'attached' });
  assert.ok(await page.locator('#digital-storm').isVisible());
  const faces = await page.evaluate(async () => {
    await document.fonts.ready;
    const loaded = await Promise.all(['400 16px GarrettGeist', '700 16px GarrettGeist', '900 16px GarrettGeist', '400 16px GarrettMono'].map(f => document.fonts.load(f)));
    return loaded.map(list => list.length > 0 && list.every(face => face.status === 'loaded'));
  });
  assert.deepEqual(faces, [true, true, true, true]);
  for (const missing of ['/fonts/nope.woff2', '/vendor/nope.js']) assert.equal((await page.request.get(origin + missing)).status(), 404);
  await login(page);
  assert.ok(await page.locator('#digital-storm').isHidden());
});

test('sign-in and chat use the desktop palettes with short theme labels from startup', async t => {
  const page = await openConsole(t);
  const { themes } = await (await page.request.get(origin + '/api/v1/themes')).json();
  const verify = async id => {
    const theme = themes.find(x => x.id === id);
    assert.ok(theme);
    const current = await page.evaluate(keys => {
      const root = document.documentElement;
      return {
        id: root.dataset.themeId, scheme: root.dataset.theme, mono: root.classList.contains('mono-ui'),
        colors: Object.fromEntries(keys.map(key => [key, root.style.getPropertyValue('--' + key.replaceAll('_', '-'))])),
      };
    }, Object.keys(theme.colors));
    assert.deepEqual(current, { id, scheme: theme.dark ? 'dark' : 'light', mono: theme.mono_ui, colors: theme.colors });
  };
  assert.equal(await page.title(), 'Agent Garrett');
  await page.getByRole('heading', { name: 'Sign in to Agent Garrett' }).waitFor();
  await verify('garrett-light');
  assert.equal(await page.textContent('#themeBtn'), 'Dark');
  assert.equal(await page.locator('.auth-note, #auInfo, #authForm .workspace-emblem').count(), 0);
  const icon = await page.getAttribute('link[rel=icon]', 'href');
  const svg = await (await page.request.get(origin + icon)).text();
  const mark = await fs.readFile(path.join(root, 'desk/assets/icon16x16.png'));
  assert.match(svg, /aria-label="Agent Garrett"/);
  assert.ok(svg.includes(mark.toString('base64')));
  const manifest = await (await page.request.get(origin + '/manifest.webmanifest')).json();
  assert.equal(manifest.name, 'Agent Garrett');
  assert.equal(manifest.short_name, 'Garrett');
  assert.equal(manifest.icons[0].src, icon);
  await page.press('#themeBtn', 'Enter');
  await verify('garrett-dark');
  await page.reload();
  await page.waitForSelector('#auEmail');
  await verify('garrett-dark');
  await page.press('#themeBtn', 'Enter');
  await login(page);
  assert.match(await page.textContent('.brand'), /Garrett/);
  assert.equal(await page.getAttribute('#input', 'placeholder'), 'Message Agent Garrett…');
  await page.press('#themeBtn', 'Enter');
  await verify('garrett-dark');
  assert.equal(await page.textContent('#themeBtn'), 'Light');
  await page.press('#themeBtn', 'Enter');
  await verify('garrett-light');
  assert.equal(await page.textContent('#themeBtn'), 'Dark');
  await page.press('#themeBtn', 'Enter');
  // The startup bundle must render the saved selection even when the catalog is unavailable.
  await page.route('**/api/v1/themes', route => route.abort());
  await reloadAfterLogin(page);
  await page.waitForSelector('#themeBtn');
  await verify('garrett-dark');
  await page.press('#themeBtn', 'Enter');
  await verify('garrett-light');
});

test('legacy choices resolve to Garrett and a delayed workspace keeps its custom selection', async t => {
  const page = await openConsole(t);
  const { themes } = await (await page.request.get(origin + '/api/v1/themes')).json();
  const custom = { ...themes[0], id: 'personal', name: 'Personal', builtin: false };
  await page.route('**/api/v1/themes', route => route.fulfill({ json: { themes: [...themes, custom] } }));
  for (const [saved, expected] of [['light', 'garrett-light'], ['dark', 'garrett-dark'], ['matrix', 'garrett-dark']]) {
    await page.evaluate(id => localStorage.setItem('veil.themeId', id), saved);
    await page.reload();
    await page.waitForSelector('#auEmail');
    assert.equal(await page.getAttribute('html', 'data-theme-id'), expected);
  }
  await page.evaluate(() => localStorage.setItem('veil.themeId', 'personal'));
  let release;
  const paused = new Promise(resolve => { release = resolve; });
  await page.route('**/api/v1/themes', async route => {
    await paused;
    await route.fallback();
  }, { times: 1 });
  await page.reload();
  await page.waitForSelector('#auEmail');
  assert.equal(await page.evaluate(() => localStorage.getItem('veil.themeId')), 'personal');
  release();
  await page.waitForSelector('html[data-theme-id="personal"]');
  assert.equal(await page.evaluate(() => localStorage.getItem('veil.themeId')), 'personal');
});

test('two live sub-chats keep independent replies, drafts and attachments through Main and reconnect', async t => {
  const page = await signIn(t);
  const main = 'parallel-main', one = main + '__s1', two = main + '__s2';
  for (const id of [main, one, two]) await seedFileChat(page, id, {});
  const me = await (await page.request.get(origin + '/api/v1/auth/me')).json();
  // Only the turn transport is simulated. Use the local server's real
  // conversation list and saved history, including after a reload.
  const branches = new Map();
  for (const [id, opening] of [[one, 'Café'], [two, 'Harbour']]) {
    const file = path.join(dir, 'data', 'u' + me.id, '_chat', 'convs', id, 'messages.jsonl');
    const commit = (role, content) => fs.appendFile(file, JSON.stringify({ role, content, ts: 1700000100 }) + '\n');
    let events = '';
    const append = frame => { events += JSON.stringify(frame) + '\n'; };
    const state = {
      live: false, interrupted: false, posts: [],
      token: delta => append({ kind: 'token', delta }),
      finish: async (content, silent = false) => {
        await commit('assistant', content);
        state.live = false;
        if (!silent) {
          append({ kind: 'message', role: 'assistant', content });
          append({ kind: 'done' });
        }
      },
    };
    branches.set(id, state);
    const endpoint = origin + '/api/v1/chat/convs/' + id;
    await page.route(endpoint, async route => {
      if (!state.live) return route.continue();
      const response = await route.fetch();
      await route.fulfill({ response, json: { ...await response.json(), live: true } });
    });
    await page.route(endpoint + '/messages', async route => {
      const { text } = route.request().postDataJSON();
      state.posts.push(text);
      state.live = true;
      await commit('user', text);
      append({ kind: 'message', role: 'user', content: text });
      state.token(opening);
      await route.fulfill({ status: 202, json: { ok: true } });
    });
    await page.route(endpoint + '/events?*', route => {
      if (state.interrupted) return route.fulfill({ status: 503 });
      const from = new URL(route.request().url()).searchParams.get('from');
      const bytes = Buffer.from(events);
      if (from === '18446744073709551615') return route.fulfill({ json: { len: bytes.length } });
      return route.fulfill({ body: bytes.subarray(Number(from)), contentType: 'text/plain' });
    });
  }
  await reloadAfterLogin(page);
  await page.click('[data-conv="' + main + '"]');
  const pick = async id => {
    const button = page.locator('[data-family="' + id + '"]');
    await button.waitFor();
    await button.press('Enter');
    await page.waitForSelector('[data-family="' + id + '"][aria-pressed="true"]');
  };
  const send = async (id, message, opening, draft) => {
    await pick(id);
    await page.fill('#input', message);
    await page.waitForSelector('#sendBtn:enabled');
    await page.press('#sendBtn', 'Enter');
    await page.waitForSelector('.msg.live:has-text("' + opening + '")');
    await page.fill('#input', draft);
  };
  await page.waitForSelector('#addBranch');
  await page.fill('#input', 'Stay in Main');
  await send(one, 'Write a menu', 'Café', 'One more course');
  await attachPixel(page);
  await send(two, 'Describe the view', 'Harbour', 'Two more sentences');
  assert.equal(await page.locator('#chipX').count(), 0);
  await pick(main);
  assert.equal(await page.inputValue('#input'), 'Stay in Main');
  const a = branches.get(one), b = branches.get(two);
  a.interrupted = true;
  await pick(one);
  await page.waitForSelector('#turnStatus:has-text("Retrying")');
  assert.equal(await page.inputValue('#input'), 'One more course');
  assert.ok(await page.isVisible('#chipX'));
  assert.match(await page.innerText('#transcript'), /Café/);
  assert.doesNotMatch(await page.innerText('#transcript'), /Harbour/);
  a.token(' au lait');
  a.interrupted = false;
  await page.waitForSelector('.msg.live:has-text("Café au lait")');
  await b.finish('Harbour at dawn', true);
  await a.finish('Café au lait');
  await page.waitForSelector('.msg.assistant:not(.live):has-text("Café au lait")');
  await pick(two);
  await page.waitForSelector('.msg.assistant:not(.live):has-text("Harbour at dawn")');
  assert.equal(await page.inputValue('#input'), 'Two more sentences');
  assert.equal(await page.locator('#chipX').count(), 0);
  assert.doesNotMatch(await page.innerText('#transcript'), /Café/);
  assert.deepEqual(a.posts, ['Write a menu']);
  assert.deepEqual(b.posts, ['Describe the view']);
  await page.reload();
  await page.click('[data-conv="' + main + '"]');
  for (const [id, content] of [[one, 'Café au lait'], [two, 'Harbour at dawn']]) {
    await pick(id);
    await page.waitForSelector('.msg.assistant:has-text("' + content + '")');
    assert.equal(await page.locator('.msg.assistant').count(), 1);
    assert.equal(await page.inputValue('#input'), '');
    assert.equal(await page.locator('#chipX').count(), 0);
  }
});

test('a failed history request can be retried by keyboard without losing the current draft', async t => {
  const page = await signIn(t);
  await seedFileChat(page, 'return-main', {});
  await seedFileChat(page, 'return-main__s1', {});
  await page.route(origin + '/api/v1/chat/convs', route => route.abort(), { times: 1 });
  await reloadAfterLogin(page);
  await page.waitForSelector('#input');
  await page.fill('#input', 'Keep this in the new chat');
  await attachPixel(page);
  const list = page.locator('#convScroll');
  assert.doesNotMatch(await list.innerText(), /will appear here/);
  const retry = list.getByRole('button', { name: 'Retry loading chats' });
  await retry.waitFor();
  await page.route(origin + '/api/v1/chat/convs', route => route.fulfill({ status: 503 }), { times: 1 });
  await retry.press('Enter');
  await page.waitForSelector('#retryChats[aria-disabled="false"]');
  assert.ok(await retry.evaluate(b => b === document.activeElement));
  await retry.press('Enter');
  await page.waitForSelector('[data-conv="return-main"]');
  assert.equal(await retry.count(), 0);
  assert.ok(await list.locator('[data-conv]').first().evaluate(b => b === document.activeElement));
  assert.match(await page.innerText('[data-conv="return-main"]'), /1 message\b/);
  await page.press('[data-conv="return-main"]', 'Enter');
  await page.waitForSelector('#addBranch');
  assert.equal(await page.inputValue('#input'), '');
  assert.equal(await page.locator('#chipX').count(), 0);
  await page.press('[data-family="return-main__s1"]', 'Enter');
  await page.waitForSelector('#transcript:has-text("Make a draft for return-main__s1")');
  await list.getByRole('button', { name: /Resume draft.*Keep this in the new chat/ }).press('Enter');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'input');
  assert.equal(await page.inputValue('#input'), 'Keep this in the new chat');
  await page.waitForSelector('#chipX');
});

test('unsent and rejected new chats stay separate on a phone and clear at sign-out', async t => {
  const page = await signIn(t, 360, 640);
  const original = 'Keep this <draft>';
  await page.fill('#input', original);
  await attachPixel(page);
  await switchAway(page);
  assert.equal(await page.inputValue('#input'), '');
  await page.fill('#input', 'Rejected message');
  await page.route('**/chat/convs/*/messages', route => route.fulfill({ status: 503, json: { err: 'Host unavailable' } }), {times: 1});
  await page.click('#sendBtn');
  await page.waitForSelector('#toasts:has-text("Host unavailable")');
  await switchAway(page);
  await page.press('#backBtn', 'Enter');
  const drafts = page.locator('[data-draft]');
  assert.equal(await drafts.count(), 2);
  assert.equal(await page.locator('[data-draft] draft').count(), 0);
  await drafts.filter({ hasText: 'Rejected message' }).press('Enter');
  assert.equal(await page.inputValue('#input'), 'Rejected message');
  assert.equal(await page.locator('#chipX').count(), 0);
  await page.press('#backBtn', 'Enter');
  await drafts.filter({ hasText: original }).press('Enter');
  assert.equal(await page.inputValue('#input'), original);
  await page.waitForSelector('#chipX');
  await page.click('#outBtn');
  await login(page);
  await page.press('#backBtn', 'Enter');
  assert.equal(await drafts.count(), 0);
  assert.doesNotMatch(await page.innerText('body'), /Rejected message|Keep this/);
});

test('the first sub-chat shares files and keeps its draft separate from Main and s2', async t => {
  const page = await fileChat(t, 'branch-main', { 'report.txt': 'Shared work' });
  await page.fill('#input', 'Keep in Main');
  await page.press('#addBranch', 'Enter');
  await page.waitForSelector('[data-family="branch-main__s1"][aria-pressed="true"]');
  assert.equal(await page.inputValue('#input'), '');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'input');
  await page.fill('#input', 'First draft');
  await page.click('#filesBtn');
  await page.click('[data-file="report.txt"]');
  await page.waitForSelector('.files-view code:has-text("Shared work")');
  await page.click('[data-family="branch-main"]');
  await page.waitForSelector('#addBranch');
  assert.equal(await page.inputValue('#input'), 'Keep in Main');
  await page.click('#addBranch');
  await page.waitForSelector('[data-family="branch-main__s2"][aria-pressed="true"]');
  assert.equal(await page.inputValue('#input'), '');
  await page.fill('#input', 'Second draft');
  await page.click('[data-family="branch-main__s1"]');
  assert.equal(await page.inputValue('#input'), 'First draft');
  await page.press('#themeBtn', 'Enter');
  await page.waitForSelector('[data-family="branch-main__s2"]');
  await page.click('[data-family="branch-main__s2"]');
  assert.equal(await page.inputValue('#input'), 'Second draft');
});

test('saved sub-chats reopen, collapse, cancel deletion and return to their parent', async t => {
  const page = await fileChat(t, 'branch-saved', {});
  await seedFileChat(page, 'branch-saved__s1', {});
  await page.reload();
  await page.press('[data-subs="branch-saved"]', 'Enter');
  const row = '[data-conv="branch-saved__s1"]';
  await page.click(row);
  await page.waitForSelector('#delConv:enabled');
  await page.press('[data-subs="branch-saved"]', 'Enter');
  assert.equal(await page.getAttribute('[data-subs="branch-saved"]', 'aria-expanded'), 'false');
  assert.equal(await page.isVisible(row), false);
  await page.press('[data-subs="branch-saved"]', 'Enter');
  await page.fill('#input', 'Keep this unless confirmed');
  page.once('dialog', d => d.dismiss());
  await page.click('#delConv');
  assert.equal(await page.inputValue('#input'), 'Keep this unless confirmed');
  page.once('dialog', d => d.accept());
  await page.click('#delConv');
  await page.waitForSelector('[data-conv="branch-saved"][aria-current="true"]');
  assert.equal(await page.isVisible(row), false);
  assert.equal(await page.inputValue('#input'), '');
  let warning;
  page.once('dialog', d => { warning = d.message(); return d.dismiss(); });
  await page.click('#delConv');
  assert.match(warning, /sub-chats/);
  await page.reload();
  await page.waitForSelector('[data-conv="branch-saved"]');
  assert.equal(await page.locator('[data-subs="branch-saved"]').count(), 0);
});

test('file views preserve the draft and support keyboard recovery and resizing', async t => {
  const page = await fileChat(t, 'desk-views', { 'first.txt': 'First', 'second.txt': 'Second' });
  await page.fill('#input', 'My note');
  await page.click('#filesBtn');
  await page.click('[data-file="first.txt"]');
  await page.waitForSelector('.files-view code:has-text("First")');
  await page.click('[data-file="second.txt"]');
  await page.waitForSelector('.files-view code:has-text("Second")');
  await page.setViewportSize({ width: 320, height: 640 });
  assert.equal(await page.isVisible('[data-file="first.txt"]'), false);
  await page.click('#threadBtn');
  assert.equal(await page.inputValue('#input'), 'My note');
  await page.click('#backBtn');
  await page.click('[data-conv="desk-views"]');
  assert.equal(await page.inputValue('#input'), 'My note');
});

test('five sub-chats fit with large text without clipping the controls', async t => {
  const page = await fileChat(t, 'branch-screen', { 'one.txt': 'Report' }, 320);
  for (let i = 1; i <= 5; i++) await seedFileChat(page, 'branch-screen__s' + i, {});
  await reloadAfterLogin(page);
  await largeText(page);
  await returnToChat(page, 'branch-screen');
  await page.setViewportSize({ width: 320, height: 568 });
  await page.waitForSelector('[data-family="branch-screen__s5"]');
  assert.equal(await page.isVisible('#addBranch'), false);
  assert.equal(await page.locator('[data-family]').count(), 6);
  const clipped = await page.evaluate(() => [...document.querySelectorAll('.brand, #themeBtn, #chatFamily button, #filesBtn, #sendBtn')]
    .filter(e => e.scrollWidth > e.clientWidth + 1 || e.getBoundingClientRect().right > innerWidth + 1)
    .map(e => e.id || e.className));
  assert.deepEqual(clipped, []);
  await page.click('#filesBtn');
  await page.click('[data-file="one.txt"]');
  await page.waitForSelector('.files-view code:has-text("Report")');
  assert.equal(await page.isVisible('#previewList'), false);
  await page.setViewportSize({ width: 1366, height: 820 });
  await page.waitForSelector('#previewList');
  await page.click('#railToggle');
  await page.waitForSelector('#previewList.view');
  assert.equal(await page.isVisible('[data-file="one.txt"]'), true);
  await page.click('#railRestore');
  await page.waitForSelector('#previewList.chat-list');
  await page.click('#threadBtn');
  await page.waitForSelector('#newConv');
});

async function connectTestHost(t) {
  const key = (await fs.readFile(path.join(dir, 'data', '.desktop_key'), 'utf8')).trim();
  const headers = { authorization: 'Bearer ' + key };
  const api = origin + '/api/v1/';
  const desktop = await browser.newContext({ extraHTTPHeaders: headers });
  t.after(() => desktop.close());
  const start = await (await desktop.request.post(api + 'oauth/garrett/start', { data: {} })).json();
  assert.ok(start.ok, start.err);
  const state = new URL(start.authorize_url).searchParams.get('state');
  const callback = await desktop.request.get(api + 'oauth/garrett/callback?code=test&state=' + encodeURIComponent(state));
  assert.match(await callback.text(), /You can close/);
  assert.equal((await (await desktop.request.get(api + 'admin/web')).json()).host_connected, true);
  return { desktop, api };
}

test('host clock is shared by tool calls and review without saving a false date correction', async t => {
  const page = await openConsole(t);
  await connectTestHost(t);
  await login(page);
  clockCalls.length = 0;
  const start = Date.now();
  await page.fill('#input', clockQuestion);
  const [response] = await Promise.all([page.waitForResponse('**/messages'), page.click('#sendBtn')]);
  const id = (await response.json()).conv;
  await page.waitForSelector('.msg.assistant:not(.live):has-text("The entry is dated")', { timeout: 20000 });
  await page.waitForSelector('#stopBtn', { state: 'hidden' });
  assert.deepEqual(clockCalls.map(c => c.phase), ['request', 'answer', 'review']);
  const stamp = clockCalls[0].stamp;
  assert.ok(clockCalls.every(c => c.stamp === stamp));
  assert.match(stamp, /^\d{4}-\d\d-\d\d \(\w+\) \d\d:\d\d UTC[+-]\d\d:\d\d$/);
  const instant = Date.parse(stamp.replace(/ \(\w+\) /, 'T').replace(' UTC', ''));
  assert.ok(instant >= start - 60000 && instant <= Date.now());
  const saved = await (await page.request.get(origin + '/api/v1/chat/convs/' + id)).text();
  assert.match(saved, /The entry is dated/);
  assert.doesNotMatch(saved, /which is a future date|Host date and time at turn start/);
});

test('a local member chats through the signed-in Desk host with separate history', async t => {
  const page = await openConsole(t);
  const { desktop, api } = await connectTestHost(t);
  const loginData = { email: 'member-chat@example.invalid', password: randomUUID() };
  assert.equal((await desktop.request.post(api + 'admin/users', { data: loginData })).status(), 201);
  await login(page, loginData.email, loginData.password);
  const count = modelCalls.length;
  await page.fill('#input', 'Hello');
  const [response] = await Promise.all([page.waitForResponse('**/messages'), page.click('#sendBtn')]);
  assert.equal(response.status(), 202);
  const id = (await response.json()).conv;
  await page.waitForSelector('.msg.assistant:not(.live):has-text("The host answered.")', { timeout: 20000 });
  assert.ok(modelCalls.length > count);
  assert.ok(modelCalls.slice(count).every(model => model === 'cyber-general-1'));
  const chats = async request => (await (await request.get(api + 'chat/convs')).json()).convs;
  assert.ok((await chats(page.request)).some(c => c.id === id));
  assert.ok(!(await chats(desktop.request)).some(c => c.id === id));
  assert.equal((await (await page.request.get(api + 'garrett/account')).json()).signed_in, false);
});

test('dashboard imports stay separate, finish pending replies and never start a live turn', async t => {
  const { desktop, api } = await connectTestHost(t);
  const ids = [randomUUID(), randomUUID(), randomUUID()];
  const copy = 'web-' + ids[0];
  const calls = [];
  const initialModels = modelCalls.length;
  let finished = false;
  dashboardService = (name, args) => {
    calls.push([name, args.chat_id]);
    if (name === 'garrett_chat_list') return {chat_limit:2, saved_chats:ids.length,
      chats:ids.map(id => ({id, state:'ready', label:'Saved'}))};
    return {messages:[
      {id:'t1',role:'user',text:'Import ' + args.chat_id,at:100},
      {id:'t1',role:'assistant',state:finished ? 'complete' : 'running',text:finished ? 'Done <img src="outside">' : 'partial',at:101},
    ]};
  };
  t.after(() => { dashboardService = null; });
  const sync = async enabled => {
    const res = await desktop.request.post(api + 'garrett/chats/sync', {data:{enabled}});
    assert.equal(res.status(), 200);
  };
  const listing = async () => (await desktop.request.get(api + 'chat/convs')).json();
  async function imported(messages) {
    for (let i=0; i<80; i++) {
      const {dashboard} = await listing();
      if (dashboard.filter(row => row.msgs === messages && ids.includes(row.id.slice(4))).length === 2) return;
      await delay(100);
    }
    assert.fail('Missing synced copies after ' + JSON.stringify(calls));
  }
  await sync(true);
  await imported(1);
  assert.deepEqual(calls, [['garrett_chat_list',undefined], ['garrett_chat_get',ids[0]], ['garrett_chat_get',ids[1]]]);
  await sync(false);
  finished = true;
  await sync(true);
  await imported(2);
  await sync(false);
  const result = await listing();
  assert.ok(!result.convs.some(c => c.id === copy));
  assert.ok(result.dashboard.find(c => c.id === copy)?.read_only);
  const page = await signIn(t);
  await page.fill('#input','Unsent local draft');
  const requests = [];
  page.on('request', req => {
    if (req.url().includes(copy)) requests.push([req.method(),req.url().split(copy)[1]]);
  });
  const row = page.locator('[data-dashboard="' + copy + '"]');
  await page.locator('.dashboard-copies summary').waitFor();
  assert.ok(!await row.isVisible());
  await page.click('.dashboard-copies summary');
  assert.equal(await page.locator('[data-conv="' + copy + '"]').count(), 0);
  await row.click();
  const dialog = page.locator('#dashboardDialog');
  await dialog.getByText(/Done <img/).waitFor();
  assert.equal(await dialog.locator('img,input,textarea,form').count(), 0);
  assert.equal(await dialog.locator('[role=log] div').count(), 2);
  assert.doesNotMatch(await dialog.textContent(), /partial/);
  await page.setViewportSize({width:375,height:740});
  assert.ok(await dialog.evaluate(d => d.scrollWidth === d.clientWidth));
  await dialog.getByRole('button', {name:'Close'}).click();
  assert.equal(await page.inputValue('#input'), 'Unsent local draft');
  assert.deepEqual(requests, [['GET','']]);
  assert.equal((await desktop.request.post(api + 'chat/convs/' + copy + '/messages', {data:{text:'No live turn'}})).status(), 403);
  assert.equal((await desktop.request.post(api + 'garrett/chats', {data:{}})).status(), 403);
  assert.equal(modelCalls.length, initialModels);
  assert.equal(calls.length, 6);
  assert.ok(calls.every(([name]) => ['garrett_chat_list','garrett_chat_get'].includes(name)));
});

test('a scheduled run carries the hosted security tools of the signed-in account', async t => {
  const { desktop, api } = await connectTestHost(t);
  hostedTools = [{ name: 'dns_lookup', description: 'Resolve a host name.',
    inputSchema: { type: 'object', properties: { domain: { type: 'string' } }, required: ['domain'] } }];
  t.after(() => { hostedTools = undefined; });
  hostedLists.length = 0;
  hostedBelts.length = 0;
  const data = { name: 'Hosted lookup', prompt: hostedPrompt, kind: 'daily', hm: '23:07', enabled: false };
  const created = await (await desktop.request.post(api + 'sched', { data })).json();
  assert.ok(created.id);
  const url = api + 'sched/' + created.id;
  try {
    const run = await desktop.request.post(url + '/run');
    assert.ok(run.ok(), await run.text());
    const { conv } = await run.json();
    // The run writes its note for the next run after it records the outcome, so wait for the turn itself to end.
    // Until the run has made its conversation the answer is a 404, which is not an end.
    for (let i = 0; ; i++) {
      const reply = await desktop.request.get(api + 'chat/convs/' + conv);
      if (reply.ok() && !(await reply.json()).live) break;
      assert.ok(i < 300, 'The scheduled run did not finish.');
      await delay(100);
    }
    const saved = (await (await desktop.request.get(api + 'sched')).json()).tasks.find(task => task.id === created.id);
    assert.match(saved.last_status, /^ok/);
    assert.ok(hostedLists.length > 0, 'The run never asked the account for its tools.');
    assert.ok(hostedBelts.some(names => names.includes('security_dns_lookup')), JSON.stringify(hostedBelts));
  } finally {
    await desktop.request.delete(url);
  }
});
