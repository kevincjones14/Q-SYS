# WyreStorm NetworkHD Alias Setter for Q-SYS — Text Controller

Sets the alias of WyreStorm NetworkHD encoders and decoders from a Q-SYS design,
through an NHD-CTL-PRO V2. Each row pairs an alias with the endpoint's IP address
(or MAC); one button writes every filled-in row to the CTL and confirms the
result. Built for 12 encoders and 24 decoders (more by raising the control
counts and the matching settings).

- Endpoints found by IP address, or by MAC for a unit that is offline
- Alias rules enforced before sending (illegal characters replaced, change logged)
- Every alias re-read from the CTL after writing, so a silent rejection is caught
- Test button reports the CTL version and lists every endpoint it knows about
- Progress and result in a status field; per-row report in the debug window

Commands sent to the CTL (Telnet, port 23, no login):

```
config get devicejsonstring
config set device alias <TrueName> <Alias>
config get version
```

The CTL only renames by true device name (`NHD-120-TX-<MAC>`), so the script
reads the device list first to map each IP or MAC to its true name.

---

## 1. Controls

Drop a **Text Controller** into the design, paste `NHD_Alias_TextController.lua`
into it, then add these in Properties → Controls. Names are case-sensitive.

| Name | Type | Count | Notes |
|---|---|---|---|
| `encoder alias` | Text | 12 | |
| `encoder IP` | Text | 12 | IPv4 address or MAC, any separator |
| `decoder alias` | Text | 24 | |
| `decoder IP` | Text | 24 | IPv4 address or MAC, any separator |
| `CTL IP` | Text | 1 | NHD-CTL-PRO V2 control-side (LAN C) address |
| `save names` | Button – Trigger | 1 | writes every filled-in row |
| `test connection` | Button – Trigger | 1 | optional |
| `status` | Text | 1 | optional: one-line progress / result |

Row *N* of `encoder alias` pairs with row *N* of `encoder IP`; likewise for
decoders. Rows with either half blank are skipped.

## 2. Setup

1. Enter the CTL's control-side address in `CTL IP`. The Core must reach port 23
   on that network, not the AV network. Leave it blank to use `CTL_IP_DEFAULT`
   from the script.
2. Press `test connection`. The status field should read
   `Connection OK: <ip> (API v2.18, system V1.x.x) - N encoders, M decoders listed in log`
   and the debug window lists every endpoint with its IP, current alias, true
   name and online state. A unit with no IP in that list is offline; use its
   MAC (the end of its true name) in the IP field instead.
3. Fill in alias and IP for each endpoint. The CTL rejects spaces and
   `, ; _ @ * &` and the word `NULL`; the script swaps offending characters for
   `-` and says so in the log. If the WyreStorm Q-SYS plugin or another driver
   is used alongside this, keep its `IN1-…` / `OUT1-…` naming.
4. Press `save names`. The status field walks through connecting, reading,
   writing and verifying, then ends with `Done: N alias(es) confirmed, M failed`.
   Rows already carrying the requested alias are left alone.

## 3. Settings

At the top of the script:

| Setting | Default | Purpose |
|---|---|---|
| `CTL_IP_DEFAULT` | `"192.168.1.100"` | used when `CTL IP` is blank |
| `CTL_PORT` | `23` | NetworkHD API port |
| `CTL_USERNAME` / `CTL_PASSWORD` | `""` | only if the CTL prompts for a Telnet login |
| `CMD_INTERVAL` | `0.3` | seconds between alias commands |
| `QUERY_TIMEOUT` | `15` | seconds to wait for a reply from the CTL |
| `VERIFY` | `true` | re-read the device list after writing |
| `PARSE_BATCH` | `8` | device records parsed per timer tick (see below) |
| `ENCODER_COUNT` / `DECODER_COUNT` | `12` / `24` | must match the control counts |

## 4. Execution limits

Q-SYS aborts any Lua event handler that does too much work in one call
("Max execution limits exceeded"). A large system's device list runs to tens or
hundreds of kilobytes, so the script never handles the whole reply inside one
network event: packets are only counted as they arrive, and once the reply is
complete it is parsed in slices of `PARSE_BATCH` records on a timer, each slice
getting a fresh execution budget. The parser reads each device's own keys after
stripping nested objects, so fields a firmware update adds inside a device
cannot be mistaken for the device's.

## 5. Log lines

All lines are prefixed `[NHD]`.

| Line | Meaning |
|---|---|
| `>> …` | command written to the CTL |
| `<< …` | CTL reply while aliases are being written |
| `device list: N bytes, M record(s)` | reply received and parsed |
| `ENCODERS (n)` / `DECODERS (n)` | endpoint table from `test connection` |
| `<row>: … OK` / `… expected … but CTL reports …` | per-row verification result |
| `<row>: … skipped` / `warning …` | row not applied, or applied to an offline or wrong-type unit |
| `no 'device json string' header seen` / `reply still incomplete` | timeout diagnostics, with what was received |

## Status

Developed against an NHD-CTL-PRO V2 (API v2.18) running system V1.9.9 and
V1.10.13 with NHD-120 endpoints. Reading the device list, setting aliases and
verification were confirmed on site on V1.9.9. The sliced parsing in section 4
was added after a V1.10.13 CTL returned a reply large enough to hit the
execution limit, and had not been confirmed on site when this was committed.
