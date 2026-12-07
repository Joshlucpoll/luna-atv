// WebRTC polyfill for tvOS WKWebView, which ships without WebRTC. Every RTCPeerConnection /
// RTCDataChannel call is forwarded to native LiveKitWebRTC over the "rtc" message handler;
// native answers through window.__lunaRTC._r (call results) and ._e (events).
// Covers what Luna uses: 1 peer connection, binary data channels, a received H.264 + Opus stream.
(() => {
  if (window.__lunaRTC) return;
  const post = m => window.webkit.messageHandlers.rtc.postMessage(m);
  // Luna only: other pages (Amazon sign-in, third-party account linking) keep WebKit's own behaviour. They still
  // tell native to drop a stream the previous page left behind (native accepts only "reset" from them).
  if (!window.__lunaSites.luna.test(location.host)) { try { post({ op: 'reset' }); } catch (e) {} return; }
  // Ids carry a per-document tag, so callbacks meant for a previous page can never hit this page's objects.
  const gen = Math.random().toString(36).slice(2, 8);
  let seq = 0;
  const nextId = p => `${p}${gen}-${++seq}`;
  const pending = new Map();
  const objs = new Map();
  post({ op: 'reset' });  // native: close whatever the previous document left open
  const call = (op, args) => new Promise((resolve, reject) => {
    const id = nextId('c');
    pending.set(id, { resolve, reject, pc: args.pc });
    post({ op, id, ...args });
  });

  const b64ToBuf = b => { const s = atob(b); const u = new Uint8Array(s.length); for (let i = 0; i < s.length; i++) u[i] = s.charCodeAt(i); return u.buffer; };
  const bufToB64 = buf => { const u = buf instanceof Uint8Array ? buf : new Uint8Array(buf); let s = ''; for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode.apply(null, u.subarray(i, i + 0x8000)); return btoa(s); };

  // EventTarget that also calls the matching on<type> property, as real WebRTC objects do.
  class Target extends EventTarget {
    _fire(type, ev) {
      const h = this['on' + type];
      if (typeof h === 'function') { try { h.call(this, ev); } catch (e) { console.error(e); } }
      this.dispatchEvent(ev);
    }
  }
  const evt = (type, props) => Object.assign(new Event(type), props);

  class MediaStreamTrack extends Target {
    constructor(kind, id, label) { super(); Object.assign(this, { kind, id: id || nextId('trk'), label: label || '', enabled: true, muted: false, readyState: 'live', contentHint: '' }); }
    stop() { this.readyState = 'ended'; }
    clone() { return this; }
    getSettings() { return {}; }
    getConstraints() { return {}; }
    getCapabilities() { return {}; }
    applyConstraints() { return Promise.resolve(); }
  }
  class MediaStream extends Target {
    constructor(arg, id) {
      super();
      this.id = id || nextId('ms');
      this._tracks = Array.isArray(arg) ? [...arg] : (arg instanceof MediaStream ? arg.getTracks() : []);
      this.active = true;
    }
    getTracks() { return [...this._tracks]; }
    getAudioTracks() { return this._tracks.filter(t => t.kind === 'audio'); }
    getVideoTracks() { return this._tracks.filter(t => t.kind === 'video'); }
    getTrackById(id) { return this._tracks.find(t => t.id === id) || null; }
    addTrack(t) { if (!this._tracks.includes(t)) { this._tracks.push(t); this._fire('addtrack', evt('addtrack', { track: t })); } }
    removeTrack(t) { this._tracks = this._tracks.filter(x => x !== t); }
    clone() { return new MediaStream(this._tracks); }
  }

  class RTCSessionDescription {
    constructor(init = {}) { this.type = init.type; this.sdp = init.sdp || ''; }
    toJSON() { return { type: this.type, sdp: this.sdp }; }
  }
  class RTCIceCandidate {
    constructor(init = {}) {
      Object.assign(this, { candidate: init.candidate || '', sdpMid: init.sdpMid ?? null, sdpMLineIndex: init.sdpMLineIndex ?? null, usernameFragment: init.usernameFragment ?? null });
      const p = this.candidate.replace(/^candidate:/, '').split(' ');
      Object.assign(this, { foundation: p[0], component: p[1] === '1' ? 'rtp' : 'rtcp', protocol: p[2], priority: +p[3], address: p[4], port: +p[5], type: p[7] });
    }
    toJSON() { return { candidate: this.candidate, sdpMid: this.sdpMid, sdpMLineIndex: this.sdpMLineIndex, usernameFragment: this.usernameFragment }; }
  }

  class RTCDataChannel extends Target {
    constructor(pc, id, label, opts = {}) {
      super();
      Object.assign(this, { _pc: pc, _id: id, label, ordered: opts.ordered ?? true, maxRetransmits: opts.maxRetransmits ?? null,
        maxPacketLifeTime: opts.maxPacketLifeTime ?? null, protocol: opts.protocol || '', negotiated: !!opts.negotiated,
        id: opts.id ?? null, readyState: 'connecting', bufferedAmount: 0, bufferedAmountLowThreshold: 0, binaryType: 'arraybuffer' });
      objs.set(id, this);
      if (pc._dcs) pc._dcs.push(this);
    }
    send(data) {
      if (this.readyState !== 'open') throw new DOMException('RTCDataChannel.readyState is not open', 'InvalidStateError');
      if (typeof data === 'string') return post({ op: 'dcSend', dc: this._id, text: data });
      post({ op: 'dcSend', dc: this._id, b64: bufToB64(data instanceof ArrayBuffer ? data : new Uint8Array(data.buffer, data.byteOffset, data.byteLength)) });
    }
    close() { if (this.readyState === 'closed') return; this.readyState = 'closing'; post({ op: 'dcClose', dc: this._id }); }
    _native(type, d) {
      if (type === 'state') {
        this.readyState = d.state;
        if (d.id != null) this.id = d.id;
        if (d.state === 'open') this._fire('open', evt('open'));
        if (d.state === 'closed') { objs.delete(this._id); this._fire('close', evt('close')); }
      } else if (type === 'message') {
        const data = d.text != null ? d.text : b64ToBuf(d.b64);
        this._fire('message', new MessageEvent('message', { data }));
      } else if (type === 'buffered') {
        const was = this.bufferedAmount;
        this.bufferedAmount = d.amount;
        if (was > this.bufferedAmountLowThreshold && d.amount <= this.bufferedAmountLowThreshold) this._fire('bufferedamountlow', evt('bufferedamountlow'));
      }
    }
  }

  const caps = window.__lunaRTCCaps || { video: { codecs: [], headerExtensions: [] }, audio: { codecs: [], headerExtensions: [] } };
  class RTCRtpReceiver {
    constructor(pc, tr, track) { this._pc = pc; this._tr = tr; this.track = track; this.transport = null; this.jitterBufferTarget = null; this.playoutDelayHint = null; }
    getParameters() { return { codecs: [], headerExtensions: [], rtcp: {} }; }
    getStats() { return this._pc.getStats(); }
    getContributingSources() { return []; }
    getSynchronizationSources() { return []; }
    static getCapabilities(kind) { return caps[kind] || null; }
  }
  class RTCRtpSender {
    constructor(pc, tr, track) { this._pc = pc; this._tr = tr; this.track = track || null; this.transport = null; this.dtmf = null; }
    replaceTrack(t) { this.track = t; return Promise.resolve(); }
    getParameters() { return { encodings: [{}], codecs: [], headerExtensions: [], rtcp: {}, transactionId: '' }; }
    setParameters() { return Promise.resolve(); }
    getStats() { return this._pc.getStats(); }
    setStreams() {}
    static getCapabilities(kind) { return caps[kind] || null; }
  }
  class RTCRtpTransceiver {
    constructor(pc, id, kind, direction, sendTrack) {
      Object.assign(this, { _pc: pc, _id: id, _kind: kind, mid: null, direction: direction || 'sendrecv', currentDirection: null, stopped: false });
      this.receiver = new RTCRtpReceiver(pc, this, new MediaStreamTrack(kind));
      this.sender = new RTCRtpSender(pc, this, sendTrack);
    }
    setCodecPreferences(codecs) { post({ op: 'setCodecPrefs', pc: this._pc._id, tr: this._id, codecs: (codecs || []).map(c => ({ mimeType: c.mimeType, clockRate: c.clockRate, channels: c.channels, sdpFmtpLine: c.sdpFmtpLine })) }); }
    stop() { this.stopped = true; this.currentDirection = 'stopped'; }
  }

  const nativeCfg = c => ({ iceServers: (c.iceServers || []).map(s => ({ urls: [].concat(s.urls || s.url || []), username: s.username, credential: s.credential })),
    iceTransportPolicy: c.iceTransportPolicy, bundlePolicy: c.bundlePolicy, rtcpMuxPolicy: c.rtcpMuxPolicy });
  class RTCPeerConnection extends Target {
    constructor(cfg = {}) {
      super();
      this._id = nextId('pc');
      this._cfg = cfg || {};
      this._tr = [];
      this._streams = new Map();
      this._dcs = [];
      Object.assign(this, { connectionState: 'new', iceConnectionState: 'new', iceGatheringState: 'new', signalingState: 'stable',
        localDescription: null, remoteDescription: null, currentLocalDescription: null, currentRemoteDescription: null,
        pendingLocalDescription: null, pendingRemoteDescription: null, canTrickleIceCandidates: null, sctp: null });
      objs.set(this._id, this);
      window.__lunaRTC.pcs.push(this);  // debug handle
      post({ op: 'pcNew', pc: this._id, cfg: nativeCfg(this._cfg) });
    }
    static generateCertificate() { return Promise.resolve({ expires: Date.now() + 864e5, getFingerprints: () => [] }); }
    getConfiguration() { return this._cfg; }
    setConfiguration(c) { this._cfg = c || {}; post({ op: 'setConfig', pc: this._id, cfg: nativeCfg(this._cfg) }); }
    _addTr(kind, direction, track) {
      const t = new RTCRtpTransceiver(this, nextId('tr'), kind, direction, track);
      this._tr.push(t);
      post({ op: 'addTransceiver', pc: this._id, tr: t._id, kind, direction: t.direction });
      return t;
    }
    addTransceiver(trackOrKind, init = {}) {
      const kind = typeof trackOrKind === 'string' ? trackOrKind : trackOrKind.kind;
      return this._addTr(kind, init.direction, typeof trackOrKind === 'string' ? null : trackOrKind);
    }
    addTrack(track) {
      // No local capture on tvOS: negotiate the m-line but send nothing.
      const free = this._tr.find(t => t._kind === track.kind && !t.sender.track && !t.stopped);
      if (free) { free.sender.track = track; return free.sender; }
      return this._addTr(track.kind, 'sendrecv', track).sender;
    }
    removeTrack(sender) { sender.track = null; }
    getTransceivers() { return [...this._tr]; }
    getSenders() { return this._tr.map(t => t.sender); }
    getReceivers() { return this._tr.map(t => t.receiver); }
    createDataChannel(label, opts = {}) {
      const ch = new RTCDataChannel(this, nextId('dc'), label, opts);
      post({ op: 'dcNew', pc: this._id, dc: ch._id, label, opts: { ordered: ch.ordered, maxRetransmits: ch.maxRetransmits, maxPacketLifeTime: ch.maxPacketLifeTime, protocol: ch.protocol, negotiated: ch.negotiated, id: ch.id } });
      return ch;
    }
    async createOffer(opts) { return new RTCSessionDescription(await call('createOffer', { pc: this._id, iceRestart: !!(opts && opts.iceRestart) })); }
    async createAnswer() { return new RTCSessionDescription(await call('createAnswer', { pc: this._id })); }
    async setLocalDescription(d) {
      if (!d || !d.sdp) d = await (this.signalingState === 'have-remote-offer' ? this.createAnswer() : this.createOffer());
      const r = await call('setLocal', { pc: this._id, type: d.type, sdp: d.sdp });
      this._applyDesc(r);
    }
    async setRemoteDescription(d) {
      const r = await call('setRemote', { pc: this._id, type: d.type, sdp: d.sdp });
      this._applyDesc(r);
    }
    _applyDesc(r) {
      const desc = x => x ? new RTCSessionDescription(x) : null;
      this.localDescription = this.currentLocalDescription = desc(r.local);
      this.remoteDescription = this.currentRemoteDescription = desc(r.remote);
      this.signalingState = r.signalingState;
      for (const m of r.mids || []) { const t = this._tr.find(x => x._id === m.tr); if (t) { t.mid = m.mid; t.currentDirection = m.currentDirection || t.direction; } }
    }
    async addIceCandidate(c) {
      if (!c || !c.candidate) return;
      await call('addIce', { pc: this._id, candidate: c.candidate, sdpMid: c.sdpMid ?? null, sdpMLineIndex: c.sdpMLineIndex ?? 0 });
    }
    async getStats() {
      const list = await call('getStats', { pc: this._id });
      return new Map(list.map(s => [s.id, s]));
    }
    restartIce() { post({ op: 'restartIce', pc: this._id }); }
    close() {
      if (this.connectionState === 'closed') return;
      this.connectionState = this.iceConnectionState = 'closed'; this.signalingState = 'closed';
      post({ op: 'pcClose', pc: this._id });
      // Drop this connection's JS objects so repeated sessions don't pile up.
      objs.delete(this._id);
      for (const ch of this._dcs) { ch.readyState = 'closed'; objs.delete(ch._id); }
      // Calls still in flight would otherwise never settle.
      for (const [id, p] of pending) if (p.pc === this._id) { pending.delete(id); p.reject(new DOMException('RTCPeerConnection is closed', 'InvalidStateError')); }
      const all = window.__lunaRTC.pcs, i = all.indexOf(this);
      if (i >= 0) all.splice(i, 1);
      if (!all.length) restoreBackdrop();
    }
    _native(type, d) {
      switch (type) {
        case 'icecandidate': {
          const cand = d && d.candidate ? new RTCIceCandidate(d) : null;
          this._fire('icecandidate', evt('icecandidate', { candidate: cand }));
          break;
        }
        case 'iceGatheringState': this.iceGatheringState = d.state; this._fire('icegatheringstatechange', evt('icegatheringstatechange')); break;
        case 'iceConnectionState': this.iceConnectionState = d.state; this._fire('iceconnectionstatechange', evt('iceconnectionstatechange')); break;
        case 'connectionState': this.connectionState = d.state; this._fire('connectionstatechange', evt('connectionstatechange')); break;
        case 'signalingState': this.signalingState = d.state; this._fire('signalingstatechange', evt('signalingstatechange')); break;
        case 'track': {
          let t = this._tr.find(x => x._id === d.tr) || this._tr.find(x => x.mid === d.mid) || this._tr.find(x => x._kind === d.kind && !x._gotTrack);
          if (!t) { t = new RTCRtpTransceiver(this, d.tr || nextId('tr'), d.kind, 'recvonly'); this._tr.push(t); }
          t._gotTrack = true;
          if (d.mid) t.mid = d.mid;
          const track = t.receiver.track;
          track.id = d.trackId || track.id;
          const streams = (d.streamIds || []).map(sid => {
            let s = this._streams.get(sid);
            if (!s) { s = new MediaStream([], sid); this._streams.set(sid, s); }
            s.addTrack(track);
            return s;
          });
          this._fire('track', evt('track', { track, streams, receiver: t.receiver, transceiver: t }));
          break;
        }
        case 'datachannel': {
          const ch = new RTCDataChannel(this, d.dc, d.label, d.opts);
          this._fire('datachannel', evt('datachannel', { channel: ch }));
          break;
        }
      }
    }
  }

  window.__lunaRTC = {
    _r(id, ok, v) { const p = pending.get(id); if (!p) return; pending.delete(id); ok ? p.resolve(v) : p.reject(new DOMException(String(v), 'OperationError')); },
    _e(obj, type, d) { const o = objs.get(obj); if (o) o._native(type, d); },
    video: { width: 0, height: 0 },
    pcs: [],
  };

  const defs = { RTCPeerConnection, webkitRTCPeerConnection: RTCPeerConnection, RTCSessionDescription, RTCIceCandidate, RTCDataChannel,
    RTCRtpTransceiver, RTCRtpReceiver, RTCRtpSender, MediaStream, MediaStreamTrack,
    RTCTrackEvent: class extends Event { constructor(t, i = {}) { super(t, i); Object.assign(this, i); } },
    RTCDataChannelEvent: class extends Event { constructor(t, i = {}) { super(t, i); this.channel = i.channel; } },
    RTCPeerConnectionIceEvent: class extends Event { constructor(t, i = {}) { super(t, i); this.candidate = i.candidate ?? null; } } };
  for (const [k, v] of Object.entries(defs)) Object.defineProperty(window, k, { value: v, writable: true, configurable: true });

  // Native video sits *under* a transparent web view, so Luna's overlays draw over the game. Make the <video>
  // and everything behind it transparent while streaming; put the old inline backgrounds back afterwards.
  // Luna sets srcObject before inserting the <video>, so (re)apply on a timer while a stream is attached.
  let cleared = [], streamVideo = null, videoOpacity = null, wasConnected = false;
  const clearBackdrop = video => {
    restoreBackdrop();
    streamVideo = video;
    wasConnected = video.isConnected;
    videoOpacity = [video, video.style.getPropertyValue('opacity'), video.style.getPropertyPriority('opacity')];
    video.style.setProperty('opacity', '0', 'important');
    applyBackdrop();
  };
  const applyBackdrop = () => {
    if (!streamVideo) return;
    // Luna removed the <video> without detaching the stream (game over): put the page's backgrounds back.
    if (!streamVideo.isConnected) { if (wasConnected) restoreBackdrop(); return; }
    wasConnected = true;
    for (let e = streamVideo; e; e = e.parentElement) {
      if (cleared.some(c => c[0] === e)) continue;
      cleared.push([e, e.style.getPropertyValue('background'), e.style.getPropertyPriority('background')]);
      e.style.setProperty('background', 'transparent', 'important');
    }
  };
  const restoreBackdrop = () => {
    for (const [e, v, p] of cleared) { if (v) e.style.setProperty('background', v, p); else e.style.removeProperty('background'); }
    if (videoOpacity) { const [e, v, p] = videoOpacity; if (v) e.style.setProperty('opacity', v, p); else e.style.removeProperty('opacity'); }
    cleared = []; streamVideo = null; videoOpacity = null; wasConnected = false;
  };
  setInterval(applyBackdrop, 500);
  // <video>.srcObject = polyfilled stream: native draws the frames; the element only reports state.
  const ME = HTMLMediaElement.prototype, VE = HTMLVideoElement.prototype;
  const desc = (p, k) => Object.getOwnPropertyDescriptor(p, k);
  const wrapGet = (p, k, fake) => { const d = desc(p, k); if (d) Object.defineProperty(p, k, { ...d, get() { return this.__lunaStream ? fake.call(this) : d.get.call(this); } }); };
  const src = desc(ME, 'srcObject');
  Object.defineProperty(ME, 'srcObject', { configurable: true, enumerable: true,
    get() { return this.__lunaStream || (src && src.get ? src.get.call(this) : null); },
    set(v) {
      if (v instanceof MediaStream) {
        this.__lunaStream = v;
        if (v.getVideoTracks().length) clearBackdrop(this);  // not for Luna's <audio> element
        this.__lunaPaused = !this.autoplay;
        if (v.getVideoTracks().length) post({ op: 'attachVideo', stream: v.id });
        setTimeout(() => ['loadstart', 'loadedmetadata', 'loadeddata', 'canplay', 'canplaythrough'].forEach(t => this.dispatchEvent(new Event(t))), 0);
        if (this.autoplay) setTimeout(() => { this.dispatchEvent(new Event('play')); this.dispatchEvent(new Event('playing')); }, 0);
        return;
      }
      if (this.__lunaStream && this.__lunaStream.getVideoTracks().length) post({ op: 'detachVideo', stream: this.__lunaStream.id });
      if (this === streamVideo) restoreBackdrop();
      this.__lunaStream = null;
      if (src && src.set) src.set.call(this, v);
    } });
  const play = ME.play, pause = ME.pause, load = ME.load;
  ME.play = function () {
    if (!this.__lunaStream) return play.call(this);
    this.__lunaPaused = false;
    setTimeout(() => { this.dispatchEvent(new Event('play')); this.dispatchEvent(new Event('playing')); }, 0);
    return Promise.resolve();
  };
  ME.pause = function () { if (!this.__lunaStream) return pause.call(this); this.__lunaPaused = true; this.dispatchEvent(new Event('pause')); };
  ME.load = function () { if (!this.__lunaStream) return load.call(this); };
  wrapGet(ME, 'paused', function () { return this.__lunaPaused; });
  wrapGet(ME, 'ended', () => false);
  wrapGet(ME, 'duration', () => Infinity);
  wrapGet(ME, 'readyState', () => 4);
  wrapGet(ME, 'currentTime', () => performance.now() / 1000);
  wrapGet(VE, 'videoWidth', () => window.__lunaRTC.video.width || 1920);
  wrapGet(VE, 'videoHeight', () => window.__lunaRTC.video.height || 1080);
  // The <video> never gets frames itself (native draws them), so WebKit's own rVFC would never fire for a stream.
  const rvfc = VE.requestVideoFrameCallback, cvfc = VE.cancelVideoFrameCallback;
  let presented = 0;  // a running count, so frame-rate checks don't see a frozen video
  VE.requestVideoFrameCallback = function (cb) {
    if (!this.__lunaStream && rvfc) return rvfc.call(this, cb);
    return requestAnimationFrame(t => cb(t, { width: this.videoWidth, height: this.videoHeight, presentedFrames: ++presented, mediaTime: t / 1000 }));
  };
  VE.cancelVideoFrameCallback = function (id) { if (!this.__lunaStream && cvfc) return cvfc.call(this, id); cancelAnimationFrame(id); };
})();
