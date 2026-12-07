--[[
  WyreStorm NetworkHD IR Control (Global Cache database) - Q-SYS Text Controller script
  Sends IR out of NHD-120TX (or other NHD) encoders via an NHD-CTL-PRO.

  ---------------------------------------------------------------------------
  CONTROLS TO CREATE (Text Controller > Controls tab)
  ---------------------------------------------------------------------------
  Name          Type              Count   Notes
  CTLIP         Text              1
  CTLStatus     Indicator/Status  1
  LastResponse  Indicator/Text    1
  EncoderAlias  Text              4       one per encoder
  IRFile        Text              4       paste one Global Cache file into each (unused ones stay empty)
  IRSelect      Text              4       one per encoder, style Combo Box: which IRFile that box uses
  FileStatus    Indicator/Status  4       one per encoder: status of its selected file
  Brand         Indicator/Text    4       one per encoder
  Codeset       Indicator/Text    4       one per encoder
  LastSent      Indicator/Text    4       one per encoder
  Function1     Text              22      cable box 1, style Combo Box
  Trigger1      Button/Trigger    22      cable box 1
  Function2     Text              22      cable box 2
  Trigger2      Button/Trigger    22      cable box 2
  Function3     Text              22      cable box 3
  Trigger3      Button/Trigger    22      cable box 3
  Function4     Text              22      cable box 4
  Trigger4      Button/Trigger    22      cable box 4
  PresetNumber  Text              12      channel numbers, shared by all boxes
  PresetName    Text              12      channel names, shared by all boxes
  Preset1       Button/Trigger    12      channel presets, cable box 1
  Preset2       Button/Trigger    12      cable box 2
  Preset3       Button/Trigger    12      cable box 3
  Preset4       Button/Trigger    12      cable box 4

  The encoder count comes from the EncoderAlias count; each encoder N uses the
  FunctionN / TriggerN / PresetN groups plus EncoderAlias[N], IRSelect[N], FileStatus[N],
  Brand[N], Codeset[N] and LastSent[N].
  Up to 4 sets of IR codes are stored (IRFile 1-4). Each cable box picks its own in
  IRSelect[N], so different box models can be mixed. Add slots by raising the IRFile count.
  Each group can have its own row count (the smaller of FunctionN/TriggerN is used).
  To add a 5th box: set the per-encoder counts (EncoderAlias, IRSelect, FileStatus, Brand,
  Codeset, LastSent) to 5 and add Function5 / Trigger5 / Preset5.
  Preset count = PresetNumber count; add more presets by raising PresetNumber, PresetName
  and every PresetN count together. Preset buttons show the channel name (or number).

  PRESET LOGOS
  Each preset button shows a logo matched from its PresetName. The name is reduced to
  letters/digits in upper case ("TSN 1", "tsn1" -> TSN1) and looked up in this order:
    1. LogoData table (base64 pasted into the script)
    2. a file on the Core in LOGO_FOLDER: TSN1.png / .svg / .jpg
       (uploaded by you, or saved there by an earlier download)
    3. download: the URL in the LogoURLs table, else LOGO_URL_TEMPLATE
  A downloaded image is base64-encoded (Crypto.Base64Encode) and written into the
  button Legend as {DrawChrome, IconData, Legend} - the same mechanism as the Fire TV
  script. It is also saved to LOGO_FOLDER so it loads without internet next time.
  No logo found / download failed -> the button shows the text name.
  Downloading needs the Core to reach the URLs (internet + DNS on the Core).

  ---------------------------------------------------------------------------
  SETUP
  ---------------------------------------------------------------------------
  1. Open the Global Cache IR file in a text editor, copy everything, and paste it
     into an IRFile text box (it loads when the box loses focus / Enter).
     Then choose it in each box's IRSelect combo box (listed by brand and model).
     The pasted data is saved with the design - no file upload to the Core needed.
  2. Enter the NHD-CTL-PRO address in CTLIP.
  3. Enter each EncoderAlias exactly as named in NHD Manager.
  4. Function rows default to the standard 22-button list when codes load;
     change any row as needed (selections are saved with the design).
  5. Enter channel numbers in PresetNumber and names in PresetName. A preset
     press sends the number one DIGIT at a time (plus ENTER if PRESET_SEND_ENTER).

  Command sent:  infrared "<irdata>" <EncoderAlias>\n
]]

-------------------------------------------------------------------------------
-- Settings
-------------------------------------------------------------------------------
local CTL_PORT       = 23
local IR_FORMAT      = "Pronto Hex"   -- "Pronto Hex" or "Global Cache sendir"
local SPLIT_REPEAT   = false          -- false = send all frames once (recommended); true = Pronto once + repeat sections
local COMMAND_GAP    = 0.3            -- seconds between queued commands
local KEEPALIVE_SEC  = 30
local DEBUG          = true           -- log sends / acks / responses to the debug window
local LOG_IR_DATA    = true           -- include the full IR code in TX log lines (long)
local PRESET_DIGIT_GAP   = 0.4               -- seconds between digits of a channel preset
local PRESET_SEND_ENTER  = false             -- true = send PRESET_ENTER_FUNC after the digits
local PRESET_ENTER_FUNC  = "CURSOR ENTER"    -- IR function used as Enter for presets
-- ----- Preset logos ----------------------------------------------------------
local LOGO_FOLDER        = "media/Logos"     -- Core folder for logo files (uploads + download cache)
-- What sits behind the logo:
--   "fill"   logo drawn on a solid LOGO_FILL_COLOR panel that covers the whole button
--   "button" normal button (its own Designer colour) with the logo inset - smaller logo
--   "none"   transparent - whatever is behind the button shows through
local LOGO_BACKGROUND    = "fill"
local LOGO_FILL_COLOR    = "#262626"         -- dark grey; "#000000" for black
local LOGO_FILL_ASPECT   = 3.4               -- your preset button's width / height (e.g. 170 x 50 = 3.4)
local LOGO_FILL_PADDING  = 0.10              -- space around the logo, as a fraction of its size
local LOGO_FILL_RADIUS   = 0.12              -- corner rounding, as a fraction of the panel height (0 = square)
local LOGO_SHOW_LEGEND   = false             -- true = keep the text name on top of the logo
local LOGO_DOWNLOAD      = true              -- master switch for downloading
local LOGO_SAVE_TO_CORE  = true              -- keep a copy of each download in LOGO_FOLDER
local LOGO_PARALLEL      = 3                 -- concurrent downloads
local LOGO_TIMEOUT       = 10                -- seconds per download
local LOGO_MAX_BYTES     = 400000            -- skip anything bigger (keeps UCI payloads sane)

-- Where to download each logo from. Key = normalized preset name (upper case, no spaces).
-- Value = a path inside the tv-logos collection ("canada/tsn-1-ca.png"), tried on each
-- LOGO_BASE_URLS host in turn, or a full "https://..." link to any PNG / JPG / SVG.
-- These logos are drawn for DARK backgrounds - give the preset buttons a dark fill.
local LogoURLs = {
  ["SNP"]   = "canada/sportsnet-pacific-ca.png",   -- compact alternative: canada/sportsnet-snp-ca.png
  ["SNO"]   = "canada/sportsnet-ontario-ca.png",   -- compact alternative: canada/sportsnet-sno-ca.png
  ["SNW"]   = "canada/sportsnet-west-ca.png",      -- compact alternative: canada/sportsnet-snw-ca.png
  ["SNE"]   = "canada/sportsnet-east-ca.png",
  ["SN1"]   = "canada/sportsnet-one-ca.png",
  ["SN360"] = "canada/sportsnet-360-ca.png",
  ["TSN"]   = "canada/tsn-ca.png",
  ["TSN1"]  = "canada/tsn-1-ca.png",
  ["TSN2"]  = "canada/tsn-2-ca.png",
  ["TSN3"]  = "canada/tsn-3-ca.png",
  ["TSN4"]  = "canada/tsn-4-ca.png",
  ["TSN5"]  = "canada/tsn-5-ca.png",
  ["GOLF"]  = "united-states/nbc-golf-channel-us.png",
  ["ESPN"]  = "united-states/espn-us.png",
  ["ESPN1"] = "united-states/espn-us.png",
  ["ESPN2"] = "united-states/espn-2-us.png",
  ["ESPN3"] = "united-states/espn-3-us.png",
  -- ["ESPN4"] = "",   -- no ESPN 4 logo in the collection; e.g. united-states/espn-u-us.png or espnews-us.png
  ["NFL"]   = "united-states/nfl-network-us.png",
  ["NHL"]   = "united-states/nhl-network-us.png",
  ["ABC"]   = "united-states/abc-us.png",            -- white version: united-states/abc-white-us.png
  ["CBS"]   = "united-states/cbs-logo-white-us.png",
  ["NBC"]   = "united-states/nbc-us.png",
  ["CTV"]   = "canada/ctv-ca.png",
  ["CBC"]   = "canada/cbc-ca.png",
  ["GLOBAL"] = "canada/global-ca.png",              -- regional ones exist too, e.g. canada/global-bc-ca.png
}

-- Hosts tried in order for the paths above (%s = the path).
local LOGO_BASE_URLS = {
  "https://tvlogo.org/%s",
  "https://raw.githubusercontent.com/tv-logo/tv-logos/main/countries/%s",
}

-- Optional: used for any name not listed in LogoURLs. %s is replaced by the normalized
-- name, e.g. "https://myserver.example/logos/%s.png" -> .../logos/TSN1.png
local LOGO_URL_TEMPLATE  = ""

-- Optional: logos pasted as base64 (no download/upload needed). Key = normalized name.
-- e.g. ["TSN1"] = "iVBORw0KGgoAAAANSUhEUgAA...",
local LogoData = {
}

local ACK_TIMEOUT    = 2.0            -- seconds to wait for the CTL to echo a command
local LOG_ALL_RX     = false          -- true = also log CTL traffic not related to IR (serial, notify, hex...)

-- Button legends: function name -> label shown on the Trigger button.
-- "DIGIT n" is shown as just the number. Anything not listed shows its function name.
local Legends = {
  ["CURSOR UP"]    = "↑",
  ["CURSOR DOWN"]  = "↓",
  ["CURSOR LEFT"]  = "←",
  ["CURSOR RIGHT"] = "→",
  ["CURSOR ENTER"] = "OK",
  ["CHANNEL UP"]   = "CH ↑",
  ["CHANNEL DOWN"] = "CH ↓",
  ["VOLUME UP"]    = "VOL ↑",
  ["VOLUME DOWN"]  = "VOL ↓",
  ["PAGE UP"]      = "PG ↑",
  ["PAGE DOWN"]    = "PG ↓",
  ["MENU MAIN"]    = "MENU",
  ["POWER TOGGLE"] = "POWER",
  ["POWER ON"]     = "ON",
  ["POWER OFF"]    = "OFF",
  ["PREVIOUS CHANNEL"]  = "LAST",
  ["MUTE TOGGLE"]       = "MUTE",
  ["PLAY PAUSE TOGGLE"] = "PLAY/PAUSE",
  ["MENU DVR"]     = "DVR",
  ["FUNCTION A"]   = "A",
  ["FUNCTION B"]   = "B",
  ["FUNCTION C"]   = "C",
  ["FUNCTION D"]   = "D",
}

-- Default function for each trigger row
local DefaultFunctions = {
  "DIGIT 1", "DIGIT 2", "DIGIT 3", "DIGIT 4", "DIGIT 5", "DIGIT 6", "DIGIT 7", "DIGIT 8", "DIGIT 9", "DIGIT 0",
  "CURSOR UP", "CURSOR DOWN", "CURSOR LEFT", "CURSOR RIGHT", "CURSOR ENTER",
  "GUIDE", "MENU MAIN", "INFO", "EXIT", "POWER TOGGLE", "CHANNEL UP", "CHANNEL DOWN",
}

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------
local rapidjson = require("rapidjson")

local OK, COMPROMISED, FAULT, NOTPRESENT, MISSING, INIT = 0, 1, 2, 3, 4, 5

local function dbg(...)
  if DEBUG then print(os.date("%H:%M:%S") .. " " .. table.concat({ ... }, " ")) end
end
local function log(...) -- always printed (connection / errors)
  print(os.date("%H:%M:%S") .. " " .. table.concat({ ... }, " "))
end
local function trim(s) return (s or ""):match("^%s*(.-)%s*$") end

-- Works whether a control was created with Count = 1 or Count > 1
local function Arr(name)
  local c = Controls[name]
  if c == nil then error("Missing control: " .. name) end
  if type(c) == "table" then return c end
  return { c }
end

local CTLIP        = Controls.CTLIP
local CTLStatus    = Controls.CTLStatus
local LastResponse = Controls.LastResponse
local EncoderAlias = Arr("EncoderAlias")
local IRFile       = Arr("IRFile")
local IRSelect     = Arr("IRSelect")
local FileStatus   = Arr("FileStatus")
local Brand        = Arr("Brand")
local Codeset      = Arr("Codeset")
local LastSent     = Arr("LastSent")
local NumEnc = #EncoderAlias
if #LastSent < NumEnc then
  print(string.format("WARNING: LastSent count is %d but there are %d encoders - set LastSent count to %d",
    #LastSent, NumEnc, NumEnc))
end

-- Channel presets: numbers/names shared, one PresetN trigger group per box
local PresetNumber = Arr("PresetNumber")
local PresetName   = Arr("PresetName")
local NumPresets   = #PresetNumber
if #PresetName < NumPresets then
  print(string.format("WARNING: PresetName count (%d) is less than PresetNumber count (%d)", #PresetName, NumPresets))
end
local Presets = {}
for e = 1, NumEnc do
  Presets[e] = Arr("Preset" .. e)
  if #Presets[e] < NumPresets then
    print(string.format("WARNING: Preset%d count (%d) is less than PresetNumber count (%d)", e, #Presets[e], NumPresets))
  end
end

-- Safe write to a box's LastSent indicator (skips it if that control doesn't exist)
local function SetLastSent(e, txt)
  if LastSent[e] then LastSent[e].String = txt end
end

-- Per cable box groups: Functions[e][i], Triggers[e][i]
local Functions, Triggers, NumTrig = {}, {}, {}
for e = 1, NumEnc do
  Functions[e] = Arr("Function" .. e)
  Triggers[e]  = Arr("Trigger" .. e)
  NumTrig[e] = math.min(#Functions[e], #Triggers[e])
  if #Functions[e] ~= #Triggers[e] then
    print(string.format("WARNING: Function%d count (%d) differs from Trigger%d count (%d); using %d rows",
      e, #Functions[e], e, #Triggers[e], NumTrig[e]))
  end
end

-- Shared IR database: codes[FUNC] = irdata, names = sorted function list
-- Active IR set per cable box (the file picked in that box's IRSelect):
-- BoxIR[e] = { codes[FUNC] = irdata, has[FUNC] = raw entry, names = sorted function list }
local BoxIR = {}
for e = 1, NumEnc do BoxIR[e] = { codes = {}, has = {}, names = {} } end

-- Per-encoder controls: warn once if a Count is too low, and never index a missing one
for _, c in ipairs({ { "IRSelect", IRSelect }, { "FileStatus", FileStatus }, { "Brand", Brand }, { "Codeset", Codeset } }) do
  if #c[2] < NumEnc then
    print(string.format("WARNING: %s count is %d but there are %d encoders - set %s count to %d", c[1], #c[2], NumEnc, c[1], NumEnc))
  end
end
-- A box whose own IRSelect is missing follows IRSelect[1]
local function SelectorFor(e) return IRSelect[e] or IRSelect[1] end
local function SetText(arr, e, txt) if arr[e] then arr[e].String = txt end end
-- One parsed set per IRFile slot: IRSets[n] = { codes, names, brand, model, bad } or { err = "..." } or nil (empty)
local IRSets = {}

-------------------------------------------------------------------------------
-- Global Cache decoding
-------------------------------------------------------------------------------
-- Expands a compressed GC string into {on,off} pairs. Each new pair is given the next
-- letter A..O in order of appearance; a letter later in the string re-uses that pair.
local function DecodeGC(s)
  local tbl, out, buf, num = {}, {}, {}, ""
  local function seen(p)
    for _, q in ipairs(tbl) do if q[1] == p[1] and q[2] == p[2] then return true end end
    return false
  end
  local function flush()
    if num ~= "" then buf[#buf + 1] = tonumber(num); num = "" end
    if #buf == 2 then
      local p = { buf[1], buf[2] }
      buf = {}
      out[#out + 1] = p
      if #tbl < 15 and not seen(p) then tbl[#tbl + 1] = p end
    end
  end
  for ch in s:gmatch(".") do
    if ch:match("%d") then
      num = num .. ch
    elseif ch == "," then
      flush()
    elseif ch:match("[A-O]") then
      flush()
      if #buf ~= 0 then return nil, "letter inside a pair" end
      local p = tbl[ch:byte() - 64]
      if not p then return nil, "undefined pair letter " .. ch end
      out[#out + 1] = p
    elseif not ch:match("%s") then
      return nil, "unexpected character '" .. ch .. "'"
    end
  end
  flush()
  if #buf ~= 0 then return nil, "odd number of timing values" end
  return out
end

local function ToPronto(freq, prs, once)
  local fw = math.floor(1000000 / (freq * 0.241246) + 0.5)
  local t = { "0000", string.format("%04X", fw), string.format("%04X", once), string.format("%04X", #prs - once) }
  for _, p in ipairs(prs) do
    t[#t + 1] = string.format("%04X", p[1])
    t[#t + 1] = string.format("%04X", p[2])
  end
  return table.concat(t, " ")
end

local function ToSendir(freq, prs, offset)
  local t = { "sendir", "1:1", "1", tostring(math.floor(freq)), "1", tostring(offset) }
  for _, p in ipairs(prs) do t[#t + 1] = tostring(p[1]); t[#t + 1] = tostring(p[2]) end
  return table.concat(t, ",")
end

-- entry = { onceDuration, repeatDuration, repeatOffset, "compressed code" }
local function BuildIR(freq, entry)
  local code = entry[4] or entry[#entry]
  if type(code) ~= "string" then return nil, "no code string" end
  local prs, err = DecodeGC(code)
  if not prs then return nil, err end
  if #prs == 0 then return nil, "empty code" end
  local offset = tonumber(entry[3]) or 1
  if offset < 1 or offset > #prs * 2 or offset % 2 == 0 then offset = 1 end
  if IR_FORMAT == "Global Cache sendir" then return ToSendir(freq, prs, offset) end
  local once = #prs
  if SPLIT_REPEAT then
    local o = math.floor((offset - 1) / 2)
    if o > 0 then once = o end
  end
  return ToPronto(freq, prs, once)
end

-------------------------------------------------------------------------------
-- IR data (pasted into the IRFile text box)
-------------------------------------------------------------------------------
local function SetFileStatus(e, val, txt)
  if FileStatus[e] then
    FileStatus[e].Value = val
    FileStatus[e].String = txt
  end
end

local function LegendFor(func)
  if func == "" then return "" end
  local digit = func:upper():match("^DIGIT%s*(%d+)$")
  if digit then return digit end
  return Legends[func:upper()] or func
end

local function UpdateLegends(e)
  for i = 1, NumTrig[e] do
    Triggers[e][i].Legend = LegendFor(trim(Functions[e][i].String))
  end
end

-- Fills one cable box's Function rows from the IR file that box uses
local function ApplyFunctions(e)
  local IR = BoxIR[e]
  for i = 1, NumTrig[e] do
    local c = Functions[e][i]
    c.Choices = IR.names
    local cur = trim(c.String)
    if #IR.names > 0 and (cur == "" or not IR.has[cur]) then
      local def = DefaultFunctions[i]
      c.String = (def and IR.has[def]) and def or ""
    end
  end
  UpdateLegends(e)
end

-- Parses the text pasted into IRFile[n] into IRSets[n]
local function ParseIR(n)
  IRSets[n] = nil
  local text = trim(IRFile[n].String)
  text = text:gsub("^\239\187\191", "") -- strip UTF-8 BOM if pasted
  if text == "" then return end
  -- tolerate stray text copied before/after the JSON object
  local s, f = text:find("{"), nil
  for k = #text, 1, -1 do if text:sub(k, k) == "}" then f = k; break end end
  if s and f and f > s then text = text:sub(s, f) end

  local ok, data = pcall(rapidjson.decode, text)
  if not ok or type(data) ~= "table" or type(data.Functions) ~= "table" then
    IRSets[n] = { err = "Invalid IR data - paste the whole file" }
    print("IRFile " .. n .. ": invalid JSON or no Functions section")
    return
  end

  -- Only the function list is read here. Each code is converted to Pronto / sendir the
  -- first time it is needed (see the __index below) and then cached - converting every
  -- code of every file at startup exceeds the Core's script execution limit.
  local set = { codes = {}, has = {}, names = {}, bad = 0,
                brand = tostring(data.Brand or ""), model = tostring(data.Name or "") }
  local freq = tonumber(data.Freq) or 38000
  for fname, entry in pairs(data.Functions) do
    if type(entry) == "table" and type(entry[4] or entry[#entry]) == "string" then
      set.has[fname] = entry
      set.names[#set.names + 1] = fname
    else
      set.bad = set.bad + 1
    end
  end
  setmetatable(set.codes, { __index = function(t, fname)
    local entry = set.has[fname]
    if not entry then return nil end
    local ir, err = BuildIR(freq, entry)
    if not ir then
      print(string.format("IRFile %d: cannot convert '%s' (%s)", n, tostring(fname), err or "?"))
      ir = false -- remembered, so a bad code is not re-tried on every press
    end
    rawset(t, fname, ir)
    return ir
  end })
  table.sort(set.names)
  IRSets[n] = set
  dbg(string.format("IRFile %d: %s %s, %d codes (%s)", n, set.brand, set.model, #set.names, IR_FORMAT))
end

-- Combo box text for a slot, e.g. "2: Rogers Ignite TV IPTV Receiver"
local function SlotLabel(n)
  local set = IRSets[n]
  if not set then return n .. ": (empty)" end
  if set.err then return n .. ": (invalid data)" end
  local name = trim(set.brand .. " " .. set.model)
  if name == "" then name = "IR file " .. n end
  return n .. ": " .. name
end

-- Slot number chosen in a box's IRSelect (from the leading "n:"), or the first usable slot
local function SelectedSlot(e)
  local n = tonumber(trim(SelectorFor(e).String):match("^(%d+)"))
  if n and n >= 1 and n <= #IRFile and IRSets[n] then return n end -- keeps a selected-but-invalid slot so its fault shows
  for k = 1, #IRFile do
    if IRSets[k] and not IRSets[k].err then return k end
  end
  return (n and n >= 1 and n <= #IRFile) and n or 1
end

local lastUsing = {} -- e -> last logged selection (keeps the log quiet)

-- Rebuilds one box's combo box list and makes its selected file active for that box
local function ApplyIRSelection(e)
  local sel = SelectorFor(e)
  local choices = {}
  for n = 1, #IRFile do
    if IRSets[n] then choices[#choices + 1] = SlotLabel(n) end -- empty slots are left off the list
  end
  sel.Choices = choices

  local n = SelectedSlot(e)
  local set = IRSets[n]
  sel.String = set and SlotLabel(n) or ""

  local IR = BoxIR[e]
  if set and not set.err then
    IR.codes, IR.has, IR.names = set.codes, set.has, set.names
    SetText(Brand, e, set.brand); SetText(Codeset, e, set.model)
  else
    IR.codes, IR.has, IR.names = {}, {}, {}
    SetText(Brand, e, ""); SetText(Codeset, e, "")
  end
  ApplyFunctions(e)

  if not set then
    SetFileStatus(e, MISSING, "Paste an IR file into IRFile 1-" .. #IRFile)
  elseif set.err then
    SetFileStatus(e, FAULT, "IRFile " .. n .. ": " .. set.err)
  elseif #set.names == 0 then
    SetFileStatus(e, FAULT, "IRFile " .. n .. ": no usable codes")
  elseif set.bad > 0 then
    SetFileStatus(e, COMPROMISED, string.format("IRFile %d: %d codes, %d unreadable entries", n, #set.names, set.bad))
  else
    SetFileStatus(e, OK, string.format("IRFile %d: %d codes loaded", n, #set.names))
  end
  if set and not set.err then
    local using = string.format("IRFile %d: %s %s, %d codes (%s)", n, set.brand, set.model, #set.names, IR_FORMAT)
    if lastUsing[e] ~= using then
      lastUsing[e] = using
      log(string.format("[IR]      Box %d using %s", e, using))
    end
  else
    lastUsing[e] = nil
  end
end

local function ApplyAllIRSelections()
  for e = 1, NumEnc do ApplyIRSelection(e) end
end

local function LoadAllIR()
  for n = 1, #IRFile do ParseIR(n) end
  ApplyAllIRSelections()
end


-------------------------------------------------------------------------------
-- Socket / queue
-------------------------------------------------------------------------------
local sock = TcpSocket.New()
sock.ReadTimeout = KEEPALIVE_SEC * 3
sock.WriteTimeout = 0
sock.ReconnectTimeout = 5

local queue, busy, rxbuf = {}, false, ""
-- queue items: { cmd = "...", info = { e, func, alias } or nil }
-- awaiting:    IR commands written to the CTL and waiting for their echo (oldest first)
local awaiting = {}

local function Desc(info)
  return string.format("Box %d '%s' -> %s", info.e, info.func, info.alias)
end

local function SetStatus(val, txt)
  CTLStatus.Value = val
  CTLStatus.String = txt
end

-- Timers are GLOBAL on purpose: a local Timer can be garbage-collected once the
-- main chunk finishes and silently stop firing.
NHDIR_QueueTimer = Timer.New()
local queueTimer = NHDIR_QueueTimer
local function ProcessQueue()
  queueTimer:Stop()
  if #queue == 0 then busy = false; return end
  busy = true
  local item = table.remove(queue, 1)
  if sock.IsConnected then
    local shown = item.cmd:gsub("\n", "")
    if item.info then
      if not LOG_IR_DATA then shown = string.format('infrared "<%d chars>" %s', #item.info.ir, item.info.alias) end
      item.info.txTime = Timer.Now()
      table.insert(awaiting, item.info)
      dbg("[TX]      " .. Desc(item.info) .. " | " .. shown)
    else
      dbg("[TX]      " .. shown)
    end
    sock:Write(item.cmd)
  elseif item.info then
    log("[DROPPED] " .. Desc(item.info) .. " - disconnected before send")
  end
  queueTimer:Start(item.gap or COMMAND_GAP)
end
queueTimer.EventHandler = ProcessQueue

local function Send(cmd, info, gap)
  if not sock.IsConnected then
    LastResponse.String = "Not connected - command dropped"
    if info then log("[DROPPED] " .. Desc(info) .. " - CTL not connected") end
    return false
  end
  table.insert(queue, { cmd = cmd, info = info, gap = gap })
  if not busy then ProcessQueue() end
  return true
end

-- CTL traffic that isn't about our IR commands: other systems' serial/CEC commands,
-- device notifications and their hex payload lines, "xxx command received:" banners.
local function IsNoise(line)
  local l = line:lower()
  if l:match("^notify%s") then return true end
  if l:match("^serial%s") then return true end
  if l:match("^cec%s") then return true end
  if l:match("^%a+ command received:?$") then return true end
  if l:match("^%x%x[%x%s]*$") then return true end -- hex dump lines, e.g. "45 52 52 0A 0D"
  return false
end

local function HandleLine(line)
  line = trim(line)
  if line == "" then return end
  if IsNoise(line) then
    if LOG_ALL_RX then dbg("[RX-other] " .. line) end
    return
  end
  local alias = line:match('^infrared%s+".-"%s+(%S+)')
  local l = line:lower()
  if alias then
    local match
    for k, info in ipairs(awaiting) do
      if info.alias:lower() == alias:lower() then match = table.remove(awaiting, k); break end
    end
    if match then
      local ms = math.floor((Timer.Now() - match.txTime) * 1000 + 0.5)
      dbg(string.format("[ACK]     %s confirmed by CTL (%d ms)", Desc(match), ms))
      SetLastSent(match.e, match.func .. " (ack)")
    else
      -- the CTL sends a second echo a few seconds after the first; nothing to do
      if LOG_ALL_RX then dbg("[RX-other] repeat infrared echo for " .. alias) end
    end
    LastResponse.String = "IR acknowledged: " .. alias
    SetStatus(OK, "Connected")
  elseif l:match("unknown command") or l:match("error") or l:match("fail") or l:match("not exist") or l:match("invalid") then
    local match = table.remove(awaiting, 1)
    if match then
      log(string.format("[REJECTED] %s | CTL replied: %s", Desc(match), line))
      SetLastSent(match.e, match.func .. " (rejected)")
      LastResponse.String = line
      SetStatus(COMPROMISED, "Connected - last command rejected")
    else
      -- error while none of our IR commands were outstanding: probably another client's
      dbg("[RX]      " .. line .. " (not ours)")
    end
  else
    dbg("[RX]      " .. line)
  end
end

-- Strips Telnet IAC negotiation (refuses all options)
local function HandleTelnet(data)
  local out, i, n = {}, 1, #data
  while i <= n do
    local b = data:byte(i)
    if b == 255 and i + 1 <= n then
      local cmd = data:byte(i + 1)
      if cmd >= 251 and cmd <= 254 and i + 2 <= n then
        local opt = data:byte(i + 2)
        if cmd == 253 then sock:Write(string.char(255, 252, opt))     -- DO   -> WONT
        elseif cmd == 251 then sock:Write(string.char(255, 254, opt)) -- WILL -> DONT
        end
        i = i + 3
      else
        i = i + 2
      end
    else
      out[#out + 1] = string.char(b)
      i = i + 1
    end
  end
  return table.concat(out)
end

local function ReadData()
  local data = sock:Read(sock.BufferLength)
  if not data then return end
  rxbuf = rxbuf .. HandleTelnet(data)
  while true do
    local s, f = rxbuf:find("[\r\n]+")
    if not s then break end
    HandleLine(rxbuf:sub(1, s - 1))
    rxbuf = rxbuf:sub(f + 1)
  end
  if #rxbuf > 4096 then rxbuf = "" end
end

-- Flags IR commands the CTL never echoed
NHDIR_AckTimer = Timer.New()
local ackTimer = NHDIR_AckTimer
ackTimer.EventHandler = function()
  local now = Timer.Now()
  for k = #awaiting, 1, -1 do
    local info = awaiting[k]
    if now - info.txTime > ACK_TIMEOUT then
      table.remove(awaiting, k)
      log(string.format("[NO ACK]  %s - no echo from CTL within %.1f s", Desc(info), ACK_TIMEOUT))
      SetLastSent(info.e, info.func .. " (no ack)")
    end
  end
end
ackTimer:Start(0.5)

NHDIR_KeepAliveTimer = Timer.New()
local keepAlive = NHDIR_KeepAliveTimer
keepAlive.EventHandler = function()
  if sock.IsConnected and not busy then Send("config get version\n") end
end

sock.EventHandler = function(s, evt, err)
  if evt == TcpSocket.Events.Connected then
    log("[CONN]    Connected to " .. trim(CTLIP.String) .. ":" .. CTL_PORT)
    SetStatus(OK, "Connected")
    rxbuf = ""
    keepAlive:Start(KEEPALIVE_SEC)
  elseif evt == TcpSocket.Events.Reconnect then
    SetStatus(INIT, "Reconnecting...")
    log("[CONN]    Reconnecting...")
  elseif evt == TcpSocket.Events.Data then
    ReadData()
  elseif evt == TcpSocket.Events.Closed then
    SetStatus(FAULT, "Connection closed")
    log("[CONN]    Connection closed")
    keepAlive:Stop()
  elseif evt == TcpSocket.Events.Error then
    SetStatus(FAULT, "Error: " .. tostring(err))
    log("[CONN]    Socket error: " .. tostring(err))
    keepAlive:Stop()
  elseif evt == TcpSocket.Events.Timeout then
    SetStatus(FAULT, "Timeout - no response")
    log("[CONN]    Timeout - no data from CTL")
    keepAlive:Stop()
  end
end

local function Connect()
  queue, busy, awaiting = {}, false, {}
  queueTimer:Stop()
  keepAlive:Stop()
  if sock.IsConnected then sock:Disconnect() end
  local ip = trim(CTLIP.String)
  if ip == "" then SetStatus(MISSING, "Enter CTL IP"); return end
  SetStatus(INIT, "Connecting to " .. ip)
  log("[CONN]    Connecting to " .. ip .. ":" .. CTL_PORT)
  sock:Connect(ip, CTL_PORT)
end

-------------------------------------------------------------------------------
-- IR send
-------------------------------------------------------------------------------
-- Queues one IR function to box e. Returns true if queued.
local function SendFunc(e, func, gap, quiet)
  local alias = trim(EncoderAlias[e].String)
  if alias == "" then SetLastSent(e, "No encoder alias"); log("[SKIP]    Box " .. e .. ": no EncoderAlias"); return false end
  local IR = BoxIR[e]
  local ir = IR.codes[func]
  if not ir then
    local why = IR.has[func] and "could not be converted" or "not in IR file"
    SetLastSent(e, func .. " " .. why); log("[SKIP]    Box " .. e .. ": '" .. func .. "' " .. why)
    return false
  end
  local info = { e = e, func = func, alias = alias, ir = ir }
  if Send(string.format('infrared "%s" %s\n', ir, alias), info, gap) then
    if not quiet then SetLastSent(e, func .. " (sent)") end
    return true
  end
  return false
end

local function SendIR(e, i)
  local func = trim(Functions[e][i].String)
  dbg(string.format("[PRESS]   Box %d Trigger %d ('%s')", e, i, func))
  if func == "" then SetLastSent(e, "No function on row " .. i); log("[SKIP]    Box " .. e .. ": no function on row " .. i); return end
  SendFunc(e, func)
end

-------------------------------------------------------------------------------
-- Channel presets
-------------------------------------------------------------------------------
local function PresetLabel(p)
  local name = trim(PresetName[p] and PresetName[p].String)
  if name ~= "" then return name end
  return trim(PresetNumber[p].String)
end

-- "TSN 1" / "tsn-1" -> "TSN1"
local function LogoKey(name)
  return (trim(name):upper():gsub("[^%w]", ""))
end

local logoCache   = {}   -- key -> { b64 = "...", src = "..." }
local logoFailed  = {}   -- key -> true after a failed download (retried when the name is re-entered)
local logoPending = {}   -- key -> true while queued / downloading
local logoQueue, logoActive = {}, 0
local logoNetWarned, logoSaveWarned = false, false
local logoShown   = {}   -- preset index -> last logged state (keeps the log quiet)

-- "png" / "jpg" / "svg" from the first bytes, or nil if it isn't an image we can use
-- Width, height of a PNG (from its header), or nil
local function PngSize(data)
  if #data < 24 or data:sub(1, 8) ~= "\137PNG\r\n\26\n" then return nil end
  local function u32(i)
    local a, b, c, d = data:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  local w, h = u32(17), u32(21)
  if w > 0 and h > 0 then return w, h end
  return nil
end

-- Builds the cache entry for an image: { b64 = IconData, chrome = DrawChrome, src = ... }
-- "fill" wraps a PNG in an SVG that has a solid panel behind it, sized to the button's shape.
local function MakeLogo(data, src)
  local logo = { b64 = Crypto.Base64Encode(data), chrome = (LOGO_BACKGROUND ~= "none"), src = src }
  if LOGO_BACKGROUND == "fill" then
    local w, h = PngSize(data)
    if w then
      local pad = 1 + 2 * LOGO_FILL_PADDING
      local cw, ch = w * pad, h * pad                       -- panel around the logo...
      if cw / ch > LOGO_FILL_ASPECT then ch = cw / LOGO_FILL_ASPECT else cw = ch * LOGO_FILL_ASPECT end -- ...stretched to the button shape
      local svg = string.format(
        '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 %d %d">' ..
        '<rect width="%d" height="%d" rx="%d" fill="%s"/>' ..
        '<image x="%d" y="%d" width="%d" height="%d" xlink:href="data:image/png;base64,',
        math.floor(cw + 0.5), math.floor(ch + 0.5), math.floor(cw + 0.5), math.floor(ch + 0.5),
        math.floor(ch * LOGO_FILL_RADIUS + 0.5), LOGO_FILL_COLOR,
        math.floor((cw - w) / 2 + 0.5), math.floor((ch - h) / 2 + 0.5), w, h)
      logo.b64 = Crypto.Base64Encode(svg .. logo.b64 .. '"/></svg>')
      logo.chrome = false
    end
    -- JPG / SVG logos can't be wrapped this way: they fall back to "button"
  end
  return logo
end

local function ImageType(data)
  if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
  if data:sub(1, 2) == "\255\216" then return "jpg" end
  if data:sub(1, 600):lower():find("<svg", 1, true) then return "svg" end
  return nil
end

-- Candidate download URLs for a name, in the order to try them (nil if none)
local function LogoUrls(key)
  local list = {}
  local v = LogoURLs[key]
  if type(v) == "string" and trim(v) ~= "" then
    v = trim(v)
    if v:match("^https?://") then
      list[#list + 1] = v
    else
      for _, base in ipairs(LOGO_BASE_URLS) do list[#list + 1] = (base:gsub("%%s", function() return v end)) end
    end
  elseif LOGO_URL_TEMPLATE ~= "" then
    list[#list + 1] = (LOGO_URL_TEMPLATE:gsub("%%s", key))
  end
  if #list == 0 then return nil end
  return list
end

-- Sources that need no network: memory, LogoData, files in LOGO_FOLDER
local function LocalLogo(key)
  if key == "" then return nil end
  if logoCache[key] then return logoCache[key] end
  if LogoData[key] and LogoData[key] ~= "" then
    logoCache[key] = { b64 = LogoData[key], chrome = (LOGO_BACKGROUND ~= "none"), src = "LogoData" }
    return logoCache[key]
  end
  for _, base in ipairs({ key, key:lower() }) do
    for _, ext in ipairs({ "png", "svg", "jpg", "PNG", "SVG", "JPG" }) do
      local path = LOGO_FOLDER .. "/" .. base .. "." .. ext
      local f = io.open(path, "rb")
      if f then
        local data = f:read("*a")
        f:close()
        if data and #data > 0 then
          logoCache[key] = MakeLogo(data, path)
          return logoCache[key]
        end
      end
    end
  end
  return nil
end

local function SaveLogoFile(key, ext, data)
  if not LOGO_SAVE_TO_CORE then return end
  local path = LOGO_FOLDER .. "/" .. key .. "." .. ext
  local ok, err = pcall(function()
    if dir and dir.get and dir.get(LOGO_FOLDER) == nil then dir.create(LOGO_FOLDER) end
    local f = assert(io.open(path, "wb"))
    f:write(data)
    f:close()
  end)
  if ok then
    dbg("[LOGO]    saved " .. path)
  elseif not logoSaveWarned then
    logoSaveWarned = true
    log("[LOGO]    cannot save " .. path .. " (" .. tostring(err) .. ") - create the folder in Core Manager > Files, or set LOGO_SAVE_TO_CORE = false")
  end
end

-- Button face: image if we have one, else the text label (same mechanism as the Fire TV script)
local function ApplyPresetFace(btn, logo, label)
  if logo then
    btn.Legend = rapidjson.encode({ DrawChrome = logo.chrome, IconData = logo.b64, Legend = LOGO_SHOW_LEGEND and label or "" })
  else
    btn.Legend = label
  end
end

local function RefreshPresetFace(p)
  local label = PresetLabel(p)
  local name = trim(PresetName[p] and PresetName[p].String)
  local key = LogoKey(name)
  local logo = LocalLogo(key)
  for e = 1, NumEnc do
    if Presets[e][p] then ApplyPresetFace(Presets[e][p], logo, label) end
  end
  -- log once per change
  local state = key .. "|" .. (logo and logo.src or (logoPending[key] and "pending" or (logoFailed[key] and "failed" or "none")))
  if name ~= "" and logoShown[p] ~= state then
    logoShown[p] = state
    if logo then dbg(string.format("[LOGO]    Preset %d '%s' -> %s", p, name, logo.src))
    elseif logoPending[key] then dbg(string.format("[LOGO]    Preset %d '%s' -> downloading", p, name))
    elseif not LogoUrls(key) then dbg(string.format("[LOGO]    Preset %d '%s' -> no logo (no %s.png in %s and no URL for %s)", p, name, key, LOGO_FOLDER, key)) end
  end
  return key, logo
end

local PumpLogoQueue -- forward declaration
local DownloadLogo

DownloadLogo = function(key, attempt)
  attempt = attempt or 1
  local urls = LogoUrls(key) or {}
  local url = urls[attempt]
  if not url then logoPending[key] = nil; logoFailed[key] = true; return end
  logoActive = logoActive + 1
  local t0 = Timer.Now()
  dbg("[LOGO]    GET " .. url .. " (" .. key .. ")")
  HttpClient.Download {
    Url = url, Timeout = LOGO_TIMEOUT,
    EventHandler = function(_, code, data, err)
      logoActive = logoActive - 1
      local ms = math.floor((Timer.Now() - t0) * 1000)
      local kind = (type(data) == "string" and #data > 0) and ImageType(data) or nil
      local problem
      if err or code ~= 200 or type(data) ~= "string" or #data == 0 then
        problem = string.format("HTTP %s / %s after %d ms", tostring(code), tostring(err), ms)
        if not logoNetWarned and (err or code == 0 or code == nil) then
          logoNetWarned = true
          log("[LOGO]    downloads are failing at the network level - does the Core have internet access and DNS?")
        end
      elseif #data > LOGO_MAX_BYTES then
        problem = string.format("%d bytes is over LOGO_MAX_BYTES (%d)", #data, LOGO_MAX_BYTES)
      elseif not kind then
        problem = "not a PNG/JPG/SVG image (got a web page?)"
      end

      if problem and urls[attempt + 1] then
        dbg(string.format("[LOGO]    %s: %s - %s, trying next source", key, url, problem))
        DownloadLogo(key, attempt + 1)
        return
      end

      logoPending[key] = nil
      if problem then
        logoFailed[key] = true
        log(string.format("[LOGO]    %s download failed: %s - %s", key, problem, url))
      else
        logoCache[key] = MakeLogo(data, "download")
        log(string.format("[LOGO]    %s downloaded, %d bytes %s in %d ms", key, #data, kind, ms))
        SaveLogoFile(key, kind, data)
      end
      -- redraw every preset that uses this name
      for p = 1, NumPresets do
        if LogoKey(PresetName[p] and PresetName[p].String or "") == key then RefreshPresetFace(p) end
      end
      PumpLogoQueue()
    end,
  }
end

PumpLogoQueue = function()
  while logoActive < LOGO_PARALLEL and #logoQueue > 0 do
    local key = table.remove(logoQueue, 1)
    if logoCache[key] or logoFailed[key] then logoPending[key] = nil else DownloadLogo(key) end
  end
end

local function UpdatePresetLegends()
  for p = 1, NumPresets do
    local key, logo = RefreshPresetFace(p)
    if LOGO_DOWNLOAD and key ~= "" and not logo and not logoPending[key] and not logoFailed[key] and LogoUrls(key) then
      logoPending[key] = true
      logoQueue[#logoQueue + 1] = key
      RefreshPresetFace(p) -- logs "downloading"
    end
  end
  PumpLogoQueue()
end

local function SendPreset(e, p)
  local number = trim(PresetNumber[p].String)
  local label = PresetLabel(p)
  dbg(string.format("[PRESET]  Box %d Preset %d ('%s') -> channel %s", e, p, label, number))
  if number == "" then SetLastSent(e, "Preset " .. p .. " empty"); log("[SKIP]    Box " .. e .. ": preset " .. p .. " has no channel number"); return end
  local digits = number:gsub("%D", "")
  if digits ~= number then log(string.format("[PRESET]  Preset %d: ignoring non-digit characters in '%s'", p, number)) end
  if digits == "" then SetLastSent(e, "Preset " .. p .. " invalid"); return end
  local IR = BoxIR[e]
  -- make sure every digit (and Enter) exists before sending anything
  for d in digits:gmatch("%d") do
    if not IR.has["DIGIT " .. d] then
      SetLastSent(e, "DIGIT " .. d .. " not in file"); log("[SKIP]    Box " .. e .. ": 'DIGIT " .. d .. "' not in IR data"); return
    end
  end
  if PRESET_SEND_ENTER and not IR.has[PRESET_ENTER_FUNC] then
    SetLastSent(e, PRESET_ENTER_FUNC .. " not in file"); log("[SKIP]    Box " .. e .. ": '" .. PRESET_ENTER_FUNC .. "' not in IR data"); return
  end
  for d in digits:gmatch("%d") do
    if not SendFunc(e, "DIGIT " .. d, PRESET_DIGIT_GAP, true) then return end
  end
  if PRESET_SEND_ENTER then SendFunc(e, PRESET_ENTER_FUNC, PRESET_DIGIT_GAP, true) end
  local txt = "Ch " .. digits
  if label ~= number then txt = txt .. " " .. label end
  SetLastSent(e, txt .. " (sent)")
end

-------------------------------------------------------------------------------
-- Event handlers & init
-------------------------------------------------------------------------------
CTLIP.EventHandler = Connect

for n = 1, #IRFile do
  IRFile[n].EventHandler = function() ParseIR(n); ApplyAllIRSelections() end
end
for k = 1, #IRSelect do
  IRSelect[k].EventHandler = function()
    for e = 1, NumEnc do
      if SelectorFor(e) == IRSelect[k] then ApplyIRSelection(e) end
    end
  end
end

for e = 1, NumEnc do
  EncoderAlias[e].EventHandler = function(c) c.String = trim(c.String) end
  for i = 1, NumTrig[e] do
    Functions[e][i].EventHandler = function() UpdateLegends(e) end
    Triggers[e][i].EventHandler = function() SendIR(e, i) end
  end
end

for p = 1, NumPresets do
  PresetNumber[p].EventHandler = function(c) c.String = trim(c.String); UpdatePresetLegends() end
  if PresetName[p] then
    PresetName[p].EventHandler = function(c)
      logoFailed[LogoKey(c.String)] = nil -- re-entering a name retries its download
      UpdatePresetLegends()
    end
  end
  for e = 1, NumEnc do
    if Presets[e][p] then Presets[e][p].EventHandler = function() SendPreset(e, p) end end
  end
end

LastResponse.String = ""
UpdatePresetLegends()
for e = 1, NumEnc do print(string.format("NHD IR: cable box %d -> %d triggers", e, NumTrig[e])) end
LoadAllIR()
Connect()
