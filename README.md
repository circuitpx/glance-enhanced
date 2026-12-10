<h1 align="center">
  <br>
  <img src="glance/Assets.xcassets/appicon.imageset/appicon.png" alt="Glance Enhanced" width="140">
  <br>
  Glance Enhanced
  <br>
</h1>

<h3 align="center">Hardened, High-Speed Face Unlock & App Lock for macOS (by Circuit)</h3>

<p align="center">
  <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-black?logo=apple">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-M--Series%20Optimized-blue?logo=apple">
  <img alt="Swift + C11 + Metal" src="https://img.shields.io/badge/Stack-Swift%20%7C%20C11%20%7C%20Metal%20%7C%20Accelerate-orange">
  <img alt="Version 1.17" src="https://img.shields.io/badge/Release-v1.17-brightgreen">
</p>

**Glance Enhanced** is a private, locally-running macOS Face Unlock and App Lock suite built for Apple Silicon Macs. All face embeddings, liveness models, security logs, and credentials stay 100% on-device.

---

## Key Enhancements (v1.17)

### Fast, Accurate Face Unlock
- **Low-latency Apple Silicon pipeline:** Camera pre-warming, fast `CGSession` polling, adaptive rolling template learning (with glasses/lighting adaptation), and `Accelerate` (`vDSP`) SIMD 512-D ArcFace vector math.
- **Tilted & angled viewing support:** Roll-invariant eye-axis alignment and natural viewing-cone attention scoring so unlocking works smoothly even with a tilted head or off-center screen angle.
- **Fast Rim Light (Metal GPU):** Apple Silicon Metal GPU compute kernel (`64×36` parallel lattice) detects dim lighting (`≤40%` overall luma or dark background) and lights the screen edge immediately during both Lock Screen and App Lock scans.

### Anti-Spoof, Attention & Security Guards
- **Neural Anti-Spoof + Glare/Bezel Detection:** Dual Core ML anti-spoof models (`AntiSpoofV1SE` & `AntiSpoofV2`) combined with screen-glare, sheen, and device-bezel detection.
- **Closed-Eye & Looking-at-Screen Gates:** Blocks unlocks when eyes are closed or looking away.
- **Built-in Camera Only:** Blocks virtual/spoofed cameras by default.
- **Failed-Attempt Auto-Lockout:** Pauses Face Unlock (including hover-to-retry) after repeated failures or spoofs until Touch ID / Mac password succeeds.
- **Encrypted Security Activity & Repeat-Intruder Log:** AES-256-GCM encrypted event log, snapshots, and repeat unknown-face tracking stored locally.

### Dynamic Island App Lock & Master Protection
- **Zero-Flash Dynamic Island App Lock:** Suppresses locked apps immediately on launch/switch, scans live face (with Rim Light) from the notch/pill, auto-falls back to Touch ID, and runs hardened post-cancel + multi-app suppression sweeps.
- **Background App Relock (`AXObserver` in C):** Native C `AXObserver` immediately detects closed main windows (e.g. WhatsApp, Messages, Notes) so background-staying apps re-lock cleanly while preserving smooth multitasking.
- **Master UI Lock & Tamper-Sealed Policy Vault:** Settings UI requires Touch ID to open, hides from `Cmd+Option+Esc` Force Quit while locked, requires Touch ID for sensitive changes/Quit, and verifies `policy.enc` against a macOS Keychain SHA-256 seal.
- **Walk-Away Auto-Lock:** Checks presence every 30s with bidirectional App Lock camera arbitration, instant covered-webcam occlusion detection, and a 2-strike active-typing lock rule.
- **One-Click Lending Mode & Global Panic Lock:** Quick menu bar controls for lending your Mac with a custom timer or locking everything immediately.

### Native Multi-Language Core
- **C11 (`glance/CoreC/`):** `mlock`/`munlock` RAM pinning and guaranteed `memset_s` memory wiping for decrypted credential buffers, cached `SACLockScreenImmediate`, and native `AXObserver` window event watchers.
- **Metal GPU (`glance/CoreMetal/`):** Runtime-compiled MSL compute shader on Apple Silicon Unified Memory for fast overall & background luma analysis.
- **Accelerate (`vDSP`):** Hardware SIMD vector operations for ArcFace embedding normalization, averaging, and cosine similarity.

---

## Installation

1. Download **`Glance-1.17-FastUnlock.dmg`** from the **Releases** page.
2. Open the `.dmg` and drag **Glance** into `/Applications`.
3. Launch Glance and grant **Camera** and **Accessibility** permissions (plus optional **Location** for Trusted Places).

## Building from Source

```bash
xcodebuild -project glance.xcodeproj -scheme glance -configuration Release -arch arm64 build
```

Run the liveness & attention self-test suite:
```bash
swiftc -O -o /tmp/liveness_selftest \
  glance/Liveness/LandmarkGeometry.swift glance/Liveness/GeometryLiveness.swift \
  glance/Liveness/GlareCue.swift glance/Liveness/GlareCueExtractor.swift \
  glance/Liveness/LivenessCues.swift glance/Liveness/LivenessScoring.swift \
  glance/Liveness/LivenessAnalyzer.swift tools/liveness_selftest.swift \
  && /tmp/liveness_selftest
```
