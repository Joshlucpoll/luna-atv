import GameController
import QuartzCore
import UIKit

/// Feeds GameController state to the page as W3C "standard" gamepads, because tvOS WebKit's own
/// navigator.getGamepads() stays empty. Sends state at display rate, only when something changed.
final class GamepadBridge: NSObject {
    private let send: (String) -> Void
    private var link: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var lastSig: [Float] = []
    private var lastKeys: [String] = []
    private var ticks = 0
    private var lastPressed = ""
    private var homeHeld = false
    private var selectHeld = false
    /// When Select/A last went down on the first pad; native text prompts only open right after one.
    private(set) var lastSelect: CFTimeInterval = 0
    /// Controller identity per W3C pad index, so a disconnect doesn't silently shift player 2 into slot 0.
    private var slots = [ObjectIdentifier?](repeating: nil, count: 4)
    /// Buttons held by non-controller input (UIKit presses, press gestures, keyboard), per source.
    private var held: [String: [Float]] = [:]
    private var heldGen: [String: Int] = [:]
    private var heldAt: [String: CFTimeInterval] = [:]
    private static let none = [Float](repeating: 0, count: 17)
    /// While a native text prompt is up the page sees every button released, so typing and remote presses
    /// don't also reach it (and the Select that opened the prompt doesn't stay held).
    var suspended = false {
        didSet {
            releaseAll()
            // Drop the GCKeyboard handler too: while it is set, GameController keeps claiming key events
            // (in the simulator Shift's release went missing, so typing got stuck in capitals).
            if suspended { GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil } else { listenKeyboard() }
        }
    }

    /// Lets go of every non-controller button and cancels pending releases. The sources stay, so a
    /// remote-only pad doesn't disconnect and reconnect.
    private func releaseAll() {
        held = held.mapValues { _ in Self.none }
        heldGen = heldGen.mapValues { $0 + 1 }
    }

    init(send: @escaping (String) -> Void) {
        self.send = send
        super.init()
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                let c = n.object as? GCController
                Log.write("pad: \(n.name.rawValue) \(c?.vendorName ?? "?") category=\(c?.productCategory ?? "?") extended=\(c?.extendedGamepad != nil) micro=\(c?.microGamepad != nil) total=\(GCController.controllers().count)")
                self?.lastSig = []
                if let c, n.name == .GCControllerDidConnect { self?.configure(c) }
            })
        }
        GCController.controllers().forEach(configure)
        // A button held while the app leaves the foreground would otherwise stay pressed when it comes back.
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.releaseAll()
        })
        observers.append(NotificationCenter.default.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
            Log.write("pad: keyboard connected"); self?.listenKeyboard()
        })
        listenKeyboard()
        // CADisplayLink retains its target; go through a weak proxy so the bridge can be released.
        link = CADisplayLink(target: WeakTick(self), selector: #selector(WeakTick.tick))
        link?.add(to: .main, forMode: .common)
        Log.write("pad: bridge started, controllers=\(GCController.controllers().count)")
    }

    func stop() {
        link?.invalidate()
        link = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = nil
    }

    deinit { stop() }

    /// Luna types pads by the Vendor/Product in Chrome's id and treats unknown ones as UNRECOGNIZED
    /// ("Connect a controller"). GameController hides USB ids, so map by category; anything else poses as Xbox.
    static func chromeId(_ category: String?) -> String {
        switch category {
        case "DualShock 4": return "DUALSHOCK 4 Wireless Controller (STANDARD GAMEPAD Vendor: 054c Product: 09cc)"
        case "DualSense": return "DualSense Wireless Controller (STANDARD GAMEPAD Vendor: 054c Product: 0ce6)"
        default: return "Xbox Wireless Controller (STANDARD GAMEPAD Vendor: 045e Product: 0b13)"
        }
    }

    /// Once per controller: ask tvOS to hand the Xbox guide / PS button to us, read the Siri Remote's touch surface
    /// as absolute positions (for `remote`'s 1st-gen edge clicks), and catch the remote's clicks as events.
    private func configure(_ c: GCController) {
        c.extendedGamepad?.buttonHome?.preferredSystemGestureState = .disabled
        c.microGamepad?.reportsAbsoluteDpadValues = true
        guard c.extendedGamepad == nil, let m = c.microGamepad else { return }
        // Event handlers, not `tick`'s poll: Back often goes down and up between two frames.
        func hold(_ i: Int) -> GCControllerButtonValueChangedHandler {
            { [weak self] _, _, down in
                guard let self, !self.suspended else { return }
                self.setHeld(i, down, source: "remote")
            }
        }
        m.buttonMenu.pressedChangedHandler = hold(1)
        // 2nd-gen remote: the ring's four clicks and the centre click are buttons of their own. Its touch position
        // can already read centre when a ring click lands, so mapping clicks by position turned ring presses into A.
        let p = c.physicalInputProfile
        if let ring = p.dpads[GCInputDirectionalCardinalDpad], let centre = p.buttons[GCInputDirectionalCenterButton] {
            for (b, i) in [(ring.up, 12), (ring.down, 13), (ring.left, 14), (ring.right, 15), (centre, 0)] { b.pressedChangedHandler = hold(i) }
        }
    }

    /// Standard mapping order: A B X Y LB RB LT RT View Menu LS RS Up Down Left Right Home.
    private static func state(_ p: GCExtendedGamepad) -> (buttons: [Float], axes: [Float]) {
        // View+Menu together also acts as Home, in case tvOS keeps the guide button for itself.
        let chordHome: Float = p.buttonOptions?.isPressed == true && p.buttonMenu.isPressed ? 1 : 0
        let buttons = [p.buttonA, p.buttonB, p.buttonX, p.buttonY, p.leftShoulder, p.rightShoulder,
                       p.leftTrigger, p.rightTrigger, p.buttonOptions, p.buttonMenu,
                       p.leftThumbstickButton, p.rightThumbstickButton,
                       p.dpad.up, p.dpad.down, p.dpad.left, p.dpad.right, p.buttonHome].map { $0?.value ?? 0 }
        var b = buttons; b[16] = max(b[16], chordHome)
        if chordHome > 0 { b[8] = 0; b[9] = 0 }
        return (b, [p.leftThumbstick.xAxis.value, -p.leftThumbstick.yAxis.value,
                    p.rightThumbstick.xAxis.value, -p.rightThumbstick.yAxis.value])
    }

    /// 1st-gen remote: the button each click picked when it went down, kept until it lets go, because the touch
    /// position can snap back to centre a frame before the click releases.
    private var remoteClick: [ObjectIdentifier: Int] = [:]

    /// Siri Remote: Play/Pause = Home. Back, and the 2nd-gen remote's ring and centre clicks, come from handlers
    /// in `configure`; a 1st-gen remote (no ring buttons) clicks its touch surface's edge for the d-pad, its centre for A.
    private func remote(_ m: GCMicroGamepad, _ c: GCController) -> [Float] {
        var b = Self.none
        if m.buttonX.isPressed { b[16] = 1 }
        if c.physicalInputProfile.dpads[GCInputDirectionalCardinalDpad] != nil { return b }  // clicks handled in `configure`
        let id = ObjectIdentifier(c)
        if m.buttonA.isPressed {
            let x = m.dpad.xAxis.value, y = m.dpad.yAxis.value
            let i = remoteClick[id] ?? (max(abs(x), abs(y)) <= 0.5 ? 0 : abs(y) >= abs(x) ? (y > 0 ? 12 : 13) : (x < 0 ? 14 : 15))
            remoteClick[id] = i
            b[i] = 1
        } else { remoteClick[id] = nil }
        return b
    }

    /// Hold button `i` for `source`. Releases keep a press visible for at least 100 ms (simulator remote taps
    /// go down and up within one frame); a newer press of the same button cancels an older pending release.
    func setHeld(_ i: Int, _ down: Bool, source: String) {
        let key = "\(source)#\(i)"
        if down {
            heldGen[key, default: 0] += 1
            heldAt[key] = CACurrentMediaTime()
            held[source, default: Self.none][i] = 1
            return
        }
        let gen = heldGen[key] ?? 0
        let wait = max(0, 0.1 - (CACurrentMediaTime() - (heldAt[key] ?? 0)))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.heldGen[key] == gen else { return }
            self.held[source]?[i] = 0
        }
    }

    /// Keyboard: the simulator's remote (on-screen or Mac keys) arrives as key events routed to GCKeyboard, not UIKit.
    private static let keyMap: [GCKeyCode: Int] = [.returnOrEnter: 0, .spacebar: 16, .escape: 1, .deleteOrBackspace: 1,
                                                   .upArrow: 12, .downArrow: 13, .leftArrow: 14, .rightArrow: 15, .keyH: 16]
    private func listenKeyboard() {
        GCKeyboard.coalesced?.keyboardInput?.keyChangedHandler = { [weak self] _, _, code, down in
            guard let self, !self.suspended else { return }
            guard let i = Self.keyMap[code] else { if down { Log.write("pad: unmapped key \(code.rawValue)") }; return }
            self.setHeld(i, down, source: "keyboard")
        }
    }

    fileprivate func tick() {
        let all = GCController.controllers()
        let extended = all.filter { $0.extendedGamepad != nil }
        let live = Set(extended.map(ObjectIdentifier.init))
        for i in slots.indices where slots[i].map({ !live.contains($0) }) ?? false { slots[i] = nil }
        for c in extended where !slots.contains(ObjectIdentifier(c)) {
            if let free = slots.firstIndex(where: { $0 == nil }) { slots[free] = ObjectIdentifier(c) }
        }
        var pads: [(index: Int, key: String, id: String, buttons: [Float], axes: [Float])] = []
        for (i, slot) in slots.enumerated() {
            guard let slot, let c = extended.first(where: { ObjectIdentifier($0) == slot }), let g = c.extendedGamepad else { continue }
            let s = Self.state(g)
            pads.append((i, "\(UInt(bitPattern: slot.hashValue))", Self.chromeId(c.productCategory), s.buttons, s.axes))
        }
        // Remotes and key presses merge into the first pad, so Luna sees one controller, not an extra player.
        let extra = all.filter { $0.extendedGamepad == nil }.compactMap { c in c.microGamepad.map { remote($0, c) } } + Array(held.values)
        if extra.contains(where: { $0.contains { $0 > 0 } }) || (pads.isEmpty && !extra.isEmpty) {
            if pads.isEmpty { pads.append((0, "remote", Self.chromeId(nil), Self.none, [0, 0, 0, 0])) }
            for r in extra { pads[0].buttons = zip(pads[0].buttons, r).map { max($0, $1) } }
        }
        if suspended { for i in pads.indices { pads[i].buttons = Self.none; pads[i].axes = [0, 0, 0, 0] } }
        let select = (pads.first?.buttons[0] ?? 0) > 0.5
        if select && !selectHeld { lastSelect = CACurrentMediaTime() }
        selectHeld = select
        // Home on any pad goes straight to Luna's overlay toggle (see gamepad-polyfill.js); games never see it.
        let home = pads.contains { $0.buttons[16] > 0.5 }
        let homePressed = home && !homeHeld
        homeHeld = home
        for i in pads.indices { pads[i].buttons[16] = 0 }
        ticks += 1
        // Build the JSON only when something changed, or once a second (a page load resets the JS side).
        let sig = pads.flatMap { [Float($0.index)] + $0.buttons + $0.axes }, keys = pads.map(\.key)
        if sig != lastSig || keys != lastKeys || ticks % 60 == 0 {
            lastSig = sig
            lastKeys = keys
            let f = { (v: [Float]) in v.map { String(format: "%.3f", $0) }.joined(separator: ",") }
            let json = "[" + pads.map { p in
                "{\"index\":\(p.index),\"key\":\"\(p.key)\",\"id\":\"\(p.id)\",\"buttons\":[\(f(p.buttons))],\"axes\":[\(f(p.axes))]}"
            }.joined(separator: ",") + "]"
            // Dev log: held buttons per pad, so we can tell if input reaches GameController.
            let pressed = pads.map { $0.buttons.enumerated().filter { $0.element > 0.1 }.map { String($0.offset) }.joined(separator: ",") }.joined(separator: " | ")
            if pressed != lastPressed { lastPressed = pressed; Log.write("pad: pressed [\(pressed)]") }
            send("window.__lunaPads && __lunaPads(\(json))")
        }
        // After the pads, so the page knows a controller before Home's fallback needs one.
        if homePressed { send("window.__lunaHome && __lunaHome()") }
    }
}

/// Weak display-link target (CADisplayLink keeps a strong reference to its target).
private final class WeakTick: NSObject {
    weak var bridge: GamepadBridge?
    init(_ bridge: GamepadBridge) { self.bridge = bridge }
    @objc func tick() { bridge?.tick() }
}
