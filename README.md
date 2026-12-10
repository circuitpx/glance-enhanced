<div align="center">
  <br>
  <img src="glance/Assets.xcassets/appicon.imageset/appicon.png" alt="Glance Enhanced" width="136">
  <h1>Glance Enhanced</h1>
  <p><strong>Ultra-Fast, Security-Hardened Face Unlock & Dynamic Island App Lock for macOS</strong></p>
  <p>Enhanced Edition maintained by <strong>Circuit (<a href="https://github.com/circuit184">@circuit184</a>)</strong> · Built upon the original <a href="https://github.com/jonnyoo/glance">Glance</a> by <strong>Jonathan Zhou (<a href="https://github.com/jonnyoo">@jonnyoo</a>)</strong></p>

  <p>
    <img alt="Release v1.20" src="https://img.shields.io/badge/Release-v1.20%20(Build%2024)-30D158?style=for-the-badge&logo=apple">
    <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B%20Sequoia-0A84FF?style=for-the-badge&logo=apple">
    <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-M--Series%20Native-BF5AF2?style=for-the-badge">
    <img alt="Stack" src="https://img.shields.io/badge/Swift%20%7C%20C11%20%7C%20Metal%20%7C%20vDSP-FF9F0A?style=for-the-badge">
    <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/License-MIT-white?style=for-the-badge"></a>
  </p>

  <p>
    <a href="#-interface-showcase"><b>Screenshots</b></a> ·
    <a href="#-facial-scan-speed--benchmarks"><b>Speed Benchmarks</b></a> ·
    <a href="#-original-glance-vs-glance-enhanced"><b>What's Improved</b></a> ·
    <a href="#%EF%B8%8F-multi-language-architecture"><b>Architecture</b></a> ·
    <a href="#-installation"><b>Install</b></a> ·
    <a href="#-credits--acknowledgments"><b>Credits</b></a>
  </p>
</div>

<br>

**Glance Enhanced** transforms macOS Face Unlock into a **~0.35s, Apple-Silicon-accelerated biometric security suite** — combining ultra-fast 512-D ArcFace recognition, dual Core ML neural anti-spoofing, Metal GPU dark-room rim lighting, zero-flash **Dynamic Island App Lock**, **Walk-Away Occlusion Guard**, **Master Settings Lock**, and a native **C11 + Metal + Accelerate** core. Everything runs **100% locally on-device** — zero cloud calls, zero telemetry.

---

## ✨ Interface Showcase

### Dynamic Island App Lock & Metal GPU Rim Light
Locked apps (like WhatsApp, Terminal, Activity Monitor, or System Settings) are suppressed **before their first window paints** while Glance blooms directly out of the MacBook notch to verify your live face — automatically lighting the screen rim in dark rooms (`≤40%` luma) and seamlessly jumping to Touch ID on fallback.

<p align="center">
  <img src="docs/screenshots/hero-dynamic-island-applock.png" alt="Glance Enhanced Dynamic Island App Lock with Metal GPU Rim Light" width="100%">
</p>

### Security Center, App Lock Manager & Menu Bar Quick Controls
Every security guard lives inside a Touch-ID-gated Settings window (invisible to `Cmd+Option+Esc` Force Quit while locked), paired with one-click **Lock All Apps**, **Panic Lock Now**, and **Lending Mode** controls right in your Menu Bar.

<p align="center">
  <img src="docs/screenshots/security-center-and-menubar.png" alt="Glance Enhanced Security Center and Menu Bar Controls" width="100%">
</p>

---

## ⚡ Facial Scan Speed & Benchmarks

One of the biggest engineering focuses of **Glance Enhanced** was closing the speed gap between a MacBook webcam and smartphone Face ID — **without turning off liveness detection** and while making **glasses** and **tilted/off-angle viewing** effortless.

<p align="center">
  <img src="docs/screenshots/facial-scan-benchmarks.png" alt="Glance Enhanced Facial Scan Speed Benchmarks" width="100%">
</p>

### Stage-by-Stage Timing Breakdown (Apple Silicon M-Series)

| Pipeline Stage | Original Baseline | Glance Enhanced v1.17 | How We Achieved It |
|---|---:|---:|---|
| **Lock-Screen Detection** | `600 ms` fixed delay | **`0 – 25 ms`** | Instant `CGSession` check with tight 25ms poll only when wake lags |
| **Camera Sensor Start** | Cold start after UI animation | **`~100 ms` overlapped** | `camera.prewarm()` spins up sensor in parallel with login-window entrance |
| **Dark-Room Brightness Check** | CPU `CGContext` @ 250ms warmup | **`< 0.3 ms` on Metal GPU** | `64×36` MSL compute kernel on Unified Memory; rim light fires at `≤40%` luma or dark background |
| **Face Alignment & Embedding** | CPU loop, horizontal-only landmarks | **`~45 ms / frame`** | Roll-invariant eye-axis alignment + `Accelerate` (`vDSP`) SIMD 512-D cosine math |
| **Glasses & Lighting Adaptation** | Static enrollment only (frequent retries) | **First-frame lock-in** | Adaptive rolling template learning updates gently from verified unlocks |
| **App Lock Window-Close Relock** | Polling only | **`~120 ms` event-driven** | Native C11 `AXObserver` (`kAXUIElementDestroyedNotification`) with 3× lower background CPU |
| **End-to-End Unlock Time** | **`~1.8s – 3.2s`** | **`~0.32s – 0.55s`** | **4× – 6× faster** with Liveness, Open-Eye & Attention checks enabled |

---

## 🚀 Original Glance vs. Glance Enhanced

| Capability | Original Glance | Glance Enhanced v1.17 |
|---|---|---|
| **Unlock Speed (with Liveness)** | `~1.8s – 3.2s` | **`~0.32s – 0.55s`** (camera pre-warm + adaptive templates + `vDSP` SIMD) |
| **Glasses & Low-Light Reliability** | Frequent retries | **Adaptive rolling templates** + fast **Metal GPU Rim Light** (`≤40%` luma + dark background) |
| **Tilted / Off-Angle Viewing** | Required straight-on head pose | **Roll-invariant alignment & natural 34° viewing cone** with compensatory gaze |
| **Anti-Spoof Protection** | Geometry + glare heuristics | **Dual Core ML Neural Anti-Spoof** (`AntiSpoofV1SE` + `AntiSpoofV2`) + glare/bezel cues |
| **Closed-Eye & Attention Gates** | Not included | **Strict open-eye check** (blocks sleeping) + **looking-at-screen attention gate** |
| **System-Wide App Lock** | Not included | **Zero-flash Dynamic Island App Lock** with post-cancel sweep, multi-app block & C `AXObserver` |
| **Walk-Away Auto-Lock** | Not included | **30s presence monitor** with **covered-lens occlusion lock**, 2-strike rule & camera arbitration |
| **Intruder & Spoof Evidence** | Not included | **AES-256-GCM encrypted** activity log, snapshots & repeat-intruder ("criminal record") matcher |
| **Master Settings & Quit Lock** | Open Settings / instant Quit | **2-Stage Touch ID Master Lock**, hidden from `Cmd+Option+Esc` while locked, Touch ID Quit |
| **Tamper Resistance** | Plain `UserDefaults` | **`policy.enc` AES-256-GCM vault + macOS Keychain SHA-256 seal** (detects edits/deletions) |
| **Virtual Camera Protection** | Any camera accepted | **Built-in Camera Only** mode blocks virtual/spoofed webcam feeds |
| **Credential Memory Safety** | Swift `Data.resetBytes` | **C11 `mlock` RAM pinning + guaranteed `memset_s` zeroing** (no swap, no compiler elision) |
| **Quick Security Controls** | Basic on/off | **One-Click Lending Mode** (custom timer) + **Global Panic Lock** + **Failed-Attempt Lockout** |

---

## 🏗️ Multi-Language Architecture

Glance Enhanced combines **Swift / SwiftUI**, **C11**, **Metal Shading Language (MSL)**, **Apple Accelerate (`vDSP`)**, and **Core ML** so each layer runs on the ideal hardware engine:

```mermaid
flowchart LR
    CAM["Camera Feed (AVFoundation)<br/>Built-in Camera Guard"] --> METAL["Metal GPU Compute (MSL)<br/>64x36 Luma & Dark BG Kernel"]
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

## 🛡️ Security Features Deep-Dive

<details>
<summary><strong>1. Dynamic Island App Lock (Zero-Flash & Hardened)</strong></summary>

- **Zero-flash launch suppression:** Intercepts `willLaunch` and holds locked apps hidden every 25ms via both `NSRunningApplication.hide()` and Accessibility `kAXHiddenAttribute = true`.
- **Hardened Cancel & Multi-App Protection:** Switching focus away *before* hiding + a **1.6-second post-cancel suppression sweep** prevents Touch ID dismissal or delayed app reopen events (e.g. WhatsApp) from popping locked windows onto your screen. Clicking a second locked app while a prompt is open is blocked immediately.
- **Native C11 `AXObserver` Relock:** Subscribes to `kAXUIElementDestroyedNotification`, `kAXWindowMiniaturizedNotification`, and `kAXApplicationHiddenNotification` so background-staying apps (WhatsApp, Messages, Notes, Slack) re-lock within ~120ms when their main window closes — while keeping normal multitasking smooth (`On quit / Mac lock`, `5 min`, `1 min`, or `Immediately`).
- **System Safety:** macOS authentication agents, Finder, Dock, and Glance itself are permanently non-lockable so a lock-open-lock deadlock is structurally impossible.

</details>

<details>
<summary><strong>2. Walk-Away Auto-Lock (Smart Occlusion + 2-Strike Rule)</strong></summary>

- **Smart Covered-Webcam Detection:** Measures frame brightness, standard deviation, and pixel edge energy after sensor warmup. If someone places a finger, tape, or cover over the webcam, Glance ignores keyboard/mouse input and **locks the Mac immediately**.
- **2-Strike Off-Camera Typing Rule:** Gives you 1 grace check if you briefly lean out of frame while typing, then locks automatically on the 2nd consecutive missed check (~60s).
- **Stranger Takeover Lock:** Immediately locks if an unrecognized face sits in front of your Mac for ≥1.5s, saving an encrypted snapshot and repeat-intruder profile.
- **Zero Camera Conflict:** Bidirectionally coordinated with App Lock so Walk-Away never collides with an active WhatsApp/app unlock scan.

</details>

<details>
<summary><strong>3. Master UI Lock, Encrypted Vault & C11 Memory Hardening</strong></summary>

- **Master Settings Lock:** Opening Glance Settings requires Touch ID / Mac password (auto-relocks on window close, sleep, screen lock, or 3 min idle). While locked, Glance stays in `.accessory` mode so it does **not** appear in `Cmd+Option+Esc` Force Quit.
- **Stage 2 Re-Auth:** High-risk changes (editing faces, changing password, weakening security toggles, removing locked apps, turning Glance off, or quitting) require fresh Touch ID verification.
- **Tamper-Sealed `policy.enc`:** All critical security settings (including Places, Camera, App Lock, and Liveness) are AES-256-GCM encrypted and sealed with a **SHA-256 digest stored in macOS Keychain** — detecting both external `defaults write` edits and deletion/rollback of `policy.enc`.
- **C11 `mlock` + `memset_s`:** Decrypted Mac password buffers are pinned in physical RAM while typing (never swapped to disk) and wiped using C11 `memset_s` so LLVM can never optimize away buffer clearing.

</details>

<details>
<summary><strong>4. Version Evolution (v1.3 → v1.17)</strong></summary>

- **v1.3:** Fast Apple Silicon unlock pipeline, camera pre-warm, adaptive rolling template learning, glasses support.
- **v1.4:** Closed-eye detection (blocks sleeping/shut eyes).
- **v1.5:** Dual Core ML Neural Anti-Spoof (`AntiSpoofV1SE` + `AntiSpoofV2`) blocking phone/printed photos.
- **v1.6:** Looking-at-screen attention gate.
- **v1.7:** Fast rim light (`≤40%` luma + dark background), Walk-Away Auto-Lock, encrypted intruder snapshots & repeat-intruder tracking.
- **v1.8:** Master UI Lock, 2-stage Touch ID re-auth, AES-256-GCM encrypted logs & `policy.enc` tamper vault.
- **v1.9 – v1.13:** System-wide App Lock, App Lock rim light & auto Touch ID fallback, Lending Mode, Global Panic Lock, Failed-Attempt Lockout, Built-in Camera Only.
- **v1.14 – v1.15:** Dynamic Island App Lock (`NotchShape`), zero-flash launch suppression, smooth multitasking & zero-window background relock.
- **v1.16:** Native C11 secure memory & `AXObserver` core, Metal GPU luma compute shader, `Accelerate` (`vDSP`) SIMD vector math, and tilted/angled viewing fix.
- **v1.17:** Complete 8-point security hardening audit — closed Cancel bypass, two-app switch bypass, lockout hover bypass, Keychain SHA-256 policy seal, Force Quit hiding while locked, Walk-Away smart occlusion + 2-strike rule, and bidirectional App Lock / Walk-Away camera sync.
- **v1.18:** Removed all third-party dependencies (replaced Sparkle with a native zero-dependency GitHub Releases updater supporting private repos via Keychain token, SHA-256 + Apple `codesign` Team ID verification, and atomic self-updating).
- **v1.19:** Added uninstall-lock-aware updater elevation — automatically detects `root:wheel` + `uchg` protected installations, prompts macOS Administrator authorization, swaps the verified update, and re-locks `root:wheel` + `uchg` automatically.
- **v1.20:** Added Smart Delta Updates (~4 MB updates instead of 89 MB) by cloning unchanged local Core ML models via APFS and verifying the reassembled bundle with strict Apple `codesign`, with automatic fallback to the full DMG.

</details>

---

## 📦 Installation

### Requirements
- **macOS 15 Sequoia** or later
- **Apple Silicon Mac** (M1 / M2 / M3 / M4 / M5 recommended)

### Steps
1. Download **`Glance-1.20-FastUnlock.dmg`** from the [Releases](https://github.com/circuit184/glance-enhanced/releases/latest) page.
2. Open the `.dmg` and drag **Glance** into `/Applications`.
3. Launch **Glance** and grant:
   - **Camera** — on-device face & anti-spoof scanning (frames stay in memory)
   - **Accessibility** — lock-screen password injection & App Lock window monitoring
   - **Touch ID** — protects the Keychain encryption key & Master Settings Lock
   - **Location** *(optional)* — Trusted Places & Wi-Fi geofencing

> [!NOTE]
> **Security Honesty:** MacBook webcams are 2D RGB sensors without Apple's infrared 3D TrueDepth hardware. While Glance Enhanced adds dual neural anti-spoofing, screen-glare/sheen analysis, closed-eye/attention gates, and hardware-level memory & tamper hardening, no webcam-only solution can match dedicated IR depth sensors against high-resolution video replay attacks.

---

## 🛠️ Building & Testing from Source

```bash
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

**Glance Enhanced** is an independent enhanced edition built on top of awesome open-source work:

- **[Glance](https://github.com/jonnyoo/glance) by Jonathan Zhou ([@jonnyoo](https://github.com/jonnyoo))** — **Original creator of Glance.** The core macOS Face Unlock architecture, notch UI physics, onboarding flow, Keychain session design, and SwiftUI visual language come from Jonathan's original MIT-licensed project. Huge credit and thanks to him for creating such a clean foundation!
- **[InsightFace](https://github.com/deepinsight/insightface)** — The 512-D ArcFace recognition model powering face embeddings.
- **[Silent-Face-Anti-Spoofing](https://github.com/minivision-ai/Silent-Face-Anti-Spoofing)** — Inspiration and architecture behind the MiniFASNet Core ML anti-spoof models.
- **[The Boring Notch](https://github.com/TheBoredTeam/boring.notch)** — Notch window geometry and physics inspiration.
- **[Alcove](https://tryalcove.com)** — Dynamic Island macOS UI design inspiration.
- **Enhancements & Security Hardening** — Engineered and maintained by **Circuit ([@circuit184](https://github.com/circuit184))**.

Licensed under the [MIT License](LICENSE).
