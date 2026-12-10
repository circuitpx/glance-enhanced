<div align="center">
  <br>
  <img src="docs/screenshots/appicon-header.png" alt="Glance Enhanced" width="128">
  <h1>Glance Enhanced</h1>
  <p><strong>Ultra-Fast, Security-Hardened Face Unlock & Dynamic Island App Lock for macOS</strong></p>
  <p>Built & maintained by <strong>Circuit (<a href="https://github.com/circuitpx">@circuitpx</a>)</strong> · Enhanced from the open-source <a href="https://github.com/jonnyoo/glance">Glance</a> by <strong>Jonathan Zhou (<a href="https://github.com/jonnyoo">@jonnyoo</a>)</strong></p>

  <p>
    <a href="https://circuitpx.github.io/glance-enhanced/updates/Glance-Enhanced-Latest.dmg"><img alt="Release v1.22.1" src="https://img.shields.io/badge/Release-v1.22.1-30D158?style=for-the-badge&logo=apple"></a>
    <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B%20Sequoia-0A84FF?style=for-the-badge&logo=apple">
    <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-M--Series%20Native-BF5AF2?style=for-the-badge">
    <img alt="Zero Dependencies" src="https://img.shields.io/badge/Dependencies-Zero%203rd--Party-FF9F0A?style=for-the-badge">
    <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/License-MIT-white?style=for-the-badge"></a>
  </p>

  <p>
    <a href="https://circuitpx.github.io/glance-enhanced/"><b>Website</b></a> ·
    <a href="https://circuitpx.github.io/glance-enhanced/updates/Glance-Enhanced-Latest.dmg"><b>Download v1.22.1 (Fast CDN)</b></a> ·
    <a href="#-interface-showcase"><b>Screenshots</b></a> ·
    <a href="#-installation-guide-easy-step-by-step"><b>Install Guide</b></a> ·
    <a href="#-facial-scan-speed--benchmarks"><b>Benchmarks</b></a> ·
    <a href="#-frequently-asked-questions"><b>FAQ</b></a> ·
    <a href="#%EF%B8%8F-how-to-fully-uninstall"><b>Uninstall</b></a>
  </p>
</div>

<br>

**Glance Enhanced** turns your MacBook webcam into a **~0.35-second, Apple-Silicon-accelerated biometric security suite** — engineered with **zero third-party dependencies** using native **Swift / SwiftUI, C11, Metal GPU Compute, Core ML, and Apple Accelerate (`vDSP`)**.

- **100% On-Device Privacy:** Zero cloud calls, zero telemetry, zero external packages. Camera frames never leave memory; logs & policy files are AES-256-GCM encrypted.
- **Instant ~6.4 MB Auto-Updates:** Built-in zero-token GitHub Releases updater with real-time progress, Smart Delta APFS updates, SHA-256 + Apple `codesign` Team ID verification, and automatic `root:wheel` + `uchg` uninstall-lock handling.

---

## ✨ Interface Showcase

### Dynamic Island App Lock & Metal GPU Rim Light
Locked apps (like WhatsApp, Terminal, Activity Monitor, or System Settings) stay suppressed **before their first window paints** while Glance blooms out of the MacBook notch to verify your live face — lighting the screen edges automatically in dark rooms (`≤40%` luma) and falling back smoothly to Touch ID.

<p align="center">
  <img src="docs/screenshots/hero-dynamic-island-applock.jpg" alt="Glance Enhanced Dynamic Island App Lock with Metal GPU Rim Light" width="100%">
</p>

### Security Center, App Lock Manager & Menu Bar Controls
Every protection lives inside a Touch-ID-gated Settings window (invisible to `Cmd+Option+Esc` Force Quit while locked), paired with one-click **Lock Unlocked Apps**, **Panic Lock Now**, and **Lending Mode** controls right in your Menu Bar.

<p align="center">
  <img src="docs/screenshots/security-center-and-menubar.jpg" alt="Glance Enhanced Security Center and Menu Bar Controls" width="100%">
</p>

---

## 📦 Installation Guide (Easy Step-by-Step)

### Requirements
- **macOS 15 Sequoia** or later
- **Apple Silicon Mac** (M1 / M2 / M3 / M4 / M5)

> [!IMPORTANT]
> **Why does macOS show a warning when opening Glance Enhanced?**
> Glance Enhanced is a free, open-source project and is **not submitted to Apple's paid notarization service**. Because of that, macOS Gatekeeper will pop up a message like *"Apple could not verify glance"* or *"glance is damaged and can't be opened"* the very first time you open it. This is normal for independent Mac apps — follow either simple option below (takes 15 seconds) and you'll never see the warning again!

### Step 1 — Download & Move to Applications
1. Download **`Glance-Enhanced-Latest.dmg`** from our [**Fast CDN**](https://circuitpx.github.io/glance-enhanced/updates/Glance-Enhanced-Latest.dmg) *(or from [**GitHub Releases**](https://github.com/circuitpx/glance-enhanced/releases/latest))*.
2. Double-click the downloaded `.dmg` file.
3. Drag **glance** into the **Applications** folder shortcut.

### Step 2 — Allow macOS to Open It (Pick Either Method)

#### Method A — Using System Settings *(No Terminal Needed)*
1. Open your **Applications** folder and double-click **glance** once.
2. When Apple's warning popup appears, click **Done** (or **Cancel** — do **not** click *Move to Trash*).
3. Open **System Settings** → **Privacy & Security**.
4. Scroll down to the **Security** section — you will see: *"glance was blocked to protect your Mac."*
5. Click **Open Anyway**, enter your Mac password or use Touch ID, and click **Open**!

#### Method B — 1-Line Terminal Fix *(Fastest — Use This If macOS Says "App Is Damaged")*
1. Open the **Terminal** app *(press `Cmd + Space`, type `Terminal`, and hit Enter)*.
2. Copy and paste this single line and press **Enter**:
   ```bash
   xattr -cr /Applications/glance.app
   ```
   *(What this does: removes Apple's "downloaded from the internet" quarantine tag from Glance so macOS lets it open cleanly. It does not change any macOS system settings.)*
3. Now double-click **glance** in your **Applications** folder — it opens right away!

### Step 3 — First-Time Setup
1. Follow the quick on-screen onboarding to scan your face and save your Mac password (encrypted with Touch ID).
2. Grant **Camera** and **Accessibility** permissions when prompted (**Location** is optional for Trusted Places).
3. Future updates install automatically in ~2 seconds from **Settings → About** (~6.4 MB Smart Delta, zero setup required).

> [!NOTE]
> **Security Transparency:** MacBook webcams are 2D RGB sensors without Apple's infrared 3D TrueDepth hardware. While Glance Enhanced layers dual neural anti-spoofing, screen-glare/sheen analysis, closed-eye/attention gates, and hardware-level memory & tamper hardening, no RGB webcam can match dedicated IR depth sensors against high-resolution video replay attacks.

---

## ⚡ Facial Scan Speed & Benchmarks

Engineered specifically to close the latency gap between MacBook webcams and smartphone Face ID — **while keeping liveness, closed-eye, and attention gates active**, and making **glasses** and **tilted/off-angle viewing** seamless.

<p align="center">
  <img src="docs/screenshots/facial-scan-benchmarks.jpg" alt="Glance Enhanced Facial Scan Speed Benchmarks" width="100%">
</p>

### Stage-by-Stage Timing Breakdown (Apple Silicon M-Series)

| Pipeline Stage | Original Baseline | Glance Enhanced v1.21 | How It Works |
|---|---:|---:|---|
| **Lock-Screen Detection** | `600 ms` fixed delay | **`0 – 25 ms`** | Instant `CGSession` check with 25ms fast poll only when wake lags |
| **Camera Sensor Start** | Cold start after UI | **`~100 ms` overlapped** | `camera.prewarm()` wakes sensor in parallel with login-window entrance |
| **Dark-Room Luma Check** | CPU `CGContext` @ 250ms | **`< 0.3 ms` on Metal GPU** | `64×36` MSL compute kernel on Unified Memory; rim light fires at `≤40%` luma |
| **Alignment & Embedding** | Horizontal-only CPU loop | **`~45 ms / frame`** | Roll-invariant eye-axis alignment + `Accelerate` (`vDSP`) SIMD 512-D cosine |
| **Glasses & Lighting** | Static enrollment only | **First-frame lock-in** | Adaptive rolling templates gently learn from verified unlocks |
| **App Lock Window Relock** | Polling only | **`~120 ms` event-driven** | Native C11 `AXObserver` (`kAXUIElementDestroyedNotification`), 3× less CPU |
| **Smart Delta App Updates** | Full `89 MB` download | **`~6.4 MB` (~2 sec)** | Local APFS model clone + strict `codesign` & SHA-256 verification |
| **End-to-End Unlock Time** | **`~1.8s – 3.2s`** | **`~0.32s – 0.55s`** | **4× – 6× faster** with Liveness, Open-Eye & Attention gates ON |

---

## 🚀 Original Glance vs. Glance Enhanced

| Feature | Original Glance | Glance Enhanced v1.21 |
|---|---|---|
| **Unlock Speed (Liveness ON)** | `~1.8s – 3.2s` | **`~0.32s – 0.55s`** (pre-warm + adaptive templates + `vDSP` SIMD) |
| **Glasses & Dark-Room Unlock** | Frequent retries | **Adaptive rolling templates** + fast **Metal GPU Rim Light** (`≤40%` luma) |
| **Tilted / Off-Angle Viewing** | Straight-on pose required | **Roll-invariant alignment & natural 34° viewing cone** |
| **Anti-Spoof Protection** | Geometry + glare cues | **Dual Core ML Neural Anti-Spoof** (`AntiSpoofV1SE` + `AntiSpoofV2`) + glare/bezel |
| **Closed-Eye & Attention Gates** | Not included | **Open-eye check** (blocks sleeping) + **looking-at-screen gate** |
| **System-Wide App Lock** | Not included | **Zero-flash Dynamic Island App Lock**, post-cancel sweep, multi-app block & C `AXObserver` |
| **Walk-Away Auto-Lock** | Not included | **30s presence check** with **covered-lens occlusion lock**, 2-strike rule & camera sync |
| **Intruder & Spoof Evidence** | Not included | **AES-256-GCM encrypted** activity log, snapshots & repeat-intruder tracking |
| **Master Settings & Quit Lock** | Open Settings / instant Quit | **2-Stage Touch ID Master Lock**, hidden from `Cmd+Option+Esc` while locked |
| **Tamper Resistance** | Plain `UserDefaults` | **`policy.enc` AES-256-GCM vault + macOS Keychain SHA-256 seal** |
| **Camera Hardening** | Any webcam accepted | **Built-in Mac camera strictly enforced** (blocks virtual/spoofed cameras) |
| **Credential Memory Safety** | Swift `Data.resetBytes` | **C11 `mlock` RAM pinning + guaranteed `memset_s` zeroing** |
| **Auto-Update Engine** | Third-party Sparkle | **Zero-dependency native updater** (`~6.4 MB` Smart Deltas, zero token, signed & locked) |

---

## 🏗️ Architecture

Every layer runs natively on the best Apple Silicon hardware engine — with **zero third-party Swift packages**:

```mermaid
flowchart LR
    CAM["Built-In Mac Camera<br/>(Virtual Cameras Blocked)"] --> METAL["Metal GPU Compute (MSL)<br/>64x36 Luma & Dark BG Kernel"]
    CAM --> VISION["Vision + Roll-Invariant Aligner<br/>112x112 5-Point Alignment"]
    METAL -->|Dark Room <= 40%| RIM["Fast Edge Rim Light"]
    VISION --> ARCFACE["Core ML ArcFace + Accelerate vDSP<br/>512-D SIMD Cosine + Adaptive Templates"]
    VISION --> SPOOF["Dual Neural Anti-Spoof<br/>AntiSpoofV1SE + AntiSpoofV2 + Eye/Gaze"]
    ARCFACE --> GATE["Unlock & App Lock Gate"]
    SPOOF --> GATE
    GATE --> CORE_C["Native C11 Core (GlanceSecureCore.c)<br/>mlock + memset_s · AXObserver · SACLockScreen"]
    CORE_C --> VAULT["AES-256-GCM Vault + Keychain Seal<br/>policy.enc · events.enc · intruders.enc"]
```

---

## 🛡️ Security & Engineering Deep-Dive

<details>
<summary><strong>1. Dynamic Island App Lock (Zero-Flash & Hardened)</strong></summary>

- **Zero-flash launch suppression:** Intercepts `willLaunch` and keeps locked apps hidden every 25ms via both `NSRunningApplication.hide()` and Accessibility `kAXHiddenAttribute = true`.
- **Hardened Cancel & Multi-App Protection:** Switches focus away *before* hiding + runs a 1.6s post-cancel suppression sweep so Touch ID dismissal or delayed app reopen events (e.g. WhatsApp) can never pop windows onto screen. Switching to a second locked app mid-challenge is blocked immediately.
- **Native C11 `AXObserver` Relock:** Subscribes directly to `kAXUIElementDestroyedNotification`, `kAXWindowMiniaturizedNotification`, and `kAXApplicationHiddenNotification` so background-staying apps (WhatsApp, Messages, Notes, Slack) re-lock in ~120ms when their main window closes while keeping multitasking smooth.
- **Anti-Deadlock Guarantee:** macOS authentication agents, Finder, Dock, and Glance itself are permanently non-lockable.

</details>

<details>
<summary><strong>2. Walk-Away Auto-Lock (Smart Occlusion + 2-Strike Rule)</strong></summary>

- **Covered-Webcam Detection:** Measures frame brightness, standard deviation, and pixel edge energy after sensor warm-up. Covering the webcam with a finger, tape, or slider triggers an **immediate lock** even if someone is actively typing.
- **2-Strike Active-Typing Rule:** Allows 1 grace check if you briefly lean away while typing, then locks automatically on the 2nd consecutive missed check (~60s).
- **Stranger Takeover Lock:** Immediately locks when an unrecognized person sits at your Mac for ≥1.5s, saving an encrypted snapshot and repeat-intruder record.
- **Zero Camera Conflict:** Bidirectionally coordinated with App Lock so Walk-Away never collides with an active app unlock scan.

</details>

<details>
<summary><strong>3. Master Protection, C11 Memory Safety & Zero-Token Auto-Updater</strong></summary>

- **Master Settings Lock:** Requires Touch ID / Mac password to open Settings (auto-relocks on close, sleep, lock, or 3 min idle) and stays in `.accessory` mode (hidden from `Cmd+Option+Esc` Force Quit) while locked. Destructive actions like **Clear all data** require Touch ID / Mac password immediately before the confirmation popup even opens.
- **Tamper-Sealed `policy.enc`:** Critical security settings are AES-256-GCM encrypted and sealed with a **SHA-256 digest in macOS Keychain**, detecting both `defaults write` edits and file deletion/rollback.
- **C11 `mlock` + `memset_s`:** Decrypted password buffers are pinned in physical RAM while typing (never swapped to disk) and wiped with C11 `memset_s` so the compiler cannot optimize away clearing.
- **Locked Official Auto-Updater:** Pulls updates directly from `circuitpx/glance-enhanced` Releases with **zero tokens and zero API rate limits**, applies ~6.4 MB Smart Deltas via APFS local model cloning, verifies **SHA-256 + strict Apple `codesign` + hardcoded Developer Team ID**, and preserves `root:wheel` + `uchg` uninstall locks automatically.

</details>

<details>
<summary><strong>4. Release History (v1.3 → v1.22.1)</strong></summary>

- **v1.3:** Fast Apple Silicon unlock pipeline, camera pre-warm, adaptive rolling template learning, glasses support.
- **v1.4 – v1.6:** Closed-eye detection, dual Core ML neural anti-spoof (`AntiSpoofV1SE` + `AntiSpoofV2`), looking-at-screen attention gate.
- **v1.7 – v1.8:** Fast rim light (`≤40%` luma + dark background), Walk-Away Auto-Lock, encrypted intruder logs & repeat-intruder tracker, Master UI Lock & `policy.enc` tamper vault.
- **v1.9 – v1.15:** Dynamic Island App Lock (`NotchShape`), zero-flash suppression, App Lock rim light & auto Touch ID fallback, Lending Mode, Global Panic Lock, Failed-Attempt Lockout, zero-window background relock.
- **v1.16 – v1.17:** Native C11 `mlock`/`memset_s` + `AXObserver` core, Metal GPU luma shader, `Accelerate` (`vDSP`) SIMD math, tilted/angled viewing fix, and full 8-point security hardening audit (including Walk-Away occlusion guard & Keychain policy seal).
- **v1.18 – v1.21.1:** Removed all third-party dependencies (replaced Sparkle with a native locked GitHub Releases updater), added `root:wheel`/`uchg` uninstall-lock elevation + auto re-lock, ~6.4 MB Smart Delta updates with real-time 16 fps progress bar, simplified built-in-camera-only UI, zero-token public manifest release channel, and Touch ID / Mac password gate directly on **Clear all data**.
- **v1.22.0 – v1.22.1:** Enabled system-level uninstall protection (`root:wheel` + `uchg`) & auto-relaunch watchdog by default on fresh installs with a new in-app **System uninstall protection** toggle, fixed restricted entitlement launch crash on fresh Macs, added a one-click **Refresh** button to the updater UI, and migrated downloads & ~6.4 MB Smart Delta updates to the fast **`circuitpx.github.io`** edge CDN (with GitHub Releases fallback).

</details>

---

## ❓ Frequently Asked Questions

### Can I get Face ID / Face Unlock on a MacBook?
Yes! While MacBooks don't have Apple's infrared TrueDepth sensor, **Glance Enhanced** uses your built-in MacBook webcam with on-device **Core ML ArcFace (512-D)** recognition and **dual neural anti-spoofing** to unlock macOS 15+ in **~0.35 seconds** directly from the notch.

### Does Glance Enhanced work with glasses, tilted angles, and in the dark?
Yes. Glance Enhanced includes **adaptive rolling template learning** (works smoothly with and without glasses), **roll-invariant alignment** (works even when your head is tilted or viewing off-angle up to 34°), and a **Metal GPU Rim Light** that lights the screen edge automatically whenever ambient light drops below 40%.

### Can I lock individual Mac apps like WhatsApp, Notes, or Terminal with Face ID?
Yes. Glance Enhanced includes a built-in **Dynamic Island App Lock** that suppresses locked apps before their first window paints, scans your live face from the notch (or falls back to Touch ID), and automatically re-locks background-staying apps like WhatsApp or Messages when their main window closes via native C11 `AXObserver`.

### Does Glance Enhanced block photos, closed eyes, or someone looking away?
Yes. It runs two Core ML anti-spoof neural models (`AntiSpoofV1SE` + `AntiSpoofV2`), screen-glare & bezel detection, a **closed-eye detector** (so your Mac won't unlock while sleeping), and a **looking-at-screen attention gate** — plus **Walk-Away Auto-Lock** that locks your Mac immediately if someone covers the webcam or takes over your screen.

### Is Glance Enhanced free, private, and safe from malware?
Yes — 100% free, MIT-licensed, open-source, and built with **zero third-party dependencies**. No camera frames, face embeddings, passwords, or logs ever leave your Mac.

---

## 🗑️ How to Fully Uninstall

You can remove Glance Enhanced and every single trace of its data completely in under 30 seconds.

### Option 1 — Easy Uninstall *(Recommended for Most Users)*
1. Click the **Glance icon** in your top Menu Bar → **Settings** (authenticate with Touch ID).
2. Open the **About** tab at the bottom.
3. Press and hold **"Clear all data"** → authenticate with **Touch ID or Mac password** → confirm **Erase All Data**. This automatically deletes your face data, encrypted password, Keychain items, logs, and stops any background watchdog.
4. Quit Glance from the top Menu Bar (**Quit**).
5. Open **Applications** and drag **glance** to the **Trash** (then empty Trash).

### Option 2 — Complete Clean Uninstall via Terminal *(Removes Everything in One Paste)*
If you want to make 100% sure zero settings, encrypted logs, or background watchdog files are left behind, open **Terminal** (`Cmd + Space` → `Terminal`), paste this block, and press **Enter**:

```bash
# 1. Stop the optional Auto-Relaunch Watchdog (if you turned it on)
launchctl bootout "gui/$(id -u)/com.jonathan.glance.watchdog" 2>/dev/null || true
rm -f ~/Library/LaunchAgents/com.jonathan.glance.watchdog.plist

# 2. Close Glance
killall glance 2>/dev/null || true

# 3. Delete the app from Applications
rm -rf /Applications/glance.app

# 4. Delete all encrypted face data, security logs, snapshots & preferences
rm -rf ~/Library/Application\ Support/glance
defaults delete com.jonathan.glance 2>/dev/null || true
```

<details>
<summary><strong>Did you lock Glance against uninstall using <code>sudo chflags uchg</code>?</strong></summary>

If you previously locked `/Applications/glance.app` with `sudo` so nobody could delete it, unlock and remove it with:
```bash
sudo chflags -R nouchg /Applications/glance.app && sudo rm -rf /Applications/glance.app
```

</details>

*(Optional)* To also remove the macOS Keychain entry manually if you skipped **"Clear all data"**, open the **Keychain Access** app, search for `com.jonathan.glance`, and delete the matching entries.

---

## 🛠️ Building & Testing from Source

Zero external packages — just clone and build with Xcode:

```bash
git clone https://github.com/circuitpx/glance-enhanced.git
cd glance-enhanced

# Build Release arm64 app
xcodebuild -project glance.xcodeproj -scheme glance -configuration Release -arch arm64 build

# Run the liveness, anti-spoof, closed-eye & angled-attention self-test suite
swiftc -O -o /tmp/liveness_selftest \
  glance/Liveness/LandmarkGeometry.swift \
  glance/Liveness/GeometryLiveness.swift \
  glance/Liveness/GlareCue.swift \
  glance/Liveness/GlareCueExtractor.swift \
  glance/Liveness/LivenessCues.swift \
  glance/Liveness/LivenessScoring.swift \
  glance/Liveness/LivenessAnalyzer.swift \
  tools/liveness_selftest.swift \
  && /tmp/liveness_selftest
```

---

## 🙏 Credits & Acknowledgments

**Glance Enhanced** is an independent enhanced edition built upon outstanding open-source work:

- **[Glance](https://github.com/jonnyoo/glance) by Jonathan Zhou ([@jonnyoo](https://github.com/jonnyoo))** — **Original creator of Glance.** The core macOS Face Unlock architecture, notch window physics, onboarding experience, Keychain session design, and SwiftUI aesthetic come from Jonathan's original MIT-licensed project. Huge thanks to him for creating such a clean foundation.
- **[InsightFace](https://github.com/deepinsight/insightface)** — The 512-D ArcFace recognition model powering on-device embeddings.
- **[Silent-Face-Anti-Spoofing](https://github.com/minivision-ai/Silent-Face-Anti-Spoofing)** — Architecture behind the MiniFASNet Core ML anti-spoof models.
- **[The Boring Notch](https://github.com/TheBoredTeam/boring.notch)** — Notch window geometry and physics inspiration.
- **[Alcove](https://tryalcove.com)** — Dynamic Island macOS UI design inspiration.
- **Enhancements, Native Core & Security Engineering** — Built and maintained by **Circuit ([@circuitpx](https://github.com/circuitpx))**.

Licensed under the [MIT License](LICENSE).
