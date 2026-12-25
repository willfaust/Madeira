// The guest's network against servers on this Mac: starts them, then runs the
// guest programs that talk to them (tests/guest/net*.c, built by
// tests/build-guest-tests.sh). Needs out/nethost (host/net/build.sh).
//   node tests/net-test.js [--mb 256] [--online name] [--nat64] [--serve]
//   node tests/net-test.js --wine [--tls] [--online name] [--mount /guest=/host ...]
// --online: looks that name up too, and gets https://name/ with --wine and --tls
// (needs the internet). --nat64: IPv4 as on an IPv6-only network, through an
// IPv6 socket and a prefix. --serve: only the servers, their ports printed, for a
// program of your own. --wine: netwin.exe under Wine instead (in a copy of the
// prefix guest/make-prefix.sh makes, unless --env WINEPREFIX=... names one). --tls: HTTPS too (a Wine with GnuTLS).
// The guest finds this Mac's 127.0.0.1 at 10.0.2.2.
'use strict';

const net = require('net');
const fs = require('fs');
const os = require('os');
const http = require('http');
const https = require('https');
const dgram = require('dgram');
const path = require('path');
const { execFileSync, spawn } = require('child_process');

const args = process.argv.slice(2);
const opt = (k, d) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : d; };

// The first line says what to do with the rest.
const tcp = net.createServer({ allowHalfOpen: true }, (s) => {
  let head = Buffer.alloc(0);
  s.on('error', () => {});
  const start = (d) => {
    head = Buffer.concat([head, d]);
    const i = head.indexOf(10);
    if (i < 0) return;
    s.off('data', start);
    s.pause();
    const [cmd, arg] = head.subarray(0, i).toString().split(' '), rest = head.subarray(i + 1);
    if (cmd === 'echo') { if (rest.length) s.write(rest); s.pipe(s); }
    else if (cmd === 'discard') { let n = rest.length; s.on('data', (b) => { n += b.length; }); s.on('end', () => s.end(String(n))); s.resume(); }
    else if (cmd === 'reset') s.resetAndDestroy();
    else if (cmd === 'call') { s.resume(); const c = net.connect(Number(arg), '127.0.0.1', () => c.end('hello')); c.on('error', () => {}); }
    else if (cmd === 'source') {
      let left = Number(arg);
      const chunk = Buffer.alloc(1 << 20, 'x');
      const more = () => { while (left > 0) { const n = Math.min(left, chunk.length); left -= n; if (!s.write(chunk.subarray(0, n))) return; } s.off('drain', more); s.end(); };
      s.on('drain', more);
      more();
    }
  };
  s.on('data', start);
});
const udp = dgram.createSocket('udp4', (m, r) => udp.send(m, r.port, r.address));

// GET /1000000: that many bytes
const web = (req, res) => { const n = Number(req.url.slice(1)) || 0; res.writeHead(200, { 'Content-Length': n }); res.end(Buffer.alloc(n, 'w')); };
function certificate() { // (signed by nobody)
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'net-test-')), key = path.join(dir, 'key'), cert = path.join(dir, 'cert');
  execFileSync('/usr/bin/openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=10.0.2.2', '-keyout', key, '-out', cert], { stdio: 'ignore' });
  const r = { key: fs.readFileSync(key), cert: fs.readFileSync(cert) };
  fs.rmSync(dir, { recursive: true });
  return r;
}
// (NET_TEST_BIND: another address of this Mac's, for a device to reach)
const BIND = process.env.NET_TEST_BIND || '127.0.0.1';
const up = (s, ...a) => new Promise((done) => s.listen(0, BIND, ...a, () => done(s.address().port)));

async function main() {
  const wine = args.includes('--wine'), tls = args.includes('--tls'), online = opt('--online');
  await new Promise((done) => udp.bind(0, BIND, done));
  udp.setSendBufferSize(1 << 20);
  const spare = net.createServer(), closed = await up(spare);
  await new Promise((done) => spare.close(done));
  const ports = [await up(tcp), udp.address().port, closed].map(String);
  if (args.includes('--serve')) return console.log(ports.join(' '));
  const env = Object.assign({}, process.env, args.includes('--nat64') ? { NET_FORCE_NAT64: '::ffff:0:0' } : {});
  const runner = ['--experimental-wasm-jspi', path.join(__dirname, '..', 'tools', 'linuxrun.js'), '--timeout', opt('--timeout', wine ? '100' : '55')];
  args.forEach((a, i) => { if (a === '--mount' || a === '--env') runner.push(a, args[i + 1]); });
  let guest;
  if (wine) {
    const urls = [`http://10.0.2.2:${await up(http.createServer(web))}/20000000`];
    if (tls) { const at = `https://10.0.2.2:${await up(https.createServer(certificate(), web))}/`; urls.push(`+${at}1`, `-${at}${1e6 * Number(opt('--tls-mb', '10'))}`); }
    if (tls && online) urls.push(`https://${online}/`);
    runner.push('--env', `WINEDEBUG=${opt('--winedebug', '-all')}`);
    if (!args.some((a) => a.startsWith('WINEPREFIX='))) {
      const home = path.join(__dirname, '../out/guest/macroot/home/user'), made = path.join(home, '.wine-nettest');
      fs.rmSync(made, { recursive: true, force: true });
      execFileSync('/bin/cp', ['-cR', path.join(home, '.wine-template'), made]); // (cloned: no space, no time)
      runner.push('--env', 'WINEPREFIX=/home/user/.wine-nettest');
      process.on('exit', () => fs.rmSync(made, { recursive: true, force: true }));
    }
    guest = ['/opt/wine/bin/wine', '/test/netwin.exe', '10.0.2.2', ...ports, opt('--mb', '32'), ...urls];
  } else guest = ['/test/netremote', '10.0.2.2', ...ports, opt('--mb', '64'), ...(online ? [online] : [])];
  const p = spawn(process.execPath, [...runner, ...guest], { env, stdio: ['ignore', 'inherit', 'pipe'] });
  let err = '';
  p.stderr.on('data', (d) => { err += d; });
  p.on('exit', (code) => {
    if (code || args.includes('--verbose')) console.error(err);
    console.log(code ? `FAILED (${code})` : 'passed');
    process.exit(code ? 1 : 0);
  });
  return undefined;
}
main();
