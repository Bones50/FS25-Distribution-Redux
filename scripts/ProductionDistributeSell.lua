-- =============================================================================
-- ProductionDistributeSell.lua
-- =============================================================================
-- Adds two production output modes, "Distribute + Sell" and "Distribute + Store",
-- selectable from the vanilla production screen's existing output toggle.
--
--   * Click detection: the production frame reads getOutputDistributionMode(ft)
--     and immediately calls setOutputDistributionMode(ft, next, nil). We treat a
--     set as a user click when the immediately-preceding get was for the same
--     (pp, ft). Savegame load calls set with no preceding get -> absolute write.
--   * Each click advances a 4-state virtual mode and writes the real vanilla flag:
--         KEEP -> 0,  DISTRIBUTE -> AUTO_DELIVER,
--         SELL -> STORE + MODE.SELL (mod sells at best price) for priced goods, or
--                 DIRECT_SELL for price-less outputs (e.g. grid electricity/methane),
--         DISTRIBUTE+SELL -> AUTO_DELIVER (+ engine override MODE.DISTRIBUTE_SELL).
--     DISTRIBUTE+SELL uses the AUTO_DELIVER flag so the base engine distributes
--     the surplus; the remainder is sold in our own hourly pass (HOOK 3).
--   * The 4th mode is labelled in the production output list through the frame's
--     populateCellForItemInSection (the row's "activity" cell).
--   * State lives in the engine override (MODE.DISTRIBUTE_SELL), so it persists
--     across save/reload and is inert if this file is removed.
--
-- Remove the feature: delete this file + its <sourceFile> line in modDesc.xml.
-- Multiplayer-safe: the vanilla mode event only carries the 3 base states, so the
-- extended modes are synced with our own ProductionOutputModeEvent (below).
-- =============================================================================

local SD = SmartDistribution
if SD == nil then
    print("[ProductionDistributeSell] SmartDistribution not present; feature disabled.")
    return
end
if ProductionPoint == nil or ProductionPoint.setOutputDistributionMode == nil
   or ProductionPoint.getOutputDistributionMode == nil then
    print("[ProductionDistributeSell] ProductionPoint API missing; feature disabled.")
    return
end

SD.PRODUCTION_DISTSELL_ENABLED = true

local function dbg(fmt, ...)
    if SD.debug then print("[ProductionDistributeSell] " .. string.format(fmt, ...)) end
end

local KEEP, DISTRIBUTE, SELL, DISTSELL, DISTSTORE, STORE, TRANSFER, DISTMARKET = 0, 1, 2, 3, 4, 5, 6, 7
local HOLD_INTERNAL_V = 8   -- Hold Internal: keep output as bulk (engine KEEP) but suppress the auto pallet-spawn
-- "Distribute across biogas plant": a Pumps & Hoses FERMENTER's methane only (5.124). The DLC's pipe feeds
-- the plant's CHP and DR does nothing else with it -- the only setting that feeds the agenitor in the base
-- game too. Asset side: MODE.PLANT_DISTRIBUTE.
local PLANT_V = 9

-- Is this the fermenter's methane (the one output that carries the plant mode)?
local function isPlantMethane(pl, ft)
    return pl ~= nil and SD.isPlantRoot ~= nil and SD.isPlantRoot(pl)
       and SD.isPlantInternal ~= nil and SD.isPlantInternal(pl, ft)
end

local function vanillaModes()
    local OM = ProductionPoint.OUTPUT_MODE or {}
    -- "store" = the output mode that retains output at the production and materialises it as
    -- pallets (for palletised goods). Use the engine's named value; fall back to 0 (legacy).
    local store = OM.STORE or OM.KEEP or 0
    return store, OM.AUTO_DELIVER, OM.DIRECT_SELL
end

local origGet = ProductionPoint.getOutputDistributionMode
local origSet = ProductionPoint.setOutputDistributionMode

local function placeableOf(pp) return pp ~= nil and pp.owningPlaceable or nil end

-- IDENTITY COMES FROM SmartDistribution.assetUid -- NEVER resolve it locally.
--
-- getUid there carries a CLIENT-SIDE REMAP this copy did not: on a multiplayer client it asks the server
-- for the placeable's real uniqueId (_serverUidById, filled by DistributionUidMapEvent at join), because
-- a PLAYER-BUILT placeable is minted a different local uniqueId on every client -- a locally generated
-- MD5 the server has never seen. Reading pl.uniqueId directly therefore produced a key nothing was ever
-- stored under.
--
-- REPORTED IN GAME 2026-08-05, and the split names the cause exactly: after a rejoin to a dedicated
-- server a SILO kept its mode while a BAKERY and a GRAIN MILL both fell back to plain "Distribute".
--   * silos go through getUid, so they were always right;
--   * productions came through here, the lookup missed, seedV saw INHERIT and fell through to the
--     vanilla engine flag -- which DR sets to AUTO_DELIVER for EVERY distribute-y compound mode, so
--     Distribute+Sell and Distribute+Store both collapsed to plain Distribute;
--   * the silo was PREPLACED, and forEachServerUid deliberately skips preplaced placeables because
--     their ids already agree on both machines -- which is why only player-built buildings broke.
-- DistributionModeEvent had already been fixed this same way ("this is why output modes came back as
-- defaults after a rejoin"); this second copy of the logic was missed.
--
-- SERVER-SIDE NOTHING CHANGES: _serverUidById is nil there, so assetUid returns pl.uniqueId exactly as
-- this function used to. The bug was only ever visible on a client.
local function uidOf(pl)
    if pl == nil then return nil end
    -- THE PRODUCTION HALF'S KEY, not the building's. On a building whose primary job is something else
    -- (a pass-through store, where the silo is primary) the production keeps its own modes under its own
    -- key -- otherwise this file reads and writes the SILO's settings. roleUid returns the bare uid
    -- whenever there is no separate production role, so an ordinary production is byte-identical.
    if SD.roleUid ~= nil and SD.productionRoleOf ~= nil then
        local u = SD.roleUid(pl, SD.productionRoleOf(pl))
        if u ~= nil then return u end
    end
    if SD.assetUid ~= nil then
        local u = SD.assetUid(pl)
        if u ~= nil then return u end
    end
    -- fallback only if SmartDistribution.lua somehow did not publish its accessor
    if pl.uniqueId ~= nil then return pl.uniqueId end
    if pl.getUniqueId ~= nil then
        local ok, u = pcall(pl.getUniqueId, pl)
        if ok and u ~= nil then return u end
    end
    return "node:" .. tostring(pl.rootNode)
end

local function isDistSell(pp, ft)
    local pl = placeableOf(pp)
    if pl == nil or SD.getAssetMode == nil then return false end
    return SD.getAssetMode(uidOf(pl), ft) == SD.MODE.DISTRIBUTE_SELL
end

local function isDistStore(pp, ft)
    local pl = placeableOf(pp)
    if pl == nil or SD.getAssetMode == nil then return false end
    return SD.getAssetMode(uidOf(pl), ft) == SD.MODE.DISTRIBUTE_STORE
end

local function isStore(pp, ft)
    local pl = placeableOf(pp)
    if pl == nil or SD.getAssetMode == nil then return false end
    return SD.getAssetMode(uidOf(pl), ft) == SD.MODE.STORE
end

local function isSell(pp, ft)
    local pl = placeableOf(pp)
    if pl == nil or SD.getAssetMode == nil then return false end
    return SD.getAssetMode(uidOf(pl), ft) == SD.MODE.SELL
end

-- per-productionPoint / per-fillType virtual mode (weak so it GCs with the world)
-- Biogas grid outputs (electricity / methane) are sellDirectly: the engine sells them the instant
-- they're produced and does NOT register them as distributable/storable outputs, so calling the
-- vanilla setOutputDistributionMode/setOutputDistribution on them throws "is not an output fillType".
-- We detect them (scanning the production definitions once per point) to skip that engine write.
local SELLDIRECT_CACHE = setmetatable({}, { __mode = "k" })   -- pp -> { [ft] = true } for sellDirectly outputs
local function isSellDirectlyOutput(pp, ft)
    if pp == nil or ft == nil then return false end
    local c = SELLDIRECT_CACHE[pp]
    if c == nil then
        c = {}
        if type(pp.productions) == "table" then
            for _, prod in ipairs(pp.productions) do
                for _, o in ipairs(prod.outputs or {}) do
                    if o.sellDirectly and o.type ~= nil then c[o.type] = true end
                end
            end
        end
        SELLDIRECT_CACHE[pp] = c
    end
    return c[ft] == true
end

-- AUTO-SOLD OUTPUTS HAVE EXACTLY TWO MODES (2026-09-30). An output with no storage cannot be held, stored,
-- sent to a market or left to wait: whatever consumers do not take this hour has either been sold or is
-- gone. So the only honest choices are Sell and Distribute + Sell, and every other v-mode collapses onto
-- Distribute + Sell -- which is also the default, because plain Distribute silently threw the surplus away
-- and "Hold" sold everything, i.e. both did the opposite of their label. Declared above seedV / getV,
-- which call it: a local used before its declaration resolves to a nil global (CLAUDE.md 5.44).
local function sellDirectV(v)
    if v == SELL then return SELL end
    return DISTSELL
end

local VTAB = setmetatable({}, { __mode = "k" })

-- WHICH VTAB ENTRIES ARE MERELY DERIVED, and therefore PROVISIONAL.
--
-- getV caches whatever seedV worked out, and used to keep it for the rest of the session. On a
-- MULTIPLAYER CLIENT that is a race it can lose: seedV resolves the building's identity through
-- SmartDistribution.assetUid, which needs the server's uid map (DistributionUidMapEvent), and that map
-- arrives asynchronously during the join burst. Anything that reads a production's mode BEFORE it lands
-- resolves the LOCAL uniqueId instead, finds no override under that key, and falls back to the global
-- default -- and then that wrong answer was cached permanently.
--
-- MEASURED IN GAME 2026-08-05, and the two buildings differ by 68 milliseconds:
--     11:03:46.767  seedV [Bread]  resolved=<local id>  stored=0   <- read BEFORE the map
--     11:03:46.835  uid map: adopted 34 server id(s)
--     11:03:51.861  seedV [Flour]  resolved=<server id> stored=5   <- read AFTER, correct
-- The player saw a Bakery on Distribute + Store come back as plain "Distribute" while a Grain Mill set
-- the same way survived, with the mode provably correct in smartDistribution.xml the whole time.
--
-- So a SEEDED entry is provisional and must be dropped whenever the information it was derived from
-- improves. An entry written by an explicit player choice (setV, from applyVLocal) is NOT provisional and
-- is never touched -- which matters because for a sellDirectly output applyVLocal maps the v-mode onto the
-- asset mode LOSSILY (DISTSTORE and DISTMARKET both -> DISTRIBUTE_SELL), so re-seeding one of those would
-- silently change the player's choice. That is why this tracks provenance instead of just clearing VTAB.
local VSEED = setmetatable({}, { __mode = "k" })   -- pp -> { [ft] = true } : this entry came from seedV

local function seedV(pp, ft)
    -- explicit per-output mod override wins (these persist + sync): Store / Distribute+Store /
    -- Distribute+Sell / Sell / Hold / Distribute that the player set on this building.
    local pl  = placeableOf(pp)
    local uid = uidOf(pl)
    local raw = (pl ~= nil and SD.getAssetMode ~= nil) and SD.getAssetMode(uid, ft) or SD.MODE.INHERIT
    -- DIAGNOSTIC (debug only). THIS is the lookup that decides a production's displayed mode, and the one
    -- place a client/server uniqueId disagreement becomes visible. It prints the LOCAL id, the RESOLVED id
    -- (which differ on a client whenever the server remap is doing its job) and the mode actually found
    -- under that key -- so a building that "reverts" can be read directly against one that does not.
    -- raw=0 means INHERIT, i.e. NOTHING was stored under the key used, and the caller then falls back to
    -- the global default (Distribute) -- which is what a spurious "reverted to Distribute" really is.
    if SD.debug then
        dbg("seedV [%s] local=%s resolved=%s stored=%s",
            tostring(SD._ftTitle ~= nil and SD._ftTitle(ft) or ft),
            tostring(pl ~= nil and pl.uniqueId or "?"), tostring(uid), tostring(raw))
    end
    if isSellDirectlyOutput(pp, ft) then
        return (raw == SD.MODE.SELL) and SELL or DISTSELL
    end
    -- the fermenter's methane: unset means the plant mode, its default (5.124)
    if isPlantMethane(pl, ft) and (raw == SD.MODE.INHERIT or raw == SD.MODE.PLANT_DISTRIBUTE) then return PLANT_V end
    if raw == SD.MODE.STORE then return STORE end
    if raw == SD.MODE.DISTRIBUTE_STORE then return DISTSTORE end
    if raw == SD.MODE.DISTRIBUTE_SELL then return DISTSELL end
    if raw == SD.MODE.SELL then return SELL end
    if raw == SD.MODE.TRANSFER_MARKET then return TRANSFER end
    if raw == SD.MODE.DISTRIBUTE_MARKET then return DISTMARKET end
    if raw == SD.MODE.HOLD then return KEEP end
    if raw == SD.MODE.HOLD_INTERNAL then return HOLD_INTERNAL_V end   -- distinct virtual state so the cycle/label can tell it from Hold Pallets
    if raw == SD.MODE.DISTRIBUTE then return DISTRIBUTE end
    -- no explicit choice (INHERIT): honour an engine flag the base game restored on load...
    local _, auto, sell = vanillaModes()
    local cur = origGet(pp, ft)
    if cur == auto then return DISTRIBUTE end
    if cur == sell then return SELL end
    -- ...otherwise follow the mod's resolved default, so an output left on the global "Distribute"
    -- default is shown (and treated) as Distribute -- keeping this label in step with the distributor.
    if pl ~= nil and SD.resolvedAssetMode ~= nil then
        local m = SD.resolvedAssetMode(pl, ft)
        if m == SD.MODE.DISTRIBUTE or m == SD.MODE.DISTRIBUTE_SELL or m == SD.MODE.DISTRIBUTE_STORE then
            return DISTRIBUTE
        end
    end
    return KEEP
end

local function getV(pp, ft)
    local t = VTAB[pp]
    if t ~= nil and t[ft] ~= nil then
        if isSellDirectlyOutput(pp, ft) then return sellDirectV(t[ft]) end
        return t[ft]
    end
    local v = seedV(pp, ft)
    VTAB[pp] = t or {}
    VTAB[pp][ft] = v
    VSEED[pp] = VSEED[pp] or {}     -- DERIVED, not chosen: may be re-derived later (see VSEED)
    VSEED[pp][ft] = true
    return v
end

local function setV(pp, ft, v)
    VTAB[pp] = VTAB[pp] or {}
    VTAB[pp][ft] = v
    if VSEED[pp] ~= nil then VSEED[pp][ft] = nil end   -- an explicit choice is never re-derived
end

-- Drop every DERIVED v-mode so the next read re-runs seedV against better information. Called when the
-- client learns something that changes what seedV would answer: the server's uid map arriving, or a
-- per-asset override being replayed into S.assets during the join sync. Explicit choices are untouched.
-- Cheap and idempotent -- it only clears cache entries; nothing is recomputed until something asks.
function SD.invalidateSeededVModes()
    for pp, fts in pairs(VSEED) do
        local t = VTAB[pp]
        if t ~= nil then for ft in pairs(fts) do t[ft] = nil end end
        VSEED[pp] = nil
    end
    -- Tell an OPEN menu to repaint now instead of waiting out its refresh interval (up to 2 s by default,
    -- longer on a big farm). Not cosmetic: a page still showing the pre-map value is a page whose "Cycle
    -- Output" button would step from the WRONG mode and write that back to the server. DistributionMenuPage
    -- watches this counter each frame; a plain integer bump keeps the GUI decoupled from this file.
    SD._vmodeEpoch = (SD._vmodeEpoch or 0) + 1
end


-- THE ENGINE WRITE MUST NEVER BE ABLE TO LOSE DR'S OWN RECORD.
--
-- Every branch of applyVLocal calls origSet (the vanilla setOutputDistributionMode) BEFORE
-- SD.applyAssetMode. The engine REJECTS a mode-set for a fill type it does not consider a live output --
-- it throws "is not an output fillType", which is exactly why the sellDirectly branch below exists. A
-- throw there skipped applyAssetMode entirely, so:
--   * setV had ALREADY cached the new v-mode, so the menu showed the new mode all session;
--   * nothing was ever written to S.assets, so nothing was saved;
--   * on reload seedV found no override and fell back to the global default -- reading "Distribute".
-- i.e. "the mode sticks while I play and reverts once I save and reload", with no error visible in the UI.
-- It also aborted whatever loop was setting several outputs, so later fill types were silently skipped --
-- which is how a building with two outputs ends up with exactly ONE entry in smartDistribution.xml.
--
-- Reported 2026-08-05: a Bakery on Distribute + Store, whose savegame had only its bread line enabled and
-- only a BREAD entry saved.
--
-- pcall'd, and the RESULT IS DELIBERATELY IGNORED. The vanilla flag is a hint DR sets so the base UI
-- agrees with it; DR's own S.assets entry is what actually drives routing and what persists. If the engine
-- will not take the flag for an output it does not recognise, that must not stop DR recording the player's
-- choice for a product it is perfectly capable of routing itself.
local function engineSet(pp, ft, mode)
    local ok, err = pcall(origSet, pp, ft, mode, true)
    if not ok then dbg("engine rejected output mode for %s: %s", tostring(ft), tostring(err)) end
    return ok
end

-- apply a virtual state on THIS machine only: refresh the cache, set the vanilla
-- output flag, and set the mod override -- all with noEventSend, so this never
-- emits a network event. Callers fire ProductionOutputModeEvent to sync peers.
local function applyVLocal(pp, ft, v)
    if isSellDirectlyOutput(pp, ft) then v = sellDirectV(v) end   -- only Sell / Distribute + Sell exist here
    setV(pp, ft, v)
    -- A production's v-mode decides which destination kinds outputDestinationsForMode resolves, so the
    -- Overview's cached DEST / OUT STATUS columns are stale the moment it changes.
    if SD.invalidateMenuMemos ~= nil then SD.invalidateMenuMemos() end
    local pl = placeableOf(pp)
    local M  = SD.MODE
    -- sellDirectly outputs (biogas electricity / methane, modded intangibles) reject the vanilla engine
    -- write -- origSet throws "is not an output fillType" -- so we must NOT call it. But we DO record the
    -- DR-side mode (unlike before, which returned early and left it at INHERIT): that makes the choice
    -- persist AND lets SmartDistribution's distribute-first path (collectVirtualProduction /
    -- sellDirectProduction) act on it. Storage / market states are meaningless for a storage-less,
    -- price-less product, so map them to the nearest sensible mode. Income for the unsold remainder is
    -- still booked by SmartDistribution.sellDirectProduction.
    if isSellDirectlyOutput(pp, ft) then
        if pl ~= nil then
            local drMode = (v == SELL) and M.SELL or M.DISTRIBUTE_SELL
            SD.applyAssetMode(pl, ft, drMode, true, SD.productionRoleOf(pl))
        end
        return
    end
    local store, _, sell = vanillaModes()   -- AUTO_DELIVER (2nd) no longer used: every distribute mode keeps STORE
    if v == PLANT_V then
        -- the DLC pipes it; DR only records the choice. setAssetMode's methane hook then switches the
        -- plant's pipe flag on (applyPlantMethaneRouting), on every machine the change reaches.
        engineSet(pp, ft, store)
        if pl ~= nil then SD.applyAssetMode(pl, ft, M.PLANT_DISTRIBUTE, true, SD.productionRoleOf(pl)) end
        return
    end
    if v == DISTSELL then
        -- STORE, not AUTO_DELIVER. AUTO_DELIVER hands the output to the engine's own auto-delivery, which
        -- for an output with a delivery target (e.g. a mod's electricity grid) SELLS it before DR's phase-1
        -- allocator can distribute -- so the product only ever got sold, never distributed (the reported
        -- bug). STORE keeps it in pp.storage: phase 1 distributes FIRST, then HOOK 3 (sellRemainder) sells
        -- the priced surplus. Mirrors how DISTSTORE / DISTMARKET already work. (The old comment claimed
        -- AUTO_DELIVER let "the base engine distribute the surplus", but DR suppresses the base engine pass,
        -- so that never happened -- it only enabled the premature sell.)
        engineSet(pp, ft, store)
        if pl ~= nil then SD.applyAssetMode(pl, ft, M.DISTRIBUTE_SELL, true, SD.productionRoleOf(pl)) end
    elseif v == DISTSTORE then
        engineSet(pp, ft, store)                            -- STORE so the production spawns its output as pallets;
        if pl ~= nil then SD.applyAssetMode(pl, ft, M.DISTRIBUTE_STORE, true, SD.productionRoleOf(pl)) end  -- phase 1 distributes from them, palletPhase stores the remainder
    elseif v == STORE then
        engineSet(pp, ft, store)                            -- vanilla STORE so output accumulates / spawns pallets;
        if pl ~= nil then SD.applyAssetMode(pl, ft, M.STORE, true, SD.productionRoleOf(pl)) end  -- engine STORE: no distribute, storePhase/palletPhase moves it all to storage
    elseif v == SELL then
        -- The mod's HOOK 3 pass can only sell outputs that have a market price (it
        -- prices via economyManager:getPricePerLiter and skips price-0 items). So:
        --   priced goods    -> hold in storage + engine MODE.SELL, sold at best price;
        --   price-less goods -> base-game direct sell (e.g. grid electricity / methane),
        --                       so they still sell exactly as they did before.
        local econ = g_currentMission ~= nil and g_currentMission.economyManager or nil
        local hasPrice = false
        if econ ~= nil and econ.getPricePerLiter ~= nil then
            local ok, p = pcall(econ.getPricePerLiter, econ, ft)
            hasPrice = ok and type(p) == "number" and p > 0
        end
        -- the fermenter's methane reads no market price but has a grid price, which sellRemainder pays; without
        -- this it fell to the engine's own direct sell, which DR suppresses -- so Sell would sell nothing (5.124)
        if not hasPrice and isPlantMethane(pl, ft) and SD.gridSellPricePerLiter ~= nil then
            hasPrice = (SD.gridSellPricePerLiter(ft) or 0) > 0
        end
        if hasPrice then
            engineSet(pp, ft, store)
            if pl ~= nil then SD.applyAssetMode(pl, ft, M.SELL, true, SD.productionRoleOf(pl)) end
        else
            engineSet(pp, ft, sell)
            if pl ~= nil then SD.applyAssetMode(pl, ft, M.INHERIT, true, SD.productionRoleOf(pl)) end
        end
    elseif v == TRANSFER then
        engineSet(pp, ft, store)                            -- keep the output in pp.storage so marketTransferPhase can drain it to the market
        if pl ~= nil then SD.applyAssetMode(pl, ft, M.TRANSFER_MARKET, true, SD.productionRoleOf(pl)) end
    elseif v == DISTMARKET then
        engineSet(pp, ft, store)                            -- keep output in pp.storage; the allocator distributes first, the remainder transfers
        if pl ~= nil then SD.applyAssetMode(pl, ft, M.DISTRIBUTE_MARKET, true, SD.productionRoleOf(pl)) end
    elseif v == HOLD_INTERNAL_V then
        engineSet(pp, ft, store)                            -- engine KEEP so output accumulates as bulk; the updateProduction gate suppresses the auto pallet-spawn
        if pl ~= nil then SD.applyAssetMode(pl, ft, M.HOLD_INTERNAL, true, SD.productionRoleOf(pl)) end
    else
        -- DISTRIBUTE and KEEP(Hold) both keep the output in pp.storage (engine STORE) so DR's phase-1
        -- allocator distributes from it. Plain DISTRIBUTE previously used AUTO_DELIVER, which for an output
        -- with a delivery target drained storage before DR could distribute (same root cause as DISTSELL
        -- above) -- and for a "Distribute" (no-sell) output, auto-delivering/selling it was wrong anyway.
        engineSet(pp, ft, store)
        -- Record the base-state choice in the mod's OWN table so the resolver can tell Hold from
        -- Distribute (the engine flag alone cannot, and an output left on the global Distribute default
        -- must be usable as a source). Both persist (save skips only INHERIT) and sync exactly as before.
        if pl ~= nil then SD.applyAssetMode(pl, ft, (v == DISTRIBUTE) and M.DISTRIBUTE or M.HOLD, true, SD.productionRoleOf(pl)) end
    end
end

local function isMP()
    return g_currentMission ~= nil and g_currentMission.missionDynamicInfo ~= nil
       and g_currentMission.missionDynamicInfo.isMultiplayer == true
end

-- ---- multiplayer sync ------------------------------------------------------
-- The vanilla output-mode event only carries the 3 base states, so the extended
-- modes (Distribute+Sell / Distribute+Store) can't ride it. This event carries the
-- full 5-state virtual mode for one (production, fillType); on every peer run()
-- re-applies it locally (vanilla flag + mod override), so the server -- which runs
-- the hourly distribute/store/sell pass -- and all clients stay in agreement.
-- Mirrors DistributionModeEvent; registered with InitEventClass below so it serializes over the net.
ProductionOutputModeEvent = {}
local POME_mt = Class(ProductionOutputModeEvent, Event)
-- REQUIRED: register the event's network id, else a client's send is silently undeliverable and
-- only the host's local change would apply (the multiplayer mode-change bug).
InitEventClass(ProductionOutputModeEvent, "ProductionOutputModeEvent")
ProductionOutputModeEvent.VSTATE_NUM_BITS = 4   -- virtual states 0..8 need 4 bits (Distribute+Market=7, Hold Internal=8)

function ProductionOutputModeEvent.emptyNew()
    return Event.new(POME_mt)
end

function ProductionOutputModeEvent.new(placeable, fillTypeIndex, vstate)
    local self = ProductionOutputModeEvent.emptyNew()
    self.placeable = placeable
    self.fillTypeIndex = fillTypeIndex
    self.vstate = vstate
    return self
end

function ProductionOutputModeEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.placeable)
    streamWriteUIntN(streamId, self.fillTypeIndex, FillTypeManager.SEND_NUM_BITS)
    streamWriteUIntN(streamId, self.vstate, ProductionOutputModeEvent.VSTATE_NUM_BITS)
end

function ProductionOutputModeEvent:readStream(streamId, connection)
    self.placeable = NetworkUtil.readNodeObject(streamId)
    self.fillTypeIndex = streamReadUIntN(streamId, FillTypeManager.SEND_NUM_BITS)
    self.vstate = streamReadUIntN(streamId, ProductionOutputModeEvent.VSTATE_NUM_BITS)
    self:run(connection)
end

function ProductionOutputModeEvent:run(connection)
    if not connection:getIsServer() then
        g_server:broadcastEvent(self, false, connection)        -- server relays to the other clients
    end
    local pl = self.placeable
    -- resolve through DR's helper so MODDED productions (wrapper specs, e.g. Fed Produktions Pack) are
    -- handled too, not just vanilla spec_productionPoint
    local pp = (SmartDistribution ~= nil and SmartDistribution.productionPointOf ~= nil)
        and SmartDistribution.productionPointOf(pl)
        or ((pl ~= nil and pl.spec_productionPoint ~= nil) and pl.spec_productionPoint.productionPoint or nil)
    if pp ~= nil then
        applyVLocal(pp, self.fillTypeIndex, self.vstate)        -- local apply only; never re-emits
    end
end

function ProductionOutputModeEvent.sendEvent(placeable, fillTypeIndex, vstate)
    if placeable == nil then return end
    if g_server ~= nil then
        g_server:broadcastEvent(ProductionOutputModeEvent.new(placeable, fillTypeIndex, vstate))
    elseif g_client ~= nil then
        g_client:getServerConnection():sendEvent(ProductionOutputModeEvent.new(placeable, fillTypeIndex, vstate))
    end
end

-- Spawn N pallets of a production output from its held stock. Spawning is server-authoritative, so a
-- client just asks the server to do it; the pallets themselves sync via normal object replication, so we
-- never relay this on. On host / single-player we spawn straight away.
DistributionSpawnEvent = {}
local DSE_mt = Class(DistributionSpawnEvent, Event)
InitEventClass(DistributionSpawnEvent, "DistributionSpawnEvent")
DistributionSpawnEvent.COUNT_NUM_BITS = 6   -- up to 63 per request (spawnPalletsFromProduction caps at 50)

local function ppOf(placeable)
    -- prefer DR's resolver so modded/wrapper production specs are found (falls back to the vanilla field)
    if SmartDistribution ~= nil and SmartDistribution.productionPointOf ~= nil then
        return SmartDistribution.productionPointOf(placeable)
    end
    return (placeable ~= nil and placeable.spec_productionPoint ~= nil) and placeable.spec_productionPoint.productionPoint or nil
end

function DistributionSpawnEvent.emptyNew() return Event.new(DSE_mt) end
-- `palletFilename` picks a pallet TYPE (nil = the spawner's own default) and `liters` is the total
-- budget across the request, so the last pallet can be partial. Both are OPTIONAL on the wire: a bool
-- guards each, which keeps an unchosen type and an unset budget at one bit rather than a string and a
-- 32-bit number. Write and read must stay in the SAME ORDER -- an asymmetry here desyncs every event
-- that follows it on the connection, not just this one.
function DistributionSpawnEvent.new(placeable, fillTypeIndex, count, palletFilename, liters)
    local self = DistributionSpawnEvent.emptyNew()
    self.placeable = placeable
    self.fillTypeIndex = fillTypeIndex
    self.count = count or 1
    self.palletFilename = palletFilename
    self.liters = liters
    return self
end
function DistributionSpawnEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.placeable)
    streamWriteUIntN(streamId, self.fillTypeIndex, FillTypeManager.SEND_NUM_BITS)
    streamWriteUIntN(streamId, self.count, DistributionSpawnEvent.COUNT_NUM_BITS)
    local hasName = type(self.palletFilename) == "string" and self.palletFilename ~= ""
    streamWriteBool(streamId, hasName)
    if hasName then streamWriteString(streamId, self.palletFilename) end
    local hasLiters = type(self.liters) == "number" and self.liters > 0
    streamWriteBool(streamId, hasLiters)
    if hasLiters then streamWriteFloat32(streamId, self.liters) end
end
function DistributionSpawnEvent:readStream(streamId, connection)
    self.placeable = NetworkUtil.readNodeObject(streamId)
    self.fillTypeIndex = streamReadUIntN(streamId, FillTypeManager.SEND_NUM_BITS)
    self.count = streamReadUIntN(streamId, DistributionSpawnEvent.COUNT_NUM_BITS)
    if streamReadBool(streamId) then self.palletFilename = streamReadString(streamId) end
    if streamReadBool(streamId) then self.liters = streamReadFloat32(streamId) end
    self:run(connection)
end
-- spawn from a production storage OR, when the placeable is a pallet-spawner husbandry (coop / sheep),
-- from its internal pending buffer. Both run server-side and sync the pallet like any world object.
local function serverSpawn(placeable, fillTypeIndex, count, palletFilename, liters)
    local pp = ppOf(placeable)
    if pp ~= nil then
        if SD.spawnPalletsFromProduction ~= nil then SD.spawnPalletsFromProduction(pp, fillTypeIndex, count, palletFilename, liters) end
    elseif placeable ~= nil and placeable.spec_husbandryPallets ~= nil and SD.spawnPalletsFromHusbandry ~= nil then
        SD.spawnPalletsFromHusbandry(placeable, fillTypeIndex, count, palletFilename, liters)
    elseif placeable ~= nil and placeable.spec_objectStorage ~= nil and SD.spawnPalletsFromShed ~= nil then
        SD.spawnPalletsFromShed(placeable, fillTypeIndex, count, palletFilename, liters)
    end
end

function DistributionSpawnEvent:run(connection)
    if connection:getIsServer() then return end   -- only the server acts on this; ignore if a client somehow receives it
    serverSpawn(self.placeable, self.fillTypeIndex, self.count, self.palletFilename, self.liters)
end

-- Host/SP: spawn directly. Client: ask the server. Returns true if the request was issued/handled.
function DistributionSpawnEvent.request(placeable, fillTypeIndex, count, palletFilename, liters)
    if placeable == nil or fillTypeIndex == nil then return false end
    if g_server ~= nil then
        serverSpawn(placeable, fillTypeIndex, count, palletFilename, liters)
        return true
    elseif g_client ~= nil then
        g_client:getServerConnection():sendEvent(
            DistributionSpawnEvent.new(placeable, fillTypeIndex, count, palletFilename, liters))
        return true
    end
    return false
end

-- ---- shared cycle + public API --------------------------------------------
-- One step of the 5-state virtual mode, applied locally and synced in MP. This
-- is the SINGLE seam both the production-screen click (HOOK 1) and the Distribution
-- dialog drive, so the two surfaces always agree.
local VLABEL = { [KEEP]="Hold", [DISTRIBUTE]="Distribute", [SELL]="Sell",
                 [DISTSELL]="Distribute + Sell", [DISTSTORE]="Distribute + Store", [STORE]="Store",
                 [TRANSFER]="Market Supply", [DISTMARKET]="Distribute + Market Supply", [HOLD_INTERNAL_V]="Hold Internal",
                 [PLANT_V]="Distribute across biogas plant" }
-- The v-modes are a SEPARATE enum from the asset MODE enum, but they name the same nine things,
-- so they deliberately reuse the dr_mode_<assetModeId> keys: a translator writes "Distribute +
-- Sell" once and both surfaces pick it up. VLABEL above stays the English fallback.
-- Declared HERE, above its first use at productionOutputVModeName -- a `local function` used
-- before its declaration parses clean and throws only when reached, which inside a GUI populate
-- aborts the page mid-render and shows an empty list (CLAUDE.md 5.44 / 5.57).
local VMODE_KEY = { [KEEP]="dr_mode_1", [DISTRIBUTE]="dr_mode_2", [SELL]="dr_mode_4",
                    [DISTSELL]="dr_mode_3", [DISTSTORE]="dr_mode_5", [STORE]="dr_mode_6",
                    [TRANSFER]="dr_mode_7", [DISTMARKET]="dr_mode_8", [HOLD_INTERNAL_V]="dr_mode_9",
                    [PLANT_V]="dr_mode_12" }
local function vLabel(v)
    local fb = VLABEL[v]
    if fb == nil then return nil end
    if SD ~= nil and SD.l10n ~= nil then return SD.l10n(VMODE_KEY[v], fb) end
    return fb
end
-- Explicit cycle order (was a plain modulo): Hold -> [Hold Internal, pallet outputs only] -> Distribute ->
-- Sell -> Distribute+Sell -> Distribute+Store -> Store -> [Market Supply, Distribute+Market] -> Hold.
-- `hasSell` is false when the Selling setting is off, and the two sell entries drop out of the ring --
-- the production-side mirror of hasSellEndpoint gating the asset ring. prevVirtual walks THIS function,
-- so the backward arrow follows automatically and the two orders cannot drift apart.
-- `hasPlant` (the fermenter's methane only, 5.124) puts "Distribute across biogas plant" at the head of
-- the ring: every step that would wrap to Hold goes there first, and it steps on to Hold.
local function nextVirtual(v, hasMarket, hasPallets, hasSell, hasPlant)
    if hasSell == nil then hasSell = true end            -- default: every existing caller is unchanged
    local wrap = hasPlant and PLANT_V or KEEP
    if v == PLANT_V         then return KEEP end
    if v == KEEP            then return hasPallets and HOLD_INTERNAL_V or DISTRIBUTE end
    if v == HOLD_INTERNAL_V then return DISTRIBUTE end
    if v == DISTRIBUTE      then return hasSell and SELL or DISTSTORE end
    if v == SELL            then return hasSell and DISTSELL or DISTSTORE end
    if v == DISTSELL        then return DISTSTORE end
    if v == DISTSTORE       then return STORE end
    if v == STORE           then return hasMarket and TRANSFER or wrap end
    if v == TRANSFER        then return DISTMARKET end
    if v == DISTMARKET      then return wrap end
    return wrap
end
-- One step BACKWARD through the ring nextVirtual defines, for the in-row left arrow.
-- DERIVED BY WALKING FORWARD and keeping the predecessor, rather than written out in reverse: a second
-- hand-maintained order would be free to drift from nextVirtual the next time a mode is added, and this
-- cannot, because it IS nextVirtual. The ring is at most 9 entries, and this runs on a click.
local function prevVirtual(v, hasMarket, hasPallets, hasSell, hasPlant)
    local cur = KEEP
    for _ = 1, 12 do                                     -- ring is <=10; the cap is a backstop
        local nxt = nextVirtual(cur, hasMarket, hasPallets, hasSell, hasPlant)
        if nxt == v then return cur end
        cur = nxt
        if cur == KEEP then break end                    -- full lap without finding v: leave it alone
    end
    return v
end

-- May this output offer a SELL mode at all? False once the Selling setting is off -- except for a
-- `sellDirectly` grid output (biogas electricity, methane), which the BASE GAME sells rather than DR, and
-- which has no other destination to fall back to. The asset-side mirror is hasSellEndpoint.
local function vSellAllowed(pl, ft)
    if SD.settings == nil or SD.settings.global == nil or SD.settings.global.sellEnabled then return true end
    return pl ~= nil and SD.isSellDirectlyFillType ~= nil and SD.isSellDirectlyFillType(pl, ft)
end
-- Degrade a stored v-mode for DISPLAY, exactly as SmartDistribution.sellMask does on the asset side:
-- a combo drops to its surviving half, a plain Sell to the default. Read-time only -- VTAB and the
-- savegame keep the player's real choice, so it all comes back when the switch does.
local function vSellMask(v, allowed)
    if allowed then return v end
    if v == DISTSELL then return DISTRIBUTE end
    if v == SELL     then return KEEP end
    return v
end

local function cycleVirtual(pp, ft, back)
    local pl = placeableOf(pp)
    -- a biogas plant MEMBER's internal product (the CHP's methane input) is the plant's, not a DR mode
    -- (5.121 B). The fermenter's methane takes the normal ring plus the plant mode (5.124).
    local hasPlant = isPlantMethane(pl, ft)
    if not hasPlant and SD.isPlantInternal ~= nil and SD.isPlantInternal(pl, ft) then
        return getV(pp, ft)
    end
    -- market modes only when a market can actually take THIS product (a market that doesn't accept, say,
    -- slurry is not an endpoint for it), not merely when some market is in range.
    local hasMarket  = pl ~= nil and SD.hasMarketEndpoint ~= nil and SD.hasMarketEndpoint(pl, ft)
    -- Hold Internal only where pallets auto-spawn -- so ALSO not when pallet spawning is switched off,
    -- or the ring carries two hold options that now do exactly the same thing (Hold and Hold Internal
    -- both simply keep the product internally once nothing can spawn).
    local hasPallets = pp.palletSpawner ~= nil
                       and (SD.palletSpawnAllowed == nil or SD.palletSpawnAllowed())
    -- Sell / Distribute + Sell only while the Selling setting is on. A `sellDirectly` output (biogas
    -- electricity, methane) is exempt: the BASE GAME sells it, not DR, so hiding it would strand a plant
    -- that has no other destination -- the same exemption hasSellEndpoint carries on the asset side.
    local hasSell = vSellAllowed(pl, ft)
    -- step from what the player is LOOKING at, not from the hidden stored value -- otherwise the arrow
    -- appears to jump a mode on a building whose stored choice is currently masked.
    local cur = vSellMask(getV(pp, ft), hasSell)
    local nv
    if isSellDirectlyOutput(pp, ft) then
        nv = (cur == SELL) and DISTSELL or SELL          -- a two-entry ring: both arrows toggle
    else
        nv = back and prevVirtual(cur, hasMarket, hasPallets, hasSell, hasPlant)
                  or nextVirtual(cur, hasMarket, hasPallets, hasSell, hasPlant)
    end
    applyVLocal(pp, ft, nv)                              -- apply on this machine immediately
    if isMP() then                                      -- and sync the rest of the session
        ProductionOutputModeEvent.sendEvent(placeableOf(pp), ft, nv)
    end
    return nv
end

-- exposed for DistributionSiloDialog (production assets): read + cycle the same mode.
-- MASKED, so the Productions tab / Overview / Advanced dialog can never show "Distribute + Sell" while
-- the pass is running plain Distribute. resolveMode masks the asset side; this is its twin, and it is the
-- one accessor all of them read.
function SD.productionOutputVMode(pp, ft)
    return vSellMask(getV(pp, ft), vSellAllowed(placeableOf(pp), ft))
end
function SD.productionOutputVModeName(v) return vLabel(v) or ("mode" .. tostring(v)) end
function SD.cycleProductionOutputMode(pp, ft) return cycleVirtual(pp, ft) end
function SD.cycleProductionOutputModeBack(pp, ft) return cycleVirtual(pp, ft, true) end

-- set an output to a SPECIFIC virtual mode (not just the next one), applied
-- locally and synced in MP. Backs "cycle all"-style unify operations.
local function setVirtual(pp, ft, v)
    applyVLocal(pp, ft, v)
    if isMP() then ProductionOutputModeEvent.sendEvent(placeableOf(pp), ft, v) end
    return v
end
function SD.setProductionOutputMode(pp, ft, v) return setVirtual(pp, ft, v) end

-- HOOK 1: detect the user's output-toggle click and drive the 5-step cycle.
-- The get-before-set adjacency is the click signal; loads set without a get.
local pPp, pFt = nil, nil

ProductionPoint.getOutputDistributionMode = function(self, ft, ...)
    local r = origGet(self, ft, ...)
    pPp, pFt = self, ft
    return r
end

ProductionPoint.setOutputDistributionMode = function(self, ft, mode, noEventSend, ...)
    local cpp, cft = pPp, pFt
    pPp, pFt = nil, nil                              -- consume
    if SD.PRODUCTION_DISTSELL_ENABLED and cpp == self and cft == ft then
        cycleVirtual(self, ft)                           -- same seam as the dialog
        return
    end
    if isSellDirectlyOutput(self, ft) then               -- engine rejects mode-set on sellDirectly outputs (load restore, etc.)
        if VTAB[self] ~= nil then VTAB[self][ft] = nil end
        return
    end
    local r = origSet(self, ft, mode, noEventSend, ...)  -- absolute write (load, etc.)
    if VTAB[self] ~= nil then VTAB[self][ft] = nil end    -- re-seed on next interaction
    return r
end

-- HOOK 2: label the 4th mode in the production menu's output list.
-- Vanilla populate runs first and labels our output "Distributing" (real flag is
-- AUTO_DELIVER); we replace the row's "activity" text.
if InGameMenuProductionFrame ~= nil and InGameMenuProductionFrame.populateCellForItemInSection ~= nil then
    local function distSellCellLabel(self, list, section, index, cell)
        if not SD.PRODUCTION_DISTSELL_ENABLED then return end
        if cell == nil or list ~= self.productsList then return end
        if self.getSelectedProduction == nil then return end
        local _, pp = self:getSelectedProduction()
        if pp == nil or pp.sortedProductions == nil then return end
        -- A Pumps & Hoses plant building shows DR's label like every other production (5.124): HOOK 1 sends
        -- its clicks through DR's ring, which carries "Distribute across biogas plant" for the methane.
        local production = pp.sortedProductions[index]
        if production == nil then return end
        local ft = production.primaryProductFillType
        if ft ~= nil then
            local activity = cell:getAttribute("activity")
            if activity ~= nil then
                local v  = getV(pp, ft)
                local nm = vLabel(v)   -- our mode label for every output (Hold / Distribute / Sell / ... / Store)
                if v == KEEP and pp.palletSpawner ~= nil then nm = SD.l10n and SD.l10n("dr_mode_holdPallets", "Hold Pallets") or "Hold Pallets" end   -- palletisable output: plain Hold auto-spawns pallets
                if nm ~= nil then activity:setText(nm) end
            end
        end
    end
    InGameMenuProductionFrame.populateCellForItemInSection =
        Utils.appendedFunction(InGameMenuProductionFrame.populateCellForItemInSection, distSellCellLabel)
else
    dbg("InGameMenuProductionFrame.populateCellForItemInSection missing; in-menu label disabled.")
end

-- HOOK 3: a "Spawn Pallets" footer button on the vanilla production menu, for parity with DR's own tab.
-- Appends to updateMenuButtons (where the frame rebuilds its footer) and adds a button when the selected
-- production has a Hold Internal output; it opens the shared spawn dialog for that output.
if InGameMenuProductionFrame ~= nil and InGameMenuProductionFrame.updateMenuButtons ~= nil then
    -- the selected product qualifies only if it's a Hold Internal output holding at least
    -- PALLET_SPAWN_MIN_L -- or a full pallet where the pallet holds less than that (see
    -- palletSpawnReady, whose rule this mirrors)
    local function spawnableSelection(frame)
        if frame == nil or frame.getSelectedProduction == nil then return nil end
        local production, pp = frame:getSelectedProduction()
        if production == nil or pp == nil or pp.palletSpawner == nil then return nil end
        local ft = production.primaryProductFillType
        local pl = (ft ~= nil) and placeableOf(pp) or nil
        if pl == nil then return nil end
        if SD.getAssetMode(uidOf(pl), ft) ~= SD.MODE.HOLD_INTERNAL then return nil end
        local cap  = SD.palletCapacityFor and SD.palletCapacityFor(pp, ft) or nil
        local held = pp.getFillLevel and pp:getFillLevel(ft) or 0
        if cap == nil or cap <= 0 or held < math.min(SD.PALLET_SPAWN_MIN_L or 100, cap) then return nil end
        return pl, ft
    end
    local function onOwnedTab(frame)
        return frame.pointsSelector == nil or InGameMenuProductionFrame.POINTS_OWNED == nil
            or frame.pointsSelector:getState() == InGameMenuProductionFrame.POINTS_OWNED
    end
    local function mayManage()
        return g_currentMission == nil or g_currentMission.getHasPlayerPermission == nil
            or g_currentMission:getHasPlayerPermission("manageProductions")
    end
    local function distSpawnMenuButton(self)
        if self == nil or self.menuButtonInfo == nil then return end
        if not onOwnedTab(self) or not mayManage() then return end
        local pl, ft = spawnableSelection(self)
        if pl == nil then return end
        self.menuButtonInfo[#self.menuButtonInfo + 1] = {
            profile     = "buttonOk",
            inputAction = InputAction.ACTIVATE_OBJECT,
            text        = (SD.l10n ~= nil) and SD.l10n("dr_title_spawnPallets", "Spawn Pallets") or "Spawn Pallets",
            callback    = function()
                if SD.openSpawnDialog ~= nil then
                    SD.openSpawnDialog(pl, ft, function(o, n, liters) DistributionSpawnEvent.request(pl, ft, n, o and o.filename or nil, liters) end)
                end
            end,
        }
    end
    InGameMenuProductionFrame.updateMenuButtons = Utils.appendedFunction(InGameMenuProductionFrame.updateMenuButtons, distSpawnMenuButton)
    dbg("vanilla production-menu Spawn button installed.")
end

-- Is this a BIOGAS plant (so its income books under INCOME_BGA -> "Biogas income" rather than generic
-- product sales)? The defining feature of a biogas plant is not that it makes electricity -- solar panels,
-- wind turbines and other generators do too, and their power is NOT biogas income -- but that it FERMENTS
-- biomass, whose byproduct is DIGESTATE. So a plant qualifies iff it produces DIGESTATE (both the base-game
-- biogas plant and modded ones like the Fed Produktions Pack BGA do; generators do not). The legacy
-- sellDirectly test is kept as a belt-and-braces fallback for a base biogas plant should the digestate
-- fill type ever be unavailable. Cached per production point.
local BIOGAS_CACHE = setmetatable({}, { __mode = "k" })
local function isBiogasPlant(pp)
    if pp == nil then return false end
    local c = BIOGAS_CACHE[pp]
    if c ~= nil then return c end
    local digestate = (g_fillTypeManager ~= nil and g_fillTypeManager.getFillTypeIndexByName ~= nil)
        and g_fillTypeManager:getFillTypeIndexByName("DIGESTATE") or nil
    local r = false
    if type(pp.productions) == "table" then
        for _, prod in ipairs(pp.productions) do
            for _, o in ipairs(prod.outputs or {}) do
                if digestate ~= nil and o.type == digestate then r = true; break end   -- fermentation byproduct: biogas-specific
                if o.sellDirectly then r = true; break end                              -- base-game biogas fallback
            end
            if r then break end
        end
    end
    BIOGAS_CACHE[pp] = r
    return r
end

-- HOOK 3: after the base engine distributes, sell the remaining surplus of
-- Distribute+Sell outputs in the same hourly pass (appended after the engine's).
local function sellRemainder(manager)
    if not SD.PRODUCTION_DISTSELL_ENABLED or SD.dryRun then return end
    -- THE SELLING SWITCH REACHES PRODUCTIONS TOO. This path resolves its mode through getAssetMode
    -- directly rather than through resolveMode, so the read-time mask cannot reach it -- and without
    -- this check a production on Sell / Distribute + Sell went on selling while every other building
    -- class obeyed the setting. (A sellDirectly grid output is unaffected either way: it never comes
    -- through here, it is sold by sellDirectProduction, which is the base game's own behaviour.)
    if SD.settings ~= nil and SD.settings.global ~= nil and not SD.settings.global.sellEnabled then
        return
    end
    if g_currentMission == nil then return end
    if not g_currentMission:getIsServer() then return end   -- selling is server-authoritative; a
    -- client running this would addMoney + zero the storage locally and desync from the host.
    local econ = g_currentMission.economyManager
    if econ == nil or econ.getPricePerLiter == nil then return end
    local excluded = (SD.settings and SD.settings.global and SD.settings.global.excludedFillTypes) or {}
    for _, farmTable in pairs(manager.farmIds or {}) do
        for _, pp in ipairs(farmTable.productionPoints or {}) do
            if pp.storage ~= nil and pp.outputFillTypeIds ~= nil then
                local farmId = (pp.getOwnerFarmId ~= nil and pp:getOwnerFarmId())
                            or (pp.owningPlaceable ~= nil and pp.owningPlaceable.ownerFarmId) or 1
                for ft in pairs(pp.outputFillTypeIds) do
                    local sellMode = nil
                    -- sellDirectly outputs (base-game biogas electricity / methane) are grid-sold by
                    -- SmartDistribution.sellDirectProduction; selling them here too would double-book.
                    -- a biogas plant's INTERNAL product (methane for its BHKW) is never DR's to sell (5.121 B)
                    if not excluded[ft] and not isSellDirectlyOutput(pp, ft)
                       and not (SD.isPlantHeld ~= nil and SD.isPlantHeld(placeableOf(pp), ft)) then
                        if isDistSell(pp, ft) then sellMode = SD.MODE.DISTRIBUTE_SELL
                        elseif isSell(pp, ft) then sellMode = SD.MODE.SELL end   -- plain Sell: mod sells the whole output at best price
                    end
                    if sellMode ~= nil then
                        -- a biogas plant's digestate also sits in its member tank (5.121 B)
                        local stores = { pp.storage }
                        if SD.plantOutputStorages ~= nil then
                            for _, ms in ipairs(SD.plantOutputStorages(placeableOf(pp), ft)) do stores[#stores + 1] = ms end
                        end
                        for _, st in ipairs(stores) do
                        local level = st.getFillLevel ~= nil and st:getFillLevel(ft) or 0
                        if level > 0 then
                            -- Market price if the product has one; otherwise the FLAT grid price (electricity /
                            -- methane read 0 from getPricePerLiter but have a real fixed value). This is what
                            -- makes Distribute+Sell actually SELL a grid product's surplus each cycle instead of
                            -- letting it pile up in the plant.
                            local unit   = econ:getPricePerLiter(ft) or 0
                            local isGrid = false
                            if unit <= 0 and SD.gridSellPricePerLiter ~= nil then
                                unit = SD.gridSellPricePerLiter(ft) or 0
                                isGrid = unit > 0
                            end
                            -- Grid products sell the WHOLE surplus immediately -- a flat price has no seasonal
                            -- peak to hold for. Priced goods keep the best-price holding gate (as silos do).
                            local pl = placeableOf(pp)
                            -- the output reserve is a floor: only what sits ABOVE it is ever sellable
                            local sell = level
                            if pl ~= nil and SD.drawableLevel ~= nil then
                                sell = SD.drawableLevel(pl, ft, level)
                            end
                            if not isGrid and pl ~= nil and SD.bestPriceSellAmount ~= nil then
                                sell = SD.bestPriceSellAmount(pl, ft, sellMode, st, level, sell)
                            end
                            local price = sell > 0 and unit or 0
                            local ftName = (g_fillTypeManager ~= nil and g_fillTypeManager.getFillTypeNameByIndex ~= nil)
                                           and g_fillTypeManager:getFillTypeNameByIndex(ft) or tostring(ft)
                            local plName = (pl ~= nil and pl.getName ~= nil) and pl:getName() or "?"
                            if price > 0 then
                                -- biogas-plant byproduct (digestate) books as Biogas income, not product sales
                                local mt = MoneyType ~= nil and (MoneyType.SOLD_PRODUCTS or MoneyType.OTHER) or nil
                                if MoneyType ~= nil and MoneyType.INCOME_BGA ~= nil and isBiogasPlant(pp) then
                                    mt = MoneyType.INCOME_BGA
                                end
                                if SD._applyMoney ~= nil then
                                    SD._applyMoney(sell * price, farmId, mt)   -- silent + tallied into the per-cycle summary
                                else
                                    g_currentMission:addMoney(sell * price, farmId, mt, true, false)
                                end
                                st:setFillLevel(level - sell, ft)
                                if SD.recordCycleStat ~= nil then
                                    SD.recordCycleStat(pl, ft, "sold", sell)
                                    SD.recordCycleStat(pl, ft, "money", sell * price)   -- so the SOLD /mo column shows the value in brackets, like the other tabs
                                end
                                dbg("prod-sell %d %s @ %.4f = %d  [%s]", sell, ftName, unit, math.floor(sell * unit + 0.5), plName)
                            elseif unit <= 0 then
                                dbg("prod-skip %s: no market price; %d L stays in plant  [%s]", ftName, level, plName)
                            else
                                dbg("prod-hold %s: best-price holding %d L (price %.4f)  [%s]", ftName, level, unit, plName)
                            end
                        end
                        end
                    end
                end
            end
        end
    end
end

-- Exposed so SmartDistribution.runHourly calls it as the LAST sell step, AFTER phase-1 distribute. It must
-- NOT be appended to hourChanged: in normal play DR DEFERS runHourly to a later update tick, so an appended
-- sellRemainder would run BEFORE the distribute pass and sell the whole surplus first -- leaving nothing to
-- distribute (a grid output like electricity then only ever got sold, never distributed). Calling it inside
-- runHourly guarantees distribute-then-sell in both the deferred (normal) and synchronous (fast-forward) paths.
SD.sellProductionRemainder = sellRemainder

if ProductionChainManager ~= nil and ProductionChainManager.hourChanged ~= nil then
    -- Flush the per-cycle money summary. Kept as an hourChanged append (independent of any early-outs); the
    -- surplus-sell now runs inside runHourly before runHourly's own flush, so its sales fold into the total.
    ProductionChainManager.hourChanged =
        Utils.appendedFunction(ProductionChainManager.hourChanged, function(_)
            if SD.flushCycleSummary ~= nil then SD.flushCycleSummary() end
        end)
else
    dbg("ProductionChainManager.hourChanged missing; remainder-sell disabled.")
end

dbg("loaded - output modes 'Distribute + Sell' and 'Distribute + Store' active.")

-- ---------------------------------------------------------------------------
-- Hold Internal: suppress the engine's AUTOMATIC pallet spawn for a production
-- whose palletisable output(s) the player set to Hold Internal. We gate the base
-- spawn with the production's own waitingForPalletToSpawn flag for the duration of
-- the base update tick, then restore it -- our own code, using a base-game flag.
-- Outputs on any other mode (incl. Hold Pallets) are left to vanilla auto-spawn.
-- v1 caveat: waitingForPalletToSpawn is per-PRODUCTION, so on a multi-output point,
-- setting ANY output to Hold Internal pauses spawning for all of them. Fine for the
-- common single-output case; can be made per-output later if needed.
-- ---------------------------------------------------------------------------
if ProductionPoint.updateProduction ~= nil then
    local origUpdateProduction = ProductionPoint.updateProduction
    ProductionPoint.updateProduction = function(self, ...)
        if self.palletSpawner == nil then return origUpdateProduction(self, ...) end   -- no spawner -> nothing to suppress
        local gate = false
        local pl = placeableOf(self)
        if pl ~= nil and SD.getAssetMode ~= nil and self.outputFillTypeIds ~= nil then
            local uid = uidOf(pl)
            for ft in pairs(self.outputFillTypeIds) do
                if SD.getAssetMode(uid, ft) == SD.MODE.HOLD_INTERNAL then gate = true; break end
            end
        end
        if not gate then return origUpdateProduction(self, ...) end
        local prev = self.waitingForPalletToSpawn
        self.waitingForPalletToSpawn = true                 -- gate the base auto-spawn for this tick
        local a, b = origUpdateProduction(self, ...)
        self.waitingForPalletToSpawn = prev                 -- restore whatever it was
        return a, b
    end
    dbg("Hold Internal pallet-spawn suppression installed.")
end
