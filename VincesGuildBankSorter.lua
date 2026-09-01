local VGBS = {}

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_LOGIN")

local moveQueue = {}
local currentTab = 0
local isRunning = false
local activeMove = nil
local lastActionTime = 0
local TICK_DELAY = 0.52
local currentPhase = 0
local actionPerformed = false

-- UI Blocker: created lazily once the relevant guild bank frame exists, and
-- anchored to that frame rather than UIParent, so a sort pass only blocks
-- clicks on the bank window (item slots, tab list, the Sort button itself)
-- instead of the whole screen. Camera control, chat, minimap etc. stay usable
-- while it runs.
--
-- containerFrame is the vanilla GuildBankFrame normally, but Baganator hides/
-- reparents that frame behind its own skinned guild view and drives the real
-- window itself - see the Baganator integration below, which points this at
-- Baganator's frame instead when it's present. Anchoring the blocker to a
-- frame Baganator has hidden would make it invisible too.
local blocker
local containerFrame

local function EnsureBlocker()
    local target = containerFrame or GuildBankFrame
    if blocker or not target then return blocker end

    blocker = CreateFrame("Frame", "VGB_BlockerFrame", target)
    blocker:SetAllPoints(target)
    blocker:SetFrameStrata("DIALOG")
    blocker:EnableMouse(true)
    blocker:Hide()

    blocker.text = blocker:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    blocker.text:SetPoint("CENTER", 0, 100)
    blocker.text:SetText("|cff00ff00VincesGuildBankSorter:|r Processing... please wait.")
    return blocker
end

-- Baganator has an "Everything" combined view (its Tabs[1], icon Everything.png)
-- that shows all guild bank tabs stacked together. Selecting it still calls
-- SetCurrentGuildBankTab(1) under the hood (see BaganatorSingleViewGuildViewMixin
-- :SetCurrentTab in Baganator/SingleViews/GuildView.lua - "Query the first guild
-- bank tab if we're using the unified view"), so GetCurrentGuildBankTab() reports
-- tab 1 exactly as if the user had picked it deliberately. Without this check a
-- sort run while looking at "Everything" would silently sort tab 1 instead of
-- doing nothing, which is easy to mistake for sorting having no effect - or
-- worse, mistake for it having sorted the tab you think you're looking at.
local function IsBaganatorUnifiedView()
    return containerFrame ~= nil and containerFrame.currentTab == 0
end

-- Forward declarations
local RunStandaloneLayoutSort
local RunPartialStackCorrectionPass

local function ResetState(quiet)
    moveQueue = {}
    isRunning = false
    activeMove = nil
    currentPhase = 0
    frame:SetScript("OnUpdate", nil)
    if blocker then blocker:Hide() end
    if GetCursorInfo() then ClearCursor() end
    if not quiet then
        DEFAULT_CHAT_FRAME:AddMessage("|cff00ff00VincesGuildBankSorter:|r System reset completed.")
    end
end

-- Main queue ticker loop
local function OnUpdate(self, elapsed)
    if not isRunning then return end

    local now = GetTime()
    if (now - lastActionTime) < TICK_DELAY then return end

    local openTab = GetCurrentGuildBankTab and GetCurrentGuildBankTab()
    if not openTab or openTab == 0 or openTab ~= currentTab then
        DEFAULT_CHAT_FRAME:AddMessage("|cffff0000VGBS Error:|r Guild bank tab closed or swapped. Aborting.")
        ResetState(true)
        return
    end

    if GetCursorInfo() then
        if activeMove then
            -- Drop item into target slot
            PickupGuildBankItem(currentTab, activeMove.toSlot)
            activeMove = nil
            lastActionTime = now
        else
            -- FAIL-SAFE LOGIC: Cursor is jammed but state is lost. Clear safely.
            ClearCursor()
        end
    else
        -- Check if previous move failed because item never left slot (Server Ignored Pickup)
        if activeMove then
            local texture = GetGuildBankItemInfo(currentTab, activeMove.fromSlot)
            if texture then
                -- Requeue the exact move since the server choked on the pickup click
                table.insert(moveQueue, 1, activeMove)
                activeMove = nil
            end
        end

        activeMove = table.remove(moveQueue, 1)
        if not activeMove then
            if currentPhase == 1 then
                currentPhase = 2
                RunStandaloneLayoutSort()
            elseif currentPhase == 2 then
                currentPhase = 3
                RunPartialStackCorrectionPass()
            else
                if actionPerformed then
                    DEFAULT_CHAT_FRAME:AddMessage("|cff00ff00VGBS Sorting Complete!|r")
                else
                    DEFAULT_CHAT_FRAME:AddMessage("|cffffd100VGBS Nothing to sort!|r")
                end
                ResetState(true)
            end
            return
        end

        local _, _, slotLocked = GetGuildBankItemInfo(currentTab, activeMove.fromSlot)
        local _, _, destLocked = GetGuildBankItemInfo(currentTab, activeMove.toSlot)

        -- If slots are processing or locked by server, return back to queue pool
        if slotLocked or destLocked then
            table.insert(moveQueue, 1, activeMove)
            activeMove = nil
            return
        end

        PickupGuildBankItem(currentTab, activeMove.fromSlot)
        lastActionTime = now
    end
end

-- Phase 1: Stack Compaction
local function RunStandaloneStackMerge()
    if IsBaganatorUnifiedView() then
        DEFAULT_CHAT_FRAME:AddMessage("|cffff0000VGBS:|r Select a single guild bank tab (not \"Everything\") before sorting.")
        return false
    end

    if isRunning then ResetState(true) end

    currentTab = GetCurrentGuildBankTab and GetCurrentGuildBankTab()
    if not currentTab or currentTab == 0 then return false end

    if GetCursorInfo() then ClearCursor() end
    moveQueue = {}

    local partials = {}

    for slot = 1, 98 do
        local texture, count = GetGuildBankItemInfo(currentTab, slot)
        local link = GetGuildBankItemLink(currentTab, slot)
        
        if texture and link then
            local id = C_Item.GetItemInfoInstant(link) or string.match(link, "item:(%d+)")
            
            if id then
                id = tonumber(id)
                local _, _, _, _, _, _, _, maxStack = C_Item.GetItemInfo(link)
                maxStack = maxStack or 1

                if maxStack > 1 and count < maxStack then
                    if not partials[id] then partials[id] = {} end
                    table.insert(partials[id], { slot = slot, count = count, maxStack = maxStack })
                end
            end
        end
    end

    for _, stacks in pairs(partials) do
        if #stacks > 1 then
            table.sort(stacks, function(a, b) return a.slot < b.slot end)
            
            local targetIdx = 1
            local sourceIdx = 2
            
            while sourceIdx <= #stacks do
                local target = stacks[targetIdx]
                local source = stacks[sourceIdx]
                local remainder = target.maxStack - target.count
                
                if remainder > 0 then
                    table.insert(moveQueue, { fromSlot = source.slot, toSlot = target.slot })
                    
                    if source.count <= remainder then
                        target.count = target.count + source.count
                        source.count = 0
                        sourceIdx = sourceIdx + 1 
                    else
                        source.count = source.count - remainder
                        target.count = target.maxStack
                        targetIdx = targetIdx + 1 
                        if targetIdx >= sourceIdx then sourceIdx = targetIdx + 1 end
                    end
                else
                    targetIdx = targetIdx + 1
                    if targetIdx >= sourceIdx then sourceIdx = targetIdx + 1 end
                end
            end
        end
    end

    if #moveQueue == 0 then return false end

    actionPerformed = true
    EnsureBlocker()
    blocker.text:SetText("|cff00ff00VGBS Phase 1:|r Stacking items...")
    blocker:Show()
    
    currentPhase = 1
    isRunning = true
    activeMove = nil
    lastActionTime = GetTime()
    frame:SetScript("OnUpdate", OnUpdate)
    return true
end

-- Key generator helper for layout indexing
local function GetItemSortKey(link)
    if not link then return "99_ZZZZ_ZZZZ_99_0000_ZZZZZZZZ" end 
    
    local name, _, _, iLevel, _, itemType, itemSubType, _, _, _, _, classID, subclassID, _, expacID = C_Item.GetItemInfo(link)
    
    name = name or string.match(link, "%[(.-)%]") or "Unknown"
    itemSubType = itemSubType or "Unknown"
    iLevel = iLevel or 0
    expacID = expacID or 0 

    local category = 3 
    local isCosmetic = (classID == 4 and subclassID == 5) or string.find(itemSubType, "Cosmetic")
    if isCosmetic then category = 2 end
    if classID == 2 or classID == 4 then category = 1 end

    local reverseExpac = 99 - expacID

    return string.format("%02d_%02d_%02d_%02d_%04d_%s", category, classID or 0, subclassID or 0, reverseExpac, 1000 - iLevel, name)
end

local function SortComparator(a, b)
    return a.key < b.key
end

-- Phase 2: Category Grid Layout Sorting
function RunStandaloneLayoutSort()
    currentTab = GetCurrentGuildBankTab and GetCurrentGuildBankTab()
    if not currentTab or currentTab == 0 then return end
    if GetCursorInfo() then ClearCursor() end

    local badCache = false
    for slot = 1, 98 do
        local link = GetGuildBankItemLink(currentTab, slot)
        if link and not C_Item.GetItemInfo(link) then
            badCache = true
            C_Item.RequestLoadItemDataByID(link)
        end
    end

    if badCache then
        EnsureBlocker()
        blocker.text:SetText("|cffffd100VGBS Sorter:|r Caching item logs...")
        blocker:Show()
        C_Timer.After(0.3, RunStandaloneLayoutSort)
        return
    end

    moveQueue = {}
    local virtualGrid = {}
    for slot = 1, 98 do
        local link = GetGuildBankItemLink(currentTab, slot)
        virtualGrid[slot] = { link = link, key = GetItemSortKey(link) }
    end

    table.sort(virtualGrid, SortComparator)

    local currentLayout = {}
    for slot = 1, 98 do currentLayout[slot] = GetGuildBankItemLink(currentTab, slot) end

    for idealSlot = 1, 98 do
        local idealItem = virtualGrid[idealSlot].link
        if currentLayout[idealSlot] ~= idealItem then
            for searchSlot = 98, idealSlot + 1, -1 do
                if currentLayout[searchSlot] == idealItem then
                    table.insert(moveQueue, { fromSlot = searchSlot, toSlot = idealSlot })
                    local temp = currentLayout[idealSlot]
                    currentLayout[idealSlot] = currentLayout[searchSlot]
                    currentLayout[searchSlot] = temp
                    break
                end
            end
        end
    end

    if #moveQueue == 0 then 
        currentPhase = 3
        RunPartialStackCorrectionPass()
        return 
    end

    actionPerformed = true
    EnsureBlocker()
    blocker.text:SetText("|cff00ff00VGBS Phase 2:|r Arranging categories...")
    blocker:Show()

    currentPhase = 2
    isRunning = true
    activeMove = nil
    lastActionTime = GetTime()
    frame:SetScript("OnUpdate", OnUpdate)
end

-- Phase 3: Optimized Single-Pass Partial Stack Repositioning
function RunPartialStackCorrectionPass()
    currentTab = GetCurrentGuildBankTab and GetCurrentGuildBankTab()
    if not currentTab or currentTab == 0 then return end
    if GetCursorInfo() then ClearCursor() end

    moveQueue = {}
    
    local slot = 1
    while slot <= 97 do
        local currentLink = GetGuildBankItemLink(currentTab, slot)
        
        if currentLink then
            local _, currentCount = GetGuildBankItemInfo(currentTab, slot)
            local _, _, _, _, _, _, _, maxStack = C_Item.GetItemInfo(currentLink)
            maxStack = maxStack or 1

            local groupEndSlot = slot
            local partialStackSlot = nil

            if currentCount < maxStack then
                partialStackSlot = slot
            end

            local lookAhead = slot + 1
            while lookAhead <= 98 and GetGuildBankItemLink(currentTab, lookAhead) == currentLink do
                groupEndSlot = lookAhead
                local _, nextCount = GetGuildBankItemInfo(currentTab, lookAhead)
                
                if nextCount < maxStack then
                    partialStackSlot = lookAhead
                end
                lookAhead = lookAhead + 1
            end

            if partialStackSlot and partialStackSlot ~= groupEndSlot then
                table.insert(moveQueue, { fromSlot = partialStackSlot, toSlot = groupEndSlot })
                actionPerformed = true
            end

            slot = groupEndSlot + 1
        else
            slot = slot + 1
        end
    end

    if #moveQueue == 0 then
        if actionPerformed then
            DEFAULT_CHAT_FRAME:AddMessage("|cff00ff00VGBS Sorting Complete!|r")
        else
            DEFAULT_CHAT_FRAME:AddMessage("|cffffd100VGBS Nothing to sort!|r")
        end
        ResetState(true)
        return
    end

    EnsureBlocker()
    blocker.text:SetText("|cff00ff00VGBS Phase 3:|r Tucking partial stacks away...")
    blocker:Show()

    currentPhase = 3
    isRunning = true
    activeMove = nil
    lastActionTime = GetTime()
    frame:SetScript("OnUpdate", OnUpdate)
end

-- Combined Entry Point Handler
local function InitMasterSort()
    if IsBaganatorUnifiedView() then
        DEFAULT_CHAT_FRAME:AddMessage("|cffff0000VGBS:|r Select a single guild bank tab (not \"Everything\") before sorting.")
        return
    end

    ResetState(true)
    actionPerformed = false
    if not RunStandaloneStackMerge() then
        currentPhase = 2
        RunStandaloneLayoutSort()
    end
end

-- Global slash mappings and exposures
VGBS.Merge = RunStandaloneStackMerge
VGBS.Sort = InitMasterSort
VGBS.Reset = ResetState

local function CreateSortButton()
    if VGB_SortButton or not GuildBankFrame then return end

    local btn = CreateFrame("Button", "VGB_SortButton", GuildBankFrame, "UIPanelButtonTemplate")
    btn:SetSize(80, 22) 
    btn:SetText("Sort Tab")
    btn:SetPoint("TOPLEFT", GuildBankFrame, "TOPLEFT", 180, -28)
    btn:SetFrameStrata("HIGH")
    
    local font = btn:GetFontString()
    if font then font:SetTextColor(0, 1, 0, 1) end

    btn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText("Vinces Guild Bank Sorter", 1, 1, 1)
        GameTooltip:AddLine("Merge item stacks and clean the tab layout grid.", 0, 1, 0, true)
        GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
    btn:SetScript("OnClick", InitMasterSort)
end

-- Baganator integration: Baganator's guild bank view reparents the real
-- GuildBankFrame onto a permanently-hidden frame and shows its own skinned
-- window instead (see BaganatorSingleViewGuildViewMixin:OnEvent in
-- Baganator/SingleViews/GuildView.lua), so CreateSortButton()'s button above
-- never becomes visible under Baganator. Baganator does still drive the real
-- guild bank API underneath (GetCurrentGuildBankTab/QueryGuildBankTab), so
-- the sort/stack logic itself is unaffected - only the button needs a
-- Baganator-specific home. Baganator's own sort-provider API
-- (Baganator.API.RegisterContainerSort) doesn't cover the guild bank as of
-- this writing, so there's no official hook to plug into; instead this hooks
-- Baganator's guild view mixin directly and parents a button onto whichever
-- frame instance it creates, anchored left of its Withdraw button the same
-- way Baganator anchors Withdraw off Deposit.
local function CreateBaganatorSortButton(guildView)
    if guildView.VGB_SortButton or not guildView.WithdrawButton then return end

    local btn = CreateFrame("Button", nil, guildView, "UIPanelButtonTemplate")
    btn:SetSize(80, 22)
    btn:SetText("Sort Tab")
    btn:SetPoint("RIGHT", guildView.WithdrawButton, "LEFT", -4, 0)
    btn:SetFrameStrata("HIGH")

    local font = btn:GetFontString()
    if font then font:SetTextColor(0, 1, 0, 1) end

    btn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText("Vinces Guild Bank Sorter", 1, 1, 1)
        GameTooltip:AddLine("Merge item stacks and clean the tab layout grid.", 0, 1, 0, true)
        GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
    btn:SetScript("OnClick", InitMasterSort)

    guildView.VGB_SortButton = btn
end

if BaganatorSingleViewGuildViewMixin then
    hooksecurefunc(BaganatorSingleViewGuildViewMixin, "OnLoad", function(self)
        containerFrame = self
        CreateBaganatorSortButton(self)
    end)
end

frame:SetScript("OnEvent", function(self, event, ...)
    local arg1 = ...
    if event == "PLAYER_LOGIN" then
        DEFAULT_CHAT_FRAME:AddMessage("|cff00ff00[Addon Loaded]:|r VincesGuildBankSorter localized.")
    elseif event == "ADDON_LOADED" and arg1 == "Blizzard_GuildBankUI" then
        CreateSortButton()
        frame:UnregisterEvent("ADDON_LOADED")
    end
end)

if GuildBankFrame then CreateSortButton() end

SLASH_VINCESGBSTACK1 = "/vgstack"
SlashCmdList["VINCESGBSTACK"] = RunStandaloneStackMerge

SLASH_VINCESGBSORT1 = "/vgsort"
SlashCmdList["VINCESGBSORT"] = InitMasterSort

SLASH_VINCESGBRESET1 = "/vgreset"
SlashCmdList["VINCESGBRESET"] = function() ResetState(false) end