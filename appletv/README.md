# Apple TV for Q-SYS — Text Controller

Controls an Apple TV from a Q-SYS Core over the network using Apple's Companion Link protocol, the same local protocol the Apple TV Remote in an iPhone's Control Center uses. Nothing else is installed anywhere: no proxy, no bridge computer, no cloud. Pair once with a PIN.

It is the sister script to `../firetv` and uses the same control names, so the same Text Controller layout and UCI page can be reused.

Apple publishes no control API. The protocol knowledge comes from the open-source [pyatv](https://pyatv.dev) project's documentation; a tvOS update can change it without notice.

---

## What it does

- Every Siri-remote key: arrows, Select, Back, Home, Control Center, Play/Pause, volume
- Press-and-hold (the `HoldRepeat` option), skip and scan
- Wake and Sleep, with live power-state feedback
- One button per installed app, with App Store icons, plus quick-launch buttons and deep links
- Text entry into the focused search or sign-in field
- Reconnects by itself; finds the Apple TV's port by mDNS on every connect

## Requirements

- Q-SYS 9.x or later (Lua 5.3) with a Scripting Engine licence
- Apple TV HD or 4K on tvOS 15 or later, on the same subnet as the Core
- Internet from the Core only if you want app icons (`APP_ICONS`)

## Setup

1. Drop a **Text Controller** into the design and paste in `AppleTV_Companion_TextController.lua`.
2. Add the controls listed in the comment block at the top of the script. The required ones are the same as the Fire TV script; the Apple TV extras (`Volume`, `Awake`, `Port`, a second `SendText` button, `Media` 4 and 5) are optional.
3. Give the Apple TV a DHCP reservation and type its address into `IP`.

## Pairing (once)

1. Press `Pairing[1]` (Pair). A 4-digit PIN appears on the TV.
2. Type it into `PIN` straight away. Entering four digits starts the check by itself.
3. `Status` counts up in percent for a few seconds, then the `Token` box fills in and the session comes up.

The Apple TV drops a pairing attempt roughly 35 to 50 seconds after it shows the PIN, so have the `PIN` box in front of you where you can see the TV.

The credentials in `Token` are the only secret. They are also saved to the Core's `media/AppleTV/` folder, keyed by IP, so a "Save to Core & Run" that blanks the box restores them. The text format is the same as pyatv's, so credentials made with `atvremote --protocol companion pair` can be pasted in instead.

To un-pair: Apple TV Settings > Remotes and Devices > Remote App and Devices, and remove the entry named `Q-SYS`.

## Good to know

- **Execution limit.** Q-SYS stops any single call into a script after about 200,000 Lua instructions. The pairing and session cryptography needs millions, so the script runs it in small steps from timer ticks. On first start it measures the Core's limit once and remembers it in `media/AppleTV/core.json`.
- **One pairing, one controller.** Two scripts sharing the same credentials knock each other off; pair each one separately.
- **Text entry** needs a system text field in focus on the TV. Apps that draw their own letter grid do not accept it.
- **Icons** come from Apple's public App Store lookup, paced to its rate limit. Apple's own built-in apps mostly have no entry there and keep a text legend.
- **Two default gateways.** A Core with a gateway on both LANs may fail to resolve names; that showed up here as icon lookups timing out.

## If something fails

Press `Debug[1]` (Diagnostics). It checks the Lua crypto against published test vectors, measures the execution limit, runs mDNS discovery, opens the port and tries the stored credentials, then prints one line such as:

```
ENV:ok  LIMIT:199k  DISC:ok:49153  TCP:ok  AUTH:ok
```

Set `LogLevel` to DEBUG for detail, or TRACE to see every message.

## Test status

- The cryptography (SRP-3072, Ed25519, X25519, ChaCha20-Poly1305, SHA-512) matches published RFC vectors and Python's `cryptography` library.
- The whole script passes an end-to-end run against a simulated Apple TV with a 200,000-instruction limit enforced on every call.
- On one real Core and Apple TV (December 2026): pairing, reconnecting after a restart, keys, app launch, Wake, Sleep, power feedback, icons and text entry have all been run. Hold-to-repeat, the media keys during playback and recovery from a dropped session have only been run against the simulator.

## Development

`AppleTV_Companion_TextController.lua` is generated; parts of the arithmetic are machine-written straight-line code. Edit the sources under `dev/src/` and rebuild:

```
cd dev
python3 build.py                 # writes ../AppleTV_Companion_TextController.lua
texlua test/test_crypto.lua ../AppleTV_Companion_TextController.lua native
./test/run_e2e.sh
```

The tests need a Lua 5.3 interpreter with LuaSocket (`texlua` from TeX Live works) and Python 3 with the `cryptography` package. `test/fake_atv.py` is the simulated Apple TV; `test/mock_qsys.lua` stands in for the Q-SYS scripting environment, including its per-call instruction limit.
