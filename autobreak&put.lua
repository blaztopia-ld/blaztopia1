-- AutoBreak + AutoPut for Roblox "Own a World" (executor script, Delta).
-- Break: the game punches the tile in front of the character while input.punch is held
--        (SproutClient RenderStepped). This script keeps that flag set. Fallback: hold the keyboard punch key.
-- Put:   learns tiles from your own manual puts (Net: "place", x, y, item) and keeps re-sending the put to them.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer

local Config = {
    ToggleKey = Enum.KeyCode.RightAlt, -- keyboard toggle for Auto Break; the on-screen buttons work too
    RefreshInterval = 0.5,             -- break fallback only: re-send the key press
    PutInterval = 0.3,                 -- seconds between put passes over all tiles
    MaxTiles = 8,
}

local alive = true
local breakEnabled = false
local putEnabled = false
local connections = {}
local statusLabel = nil

local controller = nil
local fallbackKey = nil
local fallbackHeld = false

local tiles = {} -- list of { x, y, item }
local lastSeen = "none"
local netRemote = nil

local function track(connection)
    table.insert(connections, connection)
    return connection
end

-- Pure: adds a tile or updates its item. Returns "added", "updated" or "full".
local function addTile(list, x, y, item, maxTiles)
    for _, tile in ipairs(list) do
        if tile.x == x and tile.y == y then
            tile.item = item
            return "updated"
        end
    end
    if #list >= maxTiles then
        return "full"
    end
    table.insert(list, { x = x, y = y, item = item })
    return "added"
end

-- Pure: summary of the learned tiles plus the last Net message seen.
local function statusText(list, seen, remoteFound)
    local tilePart
    if not remoteFound then
        tilePart = "Put disabled: Net remote not found"
    elseif #list == 0 then
        tilePart = "No tile yet: put one block by hand"
    else
        local parts = {}
        for _, tile in ipairs(list) do
            table.insert(parts, string.format("%d,%d", tile.x, tile.y))
        end
        tilePart = "Tiles: " .. table.concat(parts, "  ")
    end
    return tilePart .. "\nLast Net: " .. seen
end

local function refreshStatus()
    if statusLabel then
        statusLabel.Text = statusText(tiles, lastSeen, netRemote ~= nil)
    end
end

-- Break ---------------------------------------------------------------

local function findController()
    if controller and type(controller.input) == "table" then
        return controller
    end
    controller = nil
    if not getgc then
        return nil
    end
    for _, candidate in ipairs(getgc(true)) do
        if type(candidate) == "table"
            and type(rawget(candidate, "castNearby")) == "function"
            and type(rawget(candidate, "state")) == "table"
            and type(rawget(candidate, "input")) == "table" then
            controller = candidate
            return controller
        end
    end
    return nil
end

-- KeyCode currently bound to "punch": Keybinds.map(settings.keys) maps KeyCode -> action name.
local function findPunchKey(c)
    local ok, keyCode = pcall(function()
        local sprout = ReplicatedStorage:WaitForChild("Sprout", 5)
        local keybinds = require(sprout:WaitForChild("Keybinds", 5))
        local keys = c and c.state and c.state.settings and c.state.settings.keys
        for code, action in pairs(keybinds.map(keys)) do
            if action == "punch" then
                return code
            end
        end
        return nil
    end)
    return ok and keyCode or nil
end

local function releaseFallback()
    if fallbackHeld and fallbackKey then
        VirtualInputManager:SendKeyEvent(false, fallbackKey, false, game)
    end
    fallbackHeld = false
end

local function holdPunch()
    local c = findController()
    if c then
        c.input.punch = true
        return
    end
    if not fallbackKey then
        fallbackKey = findPunchKey(nil)
    end
    if fallbackKey then
        VirtualInputManager:SendKeyEvent(true, fallbackKey, false, game)
        fallbackHeld = true
    end
end

local function releasePunch()
    local c = controller
    if c and type(c.input) == "table" then
        c.input.punch = false
        c.input.punchPressed = false
    end
    releaseFallback()
end

-- Put -----------------------------------------------------------------

local netOk, netResult = pcall(function()
    local sprout = ReplicatedStorage:WaitForChild("Sprout", 10)
    return sprout:WaitForChild("Net", 10):WaitForChild("Net", 10)
end)
if netOk and netResult then
    netRemote = netResult
else
    warn("[AutoBreakPut] ReplicatedStorage.Sprout.Net.Net not found: Auto Put disabled, Auto Break still works.")
end

local function onNetFire(action, x, y, item)
    if not alive then
        return
    end
    local seen = tostring(action)
    if action == "place" then
        seen = string.format("place (%s,%s,%s)", typeof(x), typeof(y), typeof(item))
    end
    local changed = seen ~= lastSeen
    lastSeen = seen
    if action == "place" and type(x) == "number" and type(y) == "number"
        and (type(item) == "number" or type(item) == "string") then
        local result = addTile(tiles, x, y, item, Config.MaxTiles)
        if result == "full" then
            lastSeen = "tile list full (" .. Config.MaxTiles .. "): clear first"
        end
        changed = true
    end
    if changed then
        refreshStatus()
    end
end

if netRemote then
    -- Passive hook: only reads your own Net messages, never changes or blocks anything.
    local wrap = newcclosure or function(fn)
        return fn
    end
    local namecallOriginal
    namecallOriginal = hookmetamethod(game, "__namecall", wrap(function(self, ...)
        if alive and self == netRemote and getnamecallmethod() == "FireServer" and not checkcaller() then
            task.defer(onNetFire, ...)
        end
        return namecallOriginal(self, ...)
    end))
end

-- GUI -----------------------------------------------------------------

local function getGuiParent()
    if gethui then
        local guiOk, container = pcall(gethui)
        if guiOk and container then
            return container
        end
    end
    local coreOk, coreGui = pcall(function()
        local service = game:GetService("CoreGui")
        local probe = Instance.new("Folder")
        probe.Parent = service
        probe:Destroy()
        return service
    end)
    if coreOk and coreGui then
        return coreGui
    end
    return LocalPlayer:WaitForChild("PlayerGui")
end

local PANEL_WIDTH = 200
local BAR_HEIGHT = 28
local BODY_HEIGHT = 170

local gui = Instance.new("ScreenGui")
gui.Name = "AutoBreakPutGui"
gui.ResetOnSpawn = false
gui.DisplayOrder = 999
gui.Parent = getGuiParent()

local panel = Instance.new("Frame")
panel.Size = UDim2.fromOffset(PANEL_WIDTH, BAR_HEIGHT + BODY_HEIGHT)
panel.Position = UDim2.new(0, 12, 0.5, -90)
panel.BackgroundColor3 = Color3.fromRGB(28, 28, 34)
panel.BorderSizePixel = 0
panel.Parent = gui
Instance.new("UICorner", panel).CornerRadius = UDim.new(0, 8)

local titleBar = Instance.new("Frame")
titleBar.Size = UDim2.new(1, 0, 0, BAR_HEIGHT)
titleBar.BackgroundColor3 = Color3.fromRGB(40, 40, 48)
titleBar.BorderSizePixel = 0
titleBar.Parent = panel
Instance.new("UICorner", titleBar).CornerRadius = UDim.new(0, 8)

local function makeBarButton(text, offsetFromRight)
    local barButton = Instance.new("TextButton")
    barButton.Size = UDim2.fromOffset(BAR_HEIGHT, BAR_HEIGHT)
    barButton.Position = UDim2.new(1, -BAR_HEIGHT * offsetFromRight, 0, 0)
    barButton.BackgroundTransparency = 1
    barButton.TextColor3 = Color3.fromRGB(235, 235, 240)
    barButton.Font = Enum.Font.GothamBold
    barButton.TextSize = 16
    barButton.Text = text
    barButton.Parent = titleBar
    return barButton
end

local closeButton = makeBarButton("X", 1)
local minimizeButton = makeBarButton("-", 2)

local dragHandle = Instance.new("TextLabel")
dragHandle.Size = UDim2.new(1, -BAR_HEIGHT * 2, 1, 0)
dragHandle.BackgroundTransparency = 1
dragHandle.TextColor3 = Color3.fromRGB(235, 235, 240)
dragHandle.Font = Enum.Font.GothamBold
dragHandle.TextSize = 13
dragHandle.Text = "AutoBreak + Put"
dragHandle.Active = true
dragHandle.Parent = titleBar

local body = Instance.new("Frame")
body.Position = UDim2.fromOffset(0, BAR_HEIGHT)
body.Size = UDim2.new(1, 0, 0, BODY_HEIGHT)
body.BackgroundTransparency = 1
body.Parent = panel

local layout = Instance.new("UIListLayout", body)
layout.Padding = UDim.new(0, 4)
layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
Instance.new("UIPadding", body).PaddingTop = UDim.new(0, 6)

local COLOR_OFF = Color3.fromRGB(170, 50, 50)
local COLOR_ON = Color3.fromRGB(46, 160, 67)
local COLOR_NEUTRAL = Color3.fromRGB(60, 70, 110)

local function makeButton(text, color)
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(1, -16, 0, 30)
    btn.BackgroundColor3 = color
    btn.TextColor3 = Color3.fromRGB(235, 235, 240)
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 13
    btn.Text = text
    btn.Parent = body
    Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 6)
    return btn
end

local breakButton = makeButton("Auto Break: OFF", COLOR_OFF)
local putButton = makeButton("Auto Put: OFF", COLOR_OFF)
local clearButton = makeButton("Clear tiles", COLOR_NEUTRAL)

statusLabel = Instance.new("TextLabel")
statusLabel.Size = UDim2.new(1, -16, 0, 52)
statusLabel.BackgroundTransparency = 1
statusLabel.TextColor3 = Color3.fromRGB(190, 190, 200)
statusLabel.Font = Enum.Font.Gotham
statusLabel.TextSize = 12
statusLabel.TextWrapped = true
statusLabel.TextXAlignment = Enum.TextXAlignment.Left
statusLabel.TextYAlignment = Enum.TextYAlignment.Top
statusLabel.Parent = body
refreshStatus()

local dragging = false
local dragStart = nil
local startPosition = nil

track(dragHandle.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true
        dragStart = input.Position
        startPosition = panel.Position
        local changed
        changed = input.Changed:Connect(function()
            if input.UserInputState == Enum.UserInputState.End then
                dragging = false
                changed:Disconnect()
            end
        end)
    end
end))

track(UserInputService.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - dragStart
        panel.Position = UDim2.new(startPosition.X.Scale, startPosition.X.Offset + delta.X,
            startPosition.Y.Scale, startPosition.Y.Offset + delta.Y)
    end
end))

-- Toggles -------------------------------------------------------------

local function setBreakEnabled(value)
    breakEnabled = value
    breakButton.Text = value and "Auto Break: ON" or "Auto Break: OFF"
    breakButton.BackgroundColor3 = value and COLOR_ON or COLOR_OFF
    if value then
        if not findController() then
            warn("[AutoBreak] Game controller not found: using the keyboard punch key as fallback.")
        end
        if controller then
            controller.input.punchPressed = true
        end
    else
        releasePunch()
    end
    print("[AutoBreak] " .. (value and "ON" or "OFF"))
end

local function setPutEnabled(value)
    if value and (not netRemote or #tiles == 0) then
        refreshStatus()
        return
    end
    putEnabled = value
    putButton.Text = value and "Auto Put: ON" or "Auto Put: OFF"
    putButton.BackgroundColor3 = value and COLOR_ON or COLOR_OFF
end

local function shutdown()
    if not alive then
        return
    end
    alive = false
    putEnabled = false
    setBreakEnabled(false)
    pcall(function()
        RunService:UnbindFromRenderStep("AutoBreak")
    end)
    for _, connection in ipairs(connections) do
        connection:Disconnect()
    end
    gui:Destroy()
end

local minimized = false
track(minimizeButton.MouseButton1Click:Connect(function()
    minimized = not minimized
    body.Visible = not minimized
    panel.Size = UDim2.fromOffset(PANEL_WIDTH, minimized and BAR_HEIGHT or BAR_HEIGHT + BODY_HEIGHT)
    minimizeButton.Text = minimized and "+" or "-"
end))

track(closeButton.MouseButton1Click:Connect(shutdown))

track(breakButton.MouseButton1Click:Connect(function()
    setBreakEnabled(not breakEnabled)
end))

track(putButton.MouseButton1Click:Connect(function()
    setPutEnabled(not putEnabled)
end))

track(clearButton.MouseButton1Click:Connect(function()
    table.clear(tiles)
    setPutEnabled(false)
    refreshStatus()
end))

track(UserInputService.InputBegan:Connect(function(input, processed)
    if not processed and input.KeyCode == Config.ToggleKey then
        setBreakEnabled(not breakEnabled)
    end
end))

-- Loops ---------------------------------------------------------------

-- Set the punch flag right before the game's own RenderStepped reads it.
RunService:BindToRenderStep("AutoBreak", Enum.RenderPriority.First.Value, function()
    if breakEnabled and controller then
        controller.input.punch = true
    end
end)

task.spawn(function()
    while alive do
        if breakEnabled then
            holdPunch()
        end
        task.wait(Config.RefreshInterval)
    end
end)

task.spawn(function()
    while alive do
        if putEnabled and netRemote then
            for _, tile in ipairs(tiles) do
                netRemote:FireServer("place", tile.x, tile.y, tile.item)
            end
        end
        task.wait(Config.PutInterval)
    end
end)

print("[AutoBreakPut] Ready. Auto Break: tap the button or press " .. Config.ToggleKey.Name
    .. ". Auto Put: put a block by hand to learn its tile, then turn it on.")