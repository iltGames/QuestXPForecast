local addonName = ...
local title = "Quest XP Forecast"
local questFillAtlas = "UI-HUD-ExperienceBar-Fill-ArtifactPower"
local xpBarMaskAtlas = "UI-HUD-ExperienceBar-Fill-Experience"
local overlaysByBar = {}
local readyXP, inProgressXP = 0, 0
local xpBarRefreshQueued, questScanPending
local sessionStartedAt, sessionXP = nil, 0
local recentKillXP = {}
local killXPMaxSamples, killXPMaxAge = 20, 20 * 60
-- Rested, group, and raid messages append their adjustments after the XP awarded.
local killXPPattern = COMBATLOG_XPGAIN_FIRSTPERSON and "^" .. COMBATLOG_XPGAIN_FIRSTPERSON
    :gsub("%%[12]%$([sd])", "%%%1")
    :gsub("([%%%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
    :gsub("%%%%s", ".-")
    :gsub("%%%%d", "([%%d][%%d.,]*)")
local lastLevel, lastXP, lastXPMax
local xpRateTicker
local timeToLevelFormatter = CreateAndInitFromMixin(SecondsFormatterMixin, 0, SecondsFormatter.Abbreviation.Truncate)
local questFillAtlasInfo
local defaultFillColor = "FFDBA540"
-- Forever uses the Classic Era XP curve. Each entry is the XP to advance from that level.
local xpForNextLevel = {
    400, 900, 1400, 2100, 2800, 3600, 4500, 5400, 6500, 7600,
    8800, 10100, 11400, 12900, 14400, 16000, 17700, 19400, 21300, 23200,
    25200, 27300, 29400, 31700, 34000, 36400, 38900, 41400, 44300, 47400,
    50800, 54500, 58600, 62800, 67100, 71600, 76100, 80800, 85700, 90700,
    95800, 101000, 106300, 111800, 117500, 123200, 129100, 135100, 141200, 147500,
    153900, 160400, 167100, 173900, 180800, 187900, 195000, 202300, 209800,
}
local setupControlInitializers
local welcomePopup

local function UpdateQuestXPTotals()
    local readyTotal, inProgressTotal = 0, 0
    local trackedOnly = ForeverQuestXPDB.trackedOnly
    for index = 1, C_QuestLog.GetNumQuestLogEntries() do
        local entry = C_QuestLog.GetInfo(index)
        if entry and not entry.isHeader and not entry.isHidden and entry.questID > 0 then
            local questID = entry.questID
            if not trackedOnly or C_QuestLog.GetQuestWatchType(questID) ~= nil then
                local reward = GetQuestLogRewardXP(questID)
                if type(reward) == "number" and (not issecretvalue or not issecretvalue(reward)) and reward > 0 then
                    if C_QuestLog.ReadyForTurnIn(questID) then
                        readyTotal = readyTotal + reward
                    else
                        inProgressTotal = inProgressTotal + reward
                    end
                end
            end
        end
    end
    readyXP, inProgressXP = readyTotal, inProgressTotal
end

local function SetQuestFillSegment(texture, bar, width, height, startFraction, endFraction)
    if endFraction <= startFraction then
        texture:Hide()
        return
    end

    -- Sample the portion of Blizzard's fill that corresponds to this XP range.
    local left, right = questFillAtlasInfo.leftTexCoord, questFillAtlasInfo.rightTexCoord
    texture:SetTexCoord(left + (right - left) * startFraction, left + (right - left) * endFraction,
        questFillAtlasInfo.topTexCoord, questFillAtlasInfo.bottomTexCoord)
    texture:SetPoint("TOPLEFT", bar, "TOPLEFT", width * startFraction, 0)
    texture:SetSize(width * (endFraction - startFraction), height)
    texture:Show()
end

local function UpdateQuestFillOverlay(bar)
    local overlay = overlaysByBar[bar]
    local maximum = UnitXPMax("player")
    local width, height = bar:GetSize()
    if not maximum or maximum <= 0 or width <= 0 or height <= 0
        or (IsXPUserDisabled and IsXPUserDisabled()) then
        overlay.ready:Hide()
        overlay.inProgress:Hide()
        return
    end

    local current = math.min(1, UnitXP("player") / maximum)
    local ready = math.min(1, current + readyXP / maximum)
    local total = math.min(1, ready + inProgressXP / maximum)
    SetQuestFillSegment(overlay.ready, bar, width, height, current, ready)
    SetQuestFillSegment(overlay.inProgress, bar, width, height, ready, total)
end

local function CreateQuestFillTexture(bar, mask)
    local texture = bar:CreateTexture(nil, "ARTWORK", nil, -1)
    texture:SetTexture(questFillAtlasInfo.file or questFillAtlasInfo.filename)
    texture:AddMaskTexture(mask)
    texture:Hide()
    return texture
end

local function ApplyFillAppearance(texture, colorKey, opacityKey, brightness)
    local color = ForeverQuestXPDB[colorKey]
    local r, g, b = brightness, brightness, brightness
    local customColor = color ~= defaultFillColor
    if customColor then
        r, g, b = CreateColorFromHexString(color):GetRGB()
    end
    texture:SetDesaturated(customColor)
    texture:SetVertexColor(r, g, b, ForeverQuestXPDB[opacityKey])
end

local function ApplyOverlayAppearance(overlay)
    ApplyFillAppearance(overlay.ready, "readyColor", "readyOpacity", 0.8)
    ApplyFillAppearance(overlay.inProgress, "inProgressColor", "inProgressOpacity", 0.55)

    local frame = overlay.tracker.OverlayFrame
    local text = frame and frame.Text
    if text then
        local font, size, flags = text:GetFont()
        local desiredSize = ForeverQuestXPDB.fontSize
        if font and size ~= desiredSize then
            text:SetFont(font, desiredSize, flags)
        end
    end
end

local function RefreshOverlayAppearance()
    for _, overlay in pairs(overlaysByBar) do
        ApplyOverlayAppearance(overlay)
    end
end

local function GetXPToNextLevel(tracker)
    local maximum = UnitXPMax("player")
    if not maximum or maximum <= 0
        or (IsXPUserDisabled and IsXPUserDisabled())
        or (tracker.IsCapped and tracker:IsCapped()) then
        return nil
    end
    return math.max(0, maximum - UnitXP("player")), maximum
end

local function GetRestedXP()
    local restedXP = GetXPExhaustion()
    if restedXP and restedXP > 0 then
        return restedXP
    end
end

local function GetRestedXPPercent(restedXP, remainingXP, currentLevelXP)
    local currentLevelRestedXP = math.min(restedXP, remainingXP)
    local levelsCovered = currentLevelRestedXP / currentLevelXP
    restedXP = restedXP - currentLevelRestedXP

    for level = UnitLevel("player") + 1, #xpForNextLevel do
        if restedXP <= 0 then break end

        local levelXP = xpForNextLevel[level]
        local coveredXP = math.min(restedXP, levelXP)
        levelsCovered = levelsCovered + coveredXP / levelXP
        restedXP = restedXP - coveredXP
    end

    return math.floor(levelsCovered * 100 + 0.5)
end

local function RecordSessionXP()
    local level = UnitLevel("player")
    local xp = UnitXP("player")
    local xpMax = UnitXPMax("player")
    if level <= 0 or not xpMax or xpMax <= 0 then return end

    if not sessionStartedAt then
        sessionStartedAt = GetTime()
    elseif level > lastLevel then
        -- Count the XP to finish the previous level and the XP carried into this one.
        sessionXP = sessionXP + math.max(0, lastXPMax - lastXP) + xp
    elseif level == lastLevel then
        if xp < lastXP then return end -- The XP counter can roll over before the level updates.
        sessionXP = sessionXP + xp - lastXP
    end
    lastLevel, lastXP, lastXPMax = level, xp, xpMax
end

local function GetSessionXPPerHour()
    local elapsed = sessionStartedAt and (GetTime() - sessionStartedAt) or 0
    return elapsed > 0 and sessionXP * 3600 / elapsed or 0
end

local function RecordKillXP(message)
    if not killXPPattern or (issecretvalue and issecretvalue(message)) or type(message) ~= "string" then return end

    local amount = message:match(killXPPattern)
    local xp = amount and tonumber((amount:gsub("[.,]", "")))
    if not xp or xp <= 0 then return end

    recentKillXP[#recentKillXP + 1] = { xp = xp, at = GetTime() }
    if #recentKillXP > killXPMaxSamples then
        table.remove(recentKillXP, 1)
    end
    return true
end

local function GetAverageKillXP()
    local cutoff = GetTime() - killXPMaxAge
    local total, count = 0, 0
    for index = #recentKillXP, 1, -1 do
        local kill = recentKillXP[index]
        if kill.at < cutoff then break end
        total = total + kill.xp
        count = count + 1
    end
    if count > 0 then return total / count end
end

local function FormatRoundedXP(xp)
    return BreakUpLargeNumbers(math.floor(xp + 0.5))
end

local function UpdateXPBarText(tracker, hovering)
    local remaining = GetXPToNextLevel(tracker)
    if not remaining then return end

    local text = ("%s  -  %s XP to level  -  %s quest XP"):format(
        XP_STATUS_BAR_TEXT:format(UnitXP("player"), UnitXPMax("player")),
        BreakUpLargeNumbers(remaining), BreakUpLargeNumbers(readyXP + inProgressXP))
    local restedXP = GetRestedXP()
    if restedXP then
        text = text .. "  -  " .. BreakUpLargeNumbers(restedXP) .. " rested XP"
    end
    if hovering == nil then
        hovering = tracker:IsMouseMotionFocus()
    end
    if hovering or ForeverQuestXPDB.alwaysShowXPText then
        text = text .. "  -  " .. FormatRoundedXP(GetSessionXPPerHour()) .. " XP/hr"
    end
    tracker:SetBarText(text)
end

local function AddRestedXPToTooltip(tooltip, remainingXP, currentLevelXP)
    local restedXP = GetRestedXP()
    if not restedXP then return end

    local restedText = ("%s XP (%d%%)"):format(
        BreakUpLargeNumbers(restedXP), GetRestedXPPercent(restedXP, remainingXP, currentLevelXP))
    local restState, restName, restMultiplier = GetRestState()
    if tooltip.GetLeftLine and restState and restName and restMultiplier then
        local nativeText = EXHAUST_TOOLTIP1:format(restName, restMultiplier * 100)
        for index = 2, tooltip:NumLines() do
            local line = tooltip:GetLeftLine(index)
            if line and line:GetText() == nativeText then
                local heading, description = nativeText:match("^([^\n]+)\n(.+)$")
                if restState == 1 and heading and heading:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") == restName then
                    nativeText = description
                end
                line:SetText(("|cffffd200Rested XP:|r %s\n%s"):format(restedText, nativeText))
                return
            end
        end
    end

    tooltip:AddDoubleLine("Rested XP", restedText, 1, 0.82, 0, 1, 1, 1)
end

local function AppendQuestXPDetails(tracker)
    local tooltip = GetAppropriateTooltip()
    local remaining, currentLevelXP = GetXPToNextLevel(tracker)
    if not remaining or not tooltip:IsShown() then return end

    AddRestedXPToTooltip(tooltip, remaining, currentLevelXP)
    GameTooltip_AddBlankLineToTooltip(tooltip)
    GameTooltip_AddNormalLine(tooltip, ForeverQuestXPDB.trackedOnly and "Tracked quests" or "Quest XP")
    tooltip:AddDoubleLine("Ready to turn in", BreakUpLargeNumbers(readyXP) .. " XP", 1, 0.82, 0, 1, 1, 1)
    tooltip:AddDoubleLine("In progress", BreakUpLargeNumbers(inProgressXP) .. " XP", 1, 0.82, 0, 1, 1, 1)
    tooltip:AddDoubleLine("XP remaining after quests",
        BreakUpLargeNumbers(math.max(0, remaining - readyXP - inProgressXP)) .. " XP", 1, 0.82, 0, 1, 1, 1)

    local xpPerHour = GetSessionXPPerHour()
    local avgKillXP = GetAverageKillXP()
    local timeToLevel = xpPerHour > 0 and timeToLevelFormatter:Format(remaining * 3600 / xpPerHour) or "Not enough data"
    GameTooltip_AddBlankLineToTooltip(tooltip)
    GameTooltip_AddNormalLine(tooltip, "Session")
    tooltip:AddDoubleLine("Session XP per hour", FormatRoundedXP(xpPerHour) .. " XP", 1, 0.82, 0, 1, 1, 1)
    tooltip:AddDoubleLine("Avg XP per kill", avgKillXP and FormatRoundedXP(avgKillXP) .. " XP" or "Not enough data",
        1, 0.82, 0, 1, 1, 1)
    tooltip:AddDoubleLine("Time to level", timeToLevel, 1, 0.82, 0, 1, 1, 1)
    tooltip:Show()
end

local function UpdateXPBarTextVisibility(tracker)
    local frame = tracker.OverlayFrame
    if not frame or not frame.Text then return end
    if ForeverQuestXPDB.alwaysShowXPText then
        frame.Text:Show()
    elseif CharacterFrame and CharacterFrame:IsShown() then
        -- Ignore the character pane's shared text lock while honoring the bar's own lock.
        frame.Text:SetShown(GetCVarBool("xpBarText") or tracker.textLocked == true)
    end
end

local function HookXPBarTextAndTooltip(tracker)
    -- Zone refreshes can write the default label directly from Update.
    if tracker.Update then
        hooksecurefunc(tracker, "Update", function(self)
            UpdateXPBarText(self)
        end)
    end
    hooksecurefunc(tracker, "UpdateCurrentText", UpdateXPBarText)
    tracker:HookScript("OnLeave", function(self)
        UpdateXPBarText(self, false)
    end)
    if tracker.UpdateTextVisibility then
        hooksecurefunc(tracker, "UpdateTextVisibility", UpdateXPBarTextVisibility)
        tracker:UpdateTextVisibility()
    end

    local tick = tracker.ExhaustionTick
    if tick and tick.ExhaustionToolTipText then
        -- Blizzard uses this method for both the bar and the rested XP marker.
        hooksecurefunc(tick, "ExhaustionToolTipText", function()
            AppendQuestXPDetails(tracker)
        end)
    end
end

local function AttachQuestOverlays()
    local manager = StatusTrackingBarManager
    if not manager or not manager.barContainers then return end

    questFillAtlasInfo = questFillAtlasInfo or C_Texture.GetAtlasInfo(questFillAtlas)
    if not questFillAtlasInfo or not (questFillAtlasInfo.file or questFillAtlasInfo.filename) then return end

    for _, container in ipairs(manager.barContainers) do
        for _, tracker in pairs(container.bars or {}) do
            local bar = tracker.isExpBar and tracker.StatusBar
            if bar and not overlaysByBar[bar] then
                local mask = bar:CreateMaskTexture()
                mask:SetAtlas(xpBarMaskAtlas)
                mask:SetAllPoints(bar)
                overlaysByBar[bar] = {
                    tracker = tracker,
                    ready = CreateQuestFillTexture(bar, mask),
                    inProgress = CreateQuestFillTexture(bar, mask),
                }
                bar:HookScript("OnSizeChanged", UpdateQuestFillOverlay)
                bar:HookScript("OnShow", UpdateQuestFillOverlay)
                HookXPBarTextAndTooltip(tracker)
                ApplyOverlayAppearance(overlaysByBar[bar])
            end
        end
    end
end

local function RefreshXPBars()
    for bar, overlay in pairs(overlaysByBar) do
        UpdateQuestFillOverlay(bar)
        local tracker = overlay.tracker
        tracker:UpdateCurrentText()

        local tick = tracker.ExhaustionTick
        if tick and tick.ExhaustionToolTipText and GetAppropriateTooltip():IsShown()
            and (tracker:IsMouseMotionFocus() or tick:IsMouseMotionFocus()) then
            tick:ExhaustionToolTipText()
        end
    end
end

local function QueueXPBarRefresh()
    if xpBarRefreshQueued then return end
    xpBarRefreshQueued = true
    C_Timer.After(0, function()
        xpBarRefreshQueued = false
        if questScanPending then
            questScanPending = false
            AttachQuestOverlays()
            UpdateQuestXPTotals()
        end
        RecordSessionXP()
        RefreshXPBars()
    end)
end

local function QueueQuestRefresh()
    questScanPending = true
    QueueXPBarRefresh()
end

local function RefreshPinnedXPBarText()
    if InCombatLockdown() then return end

    for _, overlay in pairs(overlaysByBar) do
        UpdateXPBarText(overlay.tracker)
    end
end

local function ApplyXPBarTextSetting()
    if ForeverQuestXPDB.alwaysShowXPText then
        xpRateTicker = xpRateTicker or C_Timer.NewTicker(30, RefreshPinnedXPBarText)
    elseif xpRateTicker then
        xpRateTicker:Cancel()
        xpRateTicker = nil
    end

    for _, overlay in pairs(overlaysByBar) do
        local tracker = overlay.tracker
        if tracker.UpdateTextVisibility then
            tracker:UpdateTextVisibility()
        end
        UpdateXPBarText(tracker)
    end
end

local function RegisterAppearanceSlider(category, key, label, default, minimum, maximum, step, tooltip, formatValue)
    local setting = Settings.RegisterAddOnSetting(category, addonName .. "_" .. key, key,
        ForeverQuestXPDB, Settings.VarType.Number, label, default)
    setting:SetValueChangedCallback(RefreshOverlayAppearance)
    local options = Settings.CreateSliderOptions(minimum, maximum, step)
    options:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right, formatValue)
    return Settings.CreateSlider(category, setting, options, tooltip)
end

local function RegisterQuestFillSettings(category, key, label, opacity)
    local colorKey = key .. "Color"
    local setting = Settings.RegisterAddOnSetting(category, addonName .. "_" .. colorKey, colorKey,
        ForeverQuestXPDB, Settings.VarType.String, label .. " color", defaultFillColor)
    setting:SetValueChangedCallback(RefreshOverlayAppearance)
    local color = Settings.CreateColorSwatch(category, setting, "Choose the color of this quest XP fill.")
    local alpha = RegisterAppearanceSlider(category, key .. "Opacity", label .. " opacity", opacity, 0, 1, 0.05,
        "Adjust how much of the default XP bar shows through this fill.",
        function(value) return ("%d%%"):format(math.floor(value * 100 + 0.5)) end)
    return color, alpha
end

local function RegisterSettings()
    if not ForeverQuestXPDB then
        ForeverQuestXPDB = { firstRunPending = true }
    end
    local category = Settings.RegisterVerticalLayoutCategory(title)
    local setting = Settings.RegisterAddOnSetting(category, "ForeverQuestXP_TrackedOnly", "trackedOnly",
        ForeverQuestXPDB, Settings.VarType.Boolean, "Tracked quests only", false)
    setting:SetValueChangedCallback(QueueQuestRefresh)
    local trackedOnly = Settings.CreateCheckbox(category, setting,
        "Only preview XP from quests tracked in the objective tracker.")
    local readyColor, readyOpacity = RegisterQuestFillSettings(category, "ready", "Ready to turn in", 0.55)
    local inProgressColor, inProgressOpacity = RegisterQuestFillSettings(category, "inProgress", "In progress", 0.40)
    local fontSize = RegisterAppearanceSlider(category, "fontSize", "XP bar font size", 12, 8, 24, 1,
        "Change the size of the text shown on the XP bar.", function(value) return tostring(value) end)
    local showTextSetting = Settings.RegisterAddOnSetting(category, addonName .. "_AlwaysShowXPText", "alwaysShowXPText",
        ForeverQuestXPDB, Settings.VarType.Boolean, "Always show XP bar text", false)
    showTextSetting:SetValueChangedCallback(ApplyXPBarTextSetting)
    local alwaysShowXPText = Settings.CreateCheckbox(category, showTextSetting,
        "Keep the XP bar text visible when the mouse is away from the bar.")
    setupControlInitializers = {
        trackedOnly, readyColor, readyOpacity, inProgressColor, inProgressOpacity, fontSize, alwaysShowXPText,
    }
    Settings.RegisterAddOnCategory(category)
    ApplyXPBarTextSetting()
end

local function ShowPendingSetupPopup()
    if not ForeverQuestXPDB or not ForeverQuestXPDB.firstRunPending or InCombatLockdown() then return end

    if welcomePopup then
        welcomePopup:Show()
        ForeverQuestXPDB.firstRunPending = nil
        return
    end

    local popup = CreateFrame("Frame", addonName .. "WelcomePopup", UIParent, "BasicFrameTemplateWithInset")
    welcomePopup = popup
    popup:SetSize(620, 394)
    popup:SetPoint("CENTER")
    popup:SetFrameStrata("HIGH")
    popup:SetClampedToScreen(true)
    popup:SetMovable(true)
    popup:EnableMouse(true)
    popup.TitleText:SetText(title)
    tinsert(UISpecialFrames, popup:GetName())

    local titleBar = CreateFrame("Frame", nil, popup)
    titleBar:SetPoint("TOPLEFT", 0, 0)
    titleBar:SetPoint("TOPRIGHT", -28, 0)
    titleBar:SetHeight(22)
    titleBar:EnableMouse(true)
    titleBar:RegisterForDrag("LeftButton")
    titleBar:SetScript("OnDragStart", function() popup:StartMoving() end)
    titleBar:SetScript("OnDragStop", function() popup:StopMovingOrSizing() end)
    popup:HookScript("OnHide", function() popup:StopMovingOrSizing() end)

    local description = popup:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    description:SetPoint("TOPLEFT", 24, -44)
    description:SetPoint("TOPRIGHT", -24, -44)
    description:SetJustifyH("LEFT")
    description:SetText("Customize how quest rewards appear on your XP bar. Changes apply immediately.\n"
        .. "Hover over your XP bar for the quest XP breakdown.")

    for index, initializer in ipairs(setupControlInitializers) do
        local control = CreateFrame("Frame", nil, popup, initializer:GetTemplate())
        control:SetPoint("TOPLEFT", 12, -88 - (index - 1) * 34)
        control:SetPoint("TOPRIGHT", -12, -88 - (index - 1) * 34)
        -- The Options list normally supplies this accessor through its ScrollBox.
        control.GetElementData = function() return initializer end
        control:Init(initializer)
    end

    local done = CreateFrame("Button", nil, popup, "UIPanelButtonTemplate")
    done:SetSize(100, 24)
    done:SetPoint("BOTTOM", 0, 18)
    done:SetText("Done")
    done:SetScript("OnClick", function() popup:Hide() end)

    popup:Show()
    ForeverQuestXPDB.firstRunPending = nil
end

SLASH_QUESTXPFORECASTCONFIG1 = "/qxfconfig"
SlashCmdList.QUESTXPFORECASTCONFIG = function()
    if not ForeverQuestXPDB then return end
    ForeverQuestXPDB.firstRunPending = true
    ShowPendingSetupPopup()
end

local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("PLAYER_REGEN_ENABLED")
events:RegisterEvent("PLAYER_XP_UPDATE")
events:RegisterEvent("CHAT_MSG_COMBAT_XP_GAIN")
events:RegisterEvent("PLAYER_LEVEL_UP")
events:RegisterEvent("QUEST_LOG_UPDATE")
events:RegisterEvent("QUEST_WATCH_LIST_CHANGED")
events:RegisterEvent("QUEST_TURNED_IN")
events:RegisterEvent("QUEST_DATA_LOAD_RESULT")
events:RegisterEvent("UPDATE_EXHAUSTION")
events:SetScript("OnEvent", function(_, event, arg1)
    if event == "ADDON_LOADED" then
        if arg1 == addonName then
            RegisterSettings()
            QueueQuestRefresh()
        elseif arg1 == "Blizzard_StatusTrackingBar" and ForeverQuestXPDB then
            QueueQuestRefresh()
        end
    elseif event == "PLAYER_ENTERING_WORLD" then
        QueueQuestRefresh()
        if ForeverQuestXPDB and ForeverQuestXPDB.firstRunPending then
            C_Timer.After(0, ShowPendingSetupPopup)
        end
    elseif event == "PLAYER_REGEN_ENABLED" then
        ShowPendingSetupPopup()
    elseif event == "PLAYER_XP_UPDATE" then
        if arg1 == "player" then
            QueueXPBarRefresh()
        end
    elseif event == "CHAT_MSG_COMBAT_XP_GAIN" then
        if RecordKillXP(arg1) then
            QueueXPBarRefresh()
        end
    elseif event == "UPDATE_EXHAUSTION" then
        RefreshXPBars()
    elseif ForeverQuestXPDB then
        QueueQuestRefresh()
    end
end)
