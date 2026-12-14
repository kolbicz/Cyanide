> **Supported:** iPhone / iPad on iOS/iPadOS `17.0 – 18.7.1` or `26.0 – 26.0.1`.
> **Not supported:** iPhone 17 (A19 / A19 Pro) and M5 — Memory Integrity Enforcement.
> Any other device on a supported version works. [Details](https://github.com/kolbicz/Cyanide#supported-devices)

# Cyanide 1.42.0

Hide the "Running your automation" banner, and share the live log in one tap.

## New

- **Automation Banners (System tool):** Bluetooth, Wi-Fi, Location, Email and Message automations always show a "Running your automation" banner, and iOS doesn't list Shortcuts in Settings › Notifications, so it can't be turned off there. Tap **Hide Automation Banners** to turn Shortcuts' notifications off, as that switch would; the automations still run. It's a one-time action like OTA Updates, with no Run or Apply step: iOS saves the setting, so it stays after a respring and a reboot. **Show Automation Banners** turns them back on, and **Read Current Status** tells you which is set. It also hides Shortcuts' other notifications ("Notify When Run", errors).
- **Share Live Log:** Settings › About › Share Live Log sends the continuous live log (every line across runs and launches) by AirDrop, Files or any other share option.
