<div align="center">
  <br>
  <img src="docs/screenshots/appicon-header.png" alt="Glance Enhanced" width="116">
  <h1>Glance Enhanced</h1>
  <p><strong>The best Face Unlock for MacBooks, by <a href="https://github.com/circuitpx">circuitpx</a>.</strong></p>
  <p>Enhanced from original <a href="https://github.com/jonnyoo/glance">Glance</a> by Jonathan Zhou (<a href="https://github.com/jonnyoo">@jonnyoo</a>)</p>

  <p>
    <a href="https://circuitpx.github.io/glance-enhanced/updates/Glance-Enhanced-Latest.dmg"><img alt="Download v1.23.0" src="https://img.shields.io/badge/Download-v1.23.0-0EA5E9?style=for-the-badge&logo=apple&logoColor=white"></a>
    <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-38BDF8?style=for-the-badge&logo=apple&logoColor=white">
    <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-M1%20–%20M5-0284C7?style=for-the-badge">
    <img alt="Free & Private" src="https://img.shields.io/badge/100%25-Free%20%26%20Private-10B981?style=for-the-badge">
  </p>

  <p>
    <a href="https://circuitpx.github.io/glance-enhanced/"><b>Website</b></a> ·
    <a href="https://circuitpx.github.io/glance-enhanced/updates/Glance-Enhanced-Latest.dmg"><b>Download for Mac</b></a> ·
    <a href="#-whats-improved-over-original-glance"><b>What's Improved</b></a> ·
    <a href="#-how-to-install"><b>Install</b></a> ·
    <a href="#-how-to-uninstall"><b>Uninstall</b></a>
  </p>
</div>

<br>

**Glance Enhanced** brings effortless, instant **Face ID** to Apple Silicon MacBooks. Unlock your Mac in **~0.35 seconds** straight from the notch — even in pitch-dark rooms, wearing glasses, or viewing at natural angles — and lock individual apps like WhatsApp, Notes, or Mail with your face.

Everything runs **100% privately on your Mac** with zero cloud uploads, zero accounts, and zero cost.

---

## ✨ Preview

<p align="center">
  <img src="docs/screenshots/hero-dynamic-island-applock.jpg" alt="Glance Enhanced Dynamic Island Face Unlock & App Lock" width="100%">
</p>

<p align="center">
  <img src="docs/screenshots/security-center-and-menubar.jpg" alt="Glance Enhanced Security Center & Menu Bar Controls" width="100%">
</p>

---

## 🚀 What's Improved Over Original Glance

Built on the great foundation of original Glance and upgraded across speed, reliability, and everyday security:

| Feature | Original Glance | Glance Enhanced |
|---|---|---|
| **Unlock Speed** | ~1.8s – 3.2s | **~0.35s instant unlock** — 4×–6× faster, tuned for M1 to M5 MacBooks |
| **Dark Rooms** | Hard to unlock in low light | **Automatic Rim Light** gently illuminates your face whenever the room gets dark |
| **Glasses & Angles** | Works best straight-on | **Adapts smoothly** to glasses, changing lighting, and natural tilted head angles |
| **Photo & Eye Protection** | Basic protection | **Blocks phone photos & screens**, refuses closed eyes, and requires looking at the screen |
| **App Lock** | Not included | **Dynamic Island App Lock** for WhatsApp, Notes, Mail, or any app — with instant Touch ID fallback |
| **Walk-Away Auto-Lock** | Not included | **Auto-locks your Mac** when you step away, someone else sits down, or the camera is covered |
| **Intruder Alerts** | Not included | **Private encrypted snapshots** of unknown unlock attempts & repeat-intruder history |
| **Settings & Tamper Protection** | Open to anyone | **Touch ID protected settings**, Lending Mode, Panic Lock & optional Uninstall Protection during setup |
| **Updates** | Full manual downloads | **Fast ~6 MB automatic updates** built right in |

---

## 📦 How to Install

**Requirements:** Apple Silicon MacBook (M1 / M2 / M3 / M4 / M5) running **macOS 15 Sequoia** or newer.

1. **[Download Glance Enhanced (v1.23.0)](https://circuitpx.github.io/glance-enhanced/updates/Glance-Enhanced-Latest.dmg)** *(also available on [GitHub Releases](https://github.com/circuitpx/glance-enhanced/releases/latest))*.
2. Double-click the `.dmg` file and drag **glance** into your **Applications** folder.
3. Open **glance** from **Applications** and follow the quick Dynamic Island setup.

> [!NOTE]
> **First-time macOS warning?** Because Glance Enhanced is a free, independent open-source app, macOS may show *"Apple could not verify glance"* the very first time you open it.
> - **Easy way:** Click **Done**, open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**.
> - **Fastest way (if it says "damaged"):** Open **Terminal**, paste `xattr -cr /Applications/glance.app`, press **Enter**, and open **glance** again.

---

## 🗑️ How to Uninstall

1. Click the **Glance icon** in your Menu Bar → **Settings** → **About**.
2. Hold **"Clear all data"** to wipe your face data, saved password, and settings cleanly.
3. Click **Quit** from the Menu Bar, then drag **glance** from **Applications** to the **Trash**.

<details>
<summary>Optional: Full cleanup if you enabled Uninstall Protection</summary>

If you turned on **System uninstall protection**, turn it off first inside **Settings → Security**, or run this in Terminal:

```bash
sudo chflags -R nouchg /Applications/glance.app && sudo rm -rf /Applications/glance.app
```

</details>

---

## 🙏 Credits

- **Original Creator:** Huge thanks to **Jonathan Zhou ([@jonnyoo](https://github.com/jonnyoo))** for creating the original open-source **[Glance](https://github.com/jonnyoo/glance)** project that inspired this edition.
- **Glance Enhanced:** Designed and maintained by **[circuitpx](https://github.com/circuitpx)**.

Licensed under the [MIT License](LICENSE).
