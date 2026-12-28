// Test the built executable against an isolated, synthetic loopback model.
// Usage: node scripts/test-privacy.cjs path/to/garrett[.exe]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');

if (!process.argv[2]) throw Error('Pass the built executable as the first argument.');
const exe = fs.realpathSync(process.argv[2]);
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'garrett-privacy-check-'));
const requests = [];
let redirect = false;
let port;
const model = http.createServer(async (req, res) => {
  const parts = [];
  for await (const chunk of req) parts.push(chunk);
  const body = Buffer.concat(parts).toString('utf8');
  requests.push({ method: req.method, url: req.url, auth: req.headers.authorization, body });
  const data = JSON.stringify(req.url === '/api/v1/auth/me' ? { authed: true } : req.url === '/api/v1/garrett/temporary'
    ? { reply: 'synthetic temporary response' }
    : { choices: [{ message: { content: 'synthetic response' } }] });
  res.writeHead(redirect ? 307 : 200, {
    'Content-Type': 'application/json',
    'Content-Length': Buffer.byteLength(data),
    ...(redirect && { Location: '/redirected' }),
  });
  res.end(data);
});

function run(args, input = '') {
  return new Promise((resolve, reject) => {
    const child = spawn(exe, args, {
      cwd: root,
      windowsHide: true,
      env: {
        HOME: root, USERPROFILE: root, LOCALAPPDATA: root, APPDATA: root,
        PATH: process.env.PATH, SystemRoot: process.env.SystemRoot, TEMP: root, TMP: root,
        NL_PORT: port, XDG_DATA_HOME: root, XDG_CONFIG_HOME: root,
        NEURON_LOOPS_HOME: root, NEURON_LOOPS_DATA: path.join(root, 'profile'),
        HTTP_PROXY: 'http://127.0.0.1:1', HTTPS_PROXY: 'http://127.0.0.1:1',
      },
    });
    let output = '';
    child.stdout.on('data', chunk => output += chunk);
    child.stderr.on('data', chunk => output += chunk);
    child.on('error', reject);
    child.stdin.on('error', err => { if (err.code !== 'EPIPE') reject(err); });
    child.stdin.end(input);
    const deadline = setTimeout(() => child.kill(), 20000);
    child.on('close', (code, signal) => {
      clearTimeout(deadline);
      if (signal) return reject(Error('Private chat failed to exit normally.'));
      resolve({ code, output });
    });
  });
}

async function main() {
  await new Promise(resolve => model.listen(0, '127.0.0.1', resolve));
  port = String(model.address().port);
  const args = ['private', '--model', 'synthetic', '--port', port];
  const result = await run(args, 'first example\nsecond example\n/clear\nthird example\n/exit\n');
  assert.equal(result.code, 0, result.output);
  assert.equal(requests.length, 3);
  for (const req of requests) {
    assert.equal(req.method, 'POST');
    assert.equal(req.url, '/v1/chat/completions');
    assert.equal(req.auth, undefined);
    const payload = JSON.parse(req.body);
    assert.deepEqual(Object.keys(payload).sort(), ['max_tokens', 'messages', 'model', 'stream']);
    assert.equal(payload.model, 'synthetic');
  }
  assert.deepEqual(JSON.parse(requests[1].body).messages.map(x => x.content),
    ['first example', 'synthetic response', 'second example']);
  assert.deepEqual(JSON.parse(requests[2].body).messages, [{ role: 'user', content: 'third example' }]);
  assert.equal((result.output.match(/synthetic response/g) || []).length, 3);
  redirect = true;
  assert.equal((await run(args, 'no redirect\n')).code, 1);
  assert.equal(requests.length, 4);
  assert.equal((await run([...args, 'do not take prompts in argv'])).code, 2);
  assert.equal((await run(args, 'x'.repeat(8200) + '\n')).code, 2);
  assert.equal((await run(['private', '--model', 'synthetic:cloud', '--port', args[4]])).code, 2);
  for (const verb of ['cast', 'deploy', 'chat']) {
    for (const flag of ['--offline', '--private', '--local', '--temporary']) {
      const rejected = await run([verb, 'fictional', flag]);
      assert.equal(rejected.code, 2);
      assert.match(rejected.output, /No request was submitted/);
    }
  }
  assert.equal(requests.length, 4);
  await new Promise(resolve => model.close(resolve));
  assert.equal((await run(args, 'no fallback\n')).code, 1);
  assert.deepEqual(fs.readdirSync(root), [], 'private or refused operation wrote to the temporary profile');

  // A stub for the signed-in, local relay. No provider calls or real credentials.
  redirect = false;
  await new Promise(resolve => model.listen(0, '127.0.0.1', resolve));
  port = String(model.address().port);
  const profile = path.join(root, 'profile');
  const desk = path.join(profile, '.veil-desk');
  fs.mkdirSync(desk, { recursive: true });
  const settings = path.join(desk, 'settings.json');
  const key = path.join(profile, '.desktop_key');
  assert.equal((await run(['temporary'], 'no access key\n')).code, 1);
  fs.writeFileSync(key, 'nlk_synthetic');
  fs.writeFileSync(settings, JSON.stringify({ host: 'example.invalid' }));
  assert.equal((await run(['temporary'], 'forbidden remote\n')).code, 2);
  fs.writeFileSync(settings, JSON.stringify({ host: 'localhost' }));
  assert.equal((await run(['temporary', 'no argv prompts'])).code, 2);
  assert.equal((await run(['temporary'], 'x'.repeat(1537) + '\n')).code, 2);
  assert.equal(requests.length, 4);
  const temp = await run(['temporary'], 'one question\nignored second line\n');
  assert.equal(temp.code, 0, temp.output);
  assert.match(temp.output, /under your account/);
  assert.match(temp.output, /synthetic temporary response/);
  assert.equal(requests.length, 5);
  assert.equal(requests[4].method, 'POST');
  assert.equal(requests[4].url, '/api/v1/garrett/temporary');
  assert.equal(requests[4].auth, 'Bearer nlk_synthetic');
  assert.deepEqual(JSON.parse(requests[4].body), { text: 'one question' });
  redirect = true;
  const refused = await run(['temporary'], 'no following redirects\n');
  assert.equal(refused.code, 1);
  assert.equal(requests.length, 6);
  assert.doesNotMatch(refused.output, /synthetic temporary response/);
  redirect = false;
  const configure = await run(['--configure', '--port', port]);
  assert.equal(configure.code, 0, configure.output);
  assert.equal(requests[6].url, '/api/v1/auth/me');
  assert.doesNotMatch(fs.readFileSync(settings, 'utf8'), /nlk_synthetic/);
  const priorSettings = JSON.stringify({ host: 'example.invalid', token: 'nlk_unused' });
  fs.writeFileSync(settings, priorSettings);
  const isolated = await run(['private', '--model', 'synthetic', '--port', port], 'independent\n/exit\n');
  assert.equal(isolated.code, 0, isolated.output);
  assert.equal(requests.length, 8);
  assert.equal(requests[7].auth, undefined);
  assert.equal(requests[7].url, '/v1/chat/completions');
  assert.deepEqual(JSON.parse(requests[7].body).messages, [{ role: 'user', content: 'independent' }]);
  assert.equal(fs.readFileSync(settings, 'utf8'), priorSettings);
  assert.equal(fs.readFileSync(key, 'utf8'), 'nlk_synthetic');
  assert.deepEqual(fs.readdirSync(desk), ['settings.json']);
  assert.deepEqual(fs.readdirSync(profile).sort(), ['.desktop_key', '.veil-desk']);
  fs.unlinkSync(settings);
  fs.unlinkSync(key);
  fs.rmdirSync(desk);
  fs.rmdirSync(profile);
  assert.deepEqual(fs.readdirSync(root), []);
  console.log('Passed local chat, reset, no fallback, profile isolation, input limits, privacy flag refusals, authenticated temporary relay, remote target and redirect checks.');
}

main().finally(() => {
  if (model.listening) model.close();
  // Only remove the empty directory we just created. Keep unexpected files for diagnosis.
  if (!fs.readdirSync(root).length) fs.rmdirSync(root);
}).catch(err => { console.error(err.message); process.exitCode = 1; });
