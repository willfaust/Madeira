// What the guest sees of its network besides sockets (net.js): one adapter,
// eth0, with the addresses this device has where its traffic leaves (so what a game
// tells others on the LAN is true), the gateway, and a DNS server; and lo.
// As Linux shows it: netlink (musl's getifaddrs, Wine's notifications of a
// change), the SIOCGIF* ioctls, and the files Wine's nsiproxy and musl's
// resolver read (/proc/net, /sys/class/net, /etc/resolv.conf...).
'use strict';
const performance = globalThis.performance; // (see thread_core.js)

const { E, O, S_IF } = require('./abi.js');
const { File, BufferFile, WaitQueue, fail, BLOCK, POLLIN, POLLOUT } = require('./kernel.js');

const OP_INFO = 18; // (net.js OP)
const I_UP = 1, I_V4 = 2, I_V6 = 4, I_NAT64 = 32;
const LO = 1, ETH = 2, IFNAME = [null, 'lo', 'eth0'];
const FLAGS = { UP: 1, BROADCAST: 2, LOOPBACK: 8, RUNNING: 0x40, MULTICAST: 0x1000, LOWER_UP: 0x10000 };
const DEFAULT_MAC = [0x02, 0x4d, 0x61, 0x64, 0x65, 0x69]; // (locally administered; iOS tells no app the real one. host.mac: another)

const hex = (b) => [...b].map((x) => x.toString(16).padStart(2, '0')).join('');
const mask4 = (n) => [0, 1, 2, 3].map((i) => (0xff00 >> Math.max(0, Math.min(8, n - 8 * i))) & 0xff);
const text = (s) => new BufferFile(new TextEncoder().encode(s));
// Linux prints an IPv4 address in /proc/net/route as the u32 it is in memory
const hex4 = (a) => hex([a[3], a[2], a[1], a[0]]).toUpperCase();

class NetConfig {
  constructor(net) { this.net = net; this.k = net.k; this.listeners = new Set(); this.at = -1e9; }
  mac() { return Uint8Array.from(this.k.host.mac || DEFAULT_MAC); }
  hostname() { return this.k.host.hostname || 'madeira'; }

  // {up, v4, prefix, gw, mtu, six: [{a, prefix, scope}], gw6, bytes}, at most 2 s old
  info() {
    const now = performance.now();
    if (this.now && now - this.at < 2000) return this.now;
    const h = this.net.host(), out = { up: false, v4: null, prefix: 0, gw: null, mtu: 1500, six: [], gw6: null, rx: [0n, 0n], tx: [0n, 0n] };
    if (h && !h.call(OP_INFO, 0, 0, 0, 0)) {
      const b = h.resp.slice(0, h.n), dv = new DataView(b.buffer), flags = dv.getUint32(0, true);
      out.up = !!(flags & I_UP);
      out.mtu = dv.getUint32(4, true);
      if (flags & (I_V4 | I_NAT64)) {
        out.v4 = b.slice(8, 12);
        out.prefix = dv.getUint32(16, true);
        out.gw = b.slice(12, 16);
        if (out.gw.every((x) => !x)) { // (not said: the subnet's first address)
          const m = mask4(out.prefix);
          out.gw = out.v4.map((x, i) => x & m[i]);
          out.gw[3] |= 1;
        }
      }
      const gw6 = b.slice(24, 40);
      if (flags & I_V6 && gw6.some((x) => x)) out.gw6 = gw6;
      out.rx = [dv.getBigUint64(40, true), dv.getBigUint64(56, true)];
      out.tx = [dv.getBigUint64(48, true), dv.getBigUint64(64, true)];
      for (let i = 0, o = 72; i < dv.getUint32(20, true); i++, o += 24) out.six.push({ a: b.slice(o, o + 16), prefix: dv.getUint32(o + 16, true), scope: dv.getUint32(o + 20, true) });
      this.global6 = !!(flags & I_V6);
    }
    if (this.listeners.size) this.compare(this.now, out);
    this.now = out;
    this.at = now;
    return out;
  }
  has6() { this.info(); return !!this.global6; }
  own(v) { // eth0's address, null without one
    const i = this.info();
    if (v === 4) return i.v4 ? { v: 4, a: i.v4, port: 0, scope: 0 } : null;
    const x = i.six.find((y) => !y.scope) || i.six[0];
    return x ? { v: 6, a: x.a, port: 0, scope: x.scope } : null;
  }
  isOwn(x) {
    if (!this.net.host()) return false;
    const i = this.at < 0 ? this.info() : this.now, same = (a) => a.every((b, n) => b === x.a[n]);
    return x.v === 4 ? !!i.v4 && same(i.v4) : i.six.some((y) => same(y.a));
  }
  resolver() { return { v: 4, a: this.info().gw || Uint8Array.of(10, 0, 2, 3), port: 53, scope: 0 }; }

  // Another network (the host says so): who listens for that hears it.
  changed() { this.at = -1e9; if (this.listeners.size) this.info(); }
  compare(was, now) {
    if (!was) return;
    const same = (a, b) => (!a && !b) || (a && b && hex(a) === hex(b));
    const six = (i) => i.six.map((x) => hex(x.a)).join();
    for (const [on, i] of [[false, was], [true, now]]) {
      if (!same(was.v4, now.v4) && i.v4) this.tell(on, 0x10, this.addrMessage(4, ETH, i.v4, i.prefix, 0, on, 0, 0)); // RTMGRP_IPV4_IFADDR
      if (six(was) !== six(now)) for (const x of i.six) this.tell(on, 0x100, this.addrMessage(6, ETH, x.a, x.prefix, x.scope, on, 0, 0)); // RTMGRP_IPV6_IFADDR
    }
  }
  tell(on, group, m) { for (const s of this.listeners) if (s.groups & group) s.arrive(m, group); }

  links() { const i = this.info(); return [{ index: LO, mtu: 65536, mac: new Uint8Array(6), up: true }, { index: ETH, mtu: i.mtu, mac: this.mac(), up: i.up }]; }
  flags(index, up) {
    return index === LO ? FLAGS.UP | FLAGS.LOOPBACK | FLAGS.RUNNING | FLAGS.LOWER_UP
      : FLAGS.UP | FLAGS.BROADCAST | FLAGS.MULTICAST | (up ? FLAGS.RUNNING | FLAGS.LOWER_UP : 0);
  }
  addresses() { // [family, index, address, prefix, scope]
    const i = this.info(), out = [[4, LO, Uint8Array.of(127, 0, 0, 1), 8, 0xfe]];
    if (i.v4) out.push([4, ETH, i.v4, i.prefix, 0]);
    out.push([6, LO, Uint8Array.of(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1), 128, 0xfe]);
    for (const x of i.six) out.push([6, ETH, x.a, x.prefix, x.scope]);
    return out;
  }

  // --- netlink (rtnetlink's dumps of links, addresses and routes)
  netlink(type) { return new NetlinkSocket(this, type); }
  message(type, seq, pid, flags, body, attrs) {
    let len = 16 + body.length;
    for (const [, d] of attrs) len = ((len + 3) & ~3) + 4 + d.length;
    const b = new Uint8Array((len + 3) & ~3), dv = new DataView(b.buffer);
    dv.setUint32(0, b.length, true); // (the last one's padding too: musl walks past a length without it)
    dv.setUint16(4, type, true);
    dv.setUint16(6, flags, true);
    dv.setUint32(8, seq, true);
    dv.setUint32(12, pid, true);
    b.set(body, 16);
    let o = 16 + body.length;
    for (const [t, d] of attrs) {
      o = (o + 3) & ~3;
      dv.setUint16(o, 4 + d.length, true);
      dv.setUint16(o + 2, t, true);
      b.set(d, o + 4);
      o += 4 + d.length;
    }
    return b;
  }
  linkMessage(l, seq, pid, flags) {
    const body = new Uint8Array(16), dv = new DataView(body.buffer), u32 = (x) => new Uint8Array(Uint32Array.of(x).buffer), i = this.info();
    dv.setUint16(2, l.index === LO ? 772 : 1, true); // ARPHRD_LOOPBACK, ARPHRD_ETHER
    dv.setInt32(4, l.index, true);
    dv.setUint32(8, this.flags(l.index, l.up), true);
    dv.setUint32(12, 0xffffffff, true);
    const stats = new Uint32Array(23), low = (x) => Number(x & 0xffffffffn);
    if (l.index === ETH) stats.set([low(i.rx[1]), low(i.tx[1]), low(i.rx[0]), low(i.tx[0])]);
    return this.message(16, seq, pid, flags, body, [[1, l.mac], [2, l.index === LO ? l.mac : new Uint8Array(6).fill(255)],
      [3, new TextEncoder().encode(IFNAME[l.index] + '\0')], [4, u32(l.mtu)], [7, new Uint8Array(stats.buffer)], [16, Uint8Array.of(l.up ? 6 : 2)]]);
  }
  addrMessage(v, index, a, prefix, scope, on, seq, pid, flags = 0) {
    const body = new Uint8Array(8);
    body.set([v === 4 ? 2 : 10, prefix, 0x80, scope === 2 ? 0xfd : scope]); // (IFA_F_PERMANENT; RT_SCOPE_LINK)
    body[4] = index;
    const attrs = [[1, a]], forever = new Uint8Array(16).fill(255);
    if (v === 4) {
      attrs.push([2, a], [3, new TextEncoder().encode(IFNAME[index] + '\0')]);
      if (index === ETH) { const m = mask4(prefix); attrs.push([4, a.map((x, i) => x | (~m[i] & 255))]); }
    }
    attrs.push([6, forever]);
    return this.message(on ? 20 : 21, seq, pid, flags, body, attrs);
  }
  routeMessages(seq, pid, flags) {
    const i = this.info(), out = [], u32 = (x) => new Uint8Array(Uint32Array.of(x).buffer);
    const body = (v, dst, scope) => { const b = new Uint8Array(12); b.set([v === 4 ? 2 : 10, dst, 0, 0, 254, 4, scope, 1]); return b; }; // (table main, RTPROT_STATIC, RTN_UNICAST)
    if (i.gw && i.v4) {
      const m = mask4(i.prefix);
      out.push(this.message(24, seq, pid, flags, body(4, 0, 0), [[5, i.gw], [4, u32(ETH)]]));
      out.push(this.message(24, seq, pid, flags, body(4, i.prefix, 253), [[1, i.v4.map((x, n) => x & m[n])], [4, u32(ETH)], [7, i.v4]]));
    }
    if (i.gw6) out.push(this.message(24, seq, pid, flags, body(6, 0, 0), [[5, i.gw6], [4, u32(ETH)]]));
    return out;
  }

  // --- ioctls on any socket: struct ifreq { char name[16]; the value }
  ioctl(t, req, p) {
    const k = this.k;
    if (req < 0x8910 || req > 0x8b01) fail(E.NOTTY);
    const put = (o, b) => { k.copyOut(t, p + o, Uint8Array.from(b)); return 0; }, i32 = (x) => new Uint8Array(Int32Array.of(x).buffer);
    const addrOf = (a) => [2, 0, 0, 0, ...a, 0, 0, 0, 0, 0, 0, 0, 0];
    if (req === 0x8912) return this.ifconf(t, p); // SIOCGIFCONF
    const b = k.copyIn(t, p, 40), dv = new DataView(b.buffer, b.byteOffset, 40);
    if (req === 0x8910) { // SIOCGIFNAME
      const n = IFNAME[dv.getInt32(16, true)];
      if (!n) fail(E.NODEV);
      return put(0, new TextEncoder().encode(n.padEnd(16, '\0')));
    }
    const end = b.indexOf(0), index = IFNAME.indexOf(new TextDecoder().decode(b.subarray(0, end < 0 || end > 16 ? 16 : end)));
    if (index < 1) fail(E.NODEV);
    const l = this.links()[index - 1], a = this.addresses().find((x) => x[0] === 4 && x[1] === index), m = a && mask4(a[3]);
    switch (req) {
      case 0x8913: { const f = this.flags(index, l.up) & 0xffff; return put(16, [f & 255, f >> 8]); } // SIOCGIFFLAGS
      case 0x8915: if (!a) fail(E.ADDRNOTAVAIL); return put(16, addrOf(a[2])); // SIOCGIFADDR
      case 0x8919: if (!a) fail(E.ADDRNOTAVAIL); return put(16, addrOf(a[2].map((x, i) => x | (~m[i] & 255)))); // SIOCGIFBRDADDR
      case 0x891b: if (!a) fail(E.ADDRNOTAVAIL); return put(16, addrOf(m)); // SIOCGIFNETMASK
      case 0x891d: return put(16, i32(0)); // SIOCGIFMETRIC
      case 0x8921: return put(16, i32(l.mtu)); // SIOCGIFMTU
      case 0x8927: return put(16, [index === LO ? 4 : 1, index === LO ? 3 : 0, ...l.mac, 0, 0, 0, 0, 0, 0, 0, 0]); // SIOCGIFHWADDR
      case 0x8933: return put(16, i32(index)); // SIOCGIFINDEX
      case 0x8942: return put(16, i32(1000)); // SIOCGIFTXQLEN
      default: return fail(E.OPNOTSUPP); // (SIOCGIWNAME too: not a wireless adapter)
    }
  }
  ifconf(t, p) {
    const k = this.k, c = k.copyIn(t, p, 16), dv = new DataView(c.buffer, c.byteOffset, 16), buf = Number(dv.getBigUint64(8, true));
    const list = this.addresses().filter((x) => x[0] === 4), out = new Uint8Array(40 * list.length);
    list.forEach((x, i) => { out.set(new TextEncoder().encode(IFNAME[x[1]]), 40 * i); out[40 * i + 16] = 2; out.set(x[2], 40 * i + 20); });
    const n = buf ? Math.min(out.length, 40 * Math.floor(dv.getInt32(0, true) / 40)) : out.length;
    if (buf) k.copyOut(t, buf, out.subarray(0, n));
    k.copyOut(t, p, new Uint8Array(Int32Array.of(n).buffer));
    return 0;
  }

  // --- files: a File, or null for none
  file(path) {
    if (path.startsWith('/etc/')) return this.etc(path);
    if (path.startsWith('/sys/')) return this.sysClass(path);
    const m = /^\/proc\/(?:self\/)?net\/(\w+)$/.exec(path);
    return m ? this.procNet(m[1]) : this.sysctl(path);
  }
  etc(path) {
    if (path === '/etc/resolv.conf') return text(`nameserver ${this.net.resolver().a.join('.')}\n`);
    try { this.k.vfs.stat(path, true); return null; } catch (e) { /* the guest's file system has none: these */ }
    const me = this.own(4);
    if (path === '/etc/hosts') return text(`127.0.0.1\tlocalhost\n::1\tlocalhost\n${me ? me.a.join('.') : '127.0.1.1'}\t${this.hostname()}\n`);
    if (path === '/etc/host.conf') return text('multi on\n');
    return text(SERVICES); // /etc/services: getaddrinfo's "https"
  }
  procNet(name) {
    const i = this.info(), pad = (x, n) => String(x).padStart(n);
    switch (name) {
      case 'dev': {
        const row = (n, rx, tx) => `${pad(n, 6)}: ${pad(rx[0], 8)} ${pad(rx[1], 7)}    0    0    0     0          0         0 ${pad(tx[0], 8)} ${pad(tx[1], 7)}    0    0    0     0       0          0\n`;
        return text('Inter-|   Receive                                                |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n' +
          row('lo', [0, 0], [0, 0]) + row('eth0', i.rx, i.tx));
      }
      case 'route': {
        let s = 'Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n';
        const row = (d, g, f, m) => `eth0\t${hex4(d)}\t${hex4(g)}\t${f}\t0\t0\t100\t${hex4(m)}\t0\t0\t0\n`, zero = [0, 0, 0, 0];
        if (i.v4) {
          const m = mask4(i.prefix);
          s += row(zero, i.gw, '0003', zero) + row([...i.v4].map((x, n) => x & m[n]), zero, '0001', m);
        }
        return text(s);
      }
      case 'arp': // (the gateway's address isn't known: a made up one, so that there is a neighbour)
        return text('IP address       HW type     Flags       HW address            Mask     Device\n' +
          (i.gw ? `${i.gw.join('.').padEnd(16)} 0x1         0x2         02:4d:61:64:00:01     *        eth0\n` : ''));
      case 'if_inet6':
        return text(this.addresses().filter((x) => x[0] === 6).map(([, index, a, prefix, scope]) =>
          `${hex(a)} ${pad(index.toString(16), 2).replace(' ', '0')} ${prefix.toString(16).padStart(2, '0')} ${index === LO ? '10' : scope === 2 ? '20' : '00'} 80 ${pad(IFNAME[index], 8)}\n`).join(''));
      case 'ipv6_route': {
        const zero = '0'.repeat(32), row = (d, n, g, f, dev) => `${d} ${n.toString(16).padStart(2, '0')} ${zero} 00 ${g} 00000100 00000000 00000000 ${f} ${pad(dev, 8)}\n`;
        let s = row(zero.slice(1) + '1', 128, zero, '80200001', 'lo');
        const nets = i.six.filter((x) => x.prefix < 128).map((x) =>
          row(hex(x.a.map((b, n) => b & (0xff00 >> Math.max(0, Math.min(8, x.prefix - 8 * n))) & 0xff)), x.prefix, zero, '00000001', 'eth0'));
        s += [...new Set(nets)].join('');
        if (i.gw6) s += row(zero, 0, hex(i.gw6), '00000003', 'eth0');
        return text(s);
      }
      case 'snmp': return text(this.snmp(i));
      case 'snmp6': return text(['Ip6InReceives', 'Ip6InHdrErrors', 'Ip6InDelivers', 'Ip6OutRequests', 'Icmp6InMsgs', 'Icmp6InErrors', 'Icmp6OutMsgs', 'Icmp6OutErrors',
        'Udp6InDatagrams', 'Udp6NoPorts', 'Udp6InErrors', 'Udp6OutDatagrams'].map((n) => `${n.padEnd(32)}\t0\n`.replace('\t', ' ')).join(''));
      case 'tcp': case 'udp': case 'tcp6': case 'udp6':
        return text('  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n');
      default: return fail(E.NOENT);
    }
  }
  snmp(i) {
    const n = (c) => Array(c).fill(0).join(' ');
    return 'Ip: Forwarding DefaultTTL InReceives InHdrErrors InAddrErrors ForwDatagrams InUnknownProtos InDiscards InDelivers OutRequests OutDiscards OutNoRoutes ReasmTimeout ReasmReqds ReasmOKs ReasmFails FragOKs FragFails FragCreates\n' +
      `Ip: 2 64 ${i.rx[1]} 0 0 0 0 0 ${i.rx[1]} ${i.tx[1]} ${n(9)}\n` +
      'Icmp: InMsgs InErrors InCsumErrors InDestUnreachs InTimeExcds InParmProbs InSrcQuenchs InRedirects InEchos InEchoReps InTimestamps InTimestampReps InAddrMasks InAddrMaskReps OutMsgs OutErrors OutDestUnreachs OutTimeExcds OutParmProbs OutSrcQuenchs OutRedirects OutEchos OutEchoReps OutTimestamps OutTimestampReps OutAddrMasks OutAddrMaskReps\n' +
      `Icmp: ${n(27)}\n` +
      'Tcp: RtoAlgorithm RtoMin RtoMax MaxConn ActiveOpens PassiveOpens AttemptFails EstabResets CurrEstab InSegs OutSegs RetransSegs InErrs OutRsts InCsumErrors\n' +
      `Tcp: 1 200 120000 -1 ${n(4)} ${[...this.net.all].filter((s) => s.proto === 6 && s.state === 3).length} ${n(6)}\n` +
      `Udp: InDatagrams NoPorts InErrors OutDatagrams RcvbufErrors SndbufErrors InCsumErrors\nUdp: ${n(7)}\n`;
  }
  sysctl(path) { // (/proc/sys/net/...)
    const v = { forwarding: 0, ip_default_ttl: 64, hop_limit: 64, base_reachable_time_ms: 30000, dad_transmits: 1, ip_local_port_range: '32768\t60999',
      retrans_time_ms: 1000, disable_ipv6: 0, tcp_keepalive_time: 7200, rmem_max: 212992, wmem_max: 212992, somaxconn: 4096 }[path.split('/').pop()];
    return v === undefined ? fail(E.NOENT) : text(v + '\n');
  }
  sysClass(path) {
    const m = /^\/sys\/class\/net\/(lo|eth0)\/(\w+)$/.exec(path);
    if (!m) fail(E.NOENT);
    const l = this.links()[m[1] === 'lo' ? 0 : 1];
    const v = { carrier: l.up ? 1 : 0, operstate: l.index === LO ? 'unknown' : l.up ? 'up' : 'down', address: [...l.mac].map((x) => x.toString(16).padStart(2, '0')).join(':'),
      mtu: l.mtu, type: l.index === LO ? 772 : 1, ifindex: l.index, iflink: l.index, speed: 1000, duplex: 'full', flags: '0x' + (this.flags(l.index, l.up) & 0xffff).toString(16) }[m[2]];
    return v === undefined ? fail(E.NOENT) : text(v + '\n');
  }
}

const SERVICES = [['ftp-data', 20], ['ftp', 21], ['ssh', 22], ['telnet', 23], ['smtp', 25], ['domain', 53, 2], ['http', 80], ['pop3', 110], ['ntp', 123, 1], ['imap', 143],
  ['ldap', 389], ['https', 443], ['submission', 587], ['ldaps', 636], ['imaps', 993], ['pop3s', 995], ['ms-sql-s', 1433], ['mysql', 3306], ['ms-wbt-server', 3389],
  ['postgresql', 5432], ['http-alt', 8080]].map(([n, p, u]) => (u === 1 ? '' : `${n}\t${p}/tcp\n`) + (u ? `${n}\t${p}/udp\n` : '')).join('');

// AF_NETLINK, NETLINK_ROUTE: answers dumps, and passes on changes to those
// bound to their groups.
class NetlinkSocket extends File {
  constructor(cfg, type) {
    super('netlink');
    this.net = cfg.net;
    this.cfg = cfg;
    this.type = type & 0xf;
    this.flags = O.RDWR | (type & O.NONBLOCK);
    this.groups = 0;
    this.pid = cfg.net.nextNetlink = (cfg.net.nextNetlink || 0xffff0000) + 1;
    this.dq = []; // {data, from: its groups}
    this.rq = new WaitQueue();
  }
  sockaddr(groups) { const b = new Uint8Array(12), dv = new DataView(b.buffer); dv.setUint16(0, 16, true); if (groups === null) dv.setUint32(4, this.pid, true); dv.setUint32(8, groups === null ? this.groups : groups, true); return b; }
  bindTo(k, t, p, len) {
    if (len < 12) fail(E.INVAL);
    const b = k.copyIn(t, p, 12), dv = new DataView(b.buffer, b.byteOffset, 12);
    if (dv.getUint16(0, true) !== 16) fail(E.INVAL);
    if (dv.getUint32(4, true)) this.pid = dv.getUint32(4, true);
    this.groups = dv.getUint32(8, true);
    if (this.groups) { this.cfg.info(); this.cfg.listeners.add(this); this.net.wanted(); }
    return 0;
  }
  arrive(data, groups) {
    if (this.dq.length > 256) return;
    this.dq.push({ data, from: groups || 0 });
    this.rq.wake(this.cfg.k);
    this.cfg.k.pollChanged();
  }
  send(t, cur) {
    const b = new Uint8Array(Math.min(cur.left, 65536)), n = cur.get(b), dv = new DataView(b.buffer), c = this.cfg;
    for (let o = 0; o + 16 <= n;) {
      const len = dv.getUint32(o, true), type = dv.getUint16(o + 4, true), flags = dv.getUint16(o + 6, true), seq = dv.getUint32(o + 8, true), pid = this.pid;
      if (len < 16 || o + len > n) break;
      const fam = len > 16 ? b[o + 16] : 0;
      let out = null;
      if (type === 18) { // RTM_GETLINK: all, or one by index
        const want = flags & 0x300 || len < 24 ? 0 : dv.getInt32(o + 20, true), ls = c.links().filter((l) => !want || l.index === want);
        out = ls.map((l) => c.linkMessage(l, seq, pid, want ? 0 : 2));
        if (want) { if (out.length) { this.arrive(out[0]); o += (len + 3) & ~3; continue; } out = null; }
      } else if (type === 22) out = c.addresses().filter((a) => !fam || (fam === 2) === (a[0] === 4)).map(([v, i, a, x, scope]) => c.addrMessage(v, i, a, x, scope, true, seq, pid, 2)); // RTM_GETADDR
      else if (type === 26) out = c.routeMessages(seq, pid, 2); // RTM_GETROUTE
      else if (type === 30) out = []; // RTM_GETNEIGH
      if (out) for (const m of [...out, c.message(3, seq, pid, 2, new Uint8Array(4), [])]) this.arrive(m); // (NLMSG_DONE last)
      else { // NLMSG_ERROR: -EOPNOTSUPP, or 0 for an acknowledgement
        const e = new Uint8Array(20);
        new DataView(e.buffer).setInt32(0, type < 16 ? 0 : -E.OPNOTSUPP, true);
        e.set(b.subarray(o, o + 16), 4);
        if (type >= 16 || flags & 4) this.arrive(c.message(2, seq, pid, 0, e, []));
      }
      o += (len + 3) & ~3;
    }
    return n;
  }
  recv(t, cur, flags, info) {
    const { until } = require('./net.js');
    return until(this.cfg.k, t, this.rq, () => {
      const d = this.dq[0];
      if (!d) return BLOCK;
      const n = cur.put(d.data);
      if (!(flags & 2)) this.dq.shift(); // MSG_PEEK
      if (info) { info.d = d; info.flags = n < d.data.length ? 0x20 : 0; } // MSG_TRUNC
      return flags & 0x20 ? d.data.length : n;
    }, null, this.flags & O.NONBLOCK || flags & 0x40);
  }
  poll() { return (this.dq.length ? POLLIN : 0) | POLLOUT; }
  ioctl(k, t, req, p) { return this.cfg.ioctl(t, req, p); }
  stat() { return { mode: S_IF.SOCK | 0o777, ino: this.ino, size: 0 }; }
  release() { this.cfg.listeners.delete(this); }
}

module.exports = { NetConfig, NetlinkSocket };
