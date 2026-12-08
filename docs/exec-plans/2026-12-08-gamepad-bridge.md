# GameController Gamepad Bridge

Status: Completed

## Problem

On modern macOS, Worms W.M.D ignores Xbox and modern gamepads (either showing no
Controller option in Input Options, or listing a controller while ignoring axis,
trigger, D-pad, and Back/RStick inputs). The game binary inspects HID devices
directly via IOKit (`XJoystickDeviceOSX::Setup(__IOHIDDevice*)`), rejects
modern usage pages such as Simulation Controls (`0x02`) and Consumer (`0x0C`),
and selects legacy 2016 Microsoft kext button/axis layouts when
`Manufacturer` contains `Microsoft`.

## Scope and non-goals

In scope:
- `src/worms_gamepad.mm`: lightweight x86_64 Objective-C++ `DYLD_INTERPOSE`
  bridge translating `GCController` (`extendedGamepad`) input (with raw IOHID
  fallback) into a synthetic Sony HID layout understood natively by the game.
- `tools/inject_dylib.py`: minimal Mach-O `LC_LOAD_DYLIB` injector for
  `@executable_path/../Frameworks/libworms_gamepad.dylib`.
- `scripts/08_install_gamepad_fix.sh`: `--build-only` and `--install` installer
  using `xcrun` / SDK detection and repo logging helpers.
- `fix_worms_wmd.sh` and `docs/design/runtime-contracts.md`: wire `--build-only`
  pre-backup and `--install` before final bundle ad-hoc signing.

Non-goals:
- Modifying the game's existing `04_fix_library_paths.sh` logic or `--restore`
  flow (already backs up `Contents/MacOS/` and `Contents/Frameworks/`).
- Leaving verbose diagnostic logging enabled by default (`WORMS_GAMEPAD_LOG=1`
  is strictly opt-in).

## Constraints and risks

- `libworms_gamepad.dylib` must be x86_64 (`-arch x86_64`) and link only system
  frameworks (`Foundation`, `IOKit`, `CoreFoundation`, `GameController`, `libc++`)
  with `-install_name @executable_path/../Frameworks/libworms_gamepad.dylib` so
  `scripts/05_verify_installation.sh` and `codesign --verify --strict --deep` pass.
- Interposed `IOHID*` symbols must ignore calls originating inside Apple's
  `GameController` / `CoreHaptics` frameworks (`dladdr` caller check) to prevent
  re-entrancy loops.
- `GCController` runtime symbol resolution uses Mach-O `LC_SYMTAB` lookup for
  `InputService` hotplug refresh with graceful degradation if stripped or absent.

## Milestones

- [x] Milestone 1: Inspect `fix_worms_wmd.sh`, `runtime-contracts.md`, and harness
  validation checks (`tools/validate_harness.sh`).
- [x] Milestone 2: Add `src/worms_gamepad.mm`, `tools/inject_dylib.py`, and
  `scripts/08_install_gamepad_fix.sh`, and integrate into `fix_worms_wmd.sh`.
- [x] Milestone 3: Update `docs/design/runtime-contracts.md`, `docs/README.md`, and
  this execution plan.
- [x] Milestone 4: Run syntax, build, dry-run, and harness validation checks.

## Verification

- `bash -n fix_worms_wmd.sh scripts/*.sh tools/*.sh *.command` - shell syntax valid.
- `python3 -m py_compile tools/inject_dylib.py` - Python injector compiles cleanly.
- `./scripts/08_install_gamepad_fix.sh --build-only` - compiles x86_64
  `build/libworms_gamepad.dylib` linking only system frameworks.
- `./fix_worms_wmd.sh --dry-run` - prints the full fix plan including gamepad step.
- `./tools/validate_harness.sh` and repo security/regression test scripts - confirms
  docs index coverage, no local paths, CI classification, and mutation/signature safety.

## Progress

- 2026-12-08: Implemented minimal bridge, Mach-O injector, installer script, and
  `fix_worms_wmd.sh` integration; updated documentation and prepared Draft PR.

## Surprises & Discoveries

- `IOHIDManagerCopyDevices` often runs at startup before `GCController` finishes
  asynchronous enumeration; synthesizing a temporary raw-HID-backed virtual Sony
  slot and upgrading it to `GCController` once `GCControllerDidConnectNotification`
  fires fixes missing Controller options on launch.
- Some macOS setups expose phantom `GamePad-1` virtual HID devices alongside a
  real controller; skipping `GamePad-N` devices whenever a real HID pad is
  present prevents slot stealing.

## Decision Log

- Decided to install `libworms_gamepad.dylib` during enhancements after
  `04_fix_library_paths.sh` with `-install_name @executable_path/../Frameworks/libworms_gamepad.dylib`
  instead of adding an extra fixup pass in `04_fix_library_paths.sh`.

## Outcomes & Retrospective

- Lightweight gamepad fix integrated cleanly into the standard build, install,
  backup, signing, and verification pipeline with no extra runtime log files unless
  explicitly requested via `WORMS_GAMEPAD_LOG=1`.
