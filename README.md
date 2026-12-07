<p align="center">
  <img src="./assets/readme/hero.png" width="100%" alt="Luna on Apple TV: the Luna home screen on a TV, with the Siri Remote clickpad mapped to Luna's controls">
</p>

Luna has no Apple TV app, and tvOS has no public web view or WebRTC, so the browser route is closed. **Luna on Apple TV** runs [Amazon Luna](https://luna.amazon.com)'s own TV interface in tvOS's private `WKWebView`. It then supplies the missing WebRTC engine natively, so games stream in 1080p with hardware decoding.

<p align="center">
  <img src="./assets/readme/showcase.png" width="100%" alt="Three Apple TV screens: a Luna game page, a game streaming, and the app on the tvOS Home Screen">
</p>

> [!TIP]
> On iPad? **[luna-fullscreen](https://github.com/Joshlucpoll/luna-fullscreen)** runs Luna edge to edge, with no status bar or home indicator. Install it with SideStore.

## Features

- **Streaming:** 1080p H.264, decoded in hardware by VideoToolbox, with audio. The screensaver stays off while you play.
- **Controllers:** Xbox, PlayStation and MFi controllers appear to Luna as a standard web gamepad. The Home button goes to Luna, not tvOS. View + Menu together also works as Home.
- **Siri Remote:** you can play the whole interface without a controller.

  | Remote | Luna |
  |---|---|
  | Clickpad ring | D-pad |
  | Clickpad centre | A (select) |
  | Back | B (back) |
  | Play/Pause | Home (in-game menu, "Exit game") |

- **Sign-in:** a text field opens tvOS text entry, so you can type on your iPhone or use password AutoFill.
- **Top Shelf:** your recently played games appear above the dock. Select one to jump straight in.
- **Multiple users:** each Apple TV user gets their own Luna sign-in. Switch users in Control Center.

## How it works

<p align="center">
  <img src="./assets/readme/how-it-works.svg" width="100%" alt="Diagram: JavaScript shims in Luna's page talk to native Swift code for WebRTC, controllers, text entry and Top Shelf">
</p>

Luna's page runs unchanged. Four small scripts injected into the page connect it to native code:

| Script in the page | Native side | Job |
|---|---|---|
| `rtc-polyfill.js` | `RTCBridge.swift`, [LiveKitWebRTC](https://github.com/livekit/webrtc-xcframework) | Gives the page an `RTCPeerConnection`. tvOS WebKit is built without WebRTC. `VideoLayerView` draws the video above the page. |
| `gamepad-polyfill.js` | `GamepadBridge.swift` | Turns GameController input into a W3C gamepad, because tvOS's `getGamepads()` stays empty. |
| `text-input.js` | `LunaTVApp.swift` | Opens tvOS text entry for web fields, and adds d-pad focus on Amazon's sign-in pages. |
| `recent-games.js` | `RecentGamesStore.swift`, `LunaTVTopShelf/` | Records the games you open, and shares them with the Top Shelf through the app group. |

`LunaTVApp.swift` loads `WebKit.framework` at runtime and drives it through `@objc` shims, because the tvOS SDK has no WebKit headers.

## Install

You need an Apple TV on tvOS 17+ and a Luna account in a country where Luna runs.

> [!NOTE]
> **Region.** The app opens `luna.amazon.com`, and Luna sends you to your country's site from your IP address, as it does in a browser. A VPN changes which site you get. To pin a region, build from source and add `LUNA_HOST = luna.amazon.de` (or `.co.uk`, `.ca`, …) to `Local.xcconfig`. The known Luna domains are listed in [`LunaSites.swift`](LunaTV/LunaSites.swift).

### Download a release

1. Download `LunaTV.ipa` from the [latest release](https://github.com/Joshlucpoll/luna-atv/releases/latest).
2. Install it with [Sideloadly](https://sideloadly.io) on a Mac. Choose the Apple TV as the device, drop in the `.ipa`, and sign in with your Apple ID. Sideloadly re-signs the app for you.

> [!IMPORTANT]
> The Mac has to be paired with the Apple TV first. Open Xcode → **Window → Devices and Simulators**. On the TV, go to **Settings → Remotes and Devices → Remote App and Devices**. Keep both on the same network segment: Xcode can't reach an Apple TV on a separate VLAN. With a free Apple ID the app expires after 7 days; reinstall it to renew.

Each release is built by the [Build IPA workflow](https://github.com/Joshlucpoll/luna-atv/actions/workflows/build-ipa.yml) from the tagged commit. The IPA is ad-hoc signed with the app's entitlements, so a re-signer keeps the Top Shelf app group and the per-user sign-in.

### Build from source

You need Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen), an Apple developer team, and the Apple TV paired as above.

1. **Set your team.** Run `echo 'DEVELOPMENT_TEAM = ABCDE12345' > Local.xcconfig`. The file is git-ignored. If you use your own team, also change `com.ST42.LunaTV` and `group.com.ST42.LunaTV` in `project.yml`, then run `xcodegen generate`.
2. **Get LiveKitWebRTC.** It's 2.1 GB, so it isn't in git. `scripts/build-ipa.sh` downloads it into `vendor/` and checks its SHA-256; run it once.
3. **Build and run.** Run the `LunaTV` scheme from Xcode, or use the command line:

   ```sh
   D=<apple-tv-udid>   # from: xcrun devicectl list devices
   xcodebuild -project LunaTV.xcodeproj -scheme LunaTV -destination "platform=tvOS,id=$D" \
     -allowProvisioningUpdates -derivedDataPath build/device build
   xcrun devicectl device install app --device $D build/device/Build/Products/Debug-appletvos/LunaTV.app
   xcrun devicectl device process launch --device $D --terminate-existing com.ST42.LunaTV
   ```

To publish a release, push a version tag: `git tag v0.1.0 && git push origin v0.1.0`.

<details>
<summary><b>Debugging</b></summary>

The app logs to `Library/Caches/console.log` in its container:

```sh
xcrun devicectl device copy from --device $D --domain-type appDataContainer \
  --domain-identifier com.ST42.LunaTV --source Library/Caches/console.log --destination console.log
```

To use a dev switch, create the file in `Library/Caches`:

- `fresh-profile.txt` starts a throwaway, signed-out profile. Your saved login stays untouched.
- `prompt-answer.txt` answers the next text prompt automatically.

To redraw the icon and Top Shelf art, run `swift tools/make-icon.swift`. It needs network access.

</details>

## Limits

- It uses private tvOS WebKit, so it can never go on the App Store. You install it yourself.
- A change to Luna's web app can break it.
- Luna's in-game overlays are hidden behind the native video layer.
- A Luna country that isn't in `LunaSites.swift` needs its domain added there.

---

<sub>A personal project, not affiliated with Amazon or Apple. Luna and its logo are Amazon trademarks. Release builds bundle LiveKitWebRTC, under the WebRTC BSD licence included with each release.</sub>
