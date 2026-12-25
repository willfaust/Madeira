// The guest's network in the page, the kernel worker's side (../net.js
// host.net): requests to the app's net_request (host/net/net_host.h) through
// the kernel's own channel, as its op 48: the channel's 32-byte header, then
// the network's 16 and the bytes. Events come another way: net_web.js.
'use strict';

const NET_OP = 48, NET_MAX = 1 << 20;

// kern: the kernel's channel (kworker_web.js), ctl: shared memory of
// NET_CTL bytes that net_web.js has too
const NET_CTL = 4 * (16 + 4 * 1024);
function channelNet(kern, ctl) {
  const { u8, dv } = kern, at = 48, back = 4096;
  return {
    req: u8.subarray(at, at + NET_MAX + 64), max: NET_MAX, ctl: new Int32Array(ctl),
    flags: 0, v0: 0, v1: 0, n: 0, resp: u8.subarray(back + 16),
    start() { if (kern.ready && !kern.ready()) throw new Error('no channel to the app'); },
    call(op, sock, a, b, len) {
      dv.setUint32(32, op, true);
      dv.setUint32(36, sock, true);
      dv.setUint32(40, a, true);
      dv.setUint32(44, b, true);
      const n = kern.callPlaced(NET_OP, 0, 0, 0, 0, 16 + len);
      if (n < 16) { this.n = this.v0 = this.v1 = this.flags = 0; return n < 0 ? -n : 5; }
      this.flags = dv.getUint32(back + 4, true);
      this.v0 = dv.getUint32(back + 8, true);
      this.v1 = dv.getUint32(back + 12, true);
      this.n = n - 16;
      return dv.getInt32(back, true);
    },
  };
}
