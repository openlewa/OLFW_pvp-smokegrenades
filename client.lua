--[[
  pvp-smokegrenades — ONLY affects WEAPON_SMOKEGRENADE.
  Frag / Molotov / Sticky / Pipe / BZ Gas are never touched.
]]

local SMOKE_WEAPON = `WEAPON_SMOKEGRENADE`
local SMOKE_PROJECTILE_MODEL = `w_ex_grenadesmoke`

-- Explicitly ignored (documentation + safety if models ever collide).
local IGNORED_PROJECTILE_MODELS = {
    [`w_ex_grenadefrag`] = true,
    [`w_ex_molotov`] = true,
    [`w_ex_pe`] = true,          -- sticky bomb
    [`w_ex_pipebomb`] = true,
    [`w_ex_vehiclegrenade`] = true,
}

-- Dense smoke that fills volume; combined with an inside overlay so the cloud
-- stays visible when the camera is inside the particle sprites.
local PTFX = {
    { asset = 'core', name = 'ent_amb_smoke_foundry', scaleMul = 1.0 },
    { asset = 'core', name = 'proj_grenade_smoke', scaleMul = 1.15 },
}

local overlaySuppressed = false
local localPlayerInSmoke = false

local SMOKE_DURATION_MS = 25000
local FUSE_AFTER_LAND_MS = 1600   -- wait after settle before releasing smoke
local LAND_SPEED = 0.35
local LAND_STABLE_MS = 350
local HALF_SIZE = 2.5             -- 5m x 5m x 5m volume centered above grenade
local VEHICLE_CHAOS_RADIUS = 7.0  -- NPC cars near/in the cloud get confused
local FOLLOW_INTERVAL_MS = 100
local CHAOS_TICK_MS = 700
local INSIDE_OVERLAY_ALPHA = 160  -- 0-255 gray wash while standing in smoke

-- TaskVehicleTempAction codes: swerve, brake, accelerate, handbrake turns.
local CHAOS_ACTIONS = { 4, 5, 6, 7, 8, 23, 24, 28, 29 }

-- Emitter offsets fill the 5x5x5 box directly above the grenade.
local EMITTERS = {}
do
    local columns = {
        { x = 0.0,  y = 0.0,  scale = 1.8 },
        { x = 1.6,  y = 1.6,  scale = 1.35 },
        { x = 1.6,  y = -1.6, scale = 1.35 },
        { x = -1.6, y = 1.6,  scale = 1.35 },
        { x = -1.6, y = -1.6, scale = 1.35 },
        { x = 1.6,  y = 0.0,  scale = 1.2 },
        { x = -1.6, y = 0.0,  scale = 1.2 },
        { x = 0.0,  y = 1.6,  scale = 1.2 },
        { x = 0.0,  y = -1.6, scale = 1.2 },
    }
    -- Heights from just above the canister up to ~5m.
    local heights = { 0.5, 2.0, 3.5, 4.8 }

    for c = 1, #columns do
        for h = 1, #heights do
            EMITTERS[#EMITTERS + 1] = {
                x = columns[c].x,
                y = columns[c].y,
                z = heights[h],
                scale = columns[c].scale
            }
        end
    end
end

local trackedProjectiles = {}
local activeClouds = {} -- { coords = vector3, endsAt = number }
local activeSmokeCount = 0
local protectionRunning = false
local loadedAssets = {}

local function ensurePtfxLoaded(asset)
    if loadedAssets[asset] then return true end
    if HasNamedPtfxAssetLoaded(asset) then
        loadedAssets[asset] = true
        return true
    end

    RequestNamedPtfxAsset(asset)
    local timeout = GetGameTimer() + 5000
    while not HasNamedPtfxAssetLoaded(asset) do
        if GetGameTimer() > timeout then return false end
        Wait(10)
    end

    loadedAssets[asset] = true
    return true
end

local function ensureAllAssets()
    for i = 1, #PTFX do
        if not ensurePtfxLoaded(PTFX[i].asset) then return false end
    end
    return true
end

-- Damage shield applies ONLY to smoke-grenade damage ticks.
local function startDamageProtection()
    if protectionRunning then return end
    protectionRunning = true

    CreateThread(function()
        local ped = cache.ped
        local lastHealth = GetEntityHealth(ped)
        local lastArmour = GetPedArmour(ped)

        while activeSmokeCount > 0 do
            ped = cache.ped
            local health = GetEntityHealth(ped)
            local armour = GetPedArmour(ped)

            if (health < lastHealth or armour < lastArmour)
                and HasEntityBeenDamagedByWeapon(ped, SMOKE_WEAPON, 0) then
                if health < lastHealth then
                    SetEntityHealth(ped, lastHealth)
                end
                if armour < lastArmour then
                    SetPedArmour(ped, lastArmour)
                end
                ClearEntityLastWeaponDamage(ped)
            end

            lastHealth = GetEntityHealth(ped)
            lastArmour = GetPedArmour(ped)
            Wait(0)
        end

        protectionRunning = false
    end)
end

local function isInsideCloud(coords, cloudCoords)
    local dx = math.abs(coords.x - cloudCoords.x)
    local dy = math.abs(coords.y - cloudCoords.y)
    -- Volume sits above the grenade: z from grenade up to ~5m.
    local dz = coords.z - cloudCoords.z
    return dx <= HALF_SIZE and dy <= HALF_SIZE and dz >= -0.5 and dz <= (HALF_SIZE * 2.0)
end

local function isNearCloud(coords, cloudCoords, radius)
    local dx = coords.x - cloudCoords.x
    local dy = coords.y - cloudCoords.y
    local dz = coords.z - cloudCoords.z
    return (dx * dx + dy * dy + dz * dz) <= (radius * radius)
end

local function confuseNpcDriver(driver, vehicle)
    if not DoesEntityExist(driver) or IsPedAPlayer(driver) or IsPedDeadOrDying(driver, true) then
        return
    end
    if not DoesEntityExist(vehicle) then return end

    SetDriverAbility(driver, 0.05)
    SetDriverAggressiveness(driver, 1.0)
    SetBlockingOfNonTemporaryEvents(driver, true)

    local action = CHAOS_ACTIONS[math.random(1, #CHAOS_ACTIONS)]
    TaskVehicleTempAction(driver, vehicle, action, CHAOS_TICK_MS + 200)

    -- Occasional hard shove so cars leave their lane / clip each other.
    if math.random() < 0.35 then
        local right = GetEntityRightVector(vehicle)
        local forward = GetEntityForwardVector(vehicle)
        local side = (math.random(0, 1) == 0) and -1.0 or 1.0
        local push = 4.5 + math.random() * 5.5
        ApplyForceToEntity(
            vehicle,
            1,
            (right.x * side + forward.x * 0.15) * push,
            (right.y * side + forward.y * 0.15) * push,
            0.15,
            0.0, 0.0, 0.0,
            0, false, true, true, false, true
        )
    end
end

local function blindCopsToPlayer(playerPed, playerCoords)
    local pid = cache.playerId

    -- Police keep the wanted stars, but lose the player while they are in smoke.
    SetPoliceIgnorePlayer(pid, true)
    SetDispatchCopsForPlayer(pid, false)
    SetPlayerCanBeHassledByGangs(pid, false)

    local peds = GetGamePool('CPed')
    for i = 1, #peds do
        local ped = peds[i]
        if DoesEntityExist(ped)
            and ped ~= playerPed
            and not IsPedAPlayer(ped)
            and not IsPedDeadOrDying(ped, true)
            and IsPedCop(ped) then
            local copCoords = GetEntityCoords(ped)
            -- Blind any cop that is close enough to be chasing / scanning the cloud.
            if isNearCloud(copCoords, playerCoords, 80.0) then
                SetPedSeeingRange(ped, 0.0)
                SetPedHearingRange(ped, 0.0)
                SetPedIdRange(ped, 0.0)
                SetPedAlertness(ped, 0)
                if IsPedInCombat(ped, playerPed) or IsPedFacingPed(ped, playerPed, 90.0) then
                    ClearPedTasks(ped)
                    TaskWanderStandard(ped, 10.0, 10)
                end
            end
        end
    end
end

local function restorePoliceTracking()
    local pid = cache.playerId
    SetPoliceIgnorePlayer(pid, false)
    SetDispatchCopsForPlayer(pid, true)
    SetPlayerCanBeHassledByGangs(pid, true)
end

-- Full-screen smoke wash + police blindness while standing inside a cloud.
CreateThread(function()
    local wasHidden = false

    while true do
        local inside = false
        local now = GetGameTimer()
        local playerPed = cache.ped
        local playerCoords = GetEntityCoords(playerPed)

        for i = #activeClouds, 1, -1 do
            local cloud = activeClouds[i]
            if now >= cloud.endsAt then
                table.remove(activeClouds, i)
            elseif isInsideCloud(playerCoords, cloud.coords) then
                inside = true
            end
        end

        localPlayerInSmoke = inside

        if inside then
            wasHidden = true
            blindCopsToPlayer(playerPed, playerCoords)
            if not overlaySuppressed then
                DrawRect(0.5, 0.5, 1.0, 1.0, 185, 185, 185, INSIDE_OVERLAY_ALPHA)
            end
            Wait(0)
        else
            if wasHidden then
                restorePoliceTracking()
                wasHidden = false
            end
            Wait(#activeClouds > 0 and 50 or 150)
        end
    end
end)

-- NPC vehicles that enter the smoke activation area leave their lane / ram.
CreateThread(function()
    local lastChaosAt = {}

    while true do
        if #activeClouds == 0 then
            lastChaosAt = {}
            Wait(250)
        else
            local now = GetGameTimer()
            local vehicles = GetGamePool('CVehicle')

            for v = 1, #vehicles do
                local vehicle = vehicles[v]
                if DoesEntityExist(vehicle) and not IsEntityDead(vehicle) then
                    local driver = GetPedInVehicleSeat(vehicle, -1)
                    if driver and driver ~= 0 and not IsPedAPlayer(driver) then
                        local vehCoords = GetEntityCoords(vehicle)
                        local inSmoke = false

                        for c = 1, #activeClouds do
                            if isNearCloud(vehCoords, activeClouds[c].coords, VEHICLE_CHAOS_RADIUS) then
                                inSmoke = true
                                break
                            end
                        end

                        if inSmoke then
                            local last = lastChaosAt[vehicle] or 0
                            if (now - last) >= CHAOS_TICK_MS then
                                lastChaosAt[vehicle] = now
                                confuseNpcDriver(driver, vehicle)
                            end
                        end
                    end
                end
            end

            -- Drop stale vehicle handles so the table does not grow forever.
            for handle in pairs(lastChaosAt) do
                if not DoesEntityExist(handle) then
                    lastChaosAt[handle] = nil
                end
            end

            Wait(200)
        end
    end
end)

local function createEmittersOnEntity(entity)
    local handles = {}

    for p = 1, #PTFX do
        local fx = PTFX[p]
        for i = 1, #EMITTERS do
            local e = EMITTERS[i]
            UseParticleFxAssetNextCall(fx.asset)
            local handle = StartParticleFxLoopedOnEntity(
                fx.name,
                entity,
                e.x, e.y, e.z,
                0.0, 0.0, 0.0,
                e.scale * fx.scaleMul,
                false, false, false
            )
            if handle and handle ~= -1 then
                SetParticleFxLoopedAlpha(handle, 1.0)
                handles[#handles + 1] = handle
            end
        end
    end

    return handles
end

local function createEmittersAtCoord(coords)
    local handles = {}

    for p = 1, #PTFX do
        local fx = PTFX[p]
        for i = 1, #EMITTERS do
            local e = EMITTERS[i]
            UseParticleFxAssetNextCall(fx.asset)
            local handle = StartParticleFxLoopedAtCoord(
                fx.name,
                coords.x + e.x,
                coords.y + e.y,
                coords.z + e.z,
                0.0, 0.0, 0.0,
                e.scale * fx.scaleMul,
                false, false, false, false
            )
            if handle and handle ~= -1 then
                SetParticleFxLoopedAlpha(handle, 1.0)
                handles[#handles + 1] = { handle = handle, offset = e }
            end
        end
    end

    return handles
end

local function stopEntityEmitters(handles)
    for i = 1, #handles do
        if DoesParticleFxLoopedExist(handles[i]) then
            StopParticleFxLooped(handles[i], false)
        end
    end
end

local function stopCoordEmitters(handles)
    for i = 1, #handles do
        if DoesParticleFxLoopedExist(handles[i].handle) then
            StopParticleFxLooped(handles[i].handle, false)
        end
    end
end

local function moveCoordEmitters(handles, coords)
    for i = 1, #handles do
        local e = handles[i]
        SetParticleFxLoopedOffsets(
            e.handle,
            coords.x + e.offset.x,
            coords.y + e.offset.y,
            coords.z + e.offset.z,
            0.0, 0.0, 0.0
        )
    end
end

--- Wait until the grenade has been thrown, landed, and its fuse activates.
--- No custom smoke and no particle stripping during flight.
local function waitForActivation(projectile)
    local timeout = GetGameTimer() + 12000
    local stableSince = nil

    while DoesEntityExist(projectile) and GetGameTimer() < timeout do
        local speed = GetEntitySpeed(projectile)
        local collided = HasEntityCollidedWithAnything(projectile)

        if speed < LAND_SPEED or collided then
            if not stableSince then
                stableSince = GetGameTimer()
            elseif (GetGameTimer() - stableSince) >= LAND_STABLE_MS then
                -- Settled: wait for fuse / vanilla activation, then release.
                Wait(FUSE_AFTER_LAND_MS)
                return DoesEntityExist(projectile)
            end
        else
            stableSince = nil
        end

        Wait(50)
    end

    return false
end

local function runSmokeInstance(projectile)
    CreateThread(function()
        if not ensureAllAssets() then
            trackedProjectiles[projectile] = nil
            return
        end

        -- Phase 1–2: flight + land + fuse. Smoke is NOT released yet.
        if not waitForActivation(projectile) then
            trackedProjectiles[projectile] = nil
            return
        end

        local coords = GetEntityCoords(projectile)

        -- Strip ONLY the vanilla tear-gas FX from this smoke projectile after
        -- activation — never spawn extra gas, never touch other grenades.
        RemoveParticleFxFromEntity(projectile)

        local entityHandles = createEmittersOnEntity(projectile)
        local coordHandles = nil
        local endsAt = GetGameTimer() + SMOKE_DURATION_MS
        local cloud = { coords = coords, endsAt = endsAt }
        activeClouds[#activeClouds + 1] = cloud

        activeSmokeCount += 1
        startDamageProtection()

        while GetGameTimer() < endsAt do
            if DoesEntityExist(projectile) then
                -- Keep vanilla tear gas from reappearing on the smoke grenade.
                RemoveParticleFxFromEntity(projectile)
                coords = GetEntityCoords(projectile)
                cloud.coords = coords
                -- Entity-attached emitters follow automatically.
            else
                -- Projectile despawned: keep the cloud at last known position.
                if not coordHandles then
                    stopEntityEmitters(entityHandles)
                    entityHandles = {}
                    coordHandles = createEmittersAtCoord(coords)
                else
                    moveCoordEmitters(coordHandles, coords)
                end
                cloud.coords = coords
            end
            Wait(FOLLOW_INTERVAL_MS)
        end

        stopEntityEmitters(entityHandles)
        if coordHandles then
            stopCoordEmitters(coordHandles)
        end

        activeSmokeCount -= 1
        trackedProjectiles[projectile] = nil
    end)
end

CreateThread(function()
    -- Only the smoke grenade weapon — never frag/molotov/sticky/pipe/bzgas.
    SetWeaponDamageModifier(SMOKE_WEAPON, 0.0)

    while true do
        local objects = GetGamePool('CObject')
        for i = 1, #objects do
            local obj = objects[i]
            if not trackedProjectiles[obj] then
                local model = GetEntityModel(obj)
                if IGNORED_PROJECTILE_MODELS[model] then
                    -- leave other grenades completely alone
                elseif model == SMOKE_PROJECTILE_MODEL then
                    trackedProjectiles[obj] = true
                    runSmokeInstance(obj)
                end
            end
        end
        Wait(200)
    end
end)

exports('IsLocalPlayerInSmoke', function()
    return localPlayerInSmoke
end)

exports('SetOverlaySuppressed', function(state)
    overlaySuppressed = state and true or false
end)
