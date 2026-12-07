> **Supported:** iPhone / iPad on iOS/iPadOS `17.0 – 18.7.1` or `26.0 – 26.0.1`.
> **Not supported:** iPhone 17 (A19 / A19 Pro) and M5 — Memory Integrity Enforcement.
> Any other device on a supported version works. [Details](https://github.com/kolbicz/Cyanide#supported-devices)

# Cyanide 1.41.0

Auto-Close Switcher Cards, CarPlay without Siri as a one-tap tool, and fixes for SnowBoard Lite and M-series iPads.

## New

- **Auto-Close Switcher Cards (SpringBoard):** when one of the apps you choose quits, its App Switcher card is removed as if you had swiped it away. Works for any app whose process ends — it quits on its own, crashes or is closed by iOS — including apps that open another app and quit, which otherwise leave an empty card every time. Apps that are only in the background keep their card. Pick the apps from a searchable list with icons; a run sets it up, and it lasts until the next respring.
- **SBCustomizer – choose the Dock app from a list:** pick the app for Auto-add to Dock from your installed apps instead of typing its bundle ID.

## Changed

- **CarPlay without Siri is now a tool:** open it and tap **Lift CarPlay Lock-out** while the car is connected. The Control Center button, the Shortcuts action and `cyanide://carplay` work without turning anything on first, and it no longer shows up as Already Active.

## Fixed

- **SnowBoard Lite after the screen wakes (#22, #27):** themed icons are repaired again after locking and waking the device, including a quick wake right after locking.
- **Kernel access on M-series iPads (#25):** more reliable exploit runs on M-series iPads.
- **SpringBoard tweaks showing as pending:** SBCustomizer, Home Layout Extras, SpringBoard Tools, Locked App Previews, the DarkSword tweaks and others no longer show as pending again after reopening Cyanide without a respring.
- **Arrange Pages:** no longer loses apps from a page until the next respring when icons are moved into a full page.
