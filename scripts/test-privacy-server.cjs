// Exercise the real packaged server with a synthetic account and a disposable
// profile. No outside model, tunnel, cloud credentials or existing server.
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');

if (!process.argv[2]) throw Error('Pass the built app as the first argument.');
const source = fs.realpathSync(process.argv[2]);
const ext = process.platform === 'win32' ? '.exe' : '';
const engine = fs.realpathSync(process.argv[3] || path.join(__dirname, '..', 'bin', 'neuron' + ext));
const base = fs.realpathSync(os.tmpdir());
const work = fs.mkdtempSync(path.join(base, 'garrett-profile-check-'));
const data = path.join(work, 'profile');
const app = path.join(work, 'garrett' + ext);

async function run() {
  const slot = net.createServer();
  slot.listen(0, '127.0.0.1');
  await once(slot, 'listening');
  const port = String(slot.address().port);
  await new Promise(resolve => slot.close(resolve));
  const site = 'http://127.0.0.1:' + port;
  fs.mkdirSync(path.join(work, 'bin'));
  fs.copyFileSync(source, app);
  fs.copyFileSync(engine, path.join(work, 'bin', 'neuron' + ext));
  const sets = path.join(data, 'sets');
  fs.mkdirSync(sets, { recursive: true });
  fs.writeFileSync(path.join(sets, 'RECORDING'), 'stale-marker');
  const email = 'smoke-' + randomUUID() + '@example.invalid';
  const env = {
    SystemRoot: process.env.SystemRoot, PATH: process.env.PATH, TEMP: work, TMP: work, TMPDIR: work,
    HOME: work, USERPROFILE: work, LOCALAPPDATA: work, APPDATA: work, XDG_CONFIG_HOME: work, XDG_DATA_HOME: work,
    NEURON_LOOPS_DATA: data, NL_MODELS_DIR: path.join(work, 'models'), NL_PORT: port,
    NL_ADMIN_EMAIL: email, NL_ADMIN_PASSWORD: randomUUID(), NL_SETS_DIR: sets,
    NL_NO_OLLAMA_TUNE: '1', NL_TUNNEL: '0', NL_GARRETT_MCP_URL: 'http://127.0.0.1:1/mcp',
    HTTP_PROXY: 'http://127.0.0.1:1', HTTPS_PROXY: 'http://127.0.0.1:1', NO_PROXY: '127.0.0.1,localhost',
  };
  const server = spawn(app, ['--server-only'], { cwd: work, env, windowsHide: true, stdio: 'ignore' });
  const done = once(server, 'close');
  let cookie = '';
  async function check(route, code = 200, body, headers = {}, method = body ? 'POST' : 'GET') {
    const res = await fetch(site + '/api/v1/' + route, {
      method, redirect: 'error', signal: AbortSignal.timeout(15000),
      headers: { Origin: site, 'Content-Type': 'application/json', ...(cookie && { Cookie: cookie }), ...headers },
      body: body && JSON.stringify(body),
    });
    assert.equal(res.status, code, method + ' ' + route + ' returned HTTP ' + res.status + ', expected ' + code);
    if (route === 'auth/login') cookie = res.headers.get('set-cookie')?.split(';')[0];
    if (route === 'garrett/temporary') assert.equal(res.headers.get('cache-control'), 'no-store');
    return res.json();
  }
  try {
    const until = Date.now() + 75000;
    while (true) {
      if (server.exitCode !== null || server.signalCode) throw Error('The disposable server exited early.');
      try {
        if ((await check('health')).ok) break;
      } catch (err) {
        if (Date.now() > until) throw err;
      }
      if (Date.now() > until) throw Error('The disposable server did not become ready.');
      await delay(250);
    }
    // Verify the fresh working directory is in use before sending test inputs.
    assert.ok(fs.existsSync(path.join(data, '.desktop_key')), 'No access key in the disposable profile');
    const input = { text: 'temporary example ' + randomUUID() };
    await check('garrett/temporary', 401, input);
    await check('garrett/chats/sync', 401, { enabled: true });
    await check('auth/login', 200, { email, password: env.NL_ADMIN_PASSWORD });
    const user = await check('auth/me');
    assert.ok(user.admin && user.email === email && Number.isSafeInteger(user.id));
    assert.equal((await check('garrett/connection')).web_chat_sync, false);
    await check('garrett/chats/sync', 400, { enabled: true });
    await check('garrett/chats/sync', 200, { enabled: false });
    await check('garrett/temporary', 403, input, { 'X-Forwarded-For': '192.0.2.1' });
    await check('garrett/temporary', 400, { text: 'x'.repeat(1537) });
    await check('garrett/temporary', 401, input);
    assert.equal((await check('dataset')).recording, false);
    await check('dataset/start', 400, { label: 'example' }); // refused without consent
    assert.equal((await check('dataset')).recording, false);
    assert.equal((await check('oauth/cloudflare/r2')).auto, false);
    await check('oauth/cloudflare/r2/sync', 400, {});
    await check('oauth/cloudflare/r2/auto', 400, { auto: true });
    assert.equal((await check('garrett/sentinel/local')).judge, false);
    assert.deepEqual((await check('chat/convs')).convs, []);
    const chat = path.join(data, 'u' + user.id, '_chat');
    const copy = 'web-' + randomUUID();
    const local = 'web-20261215-122400-abcd';
    for (const id of [copy, local]) {
      const dir = path.join(chat, 'convs', id);
      fs.mkdirSync(dir, {recursive: true});
      fs.writeFileSync(path.join(dir, 'messages.jsonl'), JSON.stringify({role:'user', content:'saved ' + id, ts:65}) + '\n');
    }
    const full = await check('chat/convs');
    assert.deepEqual(full.convs.map(c => c.id), [local]);
    assert.deepEqual(full.dashboard, [{id:copy, read_only:true, title:'saved ' + copy, updated:65, msgs:1}]);
    const compact = await check('chat/convs?dashboard=ids');
    assert.deepEqual(compact.dashboard, [{id:copy, read_only:true}]);
    assert.deepEqual(compact.convs, full.convs);
    const snapshot = await check('chat/convs/' + copy);
    assert.ok(snapshot.read_only && !snapshot.live);
    assert.equal(snapshot.messages[0].content, 'saved ' + copy);
    await check('garrett/chats', 403, {});
    for (const id of [copy, copy.toUpperCase(), copy + '__s1']) {
      for (const [action, body] of [['messages',{text:'blocked'}], ['control',{op:'stop'}], ['tool_result',{id:'t', result:'x'}]]) {
        const refusal = await check('chat/convs/' + id + '/' + action, 403, body);
        assert.match(refusal.err, /read-only/);
      }
      await check('chat/tool', 403, {dir:id, tool:'list_swarms', args:'{}'});
    }
    assert.deepEqual(fs.readdirSync(path.join(chat, 'convs', copy)), ['messages.jsonl']);
    assert.ok(!fs.existsSync(path.join(chat, 'convs', copy + '__s1')));
    assert.deepEqual(await check('chat/convs/' + copy), snapshot);
    await check('chat/convs/' + local + '/control', 200, {op:'stop'});
    const removed = await check('chat/convs/' + copy, 200, null, {}, 'DELETE');
    assert.equal(removed.remote_removed, false);
    assert.deepEqual((await check('chat/convs')).dashboard, []);
    assert.equal(fs.readdirSync(path.join(chat, '.removed')).length, 1);
    await check('chat/convs/' + local, 200, null, {}, 'DELETE');
    console.log('Passed dashboard separation, read-only routes, browser chat controls and local-only removal.');
    const history = path.join(chat, 'convs', 'c123');
    const branch = history + '__s1';
    const files = path.join(chat, 'builds', 'c123');
    for (const dir of [history, branch, files]) {
      fs.mkdirSync(dir, { recursive: true });
      fs.writeFileSync(path.join(dir, 'example.txt'), 'synthetic');
    }
    const receipt = await check('chat/convs/c123', 200, null, {}, 'DELETE');
    assert.equal(receipt.scope, 'local_conversation_history');
    assert.ok(!receipt.workspace_removed && !receipt.remote_removed);
    assert.ok(!fs.existsSync(history) && !fs.existsSync(branch));
    assert.equal(fs.readFileSync(path.join(files, 'example.txt'), 'utf8'), 'synthetic');
    console.log('Passed isolated server sign-in, temporary refusals, sync and backup consent, stale recorder marker, Sentinel defaults and scoped deletion.');
  } finally {
    if (server.exitCode === null && !server.signalCode) server.kill();
    await done;
  }
}

run().finally(() => {
  // Only our newly created direct child of the temporary directory.
  if (path.dirname(work) === base && path.basename(work).startsWith('garrett-profile-check-') &&
      fs.realpathSync(work) === work) fs.rmSync(work, { recursive: true, maxRetries: 4 });
}).catch(err => { console.error(err.message); process.exitCode = 1; });
