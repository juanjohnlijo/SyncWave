# SyncWave 1.0.0

**One Sound. Every Speaker.** Play the same audio on several speakers at once (Bluetooth, wired, USB, HDMI) in sync, on any Mac.

## Download

**SyncWave-1.0.0.dmg** (3.2 MB, under **Assets** below), Universal: runs natively on Apple silicon (M1 and later) and on Intel Macs.

Requires **macOS 14.2 (Sonoma) or later**.

## Install

1. Open **SyncWave-1.0.0.dmg**.
2. Drag **SyncWave** onto **Applications**.
3. Open SyncWave from your Applications folder.

### First open: "Apple could not verify SyncWave"

SyncWave isn't notarized by Apple yet, so macOS blocks it the first time. You only need to do this once:

1. Try to open SyncWave, then click **Done** (or **OK**) in the warning.
2. Open **System Settings › Privacy & Security**.
3. Scroll down to the message about SyncWave and click **Open Anyway**.
4. Confirm with your password or Touch ID, then click **Open**.

On macOS 14 (Sonoma) you can instead Control-click SyncWave in Applications, choose **Open**, then **Open** again.

## Features

- Multi-speaker playback, synchronized: latency compensation, clock-drift correction and microphone calibration.
- Bluetooth and wired speakers, at the same time.
- Play a file, or **everything your Mac plays** (System Audio).
- Volume and delay trim for each speaker.
- Bass, Mid and Treble controls, for all speakers or for each speaker on its own.
- 16 sound presets, and you can save your own.
- Optional **SyncWave sound output**: SyncWave › Install SyncWave Sound Output… (asks for your admin password).

## Permissions

SyncWave asks only when a feature needs it:

- **Microphone:** asked only when you calibrate.
- **System Audio Recording:** asked the first time you play System Audio. If you said no, turn it on in System Settings › Privacy & Security › Screen & System Audio Recording.

## Good to know

- **Bluetooth:** calibrate Bluetooth speakers for the best sync, because their delay is much larger than macOS reports.
- **Mac mini, Mac Studio and Mac Pro** have no built-in microphone. Use a USB mic to calibrate.
- **Tested on:**
  - an M1 MacBook Pro (macOS 27) with two Bluetooth speakers;
  - Intel builds, checked under Rosetta.
- **Not yet tested:** real Intel Macs and macOS 14–26. Please open an issue if something doesn't work.

**SHA-256:** `4c66b95051cd0540ce569ff6ad34adc684114b09f39893102c86e485605613ea`

Built by Juan · Instagram [@juan_jjl_](https://www.instagram.com/juan_jjl_/)
