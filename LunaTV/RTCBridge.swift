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
                                          decoderFactory: HardwareDecoderFactory(), audioProcessingModule: nil)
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
    // Page JS drives these maps, so cap them (Luna uses 1 peer connection and a few channels).
    private static let maxPCs = 4, maxChannels = 32

    init(videoHost: UIView, send: @escaping (String) -> Void) {
        self.videoHost = videoHost
        self.send = send
    }

    deinit {
        pcs.values.forEach { $0.close() }
        audioWatch?.invalidate()
        audioObservers.forEach(NotificationCenter.default.removeObserver)
        UIApplication.shared.isIdleTimerDisabled = false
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
        // A call for a peer connection that is gone (closed, or never made) still settles its JS promise.
        if pc == nil, let id, ["createOffer", "createAnswer", "setLocal", "setRemote", "addIce", "getStats"].contains(op) {
            return reply(id, .failure(NSError(domain: "rtc", code: 2, userInfo: [NSLocalizedDescriptionKey: "peer connection closed"])))
        }

        switch op {
        case "pcNew":
            guard let pcId else { return }
            teardown(pcId)
            guard pcs.count < Self.maxPCs else { return Log.write("rtc: too many peer connections; ignored \(pcId)") }
            guard let made = PeerConnection(id: pcId, cfg: m["cfg"] as? [String: Any] ?? [:], bridge: self) else {
                return Log.write("rtc: could not create peer connection (bad configuration?)")
            }
            pcs[pcId] = made
        case "addTransceiver":
            pc?.addTransceiver(trId: m["tr"] as? String ?? "", kind: m["kind"] as? String ?? "video",
                               direction: m["direction"] as? String ?? "sendrecv")
        case "setCodecPrefs":
            pc?.setCodecPreferences(trId: m["tr"] as? String ?? "", codecs: m["codecs"] as? [[String: Any]] ?? [])
        case "dcNew":
            guard let pc, let pcId, let dcId = m["dc"] as? String, channels.count < Self.maxChannels else { return }
            if let ch = pc.createDataChannel(label: m["label"] as? String ?? "", opts: m["opts"] as? [String: Any] ?? [:]) {
                channels[dcId] = DataChannel(id: dcId, pc: pcId, channel: ch, bridge: self, announced: true)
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
            videoTracks = [:]
            hideVideo()
            stopAudioWatch()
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
        case .success(let v): send("window.__lunaRTC && __lunaRTC._r(\(Self.json(id)), true, \(Self.json(v)))")
        case .failure(let e): send("window.__lunaRTC && __lunaRTC._r(\(Self.json(id)), false, \(Self.json(e.localizedDescription)))")
        }
    }

    func event(_ obj: String, _ type: String, _ data: Any) {
        send("window.__lunaRTC && __lunaRTC._e(\(Self.json(obj)), \(Self.json(type)), \(Self.json(data)))")
    }

    /// Remote audio arrived: make sure the engine plays it out (Apple TV has no mic to record from).
    /// WebKit re-sets the app's shared AVAudioSession (category Ambient) for page audio, which stops
    /// WebRTC's engine; so re-assert playback and restart playout whenever the engine is found stopped.
    private var audioWatch: Timer?
    private var audioObservers: [NSObjectProtocol] = []
    private var audioInterrupted = false
    func gotAudio() {
        guard audioWatch == nil else { return }  // one watchdog for however many audio tracks
        audioObservers = [
            NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
                // Siri and other system audio interrupt us; don't fight them for the session until they finish.
                let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
                self?.audioInterrupted = type == .began
                Log.write("rtc: audio interruption \(type == .began ? "began" : "ended")")
                if type == .ended { self?.checkAudio() }
            },
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.checkAudio()
            },
        ]
        checkAudio()  // WebKit may already have switched the session to Ambient
        audioWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkAudio() }
    }

    private func checkAudio() {
        let adm = Self.factory.audioDeviceModule
        guard !audioInterrupted, UIApplication.shared.applicationState == .active, !adm.isEngineRunning else { return }
        let session = AVAudioSession.sharedInstance()
        Log.write("rtc: audio engine stopped (category \(session.category.rawValue)); restarting")
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch { Log.write("rtc: audio session error \(error)") }
        _ = adm.stopPlayout()
        let i = adm.initPlayout(), st = adm.startPlayout()
        Log.write("rtc: audio initPlayout=\(i) startPlayout=\(st) engine=\(adm.isEngineRunning)")
    }

    private func stopAudioWatch() {
        audioWatch?.invalidate()
        audioWatch = nil
        audioObservers.forEach(NotificationCenter.default.removeObserver)
        audioObservers = []
        audioInterrupted = false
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
        }
        shown = nil
        videoView?.removeFromSuperview()
        videoView = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func show(_ track: LKRTCVideoTrack, pc: String) {
        if let s = shown {
            if s.track === track { return }
            if let v = videoView { s.track.remove(v) }  // one track per view, or frames interleave
        }
        let view = videoView ?? {
            let v = VideoLayerView(frame: videoHost.bounds)
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.onSize = { [weak self] size in
                self?.send("window.__lunaRTC && (__lunaRTC.video = {width: \(Int(size.width)), height: \(Int(size.height))})")
            }
            videoHost.insertSubview(v, at: 0)  // under the (transparent) web view, so Luna's overlays show on top
            videoView = v
            return v
        }()
        track.add(view)
        shown = (track, pc)
        UIApplication.shared.isIdleTimerDisabled = true  // no screensaver mid-game (controller input doesn't reset it)
    }

    static func json(_ v: Any) -> String {
        // Wrap in an array so strings, numbers and booleans serialise too, then drop the brackets.
        guard JSONSerialization.isValidJSONObject([v]), let d = try? JSONSerialization.data(withJSONObject: [v]) else { return "null" }
        return String(String(decoding: d, as: UTF8.self).dropFirst().dropLast())
    }
}

// MARK: - Peer connection

private final class PeerConnection: NSObject, LKRTCPeerConnectionDelegate {
    let id: String
    weak var bridge: RTCBridge?
    private var pc: LKRTCPeerConnection!  // set in init (or init fails)
    private var transceivers: [String: LKRTCRtpTransceiver] = [:]  // JS transceiver id -> native

    /// Nil when WebRTC rejects the configuration (e.g. a malformed ICE server URL).
    init?(id: String, cfg: [String: Any], bridge: RTCBridge) {
        self.id = id
        self.bridge = bridge
        super.init()
        guard let made = RTCBridgeFactory.shared.peerConnection(with: Self.config(cfg), constraints: LKRTCMediaConstraints(
            mandatoryConstraints: nil, optionalConstraints: nil), delegate: self) else { return nil }
        pc = made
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
                let tokens = { (f: String) in Set(f.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }) }
                if fmtp.map({ tokens($0) == tokens(afmtp) }) ?? true { picked.append(a) }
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
                guard let self else { return done(.failure(NSError(domain: "rtc", code: 2))) }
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
        var sdp = Substring(candidate.sdp)
        if sdp.hasPrefix("a=") { sdp = sdp.dropFirst(2) }
        if sdp.hasPrefix("candidate:") { sdp = sdp.dropFirst("candidate:".count) }
        emit("icecandidate", ["candidate": "candidate:" + sdp,
                              "sdpMid": candidate.sdpMid ?? "0", "sdpMLineIndex": candidate.sdpMLineIndex])
    }
    func peerConnection(_ pc: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ pc: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {
        guard let bridge else { return }
        // Take the delegate now, on the signaling thread, so no early message is lost; its events wait in a
        // queue until JS has created the matching channel object.
        let dcId = "ndc\(dataChannel.channelId)-\(UUID().uuidString.prefix(6))"
        let dc = DataChannel(id: dcId, pc: id, channel: dataChannel, bridge: bridge, announced: false)
        DispatchQueue.main.async { [weak self] in
            guard let self, let bridge = self.bridge, bridge.owns(self) else { return dataChannel.close() }
            bridge.event(self.id, "datachannel", ["dc": dcId, "label": dataChannel.label,
                                                  "opts": ["ordered": dataChannel.isOrdered, "id": dataChannel.channelId]])
            bridge.adopt(dc)
        }
    }
    func peerConnection(_ pc: LKRTCPeerConnection, didAdd rtpReceiver: LKRTCRtpReceiver, streams: [LKRTCMediaStream]) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let bridge = self.bridge, bridge.owns(self), let track = rtpReceiver.track else { return }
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

    fileprivate func adopt(_ dc: DataChannel) {
        guard channels.count < Self.maxChannels else { return dc.channel.close() }
        channels[dc.id] = dc
        dc.announce()
    }
    /// False for callbacks from a peer connection that was torn down or replaced while they were in flight.
    fileprivate func owns(_ pc: PeerConnection) -> Bool { pcs[pc.id] === pc }
}

// MARK: - Data channel

private final class DataChannel: NSObject, LKRTCDataChannelDelegate {
    let id: String
    let pc: String
    let channel: LKRTCDataChannel
    weak var bridge: RTCBridge?
    /// Main thread only. Events wait here until JS has the channel object (remote channels); nil once announced.
    private var queued: [(String, Any)]?
    private var lastState: String?

    /// `announced`: JS already has the object (it created the channel); false for channels the remote side opened.
    init(id: String, pc: String, channel: LKRTCDataChannel, bridge: RTCBridge, announced: Bool) {
        self.id = id
        self.pc = pc
        self.channel = channel
        self.bridge = bridge
        queued = announced ? nil : []
        super.init()
        channel.delegate = self
        if channel.readyState == .open { dataChannelDidChangeState(channel) }
    }

    /// Main thread: JS has created the object; deliver what arrived meanwhile.
    func announce() {
        let pending = queued ?? []
        queued = nil
        pending.forEach { bridge?.event(id, $0.0, $0.1) }
    }

    /// Main thread.
    private func emit(_ type: String, _ data: Any) {
        if queued != nil { queued!.append((type, data)) } else { bridge?.event(id, type, data) }
    }
    /// One hop to main for every event, so states and messages keep their order.
    private func deliver(_ type: String, _ data: Any) {
        DispatchQueue.main.async { [weak self] in self?.emit(type, data) }
    }

    func dataChannelDidChangeState(_ ch: LKRTCDataChannel) {
        let name = [LKRTCDataChannelState.connecting: "connecting", .open: "open", .closing: "closing", .closed: "closed"][ch.readyState] ?? "connecting"
        let cid = ch.channelId
        DispatchQueue.main.async { [weak self] in
            guard let self, name != self.lastState else { return }  // init and the delegate can both report "open"
            self.lastState = name
            self.emit("state", ["state": name, "id": cid])
            if name == "closed" { self.bridge?.channels[self.id] = nil }
        }
    }

    func dataChannel(_ ch: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        deliver("message", buffer.isBinary ? ["b64": buffer.data.base64EncodedString()] : ["text": String(decoding: buffer.data, as: UTF8.self)])
    }

    func dataChannel(_ ch: LKRTCDataChannel, didChangeBufferedAmount amount: UInt64) {
        deliver("buffered", ["amount": amount])
    }
}

/// Only codecs Apple TV decodes in hardware. VideoLayerView draws CVPixelBuffer frames only; software decoders
/// (VP8/VP9/AV1) hand out I420 frames, which would play audio over a black screen.
private final class HardwareDecoderFactory: NSObject, LKRTCVideoDecoderFactory {
    private let base = LKRTCDefaultVideoDecoderFactory()
    func createDecoder(_ info: LKRTCVideoCodecInfo) -> LKRTCVideoDecoder? { base.createDecoder(info) }
    func supportedCodecs() -> [LKRTCVideoCodecInfo] { base.supportedCodecs().filter { ["H264", "H265"].contains($0.name.uppercased()) } }
}
