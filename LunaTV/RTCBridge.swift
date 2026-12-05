import AVFoundation
import Foundation
import LiveKitWebRTC
import UIKit

/// Native side of rtc-polyfill.js: one LiveKitWebRTC object per JS object, keyed by the ids JS made.
/// Calls arrive as WKScriptMessage bodies; results and events go back through `send(js:)`.
final class RTCBridge: NSObject {
    private static let factory: LKRTCPeerConnectionFactory = {
        LKRTCInitializeSSL()
        // Apple TV has no microphone: the default voice-processing I/O unit fails to start because it
        // opens input too, which silences playout. Use playback-only audio and the AVAudioEngine ADM.
        let audio = LKRTCAudioSessionConfiguration.webRTC()
        audio.category = AVAudioSession.Category.playback.rawValue
        audio.categoryOptions = []
        audio.mode = AVAudioSession.Mode.moviePlayback.rawValue
        audio.inputNumberOfChannels = 0
        LKRTCAudioSessionConfiguration.setWebRTC(audio)
        let factory = LKRTCPeerConnectionFactory(audioDeviceModuleType: .audioEngine, bypassVoiceProcessing: true,
                                          encoderFactory: LKRTCDefaultVideoEncoderFactory(),
                                          decoderFactory: LKRTCDefaultVideoDecoderFactory(), audioProcessingModule: nil)
        factory.audioDeviceModule.setPlatformVoiceProcessingAllowed(false)
        return factory
    }()

    private let send: (String) -> Void
    private let videoHost: UIView
    private var pcs: [String: PeerConnection] = [:]
    fileprivate var channels: [String: DataChannel] = [:]
    private var videoView: VideoLayerView?
    private var videoTracks: [String: (track: LKRTCVideoTrack, pc: String)] = [:]  // by stream id
    private var shown: (track: LKRTCVideoTrack, pc: String)?  // the one track drawing into videoView

    init(videoHost: UIView, send: @escaping (String) -> Void) {
        self.videoHost = videoHost
        self.send = send
    }

    /// Codec lists that RTCRtpReceiver/Sender.getCapabilities report synchronously in JS.
    static func capabilitiesScript() -> String {
        func caps(_ kind: LKRTCRtpMediaType) -> [String: Any] {
            let c = factory.rtpReceiverCapabilities(forKind: kind == .video ? "video" : "audio")
            return ["codecs": c.codecs.map { codec -> [String: Any] in
                        var d: [String: Any] = ["mimeType": codec.mimeType, "clockRate": codec.clockRate?.intValue ?? 0]
                        if let ch = codec.numChannels { d["channels"] = ch.intValue }
                        let fmtp = codec.parameters.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ";")
                        if !fmtp.isEmpty { d["sdpFmtpLine"] = fmtp }
                        return d
                    },
                    "headerExtensions": c.headerExtensions.map { ["uri": $0.uri] }]
        }
        let json = Self.json(["video": caps(.video), "audio": caps(.audio)])
        return "window.__lunaRTCCaps = \(json);"
    }

    // MARK: JS -> native

    func handle(_ body: Any) {
        guard let m = body as? [String: Any], let op = m["op"] as? String else { return }
        let id = m["id"] as? String
        let pcId = m["pc"] as? String
        let pc = pcId.flatMap { pcs[$0] }

        switch op {
        case "pcNew":
            guard let pcId else { return }
            teardown(pcId)
            pcs[pcId] = PeerConnection(id: pcId, cfg: m["cfg"] as? [String: Any] ?? [:], bridge: self)
        case "addTransceiver":
            pc?.addTransceiver(trId: m["tr"] as? String ?? "", kind: m["kind"] as? String ?? "video",
                               direction: m["direction"] as? String ?? "sendrecv")
        case "setCodecPrefs":
            pc?.setCodecPreferences(trId: m["tr"] as? String ?? "", codecs: m["codecs"] as? [[String: Any]] ?? [])
        case "dcNew":
            guard let pc, let pcId, let dcId = m["dc"] as? String else { return }
            if let ch = pc.createDataChannel(label: m["label"] as? String ?? "", opts: m["opts"] as? [String: Any] ?? [:]) {
                channels[dcId] = DataChannel(id: dcId, pc: pcId, channel: ch, bridge: self)
            }
        case "dcSend":
            guard let ch = (m["dc"] as? String).flatMap({ channels[$0] }) else { return }
            if let text = m["text"] as? String {
                ch.channel.sendData(LKRTCDataBuffer(data: Data(text.utf8), isBinary: false))
            } else if let b64 = m["b64"] as? String, let data = Data(base64Encoded: b64) {
                ch.channel.sendData(LKRTCDataBuffer(data: data, isBinary: true))
            }
        case "dcClose":
            (m["dc"] as? String).flatMap { channels[$0] }?.channel.close()
        case "createOffer", "createAnswer":
            guard let pc, let id else { return }
            pc.createDescription(offer: op == "createOffer", iceRestart: m["iceRestart"] as? Bool ?? false) { [weak self] result in self?.reply(id, result) }
        case "setLocal", "setRemote":
            guard let pc, let id else { return }
            pc.setDescription(local: op == "setLocal", type: m["type"] as? String ?? "offer", sdp: m["sdp"] as? String ?? "") {
                [weak self] result in self?.reply(id, result)
            }
        case "addIce":
            guard let pc, let id else { return }
            pc.addIce(candidate: m["candidate"] as? String ?? "", mid: m["sdpMid"] as? String,
                      index: Int32(clamping: m["sdpMLineIndex"] as? Int ?? 0)) { [weak self] result in self?.reply(id, result) }
        case "getStats":
            guard let pc, let id else { return }
            pc.stats { [weak self] list in self?.reply(id, .success(list)) }
        case "restartIce":
            pc?.restartIce()
        case "setConfig":
            pc?.setConfiguration(m["cfg"] as? [String: Any] ?? [:])
        case "pcClose":
            if let pcId { teardown(pcId) }
        case "reset":  // a new page started: drop everything the previous document created
            Array(pcs.keys).forEach(teardown)
            channels = [:]
        case "overlay":
            break  // overlays now draw over the video; the gamepad polyfill still reports open/close
        case "attachVideo":
            if let sid = m["stream"] as? String, let entry = videoTracks[sid] { show(entry.track, pc: entry.pc) }
        case "detachVideo":
            // Only when the page detaches the stream that is actually on screen.
            if let sid = m["stream"] as? String, let entry = videoTracks[sid], entry.track === shown?.track { hideVideo() }
        default:
            print("LunaTV rtc: unknown op", op)
        }
    }

    // MARK: native -> JS

    func reply(_ id: String, _ result: Result<Any, Error>) {
        switch result {
        case .success(let v): send("__lunaRTC._r(\(Self.json(id)), true, \(Self.json(v)))")
        case .failure(let e): send("__lunaRTC._r(\(Self.json(id)), false, \(Self.json(e.localizedDescription)))")
        }
    }

    func event(_ obj: String, _ type: String, _ data: Any) {
        send("__lunaRTC._e(\(Self.json(obj)), \(Self.json(type)), \(Self.json(data)))")
    }

    private let frameCounter = FrameCounter()

    /// Remote audio arrived: make sure the engine plays it out (Apple TV has no mic to record from).
    /// WebKit re-sets the app's shared AVAudioSession (category Ambient) for page audio, which stops
    /// WebRTC's engine; so re-assert playback and restart playout whenever the engine is found stopped.
    private var audioWatch: Timer?
    private var audioObservers: [NSObjectProtocol] = []
    func gotAudio() {
        guard audioWatch == nil else { return }  // one watchdog for however many audio tracks
        let adm = Self.factory.audioDeviceModule
        audioObservers = [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                          Notification.Name.AVAudioEngineConfigurationChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { n in
                Log.write("rtc: audio notice \(n.name.rawValue) \(n.userInfo ?? [:])")
            }
        }
        audioWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            let session = AVAudioSession.sharedInstance()
            guard !adm.isEngineRunning else { return }
            Log.write("rtc: audio engine stopped (category \(session.category.rawValue)); restarting")
            do {
                try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
                try session.setActive(true)
            } catch { Log.write("rtc: audio session error \(error)") }
            _ = adm.stopPlayout()
            let i = adm.initPlayout(), st = adm.startPlayout()
            Log.write("rtc: audio initPlayout=\(i) startPlayout=\(st) engine=\(adm.isEngineRunning)")
        }
    }

    private func stopAudioWatch() {
        audioWatch?.invalidate()
        audioWatch = nil
        audioObservers.forEach(NotificationCenter.default.removeObserver)
        audioObservers = []
    }

    /// Close one peer connection and release everything it owns (channels, tracks, video, audio watchdog).
    private func teardown(_ pcId: String) {
        guard let pc = pcs.removeValue(forKey: pcId) else { return }
        pc.close()
        channels = channels.filter { $0.value.pc != pcId }
        if shown?.pc == pcId { hideVideo() }
        videoTracks = videoTracks.filter { $0.value.pc != pcId }
        if pcs.isEmpty { stopAudioWatch() }
    }

    func gotVideo(_ track: LKRTCVideoTrack, streamIds: [String], pc: String) {
        Log.write("rtc: got video track \(track.trackId) streams \(streamIds)")
        streamIds.forEach { videoTracks[$0] = (track, pc) }
        show(track, pc: pc)  // shortcut: show the newest video track at once, full screen, whatever the page does
    }

    /// Remove the native video layer so Luna's page shows again after a game ends.
    private func hideVideo() {
        if let s = shown {
            if let v = videoView { s.track.remove(v) }
            s.track.remove(frameCounter)
        }
        shown = nil
        videoView?.removeFromSuperview()
        videoView = nil
    }

    private func show(_ track: LKRTCVideoTrack, pc: String) {
        if let s = shown {
            if s.track === track { return }
            if let v = videoView { s.track.remove(v) }  // one track per view, or frames interleave
            s.track.remove(frameCounter)
        }
        let view = videoView ?? {
            let v = VideoLayerView(frame: videoHost.bounds)
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.onSize = { [weak self] size in
                self?.send("__lunaRTC.video = {width: \(Int(size.width)), height: \(Int(size.height))}")
            }
            videoHost.insertSubview(v, at: 0)  // under the (transparent) web view, so Luna's overlays show on top
            videoView = v
            return v
        }()
        track.add(view)
        track.add(frameCounter)
        shown = (track, pc)
    }

    static func json(_ v: Any) -> String {
        if let s = v as? String { return json([s]).dropFirst().dropLast().description }
        guard JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed]) else { return "null" }
        return String(decoding: d, as: UTF8.self)
    }
}

// MARK: - Peer connection

private final class PeerConnection: NSObject, LKRTCPeerConnectionDelegate {
    let id: String
    weak var bridge: RTCBridge?
    private var pc: LKRTCPeerConnection!
    private var transceivers: [String: LKRTCRtpTransceiver] = [:]  // JS transceiver id -> native

    init(id: String, cfg: [String: Any], bridge: RTCBridge) {
        self.id = id
        self.bridge = bridge
        super.init()
        pc = RTCBridgeFactory.shared.peerConnection(with: Self.config(cfg), constraints: LKRTCMediaConstraints(mandatoryConstraints: nil,
                                                    optionalConstraints: nil), delegate: self)
    }

    static func config(_ cfg: [String: Any]) -> LKRTCConfiguration {
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        config.iceServers = (cfg["iceServers"] as? [[String: Any]] ?? []).map {
            LKRTCIceServer(urlStrings: $0["urls"] as? [String] ?? [], username: $0["username"] as? String,
                           credential: $0["credential"] as? String)
        }
        if cfg["iceTransportPolicy"] as? String == "relay" { config.iceTransportPolicy = .relay }
        return config
    }

    func setConfiguration(_ cfg: [String: Any]) {
        if !pc.setConfiguration(Self.config(cfg)) { Log.write("rtc: setConfiguration rejected") }
    }

    func restartIce() { pc.restartIce() }

    func addTransceiver(trId: String, kind: String, direction: String) {
        let initDict = LKRTCRtpTransceiverInit()
        initDict.direction = Self.direction(direction)
        if let t = pc.addTransceiver(of: kind == "audio" ? .audio : .video, init: initDict) { transceivers[trId] = t }
    }

    func setCodecPreferences(trId: String, codecs: [[String: Any]]) {
        guard let t = transceivers[trId], !codecs.isEmpty else { return }
        let kind = t.mediaType == .audio ? "audio" : "video"
        let available = RTCBridgeFactory.shared.rtpReceiverCapabilities(forKind: kind).codecs
        // Keep the page's order, matched by MIME type (and fmtp where given).
        var picked: [LKRTCRtpCodecCapability] = []
        for c in codecs {
            let mime = (c["mimeType"] as? String ?? "").lowercased()
            let fmtp = c["sdpFmtpLine"] as? String
            for a in available where a.mimeType.lowercased() == mime && !picked.contains(where: { $0 === a }) {
                let afmtp = a.parameters.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ";")
                if fmtp == nil || Set(fmtp!.split(separator: ";")) == Set(afmtp.split(separator: ";")) { picked.append(a) }
            }
        }
        do { try t.setCodecPreferences(picked, error: ()) } catch { print("LunaTV rtc: setCodecPreferences failed", error) }
    }

    func createDataChannel(label: String, opts: [String: Any]) -> LKRTCDataChannel? {
        let c = LKRTCDataChannelConfiguration()
        c.isOrdered = opts["ordered"] as? Bool ?? true
        if let r = opts["maxRetransmits"] as? Int { c.maxRetransmits = Int32(clamping: r) }
        if let l = opts["maxPacketLifeTime"] as? Int { c.maxPacketLifeTime = Int32(clamping: l) }
        c.protocol = opts["protocol"] as? String ?? ""
        c.isNegotiated = opts["negotiated"] as? Bool ?? false
        if let cid = opts["id"] as? Int { c.channelId = Int32(clamping: cid) }
        return pc.dataChannel(forLabel: label, configuration: c)
    }

    func createDescription(offer: Bool, iceRestart: Bool, done: @escaping (Result<Any, Error>) -> Void) {
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: iceRestart ? ["IceRestart": "true"] : nil, optionalConstraints: nil)
        let handler: (LKRTCSessionDescription?, Error?) -> Void = { sdp, err in
            DispatchQueue.main.async {
                if let sdp { done(.success(Self.descDict(sdp))) } else { done(.failure(err ?? NSError(domain: "rtc", code: 1))) }
            }
        }
        offer ? pc.offer(for: constraints, completionHandler: handler) : pc.answer(for: constraints, completionHandler: handler)
    }

    func setDescription(local: Bool, type: String, sdp: String, done: @escaping (Result<Any, Error>) -> Void) {
        let desc = LKRTCSessionDescription(type: LKRTCSessionDescription.type(for: type), sdp: sdp)
        let handler: (Error?) -> Void = { [weak self] err in
            DispatchQueue.main.async {
                guard let self else { return }
                if let err { done(.failure(err)); return }
                done(.success(self.descState()))
            }
        }
        local ? pc.setLocalDescription(desc, completionHandler: handler) : pc.setRemoteDescription(desc, completionHandler: handler)
    }

    func addIce(candidate: String, mid: String?, index: Int32, done: @escaping (Result<Any, Error>) -> Void) {
        pc.add(LKRTCIceCandidate(sdp: candidate, sdpMLineIndex: index, sdpMid: mid)) { err in
            DispatchQueue.main.async { err.map { done(.failure($0)) } ?? done(.success(NSNull())) }
        }
    }

    func stats(done: @escaping ([[String: Any]]) -> Void) {
        pc.statistics { report in
            let list = report.statistics.values.map { s -> [String: Any] in
                var d: [String: Any] = ["id": s.id, "type": s.type, "timestamp": s.timestamp_us / 1000]
                for (k, v) in s.values { d[k] = v }
                return d
            }
            // NSNumber/NSString/arrays only, so the list is valid JSON.
            DispatchQueue.main.async { done(list.filter { JSONSerialization.isValidJSONObject($0) }) }
        }
    }

    func close() { pc.close() }

    private func descState() -> [String: Any] {
        var d: [String: Any] = ["signalingState": Self.signaling(pc.signalingState)]
        if let l = pc.localDescription { d["local"] = Self.descDict(l) }
        if let r = pc.remoteDescription { d["remote"] = Self.descDict(r) }
        d["mids"] = transceivers.map { entry -> [String: Any] in
            var current = LKRTCRtpTransceiverDirection.inactive
            let has = entry.value.currentDirection(&current)
            return ["tr": entry.key, "mid": entry.value.mid, "currentDirection": has ? Self.direction(current) : NSNull()]
        }
        return d
    }

    private func jsTransceiverId(for t: LKRTCRtpTransceiver) -> String? {
        transceivers.first { $0.value === t || $0.value.mid == t.mid }?.key
    }

    // MARK: delegate (called on WebRTC's signaling thread)

    private func emit(_ type: String, _ data: Any) {
        DispatchQueue.main.async { [weak self] in guard let self else { return }; self.bridge?.event(self.id, type, data) }
    }

    func peerConnection(_ pc: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) { emit("signalingState", ["state": Self.signaling(stateChanged)]) }
    func peerConnection(_ pc: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: LKRTCPeerConnection) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {
        let names: [LKRTCIceConnectionState: String] = [.new: "new", .checking: "checking", .connected: "connected", .completed: "completed",
                                                         .failed: "failed", .disconnected: "disconnected", .closed: "closed"]
        emit("iceConnectionState", ["state": names[newState] ?? "new"])
    }
    func peerConnection(_ pc: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {
        let name = [LKRTCIceGatheringState.new: "new", .gathering: "gathering", .complete: "complete"][newState] ?? "new"
        emit("iceGatheringState", ["state": name])
        if newState == .complete { emit("icecandidate", NSNull()) }
    }
    func peerConnection(_ pc: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        let names: [LKRTCPeerConnectionState: String] = [.new: "new", .connecting: "connecting", .connected: "connected",
                                                          .disconnected: "disconnected", .failed: "failed", .closed: "closed"]
        emit("connectionState", ["state": names[newState] ?? "new"])
    }
    func peerConnection(_ pc: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {
        emit("icecandidate", ["candidate": "candidate:" + candidate.sdp.replacingOccurrences(of: "candidate:", with: ""),
                              "sdpMid": candidate.sdpMid ?? "0", "sdpMLineIndex": candidate.sdpMLineIndex])
    }
    func peerConnection(_ pc: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let bridge = self.bridge else { return }
            let dcId = "ndc\(dataChannel.channelId)-\(UUID().uuidString.prefix(6))"
            // JS must create its channel object before the first state event arrives.
            bridge.event(self.id, "datachannel", ["dc": dcId, "label": dataChannel.label,
                                                  "opts": ["ordered": dataChannel.isOrdered, "id": dataChannel.channelId]])
            bridge.adopt(dataChannel, id: dcId, pc: self.id)
        }
    }
    func peerConnection(_ pc: LKRTCPeerConnection, didAdd rtpReceiver: LKRTCRtpReceiver, streams: [LKRTCMediaStream]) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let bridge = self.bridge, let track = rtpReceiver.track else { return }
            let t = pc.transceivers.first { $0.receiver.receiverId == rtpReceiver.receiverId }
            let streamIds = streams.map { $0.streamId }
            if let video = track as? LKRTCVideoTrack { bridge.gotVideo(video, streamIds: streamIds, pc: self.id) }
            if track is LKRTCAudioTrack { bridge.gotAudio() }
            bridge.event(self.id, "track", ["kind": track.kind, "trackId": track.trackId, "streamIds": streamIds,
                                            "mid": t?.mid ?? "", "tr": t.flatMap { self.jsTransceiverId(for: $0) } ?? ""])
        }
    }

    // MARK: enum helpers

    static func descDict(_ d: LKRTCSessionDescription) -> [String: Any] {
        ["type": LKRTCSessionDescription.string(for: d.type), "sdp": d.sdp]
    }
    static func signaling(_ s: LKRTCSignalingState) -> String {
        [LKRTCSignalingState.stable: "stable", .haveLocalOffer: "have-local-offer", .haveLocalPrAnswer: "have-local-pranswer",
         .haveRemoteOffer: "have-remote-offer", .haveRemotePrAnswer: "have-remote-pranswer", .closed: "closed"][s] ?? "stable"
    }
    static func direction(_ s: String) -> LKRTCRtpTransceiverDirection {
        ["sendrecv": .sendRecv, "sendonly": .sendOnly, "recvonly": .recvOnly, "inactive": .inactive][s] ?? .sendRecv
    }
    static func direction(_ d: LKRTCRtpTransceiverDirection) -> String {
        [LKRTCRtpTransceiverDirection.sendRecv: "sendrecv", .sendOnly: "sendonly", .recvOnly: "recvonly",
         .inactive: "inactive", .stopped: "stopped"][d] ?? "sendrecv"
    }
}

/// The shared factory, reachable from PeerConnection.
enum RTCBridgeFactory {
    static var shared: LKRTCPeerConnectionFactory { RTCBridge.sharedFactory }
}

extension RTCBridge {
    static var sharedFactory: LKRTCPeerConnectionFactory { factory }

    fileprivate func adopt(_ ch: LKRTCDataChannel, id: String, pc: String) {
        channels[id] = DataChannel(id: id, pc: pc, channel: ch, bridge: self)
    }
}

// MARK: - Data channel

private final class DataChannel: NSObject, LKRTCDataChannelDelegate {
    let id: String
    let pc: String
    let channel: LKRTCDataChannel
    weak var bridge: RTCBridge?

    init(id: String, pc: String, channel: LKRTCDataChannel, bridge: RTCBridge) {
        self.id = id
        self.pc = pc
        self.channel = channel
        self.bridge = bridge
        super.init()
        channel.delegate = self
        if channel.readyState == .open { dataChannelDidChangeState(channel) }
    }

    func dataChannelDidChangeState(_ ch: LKRTCDataChannel) {
        let name = [LKRTCDataChannelState.connecting: "connecting", .open: "open", .closing: "closing", .closed: "closed"][ch.readyState] ?? "connecting"
        let cid = ch.channelId
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.bridge?.event(self.id, "state", ["state": name, "id": cid])
            if name == "closed" { self.bridge?.channels[self.id] = nil }
        }
    }

    func dataChannel(_ ch: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        let payload: [String: Any] = buffer.isBinary ? ["b64": buffer.data.base64EncodedString()]
                                                     : ["text": String(decoding: buffer.data, as: UTF8.self)]
        DispatchQueue.main.async { [weak self] in guard let self else { return }; self.bridge?.event(self.id, "message", payload) }
    }

    func dataChannel(_ ch: LKRTCDataChannel, didChangeBufferedAmount amount: UInt64) {
        DispatchQueue.main.async { [weak self] in guard let self else { return }; self.bridge?.event(self.id, "buffered", ["amount": amount]) }
    }
}

/// Logs the first decoded frame and then every 300th, to confirm video reaches the renderer.
private final class FrameCounter: NSObject, LKRTCVideoRenderer {
    private var count = 0
    func setSize(_ size: CGSize) { Log.write("rtc: renderer size \(size)") }
    func renderFrame(_ frame: LKRTCVideoFrame?) {
        guard let frame else { return }
        count += 1
        if count == 1 || count % 300 == 0 {
            let n = count, w = frame.width, h = frame.height, buf = String(describing: type(of: frame.buffer))
            DispatchQueue.main.async { Log.write("rtc: frame \(n) \(w)x\(h) \(buf)") }
        }
    }
}
