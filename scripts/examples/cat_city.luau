-- Cat City (offline Story Mode): fills the streets around you with cats.
-- Open it from the VISE menu (Insert): Extensions & Custom Menus > Cat City.
--
-- Cats appear around you as you move, wander on their own, and are removed once
-- you leave them behind. They clear out during missions and come back afterwards.
-- Your choices are remembered. Needs VISE 1.0 or newer.

local MenuBridge = require("menu_bridge")
local NpcDirector = require("npc_director")
local WorldNav = require("world_nav")

local KINDS = {
    {
        id = "house",
        name = "House cats",
        about = "American Shorthair, domestic and feral cats. Harmless.",
        models = { "crm_cat_shorthairamerican_m_00", "crm_cat_domestic_m_00", "crm_cat_feral_m_00" },
    },
    {
        id = "bobcats",
        name = "Bobcats",
        about = "Florida bobcats and the rare black one. Wild animals: they may scratch.",
        models = { "crm_bobcat_florida_m_00", "crm_bobcat_rareblack_m_00" },
    },
    {
        id = "panthers",
        name = "Panthers (dangerous)",
        about = "Florida, black and legendary panthers. They can attack you and other people.",
        models = {
            "crm_panther_florida_m_00", "crm_panther_florida_f_00", "crm_panther_black_m_00",
            "crm_panther_rareblacksouthern_m_00", "crm_panther_legendary_m_00",
        },
    },
}

local AMOUNTS = {
    { id = "few", name = "A few cats", about = "Up to 8 around you.", count = 8 },
    { id = "lots", name = "Lots of cats", about = "Up to 20 around you.", count = 20 },
    { id = "everywhere", name = "Cats everywhere", about = "Up to 40 around you. The heaviest choice for your PC.", count = 40 },
}

local SPAWN_EVERY_S = 0.4 -- one new cat at most this often
local MAX_WAITING = 4 -- cats the game may be loading at once
local WAIT_LIMIT_S = 12 -- give up on a cat that never arrives
local FAR_M = 110 -- cats farther away than this are removed
local MAX_STEP_M = 8 -- never put a cat on a roof or far below the street
local TOO_FAST = 22 -- metres per second; wait while driving faster
local MIN_FREE_PEDS = 25 -- leave the game this much room for people

local cats = NpcDirector.Director.new() -- also removes its cats if the script is unloaded
local alive = {} -- handles of the cats that are out
local waiting = {} -- spawn requests the game has not finished
local settings = { on = false, amount = "lots", house = true, bobcats = false, panthers = false }
local clock, settled = 0, 0
local since_poll, since_state, since_spawn, since_check = 0, 1, 0, 0
local next_check = 1
local in_mission, was_active, supported = false, false, nil
local banner, banner_until = "", 0
local synced, logged_first = false, false
local refused = 0 -- failed requests in a row
local page = nil

local function say(text)
    banner, banner_until = text, clock + 6
    vise.log("cat_city: " .. text)
end

-- Call a game function; returns nil when it fails.
local function try(name, sig, ...)
    local r = { pcall(vise.native.call, name, sig, ...) }
    if not r[1] then
        return nil
    end
    return table.unpack(r, 2)
end

local function get_ped()
    local ped = try("PLAYER::PLAYER_PED_ID", "->h")
    if ped and vise.native.handle_valid(ped) and try("STREAMING::IS_PLAYER_SWITCH_IN_PROGRESS", "->b") ~= true then
        return ped
    end
    return nil
end

local function can_spawn_cats()
    if supported == nil then
        supported = vise.native.resolve("VISE::_CREATE_PED_TRACKED") ~= nil
            and vise.native.resolve("VISE::_CREATE_RESULT") ~= nil
            and vise.native.resolve("VISE::_CREATE_RELEASE") ~= nil
        if not supported then
            say("Cat City needs VISE 1.0 or newer")
        end
    end
    return supported
end

local function wanted()
    for _, amount in ipairs(AMOUNTS) do
        if amount.id == settings.amount then
            return amount.count
        end
    end
    return AMOUNTS[1].count
end

local function pick_model()
    local kinds = {}
    for _, kind in ipairs(KINDS) do
        if settings[kind.id] then
            table.insert(kinds, kind)
        end
    end
    if #kinds == 0 then
        return nil
    end
    local models = kinds[math.random(#kinds)].models
    return models[math.random(#models)]
end

local function remove_all()
    for _, request in ipairs(waiting) do
        try("VISE::_CREATE_RELEASE", "u32->", request.id)
    end
    table.clear(waiting)
    for _, cat in ipairs(alive) do
        cats:delete(cat)
    end
    table.clear(alive)
end

local function order_cat(ped)
    local model = pick_model()
    if not model then
        return
    end
    local free = try("PED::_GET_NUM_FREE_SLOTS_IN_PED_POOL", "->i32")
    if type(free) == "number" and free > 0 and free < MIN_FREE_PEDS then
        return
    end
    local x, y, z = try("ENTITY::GET_ENTITY_COORDS", "h,b->v3", ped, true)
    if not x or (try("ENTITY::GET_ENTITY_SPEED", "h->f32", ped) or 0) > TOO_FAST then
        return
    end
    -- Ahead of you they start farther away, so you rarely see one appear.
    local turn = math.random() * 2 * math.pi - math.pi
    local distance = if math.abs(turn) < math.pi / 3 then math.random(40, 65) else math.random(15, 50)
    local h = (try("ENTITY::GET_ENTITY_HEADING", "h->f32", ped) or 0) + turn -- radians
    local cx, cy = x - math.sin(h) * distance, y + math.cos(h) * distance
    local ground, exact = WorldNav.resolve_ground_z(cx, cy, z, z)
    if not exact or math.abs(ground - z) > MAX_STEP_M then
        return
    end
    local id = try("VISE::_CREATE_PED_TRACKED", "u64,v3,f32->u32",
        vise.mm3_64(model), cx, cy, ground + 0.3, math.random() * 2 * math.pi)
    if id and id ~= 0 then
        table.insert(waiting, { id = id, model = model, waited = 0 })
    else
        refused += 1
    end
end

local function welcome(cat, model)
    try("ENTITY::SET_ENTITY_AS_MISSION_ENTITY", "h,b,b->", cat, true, true)
    try("ENTITY::SET_ENTITY_VISIBLE", "h,b->", cat, true)
    try("ENTITY::PLACE_ENTITY_ON_GROUND_PROPERLY", "h,b->b", cat, false)
    NpcDirector.set_ambient_wander(cat)
    cats:track(cat, "cat")
    table.insert(alive, cat)
    if not logged_first then
        logged_first = true
        vise.log("cat_city: first cat is out (" .. model .. ")")
    end
end

local function collect_cats(step)
    for i = #waiting, 1, -1 do
        local request = waiting[i]
        request.waited += step
        local state, cat = try("VISE::_CREATE_RESULT", "u32->i32,h", request.id)
        if state ~= 1 or request.waited > WAIT_LIMIT_S then
            if state == 2 and cat and vise.native.handle_valid(cat) then
                refused = 0
                welcome(cat, request.model)
            else
                refused += 1
                vise.log("cat_city: the game did not make a " .. request.model)
            end
            try("VISE::_CREATE_RELEASE", "u32->", request.id)
            table.remove(waiting, i)
        end
    end
end

-- Looks at a few cats at a time instead of all of them in one frame.
local function check_cats(ped)
    local x, y = try("ENTITY::GET_ENTITY_COORDS", "h,b->v3", ped, true)
    if not x then
        return
    end
    for _ = 1, math.min(5, #alive) do
        if next_check > #alive then
            next_check = 1
        end
        local cat = alive[next_check]
        local gone = try("ENTITY::DOES_ENTITY_EXIST", "h->b", cat) ~= true
        if not gone then
            local cx, cy = try("ENTITY::GET_ENTITY_COORDS", "h,b->v3", cat, true)
            local far = cx and WorldNav.dist2d(x, y, cx, cy) or 0
            gone = far > FAR_M or try("ENTITY::IS_ENTITY_IN_WATER", "h->b", cat) == true
                or (far > 40 and try("ENTITY::IS_ENTITY_DEAD", "h->b", cat) == true)
        end
        if gone then
            cats:delete(cat)
            table.remove(alive, next_check)
        else
            next_check += 1
        end
    end
end

-- Menu --------------------------------------------------------------------------

local function save()
    vise.storage.set("settings", settings)
end

local function show_choices()
    page:set_toggle("on", settings.on)
    for _, amount in ipairs(AMOUNTS) do
        page:set_toggle(amount.id, settings.amount == amount.id)
    end
    for _, kind in ipairs(KINDS) do
        page:set_toggle(kind.id, settings[kind.id])
    end
end

local pending = {} -- menu choices, carried out on the next tick

local bridge = MenuBridge.new()
page = bridge:add_menu("cat_city", "Cat City", "Fills the streets around you with cats. Your choices are remembered.")
page:add_toggle("on", "Cats on the streets", "Turns the cats on or off.", false, function(on)
    table.insert(pending, function()
        settings.on = on
        if on and not can_spawn_cats() then
            settings.on = false
        elseif on then
            say("Here come the cats")
        else
            remove_all()
            say("The cats have gone home")
        end
    end)
end)
for _, amount in ipairs(AMOUNTS) do
    page:add_toggle(amount.id, amount.name, amount.about, false, function()
        table.insert(pending, function()
            settings.amount = amount.id
            while #alive > amount.count do
                cats:delete(table.remove(alive))
            end
        end)
    end)
end
for _, kind in ipairs(KINDS) do
    page:add_toggle(kind.id, kind.name, kind.about, false, function(on)
        table.insert(pending, function()
            settings[kind.id] = on
            remove_all() -- start again with the new mix
        end)
    end)
end

do
    local saved = vise.storage.get("settings")
    if type(saved) == "table" then
        for key, value in pairs(settings) do
            if type(saved[key]) == type(value) then
                settings[key] = saved[key]
            end
        end
    end
    show_choices()
end

vise.on_tick(function(dt)
    if not vise.native.available() then
        return
    end
    local step = math.clamp(dt, 0, 0.25)
    clock += step

    since_poll += step
    if since_poll >= 0.1 then
        since_poll = 0
        bridge:poll()
    end
    if #pending > 0 then
        local jobs = pending
        pending = {}
        for _, job in ipairs(jobs) do
            job()
        end
        save()
        show_choices()
    end
    if not synced or bridge:is_dirty() then
        synced = true
        bridge:sync(true)
    end

    local ped = nil
    since_state += step
    if since_state >= 0.5 then
        since_state = 0
        in_mission = try("VISE::_IS_MISSION_ACTIVE", "->b") == true
        ped = get_ped()
        if not ped then
            settled = 0
        end
    end
    settled += step

    local active = settings.on and not in_mission and settled >= 5 and can_spawn_cats()
    if was_active and not active then
        remove_all()
    end
    was_active = active
    if not active then
        return
    end

    if #waiting > 0 then
        collect_cats(step)
    end
    if refused >= 12 then
        refused = 0
        settings.on = false
        show_choices()
        say("The game would not make any cats, so Cat City turned itself off")
        return
    end
    since_check += step
    since_spawn += step
    if since_check >= 0.15 and #alive > 0 then
        since_check = 0
        ped = ped or get_ped()
        if ped then
            check_cats(ped)
        end
    end
    if since_spawn >= SPAWN_EVERY_S then
        since_spawn = 0
        if #alive + #waiting < wanted() and #waiting < MAX_WAITING then
            ped = ped or get_ped()
            if ped then
                order_cat(ped)
            end
        end
    end
end)

vise.on_unload(function(reason)
    if reason ~= "shutdown" then
        remove_all()
    end
end)

if vise.ui.available() then
    vise.ui.on_hud(function()
        if clock < banner_until then
            vise.ui.draw_text(40, 100, banner, 1, 1, 1, 1)
        end
    end)
end

vise.log("cat_city: loaded. VISE menu > Extensions & Custom Menus > Cat City")
