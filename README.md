# FormGridViewer

Delayed multi-camera replay and technique analysis for any sport: up to 5 iPhones film, the Mac shows a grid
with a delay, saves takes and helps to analyze them.

[![Support me on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/W3R22DEK1W)

Status: stages 1 and 2 of the requirements are done. Tested with five synthetic cameras and one real iPhone.
Stage 3 (240 fps on iPhone, automatic anchor search) has not been started.

## Screenshots

**Mac.** `Live View` shows every camera with the delay, `Record Analysis` measures a take frame by frame, `Setup` tells whether the cameras are ready:

![Live View: three cameras show a squat from the side, the front and the back](docs/assets/mac-live.webp)

![Record Analysis: the knee angle and guide lines on one frame from three cameras](docs/assets/mac-analysis.webp)

![Setup: three of three cameras are ready](docs/assets/mac-setup.webp)

**iPhone app** before pairing (left) and **the camera page in a browser** while it films (right):

<img src="docs/assets/iphone.webp" width="280" alt="iPhone app: point the camera at the QR code on your Mac, or type the code"> <img src="docs/assets/browser.webp" width="280" alt="Camera page in a browser: connected, with picture size, frame rate and speed">

The athlete in the pictures is drawn.

## Install

The Mac app needs macOS 14 or later. Download the installer from
[Releases](https://github.com/andriitishchenko/FormGridViewer/releases/latest), or use Homebrew:

```bash
brew tap andriitishchenko/formgrid https://github.com/andriitishchenko/FormGridViewer
```

```bash
brew install --cask formgrid
```

The app asks GitHub for a newer release when it opens, and on `FormGrid` → `Check for Updates…`. It downloads the installer only
after you agree, and opens it only if it is signed by the developer of the app you have. It sends nothing else to the internet.

## How to use

1. Start the app on the Mac. At the top of the window is the mode switch: `Setup`, `Live View`, `Record Analysis`
   (⌘1, ⌘2, ⌘3). In `Setup` press `Add Camera…` to open a window with a QR code.
2. On an iPhone connected to the Mac by cable, in the same network, or close to the Mac with Wi-Fi on for both, open the app, allow the camera, point it at the QR code
   and allow the local network. This is needed only once; the code can also be typed by hand.
   With a cable plugged in, the iPhone connects over it first.
3. `Live View` is the delayed picture: pause, replay, camera choice and guide lines (`Grid lines`).
   Only cameras that send video are visible. One that disconnects disappears once its last seconds have been shown;
   during pause and replay it stays, so that it can be watched to the end.
   `Open on Second Screen` opens the picture without buttons on a second display or in a separate window.
4. Set up light and focus, then turn on `Lock exposure, focus and white balance` in `Setup`.
5. `Start Take` (Space, Return, Page Down or a remote) starts a take, a second press ends it. Without a second press the recording
   stops by itself after 30 s; `Settings` → `Take` (⌘,) accepts 5 to 60 s. The earlier mode is there too:
   `saves the time around an action`, where one press saves 4 s before the movement and 2 s after it, even if it is already over.
6. `Analyze Take` in the message about the saved take, or the `Record Analysis` mode: ←/→ is a frame, Space plays, the tools are in the bar at the top.
   Zoom: pinch on the trackpad, the mouse wheel or `−`/`+` in the corner of the picture (⌘−, ⌘=), up to 12×. Move the picture with two fingers or
   with the mouse and the `Select` tool, show all of it with ⌘0. Drawings can be placed on a zoomed picture too; exports stay whole.
   The button at the top left hides and shows the list of takes (⌃⌘S).
7. Deleting: in the `Record Analysis` list press the trash can in the row of a take. For several, select them with ⌘ or ⇧ and press ⌘⌫.
   `Move All to Trash…` removes all takes at once, after a confirmation. Takes go to the Trash.

**Camera names and state.** In `Setup` every camera has one word: `Ready`, or the reason why it is not. The ⓘ button opens
details and a name field, for example `Side`. The name is visible in all modes, is remembered for the phone and is saved in new takes.
Files are still called `cam_1.mov`, `cam_2.mov`. An offline camera can be removed there as well: `Remove Camera`. This does not
change saved takes, and the phone takes a free place again the next time it connects.

**Camera in a browser.** In `Add Camera…` open the `Browser` tab, press `Allow Browser Cameras` the first time,
scan the QR code with the phone and allow the camera. This needs a common network.
From there the page does everything itself: it connects, reconnects and reopens the camera if the system took it away.
The code is already in the QR code; if you open the address by hand, the page asks for it. To stop the browser from warning about the certificate,
open `Stop the certificate warning` at the bottom of the page once and follow the steps. Only on your own phones.
The page must stay open and the screen on: with the screen off iOS stops the camera. That is why the screen turns black 10 s after
connecting; a touch shows the state again. The app also turns the brightness down to the minimum, which a page
cannot do: lower the brightness yourself.

The Mac reloads the page by itself if it is out of date or has sent no video for 20 seconds; by hand, use `Reload Pages on All Phones` in `Settings`.
To avoid walking to the phone afterwards, allow the camera for the site for good once: in Safari on iPhone it is the page
menu → `Website Settings` → `Camera` → `Allow`. Otherwise the browser may ask for permission again.

**Zoom.** In `Live View` press the magnifier in the corner of a picture and move the slider. This is the zoom of the camera itself, so it is recorded too. While the
panel is open, the picture of all cameras runs almost without delay. Zoom is remembered for the phone and restored after it reconnects.
It does not change while a take is recorded: lengths are calibrated once for the whole take. The iPhone app films with the main lens,
from 1×; a browser may offer 0.5× too. If a camera cannot change its zoom or the iPhone app is old, there is no magnifier.

**Cameras are controlled only from the Mac.** The phones have no buttons and no video, only the state of the connection and the stream. The exposure lock
(in `Setup`) and `Picture` in `Settings` (`Smooth` is 60 fps, 720p if needed; `Sharp` is 1080p, 30 fps if needed) can be changed at any time
and also apply to cameras that connect later. Only browsers need `Picture`. If a browser cannot lock the
exposure, the camera says `Not locked`.

The Mac chooses bitrate, size and frame rate itself: it starts at half the bitrate, adds more while the network and the phone keep up, and
quickly takes it back when they do not. The reason is shown in the row of the camera: `Slow network`, `Phone is busy`, `Reduced to cool down`. Size,
frame rate and speed are in the camera details (ⓘ), as is `camera limit` when the camera itself can do no more.

`A press refers to` sets what a press means: the moment of the press itself (in the mode around a movement, corrected for the
time it takes to reach the button) or what is visible in `Live View` with the delay right now.

**If something goes wrong.** `No video` at a camera means the phone is connected but sends no frames: the app is in the background or a call
took the camera. Video resumes by itself when you return to the app, and the take contains both parts. If the message about a saved take says
`without Camera 2` (or the name of the camera), the video of that camera is not in the take. If you quit during a recording, the take is saved first.
With less than 5 GB free, `Setup` warns you; if there is no room for a take, the app says so at once. A low phone
battery is shown in the row of the camera too. While cameras are connected, the Mac does not sleep.

The iPhone must be on power with the app open: iOS forbids the camera in the background. Video between iPhone and Mac is encrypted
with a key from the code. Takes are kept in `~/Movies/FormGrid`.

## Agents (MCP)

A program that speaks the [Model Context Protocol](https://modelcontextprotocol.io) can operate the whole Mac app: cameras,
settings, delay, takes, analysis, export. It works with the app the user sees, and opens it when it is closed.

1. In `Settings` (⌘,) turn on `Allow agents to control FormGrid`. It is off at first.
2. Press `Copy` there and add the text to the settings of the agent. With the installed app it is:

   ```json
   {"mcpServers": {"formgrid": {"command": "/Applications/FormGridViewer.app/Contents/MacOS/FormGridViewer", "args": ["mcp"]}}}
   ```

An agent sees the pictures of your cameras and takes. Where they go from there depends on the agent.

**Tests without phones and without your data.** With the environment variable `FORMGRID_HOME` the server opens a separate copy of the app
that keeps takes and settings in that folder. Agents are allowed there without the switch. The path must be short and absolute.
`start_test_cameras` connects cameras that film a clock and a moving square; `view_live` and `view_take_frame` return pictures.

```json
{"mcpServers": {"formgrid-test": {"command": "…/FormGridViewer.app/Contents/MacOS/FormGridViewer", "args": ["mcp"], "env": {"FORMGRID_HOME": "/tmp/formgrid"}}}}
```

**A new tool** needs an entry in `AgentTool.all` (`Packages/FormGridCore/Sources/FormGridAgent/AgentTool.swift`), which is both what agents
read and the check of what they send, and a case in `AgentHost.run` (`App/macOS/AgentHost.swift`).

## Structure

- `App/macOS` — the Mac app (scheme `FormGridViewer`)
- `App/macOS/camera.html` — the camera page for browsers, served by `WebServer` from `FormGridMedia`
- `App/iOS` — the iPhone camera (scheme `FormGridCamera`); the simulator shows a test picture instead of a camera
- `docs/` — the website, served by GitHub Pages from `main`: static files with relative links
- `Casks/formgrid.rb` — the Homebrew cask; every release writes its version and checksum there
- `Tools/make-icons.swift` — draws the icons of both apps: `swift Tools/make-icons.swift`
- `Tools/build-mac.sh`, `Tools/notarize-mac.sh` — the release of the Mac app, see below
- `Packages/FormGridCore/Sources/FormGridCore` — logic without UI: protocol, clocks, buffer, drawings
- `Packages/FormGridCore/Sources/FormGridMedia` — codec, network, monitor, recording, export
- `Packages/FormGridCore/Sources/FormGridAgent` — MCP: the protocol, the list of tools, the socket to the running app

## Build and test

Open `FormGridViewer.xcodeproj` in Xcode 16 or later. To run on an iPhone, choose your team in Signing;
do not commit its identifier. Minimum: iOS 17, macOS 14.

```bash
swift test --package-path Packages/FormGridCore
```

```bash
xcodebuild -project FormGridViewer.xcodeproj -scheme FormGridViewer -destination 'platform=macOS,arch=arm64' build
```

```bash
xcodebuild -project FormGridViewer.xcodeproj -scheme FormGridCamera -destination 'generic/platform=iOS Simulator' build
```

Load a running Mac app with five 1080p60 cameras (replace `CODE` with the code from the window):

```bash
FORMGRID_LOAD_CODE=CODE FORMGRID_LOAD_SECONDS=45 FORMGRID_LOAD_CAMERAS=5 swift test --package-path Packages/FormGridCore --filter loadRunningApp
```

## Release of the Mac app

Raise `MARKETING_VERSION` of the target `FormGridViewer`, commit it to `main`, then push a tag with the same version:

```bash
git tag v0.1.0 && git push origin v0.1.0
```

[The release workflow](.github/workflows/release.yml) builds, signs and notarizes `FormGrid-<version>.pkg`, puts it in Releases, and writes its
version and checksum to the cask in `main`. Open apps offer the update at their next start.

It needs an environment named `release` (Settings → Environments) that takes only tags `v*` and requires your approval, with these secrets:

| Secret | Value |
|---|---|
| `CERTIFICATES_P12` | The certificates Developer ID Application and Developer ID Installer with their keys, in one `.p12` file, as base64 |
| `CERTIFICATES_PASSWORD` | The password of that file |
| `ASC_KEY_P8` | The text of an App Store Connect API key (`.p8`), for notarization |
| `ASC_KEY_ID`, `ASC_ISSUER_ID` | The identifiers of that key |

`Tools/release-secrets.sh <owner/repository>` makes all of them from the files named in `.env` and puts them into that environment.

### On this Mac

Copy `.env.example` to `.env` and fill it in. `.env`, keys and certificates are ignored by git; do not commit them.

Build the universal app, signed with Developer ID. Nothing is uploaded:

```bash
Tools/build-mac.sh
```

Notarize it and make `build/release/FormGrid-<version>.pkg`. It must be built from committed sources that have not changed since.
This uploads the app and the installer to Apple:

```bash
Tools/notarize-mac.sh
```

## Release of the iPhone app

[fastlane](https://fastlane.tools) builds the app and uploads it to App Store Connect. Copy `fastlane/.env.example` to `fastlane/.env`, fill it in
and put `AuthKey_<Key ID>.p8` next to it: git ignores both. Every upload needs a higher build number.

Build and sign `build/ios-release/FormGridCamera.ipa`. Nothing is uploaded:

```bash
fastlane ios build build_number:1
```

Build and upload it, without sending it for review:

```bash
fastlane ios app_store build_number:1
```

Send an uploaded build for review:

```bash
fastlane ios submit build_number:1 release_notes:"What changed"
```
