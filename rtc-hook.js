(() => {
  if (window.__rtc) return 'already hooked';
  const L = window.__rtc = { calls: {}, events: {}, props: {}, pcs: [], sdp: [], channels: [], sockets: [], other: {} };
  const bump = (o, k) => (o[k] = (o[k] || 0) + 1);
  const wrapProto = (name, proto) => {
    if (!proto) return;
    for (const k of Object.getOwnPropertyNames(proto)) {
      const d = Object.getOwnPropertyDescriptor(proto, k);
      if (!d || k === 'constructor') continue;
      if (typeof d.value === 'function') {
        const f = d.value;
        proto[k] = function (...a) {
          bump(L.calls, name + '.' + k);
          if (k === 'addEventListener') bump(L.events, name + ':' + a[0]);
          const r = f.apply(this, a);
          if (r && typeof r.then === 'function' && /create(Offer|Answer)/.test(k)) r.then(s => sdp(name + '.' + k, s));
          return r;
        };
      } else if (d.set && d.configurable) {
        Object.defineProperty(proto, k, { ...d, set(v) { bump(L.props, name + '.' + k + '='); return d.set.call(this, v); } });
      }
      if (d.get && d.configurable && !d.set) {
        Object.defineProperty(proto, k, { ...d, get() { bump(L.props, name + '.' + k); return d.get.call(this); } });
      }
    }
  };
  const sdp = (where, desc) => {
    const s = desc && desc.sdp; if (!s) return;
    const lines = s.split(/\r?\n/);
    L.sdp.push({ where, type: desc.type,
      m: lines.filter(l => l.startsWith('m=')),
      codecs: [...new Set(lines.filter(l => l.startsWith('a=rtpmap')).map(l => l.split(' ')[1]))],
      fmtp: lines.filter(l => l.startsWith('a=fmtp')).slice(0, 12),
      extmap: lines.filter(l => l.startsWith('a=extmap')).map(l => l.split(' ')[1]),
      misc: lines.filter(l => /^a=(sctp|max-message|setup|group|msid-semantic|ice-options|rtcp-fb)/.test(l)).slice(0, 20) });
  };
  ['RTCPeerConnection', 'RTCDataChannel', 'RTCRtpTransceiver', 'RTCRtpReceiver', 'RTCRtpSender', 'RTCSessionDescription',
   'MediaStream', 'MediaStreamTrack', 'RTCIceCandidate', 'HTMLVideoElement', 'HTMLMediaElement', 'MediaSource', 'WebSocket']
    .forEach(n => window[n] && wrapProto(n, window[n].prototype));
  const PC = window.RTCPeerConnection;
  window.RTCPeerConnection = function (cfg, ...rest) {
    const c = cfg ? { ...cfg, iceServers: (cfg.iceServers || []).map(s => ({ urls: s.urls, hasCredential: !!s.credential })) } : null;
    L.pcs.push({ cfg: c, extraArgs: rest.length ? JSON.stringify(rest) : undefined, t: Date.now() });
    const pc = new PC(cfg, ...rest);
    const srd = pc.setRemoteDescription.bind(pc), sld = pc.setLocalDescription.bind(pc);
    pc.setRemoteDescription = d => { sdp('remote', d); return srd(d); };
    pc.setLocalDescription = d => { if (d) sdp('local', d); return sld(d); };
    const cdc = pc.createDataChannel.bind(pc);
    pc.createDataChannel = (label, opts) => track(cdc(label, opts), 'local', opts);
    pc.addEventListener('datachannel', e => track(e.channel, 'remote'));
    return pc;
  };
  window.RTCPeerConnection.prototype = PC.prototype;
  Object.setPrototypeOf(window.RTCPeerConnection, PC);
  window.webkitRTCPeerConnection = window.RTCPeerConnection;
  const track = (ch, origin, opts) => {
    const info = { label: ch.label, origin, ordered: ch.ordered, maxRetransmits: ch.maxRetransmits, maxPacketLifeTime: ch.maxPacketLifeTime,
      protocol: ch.protocol, negotiated: ch.negotiated, binaryType: ch.binaryType, sent: 0, recv: 0, sentBytes: 0, recvBytes: 0, sentSizes: {}, recvSizes: {}, sampleSent: [], sampleRecv: [] };
    L.channels.push(info);
    const size = d => typeof d === 'string' ? 'str' + Math.min(d.length, 999) : 'bin' + (d.byteLength ?? d.size ?? 0);
    const hex = d => typeof d === 'string' ? 'TXT:' + d.slice(0, 80) : (d instanceof ArrayBuffer || ArrayBuffer.isView(d))
      ? [...new Uint8Array(d.buffer || d, d.byteOffset || 0, Math.min(d.byteLength, 24))].map(b => b.toString(16).padStart(2, '0')).join('') : 'blob';
    const send = ch.send.bind(ch);
    ch.send = d => { info.sent++; bump(info.sentSizes, size(d)); if (info.sampleSent.length < 6) info.sampleSent.push(hex(d)); return send(d); };
    ch.addEventListener('message', e => { info.recv++; bump(info.recvSizes, size(e.data)); if (info.sampleRecv.length < 6) info.sampleRecv.push(hex(e.data)); });
    return ch;
  };
  const WS = window.WebSocket;
  window.WebSocket = function (url, p) { L.sockets.push({ host: new URL(url, location.href).host, path: new URL(url, location.href).pathname, protocols: p }); return p ? new WS(url, p) : new WS(url); };
  window.WebSocket.prototype = WS.prototype; Object.assign(window.WebSocket, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 });
  const gp = navigator.getGamepads.bind(navigator);
  navigator.getGamepads = () => { bump(L.other, 'getGamepads'); return gp(); };
  ['requestVideoFrameCallback'].forEach(k => {
    const f = HTMLVideoElement.prototype[k]; if (f) HTMLVideoElement.prototype[k] = function (...a) { bump(L.other, k); return f.apply(this, a); };
  });
  ['requestPointerLock', 'requestFullscreen'].forEach(k => {
    const f = Element.prototype[k]; if (f) Element.prototype[k] = function (...a) { bump(L.other, k); return f.apply(this, a); };
  });
  return 'hooked; frames=' + window.frames.length;
})();
