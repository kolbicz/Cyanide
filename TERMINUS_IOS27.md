# Terminus backend draft (iOS 27.0.1)

**Draft / RFC — not ready to merge or run.** This adds a fail-closed
skeleton for a Terminus (ANE HWX) kernel R/W backend so the iOS 27
work can be reviewed in pieces. Nothing here changes behavior on any
currently supported device, and on the gated devices the backend
refuses to initialize until the TODOs below are done.

Author has no Xcode available: **this is not compile-verified**, and
the Cyanide integration is **untested on hardware**. The Terminus
primitive itself was runtime-validated standalone (below).

## Gate (exact, default-off)

- Machines: `iPhone18,1`, `iPhone18,2` only.
- OS: iOS 27.0.1, build `24A446` only (checked via `hw.machine`,
  `kern.osversion`, and `systemVersion`).
- Opt-in: Settings → "Terminus backend (iOS 27, experimental)",
  registered default `NO` (`TerminusBackendEnabled`).
- No version ranges and no other profiles. In particular this does
  **not** claim the wider 27.0–27.2.1 window or the other
  device/build rows that exist in Terminus/Cyanide-iOS27; widening
  the gate should follow per-profile validation, one row at a time.

## What is implemented

- `Cyanide/kexploit/terminus_bridge.{h,m}` — adapter following the
  `terminus_bridge` pattern from
  [mingzi88066/Cyanide-iOS27](https://github.com/mingzi88066/Cyanide-iOS27)
  (PR #2 profile rows), narrowed to the gate above: exact-size
  kernel I/O in ≤8-byte page-contained chunks, kernel base/slide
  published to `g_kernel_base`/`g_kernel_slide`, status string for
  the Settings log.
- Dispatch: `early_kread_checked` / `early_kwrite32bytes_checked`,
  `kexploit_krw_ready`, `kexploit_krw_session_active`,
  `kexploit_opa334`, and `kexploit_opa334_recover_only` route to the
  bridge only when it is selected/active. The DarkSword/opa334 path
  is untouched otherwise.
- `offsets_init()` returns early (table left zeroed) instead of
  `exit()`ing on the gated profile; the bridge refuses to run while
  offsets are missing, so no zero offset can be consumed.
- `settings_device_supported()` admits the gated profile only when
  the opt-in is on; the unsupported message explains the draft.
- `terminus_feature_allowed()` blocks every SPTM-sensitive feature
  (RemoteCall, sandbox patch, page-table walk, persistence) until
  each is individually audited against SPTM/MIE on iPhone18,x and
  tested on hardware. Blocked, not degraded.

## What is stubbed (fail-closed, in check order)

1. **iOS 27 struct/RemoteCall offsets — not derived.**
   `terminus_offsets_ready()` is hard-coded `NO`; `terminus_bridge_run()`
   returns `-12` before touching the kernel. The TODO list in
   `terminus_bridge.m` enumerates the fields (proc/proc_ro/ucred/task/
   thread/ipc/vnode/filedesc + RemoteCall saved state). Derive from
   the exact 24A446 kernelcache / matching KDK and verify each value
   against live reads. Do not copy iOS 26 values forward unverified.
2. **Terminus sources are not vendored.** The KRW API
   (`krw_init`, `krw_kreadbuf`, …) is weak-linked and declared locally
   (Terminus's `krw.h` name collides with Cyanide's). Without the
   sources the symbols are NULL and the backend reports unavailable
   (`-13`), but the app still builds and links.
3. **No persistence/recovery, no RemoteCall, no tweak features** on
   this backend yet (see the SPTM gate above).
4. `early_kwritebuf` still does its 32-byte read-modify-write through
   the bridge; once offsets exist it should use Terminus exact-size
   writes instead of snapshotting neighbours.

## Validation evidence for the primitive (standalone Terminus)

- `iPhone18,1 / 24A446` (iPhone 17 Pro, iOS 27.0.1): mapped kernel
  read/write, acknowledged bulk session, and the SpringBoard
  RemoteCall overlay runtime-validated 2026-12-26 (KRW proof PASS,
  RemoteCall overlay PASS; cleanup is boot-scoped, reboot required).
- `iPhone18,2 / 24A446` (iPhone 17 Pro Max, iOS 27.0.1): derived
  from the exact Apple CDN kernelcache — byte-identical (same
  SHA-256 `349c4692…57e3`) to the iPhone18,1 row — and
  runtime-validated on hardware 2026-12-26: KRW proof PASS,
  KRW API probe PASS, kernel I/O conformance passed.
- Records: `device_profiles/iphone18,1-24a446.json` and
  `device_profiles/iphone18,2-24a446.json` in Terminus. This is not
  a root, persistence, SPTM-bypass, or complete-jailbreak claim.

## Licensing

Cyanide is AGPL-3.0; Terminus is GPL-3.0 (The Revealer Project /
0xjohnny / @ecc521 / forcequit / htrowii / weezerOSINT). This draft
contains no Terminus code — only the bridge pattern credited to
Cyanide-iOS27 and factual profile data. If maintainers choose to
vendor Terminus (as Cyanide-iOS27 does under `Cyanide/terminus/`),
that needs an explicit license/attribution decision: GPL-3.0 code in
an AGPL-3.0 app, with Terminus's `LICENSE.txt` and credits carried
along. The weak-link design keeps that decision separate from this
skeleton.

## Suggested review path

1. Gate + dispatch + settings toggle (this draft).
2. Offset derivation for 24A446 with per-field evidence.
3. Vendor-or-link decision for Terminus sources + license notes.
4. Read-only bring-up on hardware (kread-only feature), then
   RemoteCall, then per-feature SPTM audits.
