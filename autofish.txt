-- BlazTopia: auto fish mod menu for Roblox "Own a World" (executor script).
-- Menu with a Fish tab (ON/OFF, status, catches, budget, bait in use), a Settings tab (live options) and a Bait tab
-- (pick which owned bait to fish with, or pick a target fish and let the script choose the bait), minimize and close.
-- Flow, driven by the fishState phases the server sends: wear rod -> select bait -> cast (phase "charge") ->
-- hold the cast key for a perfect cast -> wait (phase "wait") -> bite (phase "reel") -> keep the bar under
-- the fish needle -> catch -> repeat. Mode "Learn" records what the game sends and shows.
-- Nothing marked UNKNOWN is guessed.
--
-- Revision notes (on top of the previous version):
--   * Target fish: TargetFish / TargetMutation make the script use the owned bait that raises that fish's bite weight
--     the most (the bait's favor table, the Epic-and-up bonus of chum, the boss bonus), ties broken by lure speed.
--     Choose it on the Bait tab (Target row). Bait choice order: BaitItemId, then target, then BaitPolicy.
--   * RespectSeasick (default false): when false the script never pauses for the Seasick attribute or the fishing
--     budget, so it keeps casting like a manual cast does. Also available as a toggle in the Settings tab.
--   * A missing reel UI no longer stops the bot at once; it counts as a failed cycle and the bot stops only after
--     MaxCastFailures failures in a row.
--   * If no bite arrives within BiteTimeout and the line is still out, the bot stops with a clear message instead of
--     idling silently (cancelling a cast from code is UNKNOWN).
--   * fishResult payloads are printed as [BlazTopia][RESULT] so the success field can be identified (UNKNOWN).
--   * The Budget / Catches text refreshes twice per second on its own loop instead of only between casts.
--   * Instant mode (toggle in Settings): removes the waits the client controls. Config.ReelInEarly and
--     Config.InstantFinish are hooks for server messages that are UNKNOWN until captured with Learn mode.

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer

local alive = true
local enabled = false

local Config = {
    Mode = "Run",               -- "Run" | "Learn"
    ToggleKey = Enum.KeyCode.RightControl,   -- starts and stops fishing
    MenuKey = Enum.KeyCode.RightShift,       -- shows and hides the menu
    PerfectCast = true,                      -- false = plain tap cast without the sweet-spot timing

    -- Step 1: the rod must be worn in the hand slot (state.inv.worn.hand, an item with .rod).
    -- UNKNOWN how the game wears items from code: wear the rod by hand, or fill function(controller).
    EquipRod = nil,

    -- Step 2: numeric item id of the bait to fish with (see Content.Fishing.BAITS), selected with controller.select(id).
    -- Examples: 5098 Static Grub, 5100 Jungle Beetle, 4662 Fishing Fly (all +8% lure speed).
    BaitItemId = nil,
    -- Bait choice when BaitItemId is nil and no target is set. "Fastest" = the owned bait with the highest lure
    -- speed (a shorter wait for a bite: the server waits base * (1 - lure speed)). "Game" = leave it to castNearby().
    BaitPolicy = "Fastest",
    -- Aim for one fish: its key in Content.Fishing.FISH, for example "koi", "golden", "shark" or "megalodon".
    -- The script then uses the owned bait that raises that fish's bite weight the most, breaking ties by lure speed.
    -- A fish only bites in its own kind of world. TargetMutation does the same for a mutation key such as "golden",
    -- "frozen" or "rainbow" (Config only, no menu row).
    TargetFish = nil,
    TargetMutation = nil,

    -- Step 4: perfect cast. The charge meter sweeps 0 -> 1 in `period` seconds and the server sends the sweet spot.
    -- The script holds the cast key until the meter sits in the middle of it. CastBias (seconds) shifts the release.
    CastBias = 0,
    ChargeSettle = 0.15,

    -- Step 5: false = the minigame starts by itself (phase "reel"). true = also send Reel In after a bite.
    ReelInOnBite = false,

    -- Steps 6 and 7: minigame. The bar rises while the cast key is held and slides back when released.
    Minigame = {
        Deadzone = 0.02,        -- fraction of the track around the ideal bar position where the input is left alone
        Smoothing = 0.5,        -- 0..1, how fast the bar speed estimate follows the measurements
        FishSmoothing = 0.2,    -- same for the fish needle, lower because the needle jitters during its wind-up
        HoldInput = "Key",      -- "Key" (the game's cast key) or "Mouse" (left button held)
    },

    BiteTimeout = 60,
    MinigameTimeout = 45,
    PhaseTimeout = 4,
    EndTimeout = 10,
    MaxCastFailures = 5,        -- also the number of failed minigames in a row before the bot stops
    LoopDelay = 0,              -- pause between two casts; 0 = next frame. canCast() still waits for the server
    PollInterval = 0,           -- 0 = check once per frame while waiting for phases, the floor of task.wait

    -- Instant mode: removes every wait the client controls (no charge settle, no loop delay, event-driven phases).
    -- The bite wait and the server-side catch are NOT affected: the server decides those (UNKNOWN if it can be skipped).
    Instant = false,
    -- UNKNOWN effect: with Instant on, also send "reelin" as soon as the cast lands instead of after the bite.
    ReelInEarly = false,
    -- UNKNOWN until the real finishing message is known from Learn mode. function(controller, reelPayload) -> boolean.
    -- Return true when the catch was completed without the minigame; return false (or leave nil) to play the minigame.
    InstantFinish = nil,

    -- Prints where the time of each cycle goes, as [BlazTopia][T] lines.
    Timeline = true,

    -- Rest handling ------------------------------------------------------------
    -- false = never pause for the Seasick attribute or the fishing budget (AutoRest and the margin are then unused).
    -- true  = pause while Seasick is active, and also before it when AutoRest is on.
    RespectSeasick = false,
    AutoRest = true,            -- only used when RespectSeasick is true: pause before Seasick, resume after the reset
    RestMargin = 180,           -- start resting when this many fishing seconds remain before Seasick

    -- Real values of the game, in seconds. nil = use the player attributes FishLimit / FishReset, and if those are
    -- missing too, the fallbacks 5400 / 1800. UNKNOWN until read from the [BUDGET] line of Learn mode.
    FishLimitOverride = nil,
    FishResetOverride = nil,

    -- Optional voluntary schedule: fish for SessionSeconds, then rest for SessionRestSeconds. nil = off.
    -- Example: SessionSeconds = 1500, SessionRestSeconds = 1860.
    SessionSeconds = nil,
    SessionRestSeconds = nil,
}

-- Pure helpers -------------------------------------------------------------

-- On the first rising sweep the middle of the sweet spot is reached after this many seconds of holding.
local function perfectHoldSeconds(sweet, period)
    return (sweet[1] + sweet[2]) / 2 * period
end

-- Returns remaining fishing seconds before Seasick and seconds until the counter resets.
local function fishBudget(fishTime, fishLast, fishLimit, fishReset, now)
    local limit = fishLimit or 5400
    local reset = fishReset or 1800
    local counting = type(fishTime) == "number" and type(fishLast) == "number" and (now - fishLast) <= reset
    local used = counting and fishTime or 0
    local secondsUntilReset = counting and (fishLast + reset - now) or 0
    return limit - used, secondsUntilReset
end

local function formatClock(seconds)
    seconds = math.max(0, math.floor(seconds))
    return ("%d:%02d"):format(seconds // 60, seconds % 60)
end

-- Waiting helper -----------------------------------------------------------

local Helpers = {}

function Helpers.waitUntil(predicate, timeout)
    local deadline = os.clock() + timeout
    while enabled and os.clock() < deadline do
        if predicate() then
            return true
        end
        task.wait(Config.PollInterval)
    end
    return false
end

-- Game state (from SproutClient.CastPrompt) ---------------------------------

local Items = nil
do
    local sprout = ReplicatedStorage:FindFirstChild("Sprout")
    local module = sprout and sprout:FindFirstChild("Items")
    if module then
        local ok, result = pcall(require, module)
        if ok then
            Items = result
        end
    end
end

local controller = nil
local controllerWarned = false

-- The controller is the table CastPrompt receives as its first argument: it has state, fishing, castNearby.
local function findController()
    if controller and type(controller.state) == "table" and type(controller.castNearby) == "function" then
        return controller
    end
    controller = nil
    if not getgc then
        if not controllerWarned then
            warn("[BlazTopia] Executor lacks getgc: cannot locate the game controller.")
            controllerWarned = true
        end
        return nil
    end
    for _, candidate in ipairs(getgc(true)) do
        if type(candidate) == "table"
            and type(rawget(candidate, "castNearby")) == "function"
            and type(rawget(candidate, "state")) == "table" then
            controller = candidate
            controllerWarned = false
            print("[BlazTopia] Game controller found.")
            return controller
        end
    end
    if not controllerWarned then
        warn("[BlazTopia] Game controller not found (table with castNearby and state).")
        controllerWarned = true
    end
    return nil
end

local function itemById(id)
    if not Items then
        return nil
    end
    local ok, item = pcall(Items.get, id)
    if ok and type(item) == "table" then
        return item
    end
    return nil
end

local function getWornHandItem(c)
    local inventory = c.state.inv or {}
    local worn = inventory.worn or {}
    return itemById(worn.hand or 0)
end

local function wornRodReady(c)
    local item = getWornHandItem(c)
    return item ~= nil and item.rod ~= nil
end

-- Conditions castNearby() checks before it does anything, plus the activity check pause.
local function canCast(c)
    if c.state.world == nil or c.fishing or c.spectating then
        return false
    end
    if c.me and c.me.dead then
        return false
    end
    return not c.state.activityPaused
end

-- Content.Fishing holds every rod, bait and fish with their stats (lure speed, luck, ...).
local FishingContent = nil
do
    local sprout = ReplicatedStorage:FindFirstChild("Sprout")
    local content = sprout and sprout:FindFirstChild("Content")
    local module = content and content:FindFirstChild("Fishing")
    if module then
        local ok, result = pcall(require, module)
        if ok then
            FishingContent = result
        end
    end
end

local function findFishByKey(key)
    if not (FishingContent and FishingContent.FISH and key) then
        return nil
    end
    for _, fish in ipairs(FishingContent.FISH) do
        if fish.key == key then
            return fish
        end
    end
    return nil
end

-- How much a bait raises the bite weight of the target fish and the chance of the target mutation.
local function targetScore(bait, fish, mutationKey)
    local score = 1
    if fish then
        score = score * ((bait.favor and bait.favor[fish.key]) or 1)
        if (fish.rarity or 1) >= 4 and bait.rare then
            score = score * bait.rare
        end
        if fish.boss and bait.boss then
            score = score * bait.boss
        end
    end
    if mutationKey and bait.mut then
        score = score * (bait.mut[mutationKey] or bait.mut.all or 1)
    end
    return score
end

-- Among the baits you own, the one with the highest primary(bait); ties go to the higher secondary(bait), then to
-- the lower tier. Returns the item id, or nil when you own none.
local function bestOwnedBait(c, primary, secondary)
    if not (FishingContent and FishingContent.BAITS) then
        return nil
    end
    local owned = {}
    for _, stack in ipairs((c.state.inv or {}).inv or {}) do
        owned[stack[1]] = (owned[stack[1]] or 0) + stack[2]
    end
    local best, bestFirst, bestSecond, bestTier = nil, -math.huge, -math.huge, math.huge
    for _, bait in ipairs(FishingContent.BAITS) do
        if (owned[bait.id] or 0) > 0 then
            local first, second, tier = primary(bait), secondary(bait), bait.tier or 0
            if first > bestFirst
                or (first == bestFirst and (second > bestSecond or (second == bestSecond and tier < bestTier))) then
                best, bestFirst, bestSecond, bestTier = bait.id, first, second, tier
            end
        end
    end
    return best
end

local warnedTarget = nil

-- Bait for this cast: the one that favours the target fish / mutation when one is set, else the fastest lure.
local function pickBait(c)
    local fish = findFishByKey(Config.TargetFish)
    if Config.TargetFish and not fish and warnedTarget ~= Config.TargetFish then
        warnedTarget = Config.TargetFish
        warn("[BlazTopia] TargetFish \"" .. tostring(Config.TargetFish) .. "\" is not a fish key in Content.Fishing.FISH.")
    end
    local mutationKey = Config.TargetMutation
    if fish or mutationKey then
        return bestOwnedBait(c, function(bait)
            return targetScore(bait, fish, mutationKey)
        end, function(bait)
            return bait.lure or 0
        end)
    end
    return bestOwnedBait(c, function(bait)
        return bait.lure or 0
    end, function()
        return 0
    end)
end

-- Units of one owned bait, counted over every stack of the inventory.
local function ownedBaitCount(c, id)
    local total = 0
    for _, stack in ipairs((c.state.inv or {}).inv or {}) do
        if stack[1] == id then
            total = total + stack[2]
        end
    end
    return total
end

-- Display name of a bait. UNKNOWN which field holds it: item.name and bait.name are tried, else "Bait <id>".
local function baitLabel(bait)
    local item = itemById(bait.id)
    local name = (item and item.name) or bait.name
    return type(name) == "string" and name or ("Bait " .. tostring(bait.id))
end

local function baitNameById(id)
    local entry = FishingContent and FishingContent.BY_ID and FishingContent.BY_ID[id]
    return entry and baitLabel(entry) or tostring(id)
end

-- Owned baits as { id, name, count, lure, tier }, best lure speed first.
local function listOwnedBaits(c)
    local result = {}
    if not (FishingContent and FishingContent.BAITS) then
        return result
    end
    for _, bait in ipairs(FishingContent.BAITS) do
        local count = ownedBaitCount(c, bait.id)
        if count > 0 then
            result[#result + 1] = {
                id = bait.id,
                name = baitLabel(bait),
                count = count,
                lure = bait.lure or 0,
                tier = bait.tier or 0,
            }
        end
    end
    table.sort(result, function(a, b)
        if a.lure ~= b.lure then
            return a.lure > b.lure
        end
        return a.tier < b.tier
    end)
    return result
end

-- Seasick budget (from SproutClient.DebuffBar) ------------------------------

local function readFishBudget()
    return fishBudget(
        LocalPlayer:GetAttribute("FishTime"),
        LocalPlayer:GetAttribute("FishLast"),
        Config.FishLimitOverride or LocalPlayer:GetAttribute("FishLimit"),
        Config.FishResetOverride or LocalPlayer:GetAttribute("FishReset"),
        workspace:GetServerTimeNow()
    )
end

-- Seconds still to rest because of the game's own limit, or 0 when fishing is allowed.
-- With RespectSeasick off this always returns 0, so the bot behaves like a manual cast.
local function restSecondsLeft()
    if not Config.RespectSeasick then
        return 0
    end
    local now = workspace:GetServerTimeNow()
    local seasickEnds = LocalPlayer:GetAttribute("Seasick")
    if type(seasickEnds) == "number" and now < seasickEnds then
        return math.ceil(seasickEnds - now)
    end
    if not Config.AutoRest then
        return 0
    end
    local remaining, secondsUntilReset = readFishBudget()
    if remaining <= Config.RestMargin then
        return math.max(1, math.ceil(secondsUntilReset))
    end
    return 0
end

-- Voluntary session schedule ------------------------------------------------

local Session = { startedAt = nil, restUntil = nil }

local function sessionRestLeft()
    if not (Config.SessionSeconds and Config.SessionRestSeconds) then
        return 0
    end
    local now = os.clock()
    if Session.restUntil then
        if now < Session.restUntil then
            return math.ceil(Session.restUntil - now)
        end
        Session.restUntil = nil
        Session.startedAt = now
        return 0
    end
    if not Session.startedAt then
        Session.startedAt = now
    end
    if now - Session.startedAt >= Config.SessionSeconds then
        Session.restUntil = now + Config.SessionRestSeconds
        return Config.SessionRestSeconds
    end
    return 0
end

-- Learn mode ---------------------------------------------------------------

local function serialize(value, depth)
    local kind = typeof(value)
    if kind == "string" then
        return ("%q"):format(value)
    end
    if kind ~= "table" then
        return tostring(value)
    end
    if depth <= 0 then
        return "{...}"
    end
    local keys = {}
    for key in pairs(value) do
        keys[#keys + 1] = key
    end
    table.sort(keys, function(a, b)
        return tostring(a) < tostring(b)
    end)
    local parts = {}
    for i, key in ipairs(keys) do
        if i > 20 then
            parts[#parts + 1] = "..."
            break
        end
        parts[#parts + 1] = tostring(key) .. "=" .. serialize(value[key], depth - 1)
    end
    return "{" .. table.concat(parts, ", ") .. "}"
end

local function describeLogArgs(args)
    local parts = {}
    for i = 1, args.n do
        local text = serialize(args[i], 3)
        if #text > 300 then
            text = text:sub(1, 300) .. "..."
        end
        parts[i] = text
    end
    return table.concat(parts, ", ")
end

local NOISY_EVENTS = {}
for _, name in ipairs({
    "collect", "tile", "hit", "punch", "blast", "playerAdd", "playerDel", "playerWarp", "emote", "typing",
    "dropAdd", "dropDel", "pickupFly", "hurt", "look", "walkbox", "steam", "web", "lightning", "cloudRain",
    "blockFx", "skyLantern", "magSuck", "gemAward", "scytheText", "equipment", "guitar", "sinkFx",
    "infection", "egged", "playerName", "seat", "donorJoin", "sfx", "sys", "brb",
}) do
    NOISY_EVENTS[name] = true
end

local function isNoisy(args)
    return type(args[1]) == "string" and NOISY_EVENTS[args[1]] == true
end

local function startLearnMode()
    if hookmetamethod and getnamecallmethod and newcclosure and checkcaller then
        local original
        original = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
            local method = getnamecallmethod()
            if (method == "FireServer" or method == "InvokeServer") and not checkcaller() then
                local args = table.pack(...)
                if self.Name ~= "Pos" and not isNoisy(args) then
                    print(("[BlazTopia][OUT] %s:%s(%s)"):format(self:GetFullName(), method, describeLogArgs(args)))
                end
            end
            return original(self, ...)
        end))
    else
        warn("[BlazTopia] Executor lacks hookmetamethod/getnamecallmethod/newcclosure/checkcaller: outgoing calls will not be logged.")
    end

    local function watchRemote(remote)
        if remote:IsA("RemoteEvent") and remote.Name ~= "Pos" then
            remote.OnClientEvent:Connect(function(...)
                local args = table.pack(...)
                if not isNoisy(args) then
                    print(("[BlazTopia][IN] %s(%s)"):format(remote:GetFullName(), describeLogArgs(args)))
                end
            end)
        end
    end
    for _, instance in ipairs(game:GetDescendants()) do
        watchRemote(instance)
    end
    game.DescendantAdded:Connect(watchRemote)

    LocalPlayer.PlayerGui.DescendantAdded:Connect(function(descendant)
        if descendant:IsA("ScreenGui") or descendant:IsA("Frame") or descendant:IsA("ImageLabel") then
            print(("[BlazTopia][GUI+] %s (%s)"):format(descendant:GetFullName(), descendant.ClassName))
        end
    end)

    task.spawn(function()
        local last = {}
        while true do
            local c = findController()
            if c then
                local inventory = c.state.inv or {}
                local worn = inventory.worn or {}
                local snapshot = {
                    fishing = tostring(c.fishing),
                    spectating = tostring(c.spectating),
                    selected = tostring(c.state.selected),
                    hand = tostring(worn.hand),
                    world = tostring(c.state.world ~= nil),
                    activityPaused = tostring(c.state.activityPaused),
                    dead = tostring(c.me ~= nil and c.me.dead ~= nil),
                }
                for key, value in pairs(snapshot) do
                    if last[key] ~= value then
                        print(("[BlazTopia][STATE] %s = %s"):format(key, value))
                        if key == "fishing" then
                            print(("[BlazTopia][BUDGET] FishTime=%s FishLast=%s FishLimit=%s FishReset=%s Seasick=%s now=%s"):format(
                                tostring(LocalPlayer:GetAttribute("FishTime")),
                                tostring(LocalPlayer:GetAttribute("FishLast")),
                                tostring(LocalPlayer:GetAttribute("FishLimit")),
                                tostring(LocalPlayer:GetAttribute("FishReset")),
                                tostring(LocalPlayer:GetAttribute("Seasick")),
                                tostring(workspace:GetServerTimeNow())
                            ))
                        end
                        last[key] = value
                    end
                end
            end
            task.wait(0.1)
        end
    end)

    print("[BlazTopia] Learn mode on. Fish once by hand through every step, including the minigame, then send the output.")
end

-- Run mode: fishing events ---------------------------------------------------

local function getNet()
    local sprout = ReplicatedStorage:FindFirstChild("Sprout")
    local folder = sprout and sprout:FindFirstChild("Net")
    return folder and folder:FindFirstChild("Net")
end

local Fishing = { phase = nil, payload = nil, seq = 0, bites = 0, connection = nil }

local timelineLast = nil
local timelineCycleStart = nil

-- One line per server event with the seconds since the previous one, so a cycle splits into idle gap
-- (fishResult -> charge), meter hold (charge -> wait), bite wait (wait -> reel) and minigame (reel -> fishResult).
local function logTimeline(name, first)
    if not Config.Timeline then
        return
    end
    local label = nil
    if name == "fishState" and type(first) == "table" then
        label = "fishState:" .. tostring(first.phase)
    elseif name == "fishResult" or (name == "fishBite" and first == LocalPlayer.UserId) then
        label = name
    end
    if not label then
        return
    end
    local now = os.clock()
    print(("[BlazTopia][T] %-18s +%.2fs"):format(label, timelineLast and now - timelineLast or 0))
    timelineLast = now
    if not timelineCycleStart and (label == "fishState:charge" or label == "fishState:wait") then
        timelineCycleStart = now
    elseif label == "fishResult" and timelineCycleStart then
        print(("[BlazTopia][T] cycle total %.2fs"):format(now - timelineCycleStart))
        timelineCycleStart = nil
    end
end

function Fishing.start()
    if Fishing.connection then
        return true
    end
    local net = getNet()
    if not net then
        warn("[BlazTopia] Sprout.Net.Net not found: cannot follow the fishing phases.")
        return false
    end
    Fishing.connection = net.OnClientEvent:Connect(function(name, first)
        logTimeline(name, first)
        if name == "fishResult" then
            -- The success field of this payload is UNKNOWN: read it from this line.
            print("[BlazTopia][RESULT] " .. serialize(first, 3))
        end
        if name == "fishState" and type(first) == "table" then
            Fishing.payload = first
            Fishing.phase = first.phase
            Fishing.seq = Fishing.seq + 1
        elseif name == "fishBite" and first == LocalPlayer.UserId then
            Fishing.bites = Fishing.bites + 1
        end
    end)
    return true
end

function Fishing.stop()
    if Fishing.connection then
        Fishing.connection:Disconnect()
        Fishing.connection = nil
    end
end

local function waitForPhase(afterSeq, phases, timeout)
    local found = nil
    Helpers.waitUntil(function()
        if Fishing.seq > afterSeq and phases[Fishing.phase] then
            found = Fishing.payload
            return true
        end
        return false
    end, timeout)
    return found
end

-- Input -----------------------------------------------------------------------

local heldWith = nil -- the KeyCode or "Mouse" currently held down

local function holdKeyCode()
    local name = controller and controller.castKeyName or "F"
    local ok, keyCode = pcall(function()
        return Enum.KeyCode[name]
    end)
    return ok and keyCode or nil
end

local function setHold(shouldHold)
    if shouldHold then
        if heldWith then
            return
        end
        local keyCode = Config.Minigame.HoldInput == "Key" and holdKeyCode() or nil
        if keyCode then
            VirtualInputManager:SendKeyEvent(true, keyCode, false, game)
            heldWith = keyCode
        else
            local camera = workspace.CurrentCamera
            local center = camera and camera.ViewportSize / 2 or Vector2.new(0, 0)
            VirtualInputManager:SendMouseButtonEvent(center.X, center.Y, 0, true, game, 0)
            heldWith = "Mouse"
        end
    else
        if not heldWith then
            return
        end
        if heldWith == "Mouse" then
            local camera = workspace.CurrentCamera
            local center = camera and camera.ViewportSize / 2 or Vector2.new(0, 0)
            VirtualInputManager:SendMouseButtonEvent(center.X, center.Y, 0, false, game, 0)
        else
            VirtualInputManager:SendKeyEvent(false, heldWith, false, game)
        end
        heldWith = nil
    end
end

-- Step 4: hold until the charge meter sits in the middle of the sweet spot, then release (the game sends "cast").
local function perfectCast(payload)
    local sweet, period = payload.sweet, payload.period
    if not Config.PerfectCast then
        setHold(true)
        task.wait(0.05)
        setHold(false)
        return
    end
    local settle = Config.Instant and 0 or Config.ChargeSettle
    if settle > 0 then
        task.wait(settle)
    end
    if type(sweet) ~= "table" or type(period) ~= "number" or period <= 0 then
        warn("[BlazTopia] The charge phase has no sweet spot or period: casting without perfect timing.")
        setHold(true)
        task.wait(0.05)
        setHold(false)
        return
    end
    local hold = math.max(0.05, perfectHoldSeconds(sweet, period) + Config.CastBias)
    setHold(true)
    local started = os.clock()
    while enabled and os.clock() - started < hold do
        RunService.Heartbeat:Wait()
    end
    setHold(false)
end

-- Steps 6 and 7: the reel minigame -----------------------------------------------
-- Bar physics, from FishReel.step: holding accelerates the bar to the right at PUSH, releasing accelerates it to the
-- left at `pull` (3.1 for a heavy fish, times 0.85 for a sturdy rod, else 2.1). Speed is capped at 1.6 and there is
-- no friction, so the bar has to be braked in advance. The fish glides toward a target and does not react to the bar.

local PUSH = 2.4
local PULL = 2.1
local HEAVY_PULL = 3.1
local STURDY_FACTOR = 0.85

-- Where the bar centre would stop, relative to the fish, if it started braking right now.
local function restOffset(offset, relativeVelocity, push, pull)
    if relativeVelocity > 0 then
        return offset + relativeVelocity * relativeVelocity / (2 * pull)
    end
    return offset - relativeVelocity * relativeVelocity / (2 * push)
end

-- Bang-bang control with a braking prediction: hold when the bar would stop left of the fish, release when it
-- would stop right of it, and keep the current input inside the deadzone to avoid chatter.
local function decideHoldPredictive(offset, relativeVelocity, push, pull, deadzone, currentlyHolding)
    local rest = restOffset(offset, relativeVelocity, push, pull)
    if rest > deadzone then
        return false
    end
    if rest < -deadzone then
        return true
    end
    return currentlyHolding
end

-- ReelZone is the bar (left edge and width as scale of the track), FishNeedle the fish (centre as scale).
-- A second FishNeedle exists in the "decoy" phase; the real one is created first.
local function findReelUi()
    local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
    local panel = playerGui and playerGui:FindFirstChild("ReelPanel", true)
    local zone = panel and panel:FindFirstChild("ReelZone", true)
    local track = zone and zone.Parent
    if not track then
        return nil, nil
    end
    for _, child in ipairs(track:GetChildren()) do
        if child.Name == "FishNeedle" then
            return zone, child
        end
    end
    return zone, nil
end

-- Returns true when the reel UI appeared and was followed until it closed.
local function runMinigame()
    local settings = Config.Minigame
    local payload = Fishing.phase == "reel" and Fishing.payload or {}
    local pull = (payload.heavy and HEAVY_PULL or PULL) * (payload.sturdy and STURDY_FACTOR or 1)
    local deadline = os.clock() + Config.MinigameTimeout
    local started = false
    local zone, needle = nil, nil
    local previousCenter, previousFish, previousTime = nil, nil, nil
    local barVelocity, fishVelocity = 0, 0
    local lastFish = 0.5
    while enabled and os.clock() < deadline do
        if not (zone and zone:IsDescendantOf(game)) or not (needle and needle:IsDescendantOf(game)) then
            zone, needle = findReelUi()
        end
        if zone then
            started = true
            local now = os.clock()
            local center = zone.Position.X.Scale + zone.Size.X.Scale / 2
            local fishVisible = needle ~= nil and needle.Visible
            if fishVisible then
                lastFish = needle.Position.X.Scale
            end
            if not previousTime then
                previousCenter, previousFish, previousTime = center, lastFish, now
            elseif now - previousTime >= 0.004 then
                local dt = now - previousTime
                barVelocity = barVelocity + ((center - previousCenter) / dt - barVelocity) * settings.Smoothing
                local rawFish = fishVisible and (lastFish - previousFish) / dt or 0
                fishVelocity = fishVelocity + (rawFish - fishVelocity) * settings.FishSmoothing
                previousCenter, previousFish, previousTime = center, lastFish, now
            end
            setHold(decideHoldPredictive(
                center - lastFish,
                barVelocity - fishVelocity,
                PUSH,
                pull,
                settings.Deadzone,
                heldWith ~= nil
            ))
        elseif started then
            break
        end
        RunService.Heartbeat:Wait()
    end
    setHold(false)
    return started
end

local castFailures = 0
local minigameFailures = 0
local Stats = { catches = 0, bait = "game's choice" }

local function fishOnce()
    local c = findController()
    if not c or not Fishing.start() then
        return false
    end

    -- Step 1: rod worn in the hand slot.
    if not wornRodReady(c) then
        if Config.EquipRod then
            Config.EquipRod(c)
            Helpers.waitUntil(function()
                return wornRodReady(c)
            end, 3)
        end
        if not wornRodReady(c) then
            warn("[BlazTopia] No rod worn in the hand slot. Wear one by hand or fill Config.EquipRod (UNKNOWN).")
            return false
        end
    end
    if not enabled then
        return true
    end

    -- Step 2: bait. BaitItemId wins, then the target fish / mutation, then BaitPolicy "Fastest".
    local baitId = Config.BaitItemId
    if baitId and ownedBaitCount(c, baitId) == 0 then
        warn("[BlazTopia] The chosen bait is used up: falling back to the automatic choice.")
        Config.BaitItemId = nil
        baitId = nil
    end
    if not baitId and (Config.TargetFish or Config.TargetMutation or Config.BaitPolicy == "Fastest") then
        baitId = pickBait(c)
    end
    Stats.bait = baitId and baitNameById(baitId) or "game's choice"
    if baitId and c.state.selected ~= baitId then
        c.select(baitId)
        Helpers.waitUntil(function()
            return c.state.selected == baitId
        end, 3)
        if c.state.selected ~= baitId then
            warn("[BlazTopia] Could not select bait item " .. tostring(baitId) .. " (none left?): the game picks one itself.")
        end
    end
    if not enabled then
        return true
    end

    -- Step 3: cast. The server answers with phase "charge" (or straight to "wait" for rods without a meter).
    if not Helpers.waitUntil(function()
        return canCast(c)
    end, 5) then
        return true
    end
    local mark = Fishing.seq
    c.castNearby()
    local started = waitForPhase(mark, { charge = true, wait = true }, Config.PhaseTimeout)
    if not started then
        castFailures = castFailures + 1
        if castFailures >= Config.MaxCastFailures then
            warn("[BlazTopia] The cast did nothing " .. castFailures .. " times. Stand next to water, wear a rod and own some bait.")
            castFailures = 0
            return false
        end
        return true
    end
    castFailures = 0

    -- Step 4: perfect cast.
    if started.phase == "charge" then
        mark = Fishing.seq
        perfectCast(started)
        local landed = waitForPhase(mark, { wait = true, reel = true }, Config.PhaseTimeout)
        if not landed then
            return true
        end
        print(("[BlazTopia] Cast landed, perfect = %s"):format(tostring(landed.sweet ~= nil and landed.sweet ~= false)))
    end
    if not enabled then
        return true
    end

    -- Step 5: wait for the bite; the server then switches to phase "reel".
    local bitesAtStart = Fishing.bites
    local reelInSent = false
    local reel = nil
    Helpers.waitUntil(function()
        if not reelInSent and ((Config.ReelInOnBite and Fishing.bites > bitesAtStart)
            or (Config.Instant and Config.ReelInEarly)) then
            reelInSent = true
            c.send("fishReel", "reelin")
        end
        if Fishing.seq > mark then
            if Fishing.phase == "reel" then
                reel = Fishing.payload
                return true
            end
            if Fishing.phase == "done" then
                return true
            end
        end
        return false
    end, Config.BiteTimeout)
    if enabled and not reel and c.fishing and Fishing.phase ~= "done" then
        -- Cancelling a cast from code is UNKNOWN, so stop instead of idling in canCast() forever.
        warn("[BlazTopia] No bite within BiteTimeout and the line is still out. Reel in by hand, then press ON.")
        return false
    end
    if not reel or not enabled then
        return true
    end

    -- Instant finish hook (UNKNOWN message, filled by the user): skips the minigame when it reports success.
    if Config.Instant and Config.InstantFinish then
        local ok, finished = pcall(Config.InstantFinish, c, reel)
        if not ok then
            warn("[BlazTopia] InstantFinish error: " .. tostring(finished))
        elseif finished then
            Helpers.waitUntil(function()
                return not c.fishing
            end, Config.EndTimeout)
            if not c.fishing then
                Stats.catches = Stats.catches + 1
                return true
            end
        end
    end

    -- Steps 6 and 7: minigame, then wait for the game to finish the catch.
    if not runMinigame() then
        minigameFailures = minigameFailures + 1
        warn(("[BlazTopia] The reel minigame UI (ReelPanel / ReelZone) was not found (%d in a row)."):format(minigameFailures))
        Helpers.waitUntil(function()
            return not c.fishing
        end, Config.EndTimeout)
        if minigameFailures >= Config.MaxCastFailures then
            minigameFailures = 0
            return false
        end
        return true
    end
    minigameFailures = 0
    Helpers.waitUntil(function()
        return not c.fishing
    end, Config.EndTimeout)
    Stats.catches = Stats.catches + 1
    return true
end

-- Menu ---------------------------------------------------------------------

local SETTINGS_ROWS = 11
local MENU_WIDTH = 260
local TITLE_HEIGHT = 30
local TAB_HEIGHT = 26
local ROW_HEIGHT = 28
local CONTENT_HEIGHT = SETTINGS_ROWS * ROW_HEIGHT + 12
local MENU_HEIGHT = TITLE_HEIGHT + TAB_HEIGHT + CONTENT_HEIGHT

local Theme = {
    Background = Color3.fromRGB(22, 20, 26),
    Title = Color3.fromRGB(34, 30, 40),
    Accent = Color3.fromRGB(255, 122, 36),
    Idle = Color3.fromRGB(58, 54, 66),
    Good = Color3.fromRGB(46, 160, 67),
    Bad = Color3.fromRGB(170, 50, 50),
    Text = Color3.fromRGB(235, 235, 240),
    Muted = Color3.fromRGB(170, 170, 180),
}

local function clampToViewport(position, size, viewport)
    return Vector2.new(
        math.clamp(position.X, 0, math.max(0, viewport.X - size.X)),
        math.clamp(position.Y, 0, math.max(0, viewport.Y - size.Y))
    )
end

local function getGuiParent()
    if gethui then
        local ok, container = pcall(gethui)
        if ok and container then
            return container
        end
    end
    local ok, coreGui = pcall(function()
        local service = game:GetService("CoreGui")
        local probe = Instance.new("Folder")
        probe.Parent = service
        probe:Destroy()
        return service
    end)
    if ok and coreGui then
        return coreGui
    end
    return LocalPlayer:WaitForChild("PlayerGui")
end

local function makeText(className, parent, text, size, position)
    local object = Instance.new(className)
    object.Text = text
    object.Size = size
    object.Position = position
    object.BackgroundTransparency = 1
    object.Font = Enum.Font.GothamMedium
    object.TextSize = 14
    object.TextColor3 = Theme.Text
    object.Parent = parent
    return object
end

local function makeButton(parent, text, size, position, color)
    local button = makeText("TextButton", parent, text, size, position)
    button.BackgroundTransparency = 0
    button.BackgroundColor3 = color
    button.BorderSizePixel = 0
    button.AutoButtonColor = true
    Instance.new("UICorner", button).CornerRadius = UDim.new(0, 6)
    return button
end

local function isPointerInput(input)
    return input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch
end

local function roundTo(value, places)
    local factor = 10 ^ places
    return math.floor(value * factor + 0.5) / factor
end

local function createMenu(options)
    local connections = {}
    local function connect(signal, handler)
        connections[#connections + 1] = signal:Connect(handler)
    end

    local gui = Instance.new("ScreenGui")
    gui.Name = options.Name
    gui.ResetOnSpawn = false
    gui.IgnoreGuiInset = true
    gui.DisplayOrder = 999
    gui.Parent = getGuiParent()

    local main = Instance.new("Frame")
    main.Size = UDim2.fromOffset(MENU_WIDTH, MENU_HEIGHT)
    main.Position = UDim2.fromOffset(40, 100)
    main.BackgroundColor3 = Theme.Background
    main.BorderSizePixel = 0
    main.ClipsDescendants = true
    main.Active = true
    main.Parent = gui
    Instance.new("UICorner", main).CornerRadius = UDim.new(0, 8)
    local stroke = Instance.new("UIStroke")
    stroke.Color = Theme.Accent
    stroke.Thickness = 1
    stroke.Parent = main

    -- Title bar
    local titleBar = Instance.new("Frame")
    titleBar.Size = UDim2.fromOffset(MENU_WIDTH, TITLE_HEIGHT)
    titleBar.BackgroundColor3 = Theme.Title
    titleBar.BorderSizePixel = 0
    titleBar.Parent = main

    local titleLabel = makeText("TextLabel", titleBar, options.Title, UDim2.fromOffset(MENU_WIDTH - 70, TITLE_HEIGHT), UDim2.fromOffset(12, 0))
    titleLabel.TextXAlignment = Enum.TextXAlignment.Left
    titleLabel.Font = Enum.Font.GothamBold
    titleLabel.TextSize = 16
    titleLabel.TextColor3 = Theme.Accent

    local minimizeButton = makeButton(titleBar, "-", UDim2.fromOffset(24, 20), UDim2.fromOffset(MENU_WIDTH - 58, 5), Theme.Idle)
    local closeButton = makeButton(titleBar, "X", UDim2.fromOffset(24, 20), UDim2.fromOffset(MENU_WIDTH - 30, 5), Theme.Bad)

    -- Tabs
    local tabBar = Instance.new("Frame")
    tabBar.Size = UDim2.fromOffset(MENU_WIDTH, TAB_HEIGHT)
    tabBar.Position = UDim2.fromOffset(0, TITLE_HEIGHT)
    tabBar.BackgroundColor3 = Theme.Title
    tabBar.BorderSizePixel = 0
    tabBar.Parent = main

    local content = Instance.new("Frame")
    content.Size = UDim2.fromOffset(MENU_WIDTH, CONTENT_HEIGHT)
    content.Position = UDim2.fromOffset(0, TITLE_HEIGHT + TAB_HEIGHT)
    content.BackgroundTransparency = 1
    content.Parent = main

    local tabButtons, pages = {}, {}
    local function selectTab(name)
        for tabName, page in pairs(pages) do
            page.Visible = tabName == name
            tabButtons[tabName].BackgroundColor3 = tabName == name and Theme.Accent or Theme.Idle
        end
    end
    local function addTab(name, index, count)
        local width = MENU_WIDTH / count
        local button = makeButton(tabBar, name, UDim2.fromOffset(width - 8, TAB_HEIGHT - 6), UDim2.fromOffset(4 + (index - 1) * width, 3), Theme.Idle)
        button.TextSize = 13
        local page = Instance.new("Frame")
        page.Size = UDim2.fromOffset(MENU_WIDTH, CONTENT_HEIGHT)
        page.BackgroundTransparency = 1
        page.Parent = content
        tabButtons[name] = button
        pages[name] = page
        connect(button.MouseButton1Click, function()
            selectTab(name)
        end)
        return page
    end

    local fishPage = addTab("Fish", 1, 3)
    local settingsPage = addTab("Settings", 2, 3)
    local baitPage = addTab("Bait", 3, 3)

    -- Fish tab
    local toggleButton = makeButton(fishPage, "OFF", UDim2.fromOffset(MENU_WIDTH - 24, 40), UDim2.fromOffset(12, 10), Theme.Bad)
    toggleButton.TextSize = 18
    toggleButton.Font = Enum.Font.GothamBold

    local statusLabel = makeText("TextLabel", fishPage, "Ready", UDim2.fromOffset(MENU_WIDTH - 24, 20), UDim2.fromOffset(12, 58))
    statusLabel.TextXAlignment = Enum.TextXAlignment.Left
    statusLabel.TextSize = 13
    statusLabel.TextTruncate = Enum.TextTruncate.AtEnd

    local infoLabel = makeText("TextLabel", fishPage, "Catches 0", UDim2.fromOffset(MENU_WIDTH - 24, 20), UDim2.fromOffset(12, 80))
    infoLabel.TextXAlignment = Enum.TextXAlignment.Left
    infoLabel.TextSize = 12
    infoLabel.TextColor3 = Theme.Muted
    infoLabel.TextTruncate = Enum.TextTruncate.AtEnd

    local hintLabel = makeText("TextLabel", fishPage, ("%s: fishing   %s: hide menu"):format(Config.ToggleKey.Name, Config.MenuKey.Name), UDim2.fromOffset(MENU_WIDTH - 24, 20), UDim2.fromOffset(12, 110))
    hintLabel.TextXAlignment = Enum.TextXAlignment.Left
    hintLabel.TextSize = 11
    hintLabel.TextColor3 = Theme.Muted
    hintLabel.TextTruncate = Enum.TextTruncate.AtEnd

    local baitUsedLabel = makeText("TextLabel", fishPage, "Bait: -", UDim2.fromOffset(MENU_WIDTH - 24, 20), UDim2.fromOffset(12, 132))
    baitUsedLabel.TextXAlignment = Enum.TextXAlignment.Left
    baitUsedLabel.TextSize = 12
    baitUsedLabel.TextColor3 = Theme.Muted
    baitUsedLabel.TextTruncate = Enum.TextTruncate.AtEnd

    -- Rows shared by the tabs
    local function addToggleRow(page, index, label, get, set)
        local y = (index - 1) * ROW_HEIGHT + 6
        local text = makeText("TextLabel", page, label, UDim2.fromOffset(MENU_WIDTH - 90, ROW_HEIGHT - 4), UDim2.fromOffset(12, y))
        text.TextXAlignment = Enum.TextXAlignment.Left
        text.TextSize = 13
        local button = makeButton(page, "", UDim2.fromOffset(56, 22), UDim2.fromOffset(MENU_WIDTH - 68, y + 1), Theme.Idle)
        button.TextSize = 12
        local function refresh()
            local value = get()
            button.Text = value and "ON" or "OFF"
            button.BackgroundColor3 = value and Theme.Good or Theme.Idle
        end
        refresh()
        connect(button.MouseButton1Click, function()
            set(not get())
            refresh()
        end)
    end

    local function addStepperRow(page, index, label, get, set, step, minValue, maxValue, format)
        local y = (index - 1) * ROW_HEIGHT + 6
        local text = makeText("TextLabel", page, label, UDim2.fromOffset(MENU_WIDTH - 130, ROW_HEIGHT - 4), UDim2.fromOffset(12, y))
        text.TextXAlignment = Enum.TextXAlignment.Left
        text.TextSize = 13
        local minus = makeButton(page, "-", UDim2.fromOffset(22, 22), UDim2.fromOffset(MENU_WIDTH - 114, y + 1), Theme.Idle)
        local valueLabel = makeText("TextLabel", page, "", UDim2.fromOffset(54, 22), UDim2.fromOffset(MENU_WIDTH - 90, y + 1))
        valueLabel.TextSize = 12
        local plus = makeButton(page, "+", UDim2.fromOffset(22, 22), UDim2.fromOffset(MENU_WIDTH - 34, y + 1), Theme.Idle)
        local function refresh()
            valueLabel.Text = format(get())
        end
        refresh()
        local function change(delta)
            set(roundTo(math.clamp(get() + delta, minValue, maxValue), 3))
            refresh()
        end
        connect(minus.MouseButton1Click, function()
            change(-step)
        end)
        connect(plus.MouseButton1Click, function()
            change(step)
        end)
    end

    -- A row at height y that steps through a list of options with < and >. Returns a function that redraws it.
    local function addCycleRow(page, y, label, optionNames, getIndex, setIndex)
        local text = makeText("TextLabel", page, label, UDim2.fromOffset(52, 22), UDim2.fromOffset(12, y))
        text.TextXAlignment = Enum.TextXAlignment.Left
        text.TextSize = 13
        local backward = makeButton(page, "<", UDim2.fromOffset(22, 22), UDim2.fromOffset(66, y), Theme.Idle)
        local valueLabel = makeText("TextLabel", page, "", UDim2.fromOffset(MENU_WIDTH - 130, 22), UDim2.fromOffset(92, y))
        valueLabel.TextSize = 11
        valueLabel.TextTruncate = Enum.TextTruncate.AtEnd
        local forward = makeButton(page, ">", UDim2.fromOffset(22, 22), UDim2.fromOffset(MENU_WIDTH - 34, y), Theme.Idle)
        local function refresh()
            valueLabel.Text = optionNames[getIndex()] or "?"
        end
        refresh()
        local function move(delta)
            setIndex((getIndex() - 1 + delta) % #optionNames + 1)
            refresh()
        end
        connect(backward.MouseButton1Click, function()
            move(-1)
        end)
        connect(forward.MouseButton1Click, function()
            move(1)
        end)
        return refresh
    end

    local function restartSession()
        Session.startedAt = os.clock()
        Session.restUntil = nil
    end

    -- Settings tab (SETTINGS_ROWS rows)
    addToggleRow(settingsPage, 1, "Perfect Cast", function()
        return Config.PerfectCast
    end, function(value)
        Config.PerfectCast = value
    end)
    addToggleRow(settingsPage, 2, "Respect Seasick", function()
        return Config.RespectSeasick
    end, function(value)
        Config.RespectSeasick = value
    end)
    addToggleRow(settingsPage, 3, "Auto Rest", function()
        return Config.AutoRest
    end, function(value)
        Config.AutoRest = value
    end)
    addToggleRow(settingsPage, 4, "Reel In On Bite", function()
        return Config.ReelInOnBite
    end, function(value)
        Config.ReelInOnBite = value
    end)
    addToggleRow(settingsPage, 5, "Fastest Bait", function()
        return Config.BaitPolicy == "Fastest"
    end, function(value)
        Config.BaitPolicy = value and "Fastest" or "Game"
    end)
    addToggleRow(settingsPage, 6, "Cycle Log", function()
        return Config.Timeline
    end, function(value)
        Config.Timeline = value
    end)
    addStepperRow(settingsPage, 7, "Cast Bias", function()
        return Config.CastBias
    end, function(value)
        Config.CastBias = value
    end, 0.01, -0.3, 0.3, function(value)
        return ("%+.2f s"):format(value)
    end)
    addStepperRow(settingsPage, 8, "Loop Delay", function()
        return Config.LoopDelay
    end, function(value)
        Config.LoopDelay = value
    end, 0.05, 0, 2, function(value)
        return ("%.2f s"):format(value)
    end)
    addStepperRow(settingsPage, 9, "Fish Session", function()
        return (Config.SessionSeconds or 0) / 60
    end, function(minutes)
        Config.SessionSeconds = minutes > 0 and minutes * 60 or nil
        restartSession()
    end, 5, 0, 120, function(minutes)
        return minutes > 0 and ("%d min"):format(minutes) or "off"
    end)
    addStepperRow(settingsPage, 10, "Session Rest", function()
        return (Config.SessionRestSeconds or 0) / 60
    end, function(minutes)
        Config.SessionRestSeconds = minutes > 0 and minutes * 60 or nil
        restartSession()
    end, 5, 0, 120, function(minutes)
        return minutes > 0 and ("%d min"):format(minutes) or "off"
    end)
    addToggleRow(settingsPage, 11, "Instant Mode", function()
        return Config.Instant
    end, function(value)
        Config.Instant = value
    end)

    -- Bait tab: the baits you own (tap one to fish with it), or a target fish and the script picks the bait.
    local renderBaits = nil

    local currentLabel = makeText("TextLabel", baitPage, "", UDim2.fromOffset(MENU_WIDTH - 24, 22), UDim2.fromOffset(12, 6))
    currentLabel.TextXAlignment = Enum.TextXAlignment.Left
    currentLabel.TextSize = 12
    currentLabel.TextTruncate = Enum.TextTruncate.AtEnd

    local autoButton = makeButton(baitPage, "Auto (Fastest)", UDim2.fromOffset(112, 24), UDim2.fromOffset(12, 32), Theme.Idle)
    autoButton.TextSize = 12
    local refreshButton = makeButton(baitPage, "Refresh", UDim2.fromOffset(112, 24), UDim2.fromOffset(MENU_WIDTH - 124, 32), Theme.Idle)
    refreshButton.TextSize = 12

    -- Target choices: "Any" plus every fish of Content.Fishing.FISH, rarest first.
    local fishNames, fishKeys = { "Any" }, { false }
    if FishingContent and FishingContent.FISH then
        local list = {}
        for _, fish in ipairs(FishingContent.FISH) do
            list[#list + 1] = fish
        end
        table.sort(list, function(a, b)
            if (a.rarity or 1) ~= (b.rarity or 1) then
                return (a.rarity or 1) > (b.rarity or 1)
            end
            return a.name < b.name
        end)
        for _, fish in ipairs(list) do
            local rarity = FishingContent.RARITY and FishingContent.RARITY[fish.rarity or 1]
            local tag = rarity and rarity.name or "?"
            if fish.world then
                tag = tag .. ", " .. fish.world
            end
            fishNames[#fishNames + 1] = ("%s (%s)"):format(fish.name, tag)
            fishKeys[#fishKeys + 1] = fish.key
        end
    end

    local refreshTarget = addCycleRow(baitPage, 60, "Target", fishNames, function()
        return table.find(fishKeys, Config.TargetFish or false) or 1
    end, function(index)
        Config.TargetFish = fishKeys[index] or nil
        if Config.TargetFish then
            Config.BaitItemId = nil
        end
        renderBaits()
    end)

    local baitList = Instance.new("ScrollingFrame")
    baitList.Size = UDim2.fromOffset(MENU_WIDTH - 16, CONTENT_HEIGHT - 94)
    baitList.Position = UDim2.fromOffset(8, 88)
    baitList.BackgroundColor3 = Theme.Title
    baitList.BorderSizePixel = 0
    baitList.ScrollBarThickness = 4
    baitList.CanvasSize = UDim2.fromOffset(0, 0)
    baitList.AutomaticCanvasSize = Enum.AutomaticSize.Y
    baitList.Parent = baitPage
    Instance.new("UICorner", baitList).CornerRadius = UDim.new(0, 6)
    local listLayout = Instance.new("UIListLayout")
    listLayout.Padding = UDim.new(0, 4)
    listLayout.Parent = baitList
    local listPadding = Instance.new("UIPadding")
    listPadding.PaddingTop = UDim.new(0, 4)
    listPadding.PaddingLeft = UDim.new(0, 4)
    listPadding.Parent = baitList

    local baitNames = {}

    local function refreshCurrent()
        local targeted = Config.TargetFish or Config.TargetMutation
        if Config.BaitItemId then
            currentLabel.Text = "Using: " .. (baitNames[Config.BaitItemId] or ("Bait " .. tostring(Config.BaitItemId)))
        elseif targeted then
            currentLabel.Text = "Using: best owned bait for the target"
        elseif Config.BaitPolicy == "Fastest" then
            currentLabel.Text = "Using: Auto (fastest owned)"
        else
            currentLabel.Text = "Using: the game's own choice"
        end
        local automatic = not Config.BaitItemId and not targeted and Config.BaitPolicy == "Fastest"
        autoButton.BackgroundColor3 = automatic and Theme.Accent or Theme.Idle
    end

    renderBaits = function()
        for _, child in ipairs(baitList:GetChildren()) do
            if child:IsA("TextButton") or child:IsA("TextLabel") then
                child:Destroy()
            end
        end
        local c = findController()
        local baits = c and listOwnedBaits(c) or {}
        baitNames = {}
        if #baits == 0 then
            local text = c and "No baits found. Press Refresh." or "Game controller not found."
            local empty = makeText("TextLabel", baitList, text, UDim2.new(1, -8, 0, 26), UDim2.fromOffset(0, 0))
            empty.TextSize = 12
            empty.TextColor3 = Theme.Muted
            refreshCurrent()
            return
        end
        for _, bait in ipairs(baits) do
            baitNames[bait.id] = bait.name
            local selected = Config.BaitItemId == bait.id
            local label = ("%s  x%d  lure %s"):format(bait.name, bait.count, tostring(bait.lure))
            local button = makeButton(baitList, label, UDim2.new(1, -8, 0, 26), UDim2.fromOffset(0, 0), selected and Theme.Accent or Theme.Idle)
            button.TextSize = 12
            button.TextTruncate = Enum.TextTruncate.AtEnd
            button.MouseButton1Click:Connect(function()
                Config.BaitItemId = bait.id
                Config.TargetFish = nil
                refreshTarget()
                local live = findController()
                if live and live.select then
                    pcall(live.select, bait.id)
                end
                renderBaits()
            end)
        end
        refreshCurrent()
    end

    connect(autoButton.MouseButton1Click, function()
        Config.BaitItemId = nil
        Config.BaitPolicy = "Fastest"
        Config.TargetFish = nil
        refreshTarget()
        renderBaits()
    end)
    connect(refreshButton.MouseButton1Click, function()
        renderBaits()
    end)
    connect(tabButtons["Bait"].MouseButton1Click, function()
        renderBaits()
    end)
    renderBaits()

    selectTab("Fish")

    local menu = {}

    function menu.SetEnabled(value)
        toggleButton.Text = value and "ON" or "OFF"
        toggleButton.BackgroundColor3 = value and Theme.Good or Theme.Bad
    end

    function menu.SetStatus(text)
        statusLabel.Text = text
    end

    function menu.SetInfo(text)
        infoLabel.Text = text
    end

    function menu.SetBait(text)
        baitUsedLabel.Text = text
    end

    function menu.ToggleVisible()
        gui.Enabled = not gui.Enabled
    end

    function menu.Destroy()
        for _, connection in ipairs(connections) do
            connection:Disconnect()
        end
        gui:Destroy()
    end

    connect(toggleButton.MouseButton1Click, function()
        options.OnToggle()
    end)
    connect(closeButton.MouseButton1Click, function()
        options.OnClose()
    end)

    local minimized = false
    connect(minimizeButton.MouseButton1Click, function()
        minimized = not minimized
        tabBar.Visible = not minimized
        content.Visible = not minimized
        minimizeButton.Text = minimized and "+" or "-"
        main.Size = UDim2.fromOffset(MENU_WIDTH, minimized and TITLE_HEIGHT or MENU_HEIGHT)
    end)

    local dragging, dragStart, startPosition = false, nil, nil
    connect(titleBar.InputBegan, function(input)
        if isPointerInput(input) then
            dragging = true
            dragStart = Vector2.new(input.Position.X, input.Position.Y)
            startPosition = main.AbsolutePosition
        end
    end)
    connect(UserInputService.InputChanged, function(input)
        local moved = input.UserInputType == Enum.UserInputType.MouseMovement
            or input.UserInputType == Enum.UserInputType.Touch
        if dragging and moved then
            local current = Vector2.new(input.Position.X, input.Position.Y)
            local camera = workspace.CurrentCamera
            local viewport = camera and camera.ViewportSize or Vector2.new(1920, 1080)
            local target = clampToViewport(startPosition + (current - dragStart), main.AbsoluteSize, viewport)
            main.Position = UDim2.fromOffset(target.X, target.Y)
        end
    end)
    connect(UserInputService.InputEnded, function(input)
        if isPointerInput(input) then
            dragging = false
        end
    end)

    return menu
end

-- Entry --------------------------------------------------------------------

if Config.Mode == "Learn" then
    startLearnMode()
else
    local menu
    local keyConnection

    local function setEnabled(value)
        enabled = value
        if not value then
            setHold(false)
        else
            Session.startedAt = os.clock()
            Session.restUntil = nil
        end
        menu.SetEnabled(value)
        menu.SetStatus(value and "Running" or "Stopped")
        print("[BlazTopia] " .. (value and "ON" or "OFF"))
    end

    local function shutdown()
        alive = false
        setEnabled(false)
        keyConnection:Disconnect()
        Fishing.stop()
        menu.Destroy()
        print("[BlazTopia] Closed.")
    end

    menu = createMenu({
        Name = "BlazTopiaMenu",
        Title = "BlazTopia",
        OnToggle = function()
            setEnabled(not enabled)
        end,
        OnClose = shutdown,
    })
    menu.SetStatus("Ready. Press ON to start")
    Fishing.start()

    keyConnection = UserInputService.InputBegan:Connect(function(input, processed)
        if processed then
            return
        end
        if input.KeyCode == Config.ToggleKey then
            setEnabled(not enabled)
        elseif input.KeyCode == Config.MenuKey then
            menu.ToggleVisible()
        end
    end)

    -- Budget, catches and the bait in use refresh on their own loop, so a long fishing cycle does not freeze them.
    task.spawn(function()
        while alive do
            local remaining = readFishBudget()
            menu.SetInfo(("Catches %d | Budget %s"):format(Stats.catches, formatClock(remaining)))
            menu.SetBait("Bait: " .. Stats.bait)
            task.wait(0.5)
        end
    end)

    task.spawn(function()
        while alive do
            local gameRest = enabled and restSecondsLeft() or 0
            local sessionRest = enabled and sessionRestLeft() or 0
            local activityOpen = enabled and controller ~= nil and controller.state.activityPaused
            if gameRest > 0 then
                menu.SetStatus(("Resting %s (Seasick limit)"):format(formatClock(gameRest)))
            elseif sessionRest > 0 then
                menu.SetStatus(("Resting %s (session break)"):format(formatClock(sessionRest)))
            elseif activityOpen then
                menu.SetStatus("Activity check open: answer it by hand")
            elseif enabled then
                menu.SetStatus("Running")
                local ok, result = pcall(fishOnce)
                if not alive then
                    break
                end
                if enabled then
                    if not ok then
                        warn("[BlazTopia] Error: " .. tostring(result))
                        setEnabled(false)
                        menu.SetStatus("Error, see console")
                    elseif result == false then
                        setEnabled(false)
                        menu.SetStatus("Stopped, see console")
                    end
                end
            end
            task.wait(enabled and (Config.Instant and 0 or Config.LoopDelay) or 0.2)
        end
    end)

    print("[BlazTopia] Run mode ready. Use the ON button or press " .. Config.ToggleKey.Name .. ".")
end
