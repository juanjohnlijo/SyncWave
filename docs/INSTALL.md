# Installing SyncWave

**You need** a Mac with macOS 14.2 (Sonoma) or later. Apple silicon and Intel Macs are both supported natively.

## Install

1. Download **SyncWave-1.0.0.dmg**.
2. Double-click it to open the installer window.
3. Drag **SyncWave** onto the **Applications** folder.
4. Open **SyncWave** from your Applications folder (or Launchpad / Spotlight).
5. Eject the "SyncWave" disk in the Finder sidebar. You can delete the DMG.

Nothing else needs to be installed.

## First launch

- **Choose your speakers:** connect the speakers you want to use. Wired, USB, HDMI and Bluetooth all work. Then switch on each one in its card.
- **Play a file:** choose **File › Open Audio File…** or drag a file onto the window.
- **Or play everything your Mac plays:** choose **System Audio** and press Play.
  - The first time, macOS asks to let SyncWave record system audio. SyncWave uses this only to send that audio to your speakers.
  - If you said no, turn it on in **System Settings › Privacy & Security › Screen & System Audio Recording**.
- **Calibrate for the tightest sync**, especially with Bluetooth: press **Calibrate all speakers** in a quiet room.
  - macOS asks for microphone access the first time. The microphone is used only during calibration.
  - If you said no, turn it on in **System Settings › Privacy & Security › Microphone**.
  - Macs without a built-in microphone (Mac mini, Mac Studio, Mac Pro) need a USB microphone to calibrate. A Bluetooth headset microphone is not used, because it would switch the headset to low-quality call mode.

## Optional: the SyncWave sound output

- **What it does:** **SyncWave › Install SyncWave Sound Output…** adds "SyncWave" as a sound output in **System Settings › Sound**. Choose it there to send everything your Mac plays to SyncWave, with no recording permission needed.
- **Password:** macOS asks for an administrator password in its own window.
- **Brief pause:** all sound pauses for about two seconds while it installs.
- **Removing it:** use **SyncWave › Remove SyncWave Sound Output…**.

## Uninstall

1. If you installed the sound output, choose **SyncWave › Remove SyncWave Sound Output…** first.
2. Drag **SyncWave** from Applications to the Bin.

## If macOS says it can't verify SyncWave

SyncWave isn't notarized by Apple yet, so macOS blocks the first launch. Download it only from the official GitHub release page, then:

1. Try to open SyncWave, then click **Done** in the warning.
2. Open **System Settings › Privacy & Security**, scroll down and click **Open Anyway** next to SyncWave.
3. Confirm with your password or Touch ID, then click **Open**.

You only have to do this once. On macOS 14 you can also Control-click the app, choose **Open**, then **Open** again.
