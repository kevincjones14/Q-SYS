# WyreStorm NetworkHD IR Control for Q-SYS — Text Controller

Sends IR commands to cable boxes from the IR port of WyreStorm NetworkHD encoders
(NHD-120TX and similar) through an NHD-CTL-PRO. IR codes come from Global Caché
database files, pasted straight into the design. One script drives up to four
cable boxes (more by raising the control counts).

- 22 function buttons per box, each assignable from the loaded IR file
- 12 shared channel presets (number + name) with a preset button per box
- Channel logos on the preset buttons, downloaded and cached on the Core
- Up to four IR files stored; each box picks its own
- Send / acknowledge logging in the debug window

Command sent to the CTL (Telnet, port 23, no login):

```
infrared "<Pronto hex or sendir string>" <EncoderAlias>
```

---

## 1. Controls

Drop a **Text Controller** into the design, paste `NHD_IR_TextController.lua` into
it, then add these in Properties → Controls. Names are case-sensitive.

| Name | Type | Count | Notes |
|---|---|---|---|
| `CTLIP` | Text | 1 | NHD-CTL-PRO address |
| `CTLStatus` | Indicator – Status | 1 | |
| `LastResponse` | Indicator – Text | 1 | |
| `EncoderAlias` | Text | 4 | one per box, exactly as named in NHD Manager |
| `IRFile` | Text | 4 | paste one Global Caché file into each |
| `IRSelect` | Text (Combo Box) | 4 | one per box: which `IRFile` it uses |
| `FileStatus` | Indicator – Status | 4 | one per box |
| `Brand` | Indicator – Text | 4 | one per box |
| `Codeset` | Indicator – Text | 4 | one per box |
| `LastSent` | Indicator – Text | 4 | one per box |
| `Function1` … `Function4` | Text (Combo Box) | 22 each | function for each button row |
| `Trigger1` … `Trigger4` | Button – Trigger | 22 each | sends the row's function |
| `PresetNumber` | Text | 12 | channel numbers, shared by all boxes |
| `PresetName` | Text | 12 | channel names, shared by all boxes |
| `Preset1` … `Preset4` | Button – Trigger | 12 each | channel presets per box |

Box *N* uses `EncoderAlias[N]`, `IRSelect[N]`, `FunctionN`, `TriggerN` and `PresetN`.
The number of boxes comes from the `EncoderAlias` count; to add a fifth, raise the
per-box counts to 5 and add `Function5`, `Trigger5` and `Preset5`.

## 2. Setup

1. Open a Global Caché IR file in a text editor, copy all of it, and paste it into
   an `IRFile` box. It is saved with the design; nothing is uploaded to the Core.
2. Enter the CTL address in `CTLIP`.
3. For each box, enter its `EncoderAlias` and choose its file in `IRSelect`.
4. Function rows fill with a default 22-button list (digits, cursor, guide, menu,
   info, exit, power, channel up/down). Change any row from its combo box.
5. Enter channel numbers and names in `PresetNumber` / `PresetName`. A preset
   press sends the number one digit at a time.

## 3. Settings

At the top of the script:

| Setting | Default | Purpose |
|---|---|---|
| `IR_FORMAT` | `"Pronto Hex"` | switch to `"Global Cache sendir"` if the encoder firmware expects it |
| `SPLIT_REPEAT` | `false` | send press + repeat frames once, or as Pronto once/repeat sections |
| `COMMAND_GAP` | `0.3` | seconds between queued commands |
| `PRESET_DIGIT_GAP` | `0.4` | seconds between digits of a preset |
| `PRESET_SEND_ENTER` | `false` | send Enter after the digits |
| `DEBUG` / `LOG_IR_DATA` / `LOG_ALL_RX` | `true` / `true` / `false` | log detail |
| `LOGO_BACKGROUND` | `"fill"` | `"fill"`, `"button"` or `"none"` behind each logo |
| `LOGO_FILL_COLOR` / `LOGO_FILL_ASPECT` | `"#262626"` / `3.4` | panel colour and button width ÷ height |

## 4. Channel logos

Each preset button shows a logo matched from its `PresetName` (case, spaces and
punctuation ignored: "TSN 1" → `TSN1`). Lookup order:

1. `LogoData` table in the script (base64)
2. a file in `media/Logos` on the Core (`TSN1.png`, …)
3. download from the `LogoURLs` table, then cached to `media/Logos`

`LogoURLs` is pre-filled for SNP, SNO, SNW, TSN1–5, GOLF, ESPN1–3, NFL, NHL, ABC,
CBS, NBC, CTV, CBC and GLOBAL, pointing at the
[tv-logos](https://github.com/tv-logo/tv-logos) collection. Downloading needs
internet and DNS on the Core. The logos are trademarks of their networks and are
hosted by a third party; confirm you are entitled to use them before deploying.

## 5. Log lines

| Tag | Meaning |
|---|---|
| `[PRESS]` / `[PRESET]` | a button was pressed |
| `[TX]` | command written to the CTL |
| `[ACK]` | CTL echoed the command (it accepted it; this does not prove the box reacted) |
| `[REJECTED]` / `[NO ACK]` / `[DROPPED]` / `[SKIP]` | command refused, unanswered, sent while offline, or not sendable |
| `[CONN]` | connection state |
| `[LOGO]` / `[IR]` | logo and IR file loading |

## Status

Developed against an NHD-CTL-PRO (API v2.18) with Motorola DCX3200 and Telus IPTV
code sets. Sending, acknowledgement, presets and logo download were confirmed on
site during development. The most recent changes (per-box `IRSelect`, converting
codes on first use, solid logo background) had not been confirmed on site when
this was committed.
