-- SessionStats: time, XP, gold and loot since login, with pause, reset and close buttons.
-- Counts restart on each new login. A /reload keeps them.
-- While paused the clock stops and XP, gold or loot gained isn't counted, so the
-- per-hour rates only cover active time.
-- Loot value is what the items you pick up sell for at a vendor. Selling those items
-- later doesn't add to Gold as well, so nothing counts twice.

local ADDON = ...
local f = CreateFrame("Frame", "SessionStatsFrame", UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)

local db            -- SessionStatsDB (per character)
local lastXP, lastMax, lastLevel, lastMoney
local VENDOR_GRACE = 5  -- seconds after closing a vendor in which a sale can still come through
local vendorOpen, vendorClosedAt = false, nil
local inBags = {}   -- while selling: how many of each looted item you carried at the last look
local asked = {}    -- items whose vendor price has been asked for

local ItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local ItemCount = (C_Item and C_Item.GetItemCount) or GetItemCount

-- Helpers -------------------------------------------------------------------

local function FormatTime(sec)
  sec = math.max(0, math.floor(sec))
  return string.format("%d:%02d:%02d", math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60)
end

local function FormatMoney(copper)
  copper = math.max(0, math.floor(copper or 0))
  local g = math.floor(copper / 10000)
  local s = math.floor(copper / 100) % 100
  local c = copper % 100
  if g > 0 then
    return string.format("%d|cffffd700g|r %d|cffc7c7cfs|r %d|cffeda55fc|r", g, s, c)
  elseif s > 0 then
    return string.format("%d|cffc7c7cfs|r %d|cffeda55fc|r", s, c)
  end
  return string.format("%d|cffeda55fc|r", c)
end

local function FormatNumber(n)
  local s = tostring(math.floor(n))
  local out
  repeat
    s, out = s:gsub("^(%d+)(%d%d%d)", "%1,%2")
  until out == 0
  return s
end

-- Active seconds: time since start, minus every paused stretch.
local function Elapsed()
  local now = db.pausedAt or time()
  return now - (db.start or now) - (db.pausedTotal or 0)
end

local function PerHour(amount)
  local e = Elapsed()
  if e < 60 then return 0 end
  return amount * 3600 / e
end

-- Loot ----------------------------------------------------------------------
-- db.loot[itemID] = { got = how many you picked up, left = how many of those you haven't sold,
--                     price = what one sells for at a vendor }

-- A chat line like "You receive loot: %sx%d." as a pattern that captures the item link and count.
local function LootPattern(text)
  local p = text:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
  p = p:gsub("%%%%s", "(.+)"):gsub("%%%%d", "(%%d+)")
  return "^" .. p .. "$"
end
local LOOT_MANY = LootPattern(LOOT_ITEM_SELF_MULTIPLE or "You receive loot: %sx%d.")
local LOOT_ONE = LootPattern(LOOT_ITEM_SELF or "You receive loot: %s.")

-- What one of an item sells for at a vendor, or nil until the game has the item.
local function SellPrice(itemID)
  if not ItemInfo then return 0 end
  local name, _, _, _, _, _, _, _, _, _, price = ItemInfo(itemID)
  if name then return price or 0 end
  if not asked[itemID] and C_Item and C_Item.RequestLoadItemDataByID then
    asked[itemID] = true
    C_Item.RequestLoadItemDataByID(itemID)
  end
  return nil
end

-- What everything you picked up this session sells for at a vendor.
local function LootValue()
  local total = 0
  for itemID, e in pairs(db.loot) do
    e.price = e.price or SellPrice(itemID)
    if e.price == 0 then
      db.loot[itemID] = nil  -- can't be sold
    else
      total = total + e.got * (e.price or 0)
    end
  end
  return total
end

-- "You receive loot: ..." is an item you picked up. Other players' loot, quest rewards and
-- things you buy are worded differently, so they don't count.
local function OnLoot(msg)
  if db.pausedAt or type(msg) ~= "string" then return end
  local link, count = msg:match(LOOT_MANY)
  if not link then link = msg:match(LOOT_ONE) end
  local itemID = link and tonumber(link:match("item:(%d+)"))
  if not itemID then return end
  count = tonumber(count) or 1
  local e = db.loot[itemID] or { got = 0, left = 0 }
  e.price = e.price or SellPrice(itemID)
  if e.price == 0 then return end  -- can't be sold to a vendor
  e.got, e.left = e.got + count, e.left + count
  db.loot[itemID] = e
end

-- True while a vendor is open, and for a few seconds after, since the game takes a moment to
-- take a sold item out of your bags.
local function Selling()
  return vendorOpen or (vendorClosedAt ~= nil and GetTime() - vendorClosedAt < VENDOR_GRACE)
end

-- While selling, a looted item that leaves your bags has been sold. Its money comes in as gold,
-- but it's already in Loot value, so that much comes off Gold again. Items you had before the
-- session aren't in Loot value, so selling them still counts as gold. While paused, neither counts.
local function CheckSold()
  if not (db and ItemCount and Selling()) then return end
  for itemID, e in pairs(db.loot) do
    if e.left > 0 then
      local now = ItemCount(itemID) or 0
      local before = inBags[itemID]
      if before and now < before then
        local sold = math.min(before - now, e.left)
        e.left = e.left - sold
        if not db.pausedAt then db.gold = db.gold - sold * (e.price or SellPrice(itemID) or 0) end
      end
      inBags[itemID] = now
    else
      inBags[itemID] = nil  -- all sold; look again if you loot more
    end
  end
end

-- Session -------------------------------------------------------------------

local function Snapshot()
  lastXP, lastMax, lastLevel = UnitXP("player"), UnitXPMax("player"), UnitLevel("player")
  lastMoney = GetMoney()
end

local function Reset()
  db.start = time()
  db.xp = 0
  db.gold = 0
  db.loot = {}
  db.pausedTotal = 0
  db.pausedAt = nil
  inBags = {}
  Snapshot()
end

local function TogglePause()
  CheckSold()  -- settle what you've sold so far first
  if db.pausedAt then
    db.pausedTotal = (db.pausedTotal or 0) + (time() - db.pausedAt)
    db.pausedAt = nil
    Snapshot()  -- anything gained while paused stays uncounted
  else
    db.pausedAt = time()
  end
end

-- Window --------------------------------------------------------------------

f:SetSize(220, 128)
f:SetFrameStrata("MEDIUM")
f:SetClampedToScreen(true)
f:SetMovable(true)
f:EnableMouse(true)
f:RegisterForDrag("LeftButton")
if f.SetBackdrop then
  f:SetBackdrop({
    bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 14,
    insets = { left = 3, right = 3, top = 3, bottom = 3 },
  })
  f:SetBackdropColor(0, 0, 0, 0.75)
end

local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
title:SetPoint("TOPLEFT", 10, -8)
title:SetText("Session")

local function Line(y)
  local label = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  label:SetPoint("TOPLEFT", 10, y)
  local value = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  value:SetPoint("TOPRIGHT", -10, y)
  value:SetJustifyH("RIGHT")
  return label, value
end

local timeLabel, timeText = Line(-28)
local xpLabel, xpText     = Line(-44)
local goldLabel, goldText = Line(-60)
local lootLabel, lootText = Line(-76)
local gphLabel, gphText   = Line(-92)
timeLabel:SetText("Time")
xpLabel:SetText("XP")
goldLabel:SetText("Gold")
lootLabel:SetText("Loot value")
gphLabel:SetText("Gold per hour")

local resetBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
resetBtn:SetSize(52, 18)
resetBtn:SetPoint("TOPRIGHT", -28, -5)
resetBtn:SetText("Reset")
resetBtn:SetScript("OnClick", function() Reset(); f:Refresh() end)

local pauseBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
pauseBtn:SetSize(58, 18)
pauseBtn:SetPoint("TOPRIGHT", resetBtn, "TOPLEFT", -2, 0)
pauseBtn:SetText("Pause")
pauseBtn:SetScript("OnClick", function() TogglePause(); f:Refresh() end)

-- Close button: hides the window until /sstats brings it back.
local closeBtn = CreateFrame("Button", nil, f, "UIPanelCloseButton")
closeBtn:SetSize(24, 24)
closeBtn:SetPoint("TOPRIGHT", -1, -1)
closeBtn:SetScript("OnClick", function()
  f:Hide()
  if db then db.hidden = true end
  print("|cff33ff99SessionStats|r: hidden. Type /sstats to show it again.")
end)

-- Hover for per-hour rates
f:SetScript("OnEnter", function(self)
  if not db then return end
  local total = db.gold + LootValue()
  GameTooltip:SetOwner(self, "ANCHOR_TOP")
  GameTooltip:AddLine("SessionStats")
  GameTooltip:AddDoubleLine("XP per hour", FormatNumber(PerHour(db.xp)), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddDoubleLine("Gold and loot", FormatMoney(total), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddDoubleLine("Gold per hour", FormatMoney(PerHour(total)), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddLine("Loot value is what the items you picked up sell for at a vendor. Selling them "
    .. "doesn't add to Gold again, so nothing counts twice. Gold per hour counts both.", 0.6, 0.6, 0.6, true)
  if db.pausedAt then GameTooltip:AddLine("Paused: the clock and counts are stopped.", 1, 0.5, 0.25) end
  GameTooltip:AddLine("Drag to move. /sstats to show or hide.", 0.6, 0.6, 0.6)
  GameTooltip:Show()
end)
f:SetScript("OnLeave", function() GameTooltip:Hide() end)

f:SetScript("OnDragStart", function(self) self:StartMoving() end)
f:SetScript("OnDragStop", function(self)
  self:StopMovingOrSizing()
  local point, _, relPoint, x, y = self:GetPoint()
  db.pos = { point, relPoint, x, y }
end)

function f:Refresh()
  if not db then return end
  local loot = LootValue()
  timeText:SetText(FormatTime(Elapsed()))
  xpText:SetText(FormatNumber(db.xp))
  goldText:SetText(FormatMoney(db.gold))
  lootText:SetText(FormatMoney(loot))
  gphText:SetText(FormatMoney(PerHour(db.gold + loot)))
  if db.pausedAt then
    title:SetText("|cffff8040Paused|r")  -- short, so it doesn't run under the buttons
    pauseBtn:SetText("Resume")
  else
    title:SetText("Session")
    pauseBtn:SetText("Pause")
  end
end

local tick = 0
f:SetScript("OnUpdate", function(self, elapsed)
  tick = tick + elapsed
  if tick >= 1 then
    tick = 0
    self:Refresh()
  end
end)

-- Tracking ------------------------------------------------------------------

local function OnXP()
  if db.pausedAt then Snapshot(); return end
  local xp, max, level = UnitXP("player"), UnitXPMax("player"), UnitLevel("player")
  if level > lastLevel then
    -- Finished the old level, then gained some of the new one.
    db.xp = db.xp + (lastMax - lastXP) + xp
  elseif level == lastLevel and xp > lastXP then
    db.xp = db.xp + (xp - lastXP)
  end
  lastXP, lastMax, lastLevel = xp, max, level
end

local function OnMoney()
  if db.pausedAt then Snapshot(); return end
  local money = GetMoney()
  if money > lastMoney then
    db.gold = db.gold + (money - lastMoney)  -- only money coming in; spending isn't subtracted
  end
  lastMoney = money
end

for _, event in ipairs({ "PLAYER_ENTERING_WORLD", "PLAYER_XP_UPDATE", "PLAYER_MONEY", "CHAT_MSG_LOOT",
                         "MERCHANT_SHOW", "MERCHANT_CLOSED" }) do
  f:RegisterEvent(event)
end
-- Your bags change after a sale. BAG_UPDATE_DELAYED comes once per change; older clients only have BAG_UPDATE.
if not pcall(f.RegisterEvent, f, "BAG_UPDATE_DELAYED") then f:RegisterEvent("BAG_UPDATE") end

f:SetScript("OnEvent", function(self, event, arg1)
  if event == "PLAYER_ENTERING_WORLD" then
    local isInitialLogin = arg1
    local first = not db
    SessionStatsDB = SessionStatsDB or {}
    db = SessionStatsDB
    if first then
      -- New login (or no saved session): start fresh. A /reload keeps the counts.
      if isInitialLogin or not db.start then
        Reset()
      else
        Snapshot()
      end
      db.loot = db.loot or {}  -- saved by a version from before loot was counted
      self:ClearAllPoints()
      if db.pos then
        self:SetPoint(db.pos[1], UIParent, db.pos[2], db.pos[3], db.pos[4])
      else
        self:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -200, -200)
      end
      if db.hidden then self:Hide() else self:Show() end
    end
    self:Refresh()
  elseif not db then
    return
  elseif event == "PLAYER_XP_UPDATE" then
    OnXP()
    self:Refresh()
  elseif event == "PLAYER_MONEY" then
    OnMoney()
    CheckSold()
    self:Refresh()
  elseif event == "CHAT_MSG_LOOT" then
    OnLoot(arg1)
    self:Refresh()
  elseif event == "MERCHANT_SHOW" then
    if not Selling() then inBags = {} end  -- start from what you carry now
    vendorOpen = true
    CheckSold()
  elseif event == "MERCHANT_CLOSED" then
    CheckSold()
    vendorOpen, vendorClosedAt = false, GetTime()
    self:Refresh()
  elseif Selling() then  -- BAG_UPDATE_DELAYED or BAG_UPDATE
    CheckSold()
    self:Refresh()
  end
end)

-- Slash command -------------------------------------------------------------

SLASH_SESSIONSTATS1 = "/sstats"
SLASH_SESSIONSTATS2 = "/sessionstats"
SlashCmdList.SESSIONSTATS = function(msg)
  msg = (msg or ""):lower():match("^%s*(.-)%s*$")
  if not db then return end
  if msg == "reset" then
    Reset(); f:Refresh()
    print("|cff33ff99SessionStats|r: reset.")
  elseif msg == "pause" or msg == "resume" then
    if (msg == "pause") ~= (db.pausedAt ~= nil) then TogglePause(); f:Refresh() end
  elseif f:IsShown() then
    f:Hide(); db.hidden = true
  else
    f:Show(); db.hidden = false; f:Refresh()
  end
end
