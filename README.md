<div align="center">

<img src="Resources/Logo.png" width="140" alt="SyncWave logo">

# SyncWave

**One Sound. Every Speaker.**

Play the same audio on several speakers at once (Bluetooth, wired, USB and HDMI), perfectly in sync, on your Mac.

[![Download](https://img.shields.io/badge/Download-SyncWave%201.0.0-1951FC?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/juanjohnlijo/SyncWave/releases/latest)

![macOS](https://img.shields.io/badge/macOS-14.2%2B-0B2CB1?style=flat-square)
![Universal](https://img.shields.io/badge/Apple%20silicon%20%2B%20Intel-Universal-3781FC?style=flat-square)
![Size](https://img.shields.io/badge/size-3.2%20MB-77C1FC?style=flat-square)

</div>

---

## Why SyncWave

macOS can send sound to more than one speaker, but Bluetooth speakers then play a quarter of a second behind wired ones, which is a clear echo. SyncWave gives each speaker its own timing, so every one is heard at the same moment.

## Features

- 🔊 **Multi-speaker sync**: Bluetooth and wired together, aligned to within milliseconds.
- 🎯 **One-click calibration**: measures each speaker's real delay with your Mac's microphone.
- 🎵 **Play anything**: an audio file, or everything your Mac plays (System Audio).
- 💎 **Bit-perfect audio**: no compression, no loudness tricks, no needless resampling.
- 🎛️ **Bass, Mid & Treble**: for all speakers or each one, with 16 presets plus your own.
- 🎚️ **Per-speaker volume and delay trim**.
- 🔌 **Plug and play**: speakers that disconnect rejoin automatically.

## Install

1. Download **[SyncWave-1.0.0.dmg](https://github.com/juanjohnlijo/SyncWave/releases/latest)**.
2. Open it and drag **SyncWave** onto **Applications**.
3. Open SyncWave from Applications.

> **First open blocked?** SyncWave isn't notarized by Apple yet. Go to **System Settings › Privacy & Security**, scroll down and click **Open Anyway**. You only need to do this once.

Full steps, permissions and uninstalling: [docs/INSTALL.md](docs/INSTALL.md).

## Quick start

1. Connect your speakers and switch each one on in SyncWave.
2. Drop an audio file on the window, or choose **System Audio**.
3. Press **Calibrate all speakers** in a quiet room for the tightest sync.

## Requirements

| | |
|---|---|
| **macOS** | 14.2 Sonoma or later |
| **Mac** | Apple silicon or Intel (Universal app) |
| **Calibration** | Built-in or USB microphone |

## Build from source

```bash
git clone https://github.com/juanjohnlijo/SyncWave.git
cd SyncWave
./scripts/build-app.sh && open build/SyncWave.app
```

Needs Xcode command-line tools. Run `swift test` for the engine tests, or `./scripts/release.sh` for a DMG.

## Documentation

| | |
|---|---|
| [Architecture & measurements](docs/ARCHITECTURE.md) | How sync and fidelity work, test results, limitations |
| [Sync engine](docs/SYNC-ENGINE.md) | Calibration method and results on real speakers |
| [Tone & UI](docs/TONE-AND-UI.md) | Tone controls and presets |
| [Releasing](docs/RELEASE.md) | Signing, notarization, supported systems |
| [Test report](docs/RELEASE-TEST-REPORT.md) | What was and wasn't tested |

---

<div align="center">

Built by **Juan** · [Instagram @juan_jjl_](https://www.instagram.com/juan_jjl_/)

</div>
