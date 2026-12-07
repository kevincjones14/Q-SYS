# Fire TV for Q-SYS — Text Controller

Controls an Amazon Fire TV stick from a Q-SYS Core using the local "Lightning" REST API that the official Fire TV phone app uses. No ADB or developer mode is needed, and pairing survives reboots and firmware updates.

It shares its control names with `../appletv`, so the same Text Controller layout and UCI page can be reused.

---

## What it does

- D-pad, Select, Back, Home, Menu, Play/Pause, Rewind and Fast Forward, with hold-to-repeat
- Wake and Sleep (wake uses a DIAL request on port 8009, which works while the stick is asleep)
- One button per installed app with Amazon's own artwork, plus quick-launch buttons
- Text entry into the on-screen keyboard
- Automatic wake-and-retry when the stick does not answer

## Setup

1. Drop a **Text Controller** into the design and paste in `FireTV_Lightning_TextController.lua`.
2. Add the controls listed in the comment block at the top of the script.
3. Type the stick's address into `IP`.

## Pairing (once)

1. Press `Pairing[1]` (Pair). A 4-digit PIN appears on the TV.
2. Type it into `PIN` and press `Pairing[2]` (VerifyPIN). The `Token` box fills in.

The token is the only secret. It is also saved to the Core's `media/FireTV/` folder, keyed by IP, so a "Save to Core & Run" that blanks the box restores it.

## If something fails

Press `Debug[1]` (Diagnostics) for a three-step check: DIAL on port 8009, the API on port 8080, and the token. Set `LogLevel` to DEBUG or TRACE for more detail.
