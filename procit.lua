_addon.name     = 'procit'
_addon.author   = 'drakesbanereal1'
_addon.version  = '1.0.0'
_addon.commands = {'procit', 'pi'}

--[[ ProcIt - shows what can proc right now in Abyssea, Voidwatch and old Dynamis (read-only, never sends anything)

  It works out by itself which one you are doing:
     Abyssea / Dynamis  from the zone
     Voidwatch          from the Voidwatcher status, or the chat line when the rift monster appears

  Commands:  //pi                    open / close the window
             //pi abyssea | voidwatch | dynamis      look at that tab
             //pi mine               only list what you can do right now / list everything
             //pi reset              forget hints and tries for this monster
             //pi auto               open and close by itself: on / off
             //pi show | hide | status | pos <x> <y>

  How it works:
     time change   polls detect() for the current content and records when a monster was claimed
     action        remembers each player's last action and which triggers have been tried
     incoming text reads weakness hints and proc messages; the last action tells which trigger did it
     UI.draw       rebuilds the whole window from that state

  Design notes:
     - Proc messages do not name the trigger, so they are matched to that player's last action.
     - Trigger names must match the spelling in Windower's resources, because every lookup is by name.
     - Claim time is sampled about every 2.4 seconds, so it can be one or two Vana'diel minutes late.
     - Chat patterns are for the English client.

  Data sources: community wiki tables for the triggers; Dynamis monster names from DynamisHelper
  by Krizz (see THIRD-PARTY-NOTICES.txt).
]]

require('tables')
require('strings')
local texts  = require('texts')
local config = require('config')
local res    = require('resources')

local settings = config.load({win = {x = 420, y = 160}, tab = 'abyssea', auto = true, mine = false})

-------------------------------------------------------------------------------
-- where the content is
-------------------------------------------------------------------------------
-- Zone id -> short name. Ids are from Windower's res/zones.lua.
local ABY_ZONE = {[15] = 'Konschtat', [45] = 'Tahrongi', [132] = 'La Theine', [215] = 'Attohwa', [216] = 'Misareaux', [217] = 'Vunkerl',
    [218] = 'Altepa', [253] = 'Uleguerand', [254] = 'Grauberg', [255] = 'Empyreal Paradox'}
local DYN_ZONE = {[39] = 'Valkurm', [40] = 'Buburimu', [41] = 'Qufim', [42] = 'Tavnazia', [134] = 'Beaucedine', [135] = 'Xarcabard',
    [185] = "San d'Oria", [186] = 'Bastok', [187] = 'Windurst', [188] = 'Jeuno',
    [294] = "San d'Oria [D]", [295] = 'Bastok [D]', [296] = 'Windurst [D]', [297] = 'Jeuno [D]'}
local DIVERGENCE_FIRST_ZONE = 294       -- this id and up in DYN_ZONE are Dynamis - Divergence
local VOIDWATCHER = 475                 -- status id, active during a Voidwatch fight
local VW_FIGHT_SECONDS = 1800           -- the game allows 30 minutes for a Voidwatch fight

-- Values the game uses in its own data
local SPAWN_MONSTER = 16                -- mob.spawn_type of a monster
local JOB_BLU = 16                      -- job id of Blue Mage
local MSG_USES_ABILITY = 110            -- action message "uses <job ability>"
local PARAM_INTERRUPTED = 28787         -- action param when a move or spell is interrupted
local LAST_PLAYER_CHAT_MODE = 15        -- chat modes 1-15 are lines typed by players

-------------------------------------------------------------------------------
-- proc tables. Names are spelled like the game's own data so they can be matched to what you can use.
-------------------------------------------------------------------------------
-- Index = day number + 1, because info.day counts from 0 (Firesday).
local ELEMENTS = {'fire', 'earth', 'water', 'wind', 'ice', 'lightning', 'light', 'darkness'}       -- same order as the days
local DAYS = {[0] = 'Firesday', 'Earthsday', 'Watersday', 'Windsday', 'Iceday', 'Lightningday', 'Lightsday', 'Darksday'}

--- Split a comma separated string into a trimmed array.
-- @param s string
-- @return table
local function split(s)
    local t = {}
    for w in s:gmatch('[^,]+') do t[#t + 1] = (w:gsub('^%s+', ''):gsub('%s+$', '')) end
    return t
end
--- Split the second field of every {name, 'a, b, c'} row in place.
local function lists(t) for _, e in ipairs(t) do e[2] = split(e[2]) end return t end

-- Abyssea yellow: one list for each day
local YELLOW = {
    fire      = split('Fire III, Fire IV, Firaga III, Flare, Katon: Ni, Ice Threnody, Heat Breath'),
    earth     = split('Stone III, Stone IV, Stonega III, Quake, Doton: Ni, Ltng. Threnody, Magnetite Cloud'),
    water     = split('Water III, Water IV, Waterga III, Flood, Suiton: Ni, Fire Threnody, Maelstrom'),
    wind      = split('Aero III, Aero IV, Aeroga III, Tornado, Huton: Ni, Earth Threnody, Mysterious Light'),
    ice       = split('Blizzard III, Blizzard IV, Blizzaga III, Freeze, Hyoton: Ni, Wind Threnody, Ice Break'),
    lightning = split('Thunder III, Thunder IV, Thundaga III, Burst, Raiton: Ni, Water Threnody, Mind Blast'),
    light     = split('Banish II, Banish III, Banishga II, Holy, Flash, Dark Threnody, Radiant Breath'),
    darkness  = split('Drain, Aspir, Dispel, Bio II, Kurayami: Ni, Light Threnody, Eyes On Me'),
}
-- Abyssea blue: by time of day
local BLUE_WS = {
    piercing = lists{{'dagger', 'Shadowstitch, Dancing Edge, Shark Bite, Evisceration'}, {'polearm', 'Skewer, Wheeling Thrust, Impulse Drive'},
        {'archery', 'Sidewinder, Blast Arrow, Arching Arrow, Empyreal Arrow'}, {'marksmanship', 'Slug Shot, Blast Shot, Heavy Shot, Detonator'}},
    slashing = lists{{'sword', 'Vorpal Blade, Swift Blade, Savage Blade'}, {'great sword', 'Spinning Slash, Ground Strike'},
        {'axe', 'Mistral Axe, Decimation'}, {'great axe', 'Full Break, Steel Cyclone'}, {'scythe', 'Cross Reaper, Spiral Hell'},
        {'katana', 'Blade: Ten, Blade: Ku'}, {'great katana', 'Tachi: Gekko, Tachi: Kasha'}},
    blunt    = lists{{'hand-to-hand', 'Raging Fists, Spinning Attack, Howling Fist, Dragon Kick, Asuran Fists'},
        {'club', 'Skullbreaker, True Strike, Judgment, Hexa Strike, Black Halo'},
        {'staff', 'Heavy Swing, Shell Crusher, Full Swing, Spirit Taker, Retribution'}},
}
-- {damage type, start, end} in minutes since Vana'diel midnight. Blunt wraps past midnight, so its start is larger than its end.
local BLUE_KINDS = {{'piercing', 360, 840}, {'slashing', 840, 1320}, {'blunt', 1320, 360}}
-- Abyssea red: {element, weapon skill, weapon}. The time of day does not matter for these.
local RED_WS = {
    {'fire', 'Red Lotus Blade', 'Sword'}, {'earth', 'Earth Crusher', 'Staff'}, {'wind', 'Cyclone', 'Dagger'}, {'wind', 'Tachi: Jinpu', 'G.Katana'},
    {'ice', 'Freezebite', 'G.Sword'}, {'lightning', 'Raiden Thrust', 'Polearm'}, {'light', 'Seraph Blade', 'Sword'}, {'light', 'Tachi: Koki', 'G.Katana'},
    {'light', 'Seraph Strike', 'Club'}, {'light', 'Sunburst', 'Staff'}, {'darkness', 'Energy Drain', 'Dagger'}, {'darkness', 'Shadow of Death', 'Scythe'},
    {'darkness', 'Blade: Ei', 'Katana'},
}

-- Voidwatch
local VW_WS = lists{
    {'archery', 'Flaming Arrow, Piercing Arrow, Dulling Arrow, Sidewinder, Blast Arrow, Arching Arrow, Empyreal Arrow, Refulgent Arrow'},
    {'axe', 'Raging Axe, Smash Axe, Gale Axe, Avalanche Axe, Spinning Axe, Rampage, Calamity, Mistral Axe, Decimation, Bora Axe'},
    {'club', 'Shining Strike, Seraph Strike, Brainshaker, Skullbreaker, True Strike, Judgment, Hexa Strike, Black Halo, Flash Nova'},
    {'dagger', 'Wasp Sting, Gust Slash, Shadowstitch, Viper Bite, Cyclone, Energy Steal, Energy Drain, Dancing Edge, Shark Bite, Evisceration, Aeolian Edge'},
    {'great axe', 'Shield Break, Iron Tempest, Sturmwind, Armor Break, Keen Edge, Weapon Break, Raging Rush, Full Break, Steel Cyclone, Fell Cleave'},
    {'great katana', 'Tachi: Enpi, Tachi: Hobaku, Tachi: Goten, Tachi: Kagero, Tachi: Jinpu, Tachi: Koki, Tachi: Yukikaze, Tachi: Gekko, Tachi: Kasha, Tachi: Ageha'},
    {'great sword', 'Hard Slash, Power Slash, Frostbite, Freezebite, Shockwave, Crescent Moon, Sickle Moon, Spinning Slash, Ground Strike, Herculean Slash'},
    {'hand-to-hand', 'Combo, Shoulder Tackle, One Inch Punch, Backhand Blow, Raging Fists, Spinning Attack, Howling Fist, Dragon Kick, Asuran Fists, Tornado Kick'},
    {'katana', 'Blade: Rin, Blade: Retsu, Blade: Teki, Blade: To, Blade: Chi, Blade: Ei, Blade: Jin, Blade: Ten, Blade: Ku, Blade: Yu'},
    {'marksmanship', 'Hot Shot, Split Shot, Sniper Shot, Slug Shot, Blast Shot, Heavy Shot, Detonator, Numbing Shot'},
    {'polearm', 'Double Thrust, Thunder Thrust, Raiden Thrust, Leg Sweep, Penta Thrust, Vorpal Thrust, Skewer, Wheeling Thrust, Impulse Drive, Sonic Thrust'},
    {'scythe', 'Slice, Dark Harvest, Shadow of Death, Nightmare Scythe, Spinning Scythe, Vorpal Scythe, Guillotine, Cross Reaper, Spiral Hell, Infernal Scythe'},
    {'staff', 'Heavy Swing, Rock Crusher, Earth Crusher, Starburst, Sunburst, Shell Crusher, Full Swing, Spirit Taker, Retribution, Cataclysm'},
    {'sword', 'Fast Blade, Burning Blade, Red Lotus Blade, Flat Blade, Shining Blade, Seraph Blade, Circle Blade, Spirits Within, Vorpal Blade, Swift Blade, Savage Blade, Sanguine Blade'},
}
local VW_JA = lists{
    {'warrior', 'Provoke'}, {'monk', 'Chi Blast'}, {'black mage', 'Enmity Douse'}, {'thief', 'Bully'}, {'paladin', 'Shield Bash'},
    {'dark knight', 'Weapon Bash'}, {'ranger', 'Shadowbind'}, {'dragoon', 'Jump, High Jump, Spirit Jump, Soul Jump'},
    {'corsair', 'Fire Shot, Ice Shot, Wind Shot, Earth Shot, Thunder Shot, Water Shot'},
    {'dancer', 'Quickstep, Stutter Step, Box Step, Feather Step, Violent Flourish, Animated Flourish, Desperate Flourish, Wild Flourish'},
    {'scholar', 'Libra'},
}
local VW_PACT = {fire = 'Fire IV (Ifrit)', ice = 'Blizzard IV (Shiva)', wind = 'Aero IV (Garuda)', earth = 'Stone IV (Titan)', lightning = 'Thunder IV (Ramuh)',
    water = 'Water IV (Leviathan)', light = 'Holy Mist (Carbuncle)', darkness = 'Night Terror (Diabolos), Lunar Bay (Fenrir)'}
-- {key as written in hints, short label}; also sets the display order.
local MAGIC = {{'black magic', 'Black'}, {'white magic', 'White'}, {'ninjutsu', 'Ninjutsu'}, {'bard songs', 'Song'}, {'blue magic', 'Blue'}}
local VW_MAGIC = {
    fire = {['black magic'] = 'Pyrohelix, Fire II, Fire III, Fire IV, Firaga, Firaga II, Firaga III, Firaja, Flare, Burn', ['white magic'] = 'Addle',
        ninjutsu = 'Katon: Ichi, Katon: Ni', ['bard songs'] = 'Ice Threnody', ['blue magic'] = 'Firespit, Heat Breath, Thermal Pulse, Blastbomb'},
    earth = {['black magic'] = 'Geohelix, Stone II, Stone III, Stone IV, Stonega, Stonega II, Stonega III, Stoneja, Quake, Rasp', ['white magic'] = 'Slow',
        ninjutsu = 'Doton: Ichi, Doton: Ni, Hojo: Ichi, Hojo: Ni', ['bard songs'] = 'Ltng. Threnody, Battlefield Elegy, Carnage Elegy',
        ['blue magic'] = 'Sandspin, Magnetite Cloud, Cimicine Discharge, Bad Breath'},
    water = {['black magic'] = 'Hydrohelix, Water II, Water III, Water IV, Waterga, Waterga II, Waterga III, Waterja, Flood, Drown, Poison, Poison II, Poisonga',
        ninjutsu = 'Suiton: Ichi, Suiton: Ni, Dokumori: Ichi, Aisha: Ichi', ['bard songs'] = 'Fire Threnody',
        ['blue magic'] = 'Acrid Stream, Maelstrom, Corrosive Ooze, Cursed Sphere'},
    wind = {['black magic'] = 'Anemohelix, Aero II, Aero III, Aero IV, Aeroga, Aeroga II, Aeroga III, Aeroja, Tornado, Choke',
        ninjutsu = 'Huton: Ichi, Huton: Ni', ['bard songs'] = 'Earth Threnody', ['blue magic'] = 'Hecatomb Wave, Mysterious Light, Leafstorm, Reaving Wind'},
    ice = {['black magic'] = 'Cryohelix, Blizzard II, Blizzard III, Blizzard IV, Blizzaga, Blizzaga II, Blizzaga III, Freeze, Frost', ['white magic'] = 'Paralyze',
        ninjutsu = 'Hyoton: Ichi, Hyoton: Ni, Jubaku: Ichi', ['bard songs'] = 'Wind Threnody', ['blue magic'] = 'Infrasonics, Ice Break, Cold Wave, Frost Breath'},
    lightning = {['black magic'] = 'Ionohelix, Thunder II, Thunder III, Thunder IV, Thundaga, Thundaga II, Thundaga III, Burst, Shock, Stun',
        ninjutsu = 'Raiton: Ichi, Raiton: Ni', ['bard songs'] = 'Water Threnody', ['blue magic'] = 'Temporal Shift, Mind Blast, Charged Whisker, Blitzstrahl'},
    light = {['black magic'] = 'Luminohelix', ['white magic'] = 'Banish II, Banish III, Banishga, Banishga II, Holy, Flash, Dia II, Diaga',
        ['bard songs'] = 'Dark Threnody, Magic Finale', ['blue magic'] = 'Actinic Burst, Radiant Breath, Blank Gaze, Light of Penance'},
    darkness = {['black magic'] = 'Noctohelix, Drain, Aspir, Absorb-TP, Absorb-ACC, Absorb-STR, Absorb-DEX, Absorb-AGI, Absorb-VIT, Absorb-INT, Absorb-MND, Absorb-CHR, Bio II, Blind, Dispel',
        ninjutsu = 'Kurayami: Ichi, Kurayami: Ni, Yurin: Ichi', ['bard songs'] = 'Light Threnody', ['blue magic'] = 'Death Ray, Eyes On Me, Sandspray'},
}
for _, e in pairs(VW_MAGIC) do for k, v in pairs(e) do e[k] = split(v) end end
-- {key item id, what its hints cover}.
local PERIAPTS = {{1777, 'guidance (WS, abilities)'}, {1778, 'percipience (element)'}, {1855, 'clarity (magic type)'}, {1854, 'sapience (avatars)'}}

-- old Dynamis
local DTYPE = {ja = 'Job Abilities', ma = 'Magic', ws = 'Weapon Skills'}
local DTYPE_LONG = {ja = 'JOB ABILITIES (and Ready)', ma = 'SPELLS (and Blood Pacts)', ws = 'WEAPON SKILLS (and Automaton attachments)', any = 'ANYTHING', none = 'NOTHING - cannot be procced'}
local NIGHT = {     -- coin, monsters, proc type 0:00-8:00 / 8:00-16:00 / 16:00-24:00
    {'Shells', {'ws', 'ma', 'ja'}, split('Crab, Dhalmel, Scorpion, Goobbue, Manticore, Treant, Diremite, Raptor, Tiger, Leech, Worm')},
    {'Bynes',  {'ja', 'ws', 'ma'}, split('Crawler, Raven, Uragnite, Fly, Flytrap, Funguar, Gaylas, Kraken, Roc, Bugard, Hornet')},
    {'Bronze', {'ma', 'ja', 'ws'}, split('Bunny, Eft, Mandragora, Hippogryph, Sabotender, Sheep, Snoll, Stirge, Weapon, Cluster, Makara')},
}
-- Key items for the five time extensions.
local GRANULES = {1545, 1546, 1547, 1548, 1549}
local DMOB = {}         -- lower case name -> type
do
    local m = dofile(windower.addon_path .. 'mobs.lua')
    for key, t in pairs({ja = 'ja', magic = 'ma', ws = 'ws', none = 'none'}) do
        for _, n in ipairs(m[key]) do DMOB[n:lower()] = t end
    end
    DMOB['nightmare taurus'] = 'any'
end
-- Nightmare monsters: lower case name -> proc type for each third of the day.
local NMOB = {}
for _, g in ipairs(NIGHT) do for _, n in ipairs(g[3]) do NMOB['nightmare ' .. n:lower()] = g[2] end end

-- Reverse lookups, built once at load so event handlers do not search the tables above:
-- weapon skill -> weapon, job ability -> job, spell -> {element, magic type}.
local WS_WEAPON, JA_JOB, SPELL_INFO = {}, {}, {}
for _, e in ipairs(VW_WS) do for _, n in ipairs(e[2]) do WS_WEAPON[n] = e[1] end end
for _, e in ipairs(VW_JA) do for _, n in ipairs(e[2]) do JA_JOB[n] = e[1] end end
for el, e in pairs(VW_MAGIC) do for typ, l in pairs(e) do for _, n in ipairs(l) do SPELL_INFO[n] = {el, typ} end end end
-- Abyssea: kind .. name -> colour, for example COLOR_OF['wsCyclone'] = 'red'. The kind ('ws' or 'ma')
-- keeps a weapon skill and a spell with the same name apart. Tried triggers use the same keys.
local COLOR_OF = {}
for _, k in pairs(BLUE_WS) do for _, e in ipairs(k) do for _, n in ipairs(e[2]) do COLOR_OF['ws' .. n] = 'blue' end end end
for _, e in ipairs(RED_WS) do COLOR_OF['ws' .. e[2]] = 'red' end
for _, l in pairs(YELLOW) do for _, n in ipairs(l) do COLOR_OF['ma' .. n] = 'yellow' end end

local SPELL_ID = {}     -- name -> id, only for the spells above
for id, s in pairs(res.spells) do
    if type(s) == 'table' and s.en and (SPELL_INFO[s.en] or COLOR_OF['ma' .. s.en]) and not SPELL_ID[s.en] then SPELL_ID[s.en] = id end
end

-------------------------------------------------------------------------------
-- state
-------------------------------------------------------------------------------
local MODE = nil                -- 'abyssea' / 'voidwatch' / 'dynamis' / nil
local DIV = false               -- inside Dynamis - Divergence
local ready = false
local vw_until, vw_buff = 0, false
-- Record fields: name, min and day (claim time), saw (seen unclaimed before the claim),
-- hint, tried, done. hint and done are keyed by colour.
local ABY, CUR = {}, nil        -- Abyssea: monster id -> record, id being fought
local VW = {hints = {}, landed = {}, tried = {}}
local DYN = {done = {}, count = 0}
local LAST = {}                 -- player name -> their last action
local BUSY = {}                 -- monster id -> until when it is casting / using a move
local last_proc = {}
-- Cache of usable actions, refreshed by refresh_can(). ma = spells, pj = {ability, is ready} that target enemies.
local CAN = {at = -99, ws = {}, ja = {}, ma = {}, pj = {}}

-- Forward declarations: used by handlers that come before their definitions.
local render, render_soon, changed_mode
local function chat(msg) windower.add_to_chat(207, '[ProcIt] ' .. msg) end
--- Capitalise the first letter of every word, including after a hyphen.
local function upper(s) return (s:gsub('^%l', string.upper):gsub('([ %-])(%l)', function(a, b) return a .. b:upper() end)) end
--- Format minutes since midnight as H:MM.
local function clock(m) m = math.floor(m) % 1440; return ('%d:%02d'):format(math.floor(m / 60), m % 60) end
local function info() return windower.ffxi.get_info() or {} end

--- Rebuild the cache of what the player can use with the current job, weapon and spells.
-- Limited to once every 5 seconds because it walks the spell and ability lists. A job change
-- sets CAN.at back so the next draw refreshes at once.
local function refresh_can()
    if os.clock() - CAN.at < 5 then return end
    local p = windower.ffxi.get_player()
    if not p then return end
    CAN = {at = os.clock(), ws = {}, ja = {}, ma = {}, pj = {}}
    local ab = windower.ffxi.get_abilities() or {}
    for _, id in pairs(ab.weapon_skills or {}) do local w = res.weapon_skills[id]; if w then CAN.ws[w.en] = true end end
    local cd = windower.ffxi.get_ability_recasts() or {}
    for _, id in pairs(ab.job_abilities or {}) do
        local a = res.job_abilities[id]
        if a then
            CAN.ja[a.en] = true
            local tg = a.targets
            local enemy = type(tg) == 'table' and tg['Enemy'] or tg == 32
            if enemy and a.prefix ~= '/pet' then CAN.pj[#CAN.pj + 1] = {a.en, (cd[a.recast_id] or 0) == 0} end
        end
    end
    table.sort(CAN.pj, function(a, b) return a[1] < b[1] end)
    local known, set = windower.ffxi.get_spells() or {}, nil
    for name, id in pairs(SPELL_ID) do
        local s = res.spells[id]
        local lv = s.levels or {}
        local main, sub = lv[p.main_job_id], lv[p.sub_job_id]
        local ok = known[id] and ((main and main <= (p.main_job_level or 0)) or (sub and sub <= (p.sub_job_level or 0)))
        if ok and s.type == 'BlueMagic' then       -- blue spells also have to be set
            if not set then
                set = {}
                local function add(d) for _, sid in pairs(type(d) == 'table' and d.spells or {}) do set[sid] = true end end
                if p.main_job_id == JOB_BLU then add(windower.ffxi.get_mjob_data()) elseif p.sub_job_id == JOB_BLU then add(windower.ffxi.get_sjob_data()) end
            end
            ok = set[id]
        end
        if ok then CAN.ma[name] = true end
    end
end

--- Abyssea blue: damage type for a time of day.
-- @param min number minutes since midnight
-- @return table a row of BLUE_KINDS
local function kind_at(min)
    for _, k in ipairs(BLUE_KINDS) do
        if k[2] < k[3] and min >= k[2] and min < k[3] or k[2] > k[3] and (min >= k[2] or min < k[3]) then return k end
    end
end
--- Abyssea blue: damage type that a weapon belongs to.
-- @param w string lower case weapon type, such as 'great axe'
-- @return string|nil piercing, slashing or blunt
local function kind_of_weapon(w)
    for name, l in pairs(BLUE_WS) do for _, e in ipairs(l) do if e[1] == w then return name end end end
end

--- The monster being targeted, else the current battle target.
-- The spawn type check leaves out NPCs, pets and trusts.
-- @return table|nil mob
local function target()
    for _, k in ipairs({'t', 'bt'}) do
        local m = windower.ffxi.get_mob_by_target(k)
        if m and m.is_npc and m.spawn_type == SPAWN_MONSTER and (m.hpp or 0) > 0 then return m end
    end
end
--- Abyssea record of a monster id; accepts nil so callers can pass CUR as it is.
local function aby_rec(id) return id and ABY[id] end
--- Keep the Abyssea records current: drop dead monsters and record new claims.
-- The claim time and day decide which blue and yellow triggers are possible.
local function track()
    local now = info()
    for id in pairs(ABY) do
        local m = windower.ffxi.get_mob_by_id(id)
        if m and (m.hpp or 0) == 0 then ABY[id] = nil; if CUR == id then CUR = nil end end
    end
    local m = target()
    if not m then return end
    if (m.claim_id or 0) ~= 0 then
        if not ABY[m.id] then
            ABY[m.id] = {name = m.name, min = now.time or 0, day = now.day or 0, saw = last_proc.free == m.id, hint = {}, tried = {}, done = {}}
        end
        CUR = m.id
    else
        last_proc.free = m.id   -- watched before the claim, so its time will be right to within one poll
    end
end

-------------------------------------------------------------------------------
-- hints and procs from chat
-------------------------------------------------------------------------------
local JOB_NAMES = {'warrior', 'monk', 'white mage', 'black mage', 'red mage', 'thief', 'paladin', 'dark knight', 'beastmaster', 'bard', 'ranger', 'samurai',
    'ninja', 'dragoon', 'summoner', 'blue mage', 'corsair', 'puppetmaster', 'dancer', 'scholar', 'geomancer', 'rune fencer'}
local IS_ELEMENT = {}
for _, e in ipairs(ELEMENTS) do IS_ELEMENT[e] = e end
IS_ELEMENT.thunder, IS_ELEMENT.dark = 'lightning', 'darkness'

--- Turn a weakness message into a hint.
-- The order of the checks matters: pet wording can also contain an element, and
-- 'elemental weapon skills' has to be caught before plain 'weapon skills'.
-- @param text string chat line without colour codes
-- @return table|nil {level = 1|3|5, raw, kind, weapon, element, magic, job, key}
local function parse_hint(text)
    local level, what = text:lower():match('the fiend appears%s*(%a*)%s*vulnerable to ([^!]+)')
    if not what then return end
    local h = {level = level == 'extremely' and 5 or level == 'highly' and 3 or 1, raw = what}
    local el = what:match('(%a+) elemental')
    h.element = el and IS_ELEMENT[el]
    local function has(s) return what:find(s, 1, true) end
    if has('blood pact') or has('avatar') or has('summoner') then h.kind = 'pact'
    elseif has('automaton') or has('puppetmaster') then h.kind = 'auto'
    elseif has('beastmaster') or has('pet') then h.kind = 'jug'
    elseif h.element and has('weapon skill') then h.kind = 'elemental ws'
    elseif has('weapon skill') then h.kind = 'ws'; h.weapon = what:match('^(.-) weapon skill')
    else
        for _, t in ipairs(MAGIC) do if has(t[1]) then h.magic = t[1] end end
        if has('song') then h.magic = 'bard songs' end
        if h.element or h.magic then h.kind = 'magic'
        else for _, j in ipairs(JOB_NAMES) do if has(j) then h.kind = 'ja'; h.job = j end end end
    end
    h.key = table.concat({h.kind or what, h.weapon or '', h.element or '', h.magic or '', h.job or ''}, '|')
    return h
end

--- Store an Abyssea hint. There is one trigger per colour, so the newest hint replaces the old one.
-- @param h table from parse_hint
local function aby_hint(h)
    local r = aby_rec(CUR)
    if not r then track(); r = aby_rec(CUR) end
    if not r then return end
    local color, val
    if h.kind == 'ws' then color, val = 'blue', h.weapon
    elseif h.kind == 'elemental ws' then color, val = 'red', h.element
    elseif h.kind == 'magic' then color, val = 'yellow', h.element end
    if not val then return end
    if r.hint[color] and r.hint[color] ~= val then      -- the answer changed: old tries no longer count
        for n in pairs(r.tried) do if COLOR_OF[n] == color then r.tried[n] = nil end end
    end
    r.hint[color] = val
end
--- Store a Voidwatch hint, strongest first. Several can be active; repeats are ignored.
-- @param h table from parse_hint
local function vw_hint(h)
    for _, o in ipairs(VW.hints) do if o.key == h.key and o.level == h.level then return end end
    table.insert(VW.hints, h)
    table.sort(VW.hints, function(a, b) if a.level ~= b.level then return a.level > b.level end return a.key < b.key end)
end
--- Could action a be the trigger that hint h describes?
-- Pet hints match any pet action, because the owner's pet type is not known here.
-- @param h table from parse_hint
-- @param a table an entry of LAST
-- @return boolean|nil
local function fits(h, a)
    if a.kind == 'ws' then return h.kind == 'ws' and WS_WEAPON[a.name] == h.weapon end
    if a.kind == 'ja' then return h.kind == 'ja' and JA_JOB[a.name] == h.job end
    if a.kind == 'pet' then return h.kind == 'pact' or h.kind == 'auto' or h.kind == 'jug' end
    local s = SPELL_INFO[a.name]
    return h.kind == 'magic' and s and (not h.element or h.element == s[1]) and (not h.magic or h.magic == s[2])
end

--- Forget the Voidwatch fight: hints, hits and tries.
local function reset_vw() VW = {hints = {}, landed = {}, tried = {}} end
--- Record a proc and work out which action caused it.
-- The chat line only names the player, so the trigger is taken to be that player's last action,
-- as long as it was less than 6 seconds ago.
-- @param who string name from the chat line
local function on_proc(who)
    if last_proc.at and os.clock() - last_proc.at < 2 and last_proc.who == who then return end     -- the line shows up twice
    local a = LAST[who]
    if a and os.clock() - a.at > 6 then a = nil end
    last_proc.at, last_proc.who, last_proc.act = os.clock(), who, a
    local label = a and a.name or '?'
    if MODE == 'voidwatch' then
        table.insert(VW.landed, 1, {label, who}); VW.landed[8] = nil
        VW.tried = {}           -- a hit weakness is swapped for a new random one
        for k, h in ipairs(VW.hints) do if a and fits(h, a) then table.remove(VW.hints, k); break end end
    elseif MODE == 'dynamis' then
        DYN.count = DYN.count + 1
        local id = a and a.mob or (target() or {}).id
        if id then DYN.done[id] = who end
    elseif MODE == 'abyssea' then
        last_proc.rec = a and ABY[a.mob] or aby_rec(CUR)
        local c = a and COLOR_OF[a.kind .. a.name]
        if last_proc.rec and c then last_proc.rec.done[c] = {label, who}; last_proc.color = c else last_proc.color = nil end
    end
end
--- Correct the Abyssea proc colour from the follow-up message.
-- That message says what the proc did to the monster, so it is more certain than the last action.
-- @param color string red, blue or yellow
local function proc_effect(color)
    if MODE ~= 'abyssea' or not last_proc.at or os.clock() - last_proc.at > 4 or not last_proc.rec then return end
    if last_proc.color == color then return end
    if last_proc.color then last_proc.rec.done[last_proc.color] = nil end
    last_proc.rec.done[color] = {last_proc.act and last_proc.act.name or '?', last_proc.who}
    last_proc.color = color
end

windower.register_event('incoming text', function(original, _modified, mode)
    if not ready or mode <= LAST_PLAYER_CHAT_MODE or not original:find('fiend', 1, true) then return end
    -- Remove the game's two byte colour codes before matching.
    local text = original:gsub('[\30\31\127].', '')
    if text:find('fiend materializes from the planar rift', 1, true) then
        vw_until = os.time() + VW_FIGHT_SECONDS; reset_vw(); changed_mode()
        return
    end
    if not MODE then return end
    if text:find('The fiend appears', 1, true) then
        local h = parse_hint(text)
        if not h then return end
        if MODE == 'abyssea' then aby_hint(h) elseif MODE == 'voidwatch' then vw_hint(h) end
    elseif text:find('the fiend!', 1, true) then
        local who, verb = text:match("(%a+)'s attack (%a+) the fiend!")
        if not who then return end
        if verb ~= 'staggers' and verb ~= 'devastates' then return end
        on_proc(who)
    elseif text:find('frozen in its tracks', 1, true) then proc_effect('red')
    elseif text:find('unable to use special attacks', 1, true) then proc_effect('blue')
    elseif text:find('unable to cast', 1, true) then proc_effect('yellow')
    else return end
    render_soon()
end)

-- misses, full resists and "no effect" cannot proc, so they do not count as a try
-- Ids are from Windower's res/action_messages.lua.
local FAIL = {[75] = 1, [85] = 1, [156] = 1, [158] = 1, [188] = 1, [189] = 1, [248] = 1, [283] = 1, [284] = 1, [323] = 1, [324] = 1, [355] = 1, [423] = 1,
    [653] = 1, [654] = 1, [655] = 1, [656] = 1, [658] = 1, [659] = 1}

-- Action categories used: 3 weapon skill, 4 spell, 6/14/15 job ability, 13 pet move,
-- 7 and 8 the start of a move or spell. Some job abilities arrive as category 3 and are told
-- apart by their message.
windower.register_event('action', function(act)
    if not ready or not MODE then return end
    local cat = act.category
    if cat < 3 or cat == 5 or cat == 9 or cat == 10 or cat == 12 then return end
    local actor = windower.ffxi.get_mob_by_id(act.actor_id)
    if not actor then return end
    if actor.spawn_type == SPAWN_MONSTER then      -- a monster: nothing procs while it is casting or using a move
        -- The 8 seconds are a fallback in case the end of the move is never seen.
        if cat == 7 or cat == 8 then BUSY[actor.id] = act.param ~= PARAM_INTERRUPTED and os.clock() + 8 or nil else BUSY[actor.id] = nil end
        return
    end
    local tg = act.targets and act.targets[1]
    local mob = tg and windower.ffxi.get_mob_by_id(tg.id)
    if not mob or mob.spawn_type ~= SPAWN_MONSTER then return end
    local msg = tg.actions and tg.actions[1] and tg.actions[1].message or 0
    local kind, item
    if cat == 3 and msg ~= MSG_USES_ABILITY then kind, item = 'ws', res.weapon_skills[act.param]
    elseif cat == 4 then kind, item = 'ma', res.spells[act.param]
    elseif cat == 3 or cat == 6 or cat == 14 or cat == 15 then kind, item = 'ja', res.job_abilities[act.param]
    elseif cat == 13 then kind, item = 'pet', res.job_abilities[act.param] or {en = 'Pet move'} end
    if not item then return end
    local who = actor.name
    if kind == 'pet' then               -- chat may name the pet or its owner
        LAST[who] = {name = item.en, kind = kind, mob = mob.id, at = os.clock()}
        local owner
        for _, p in pairs(windower.ffxi.get_party() or {}) do
            if type(p) == 'table' and p.mob and p.mob.pet_index and p.mob.pet_index == actor.index then owner = p.name end
        end
        who = owner or who
    end
    LAST[who] = {name = item.en, kind = kind, mob = mob.id, at = os.clock()}
    if MODE == 'abyssea' then track() end
    if actor.is_npc or FAIL[msg] or (BUSY[mob.id] and BUSY[mob.id] > os.clock()) then return end
    if MODE == 'abyssea' and ABY[mob.id] and COLOR_OF[kind .. item.en] then ABY[mob.id].tried[kind .. item.en] = true; render_soon()
    elseif MODE == 'voidwatch' then VW.tried[kind .. item.en] = true; render_soon() end
end)

-------------------------------------------------------------------------------
-- window
-------------------------------------------------------------------------------
-- The window is made of Windower primitives and text objects that are created once and reused.
-- used marks what the current draw touched; everything else gets hidden.
local UI = {prims = {}, texts = {}, used = {}, hits = {}, visible = false, w = 820, h = 300, n = 0}
local P = {     -- {alpha, r, g, b}
    bg  = {228, 12, 18, 34},  bar = {240, 22, 32, 58},   head = {220, 28, 40, 70}, btn = {235, 38, 56, 96}, on = {240, 66, 104, 184},
    x   = {235, 120, 40, 40}, row = {130, 30, 30, 40},   done = {170, 24, 80, 36},
    blue = {215, 24, 60, 140}, yellow = {215, 120, 100, 16}, red = {215, 130, 28, 28},
}
local TABS = {{'abyssea', 'Abyssea'}, {'voidwatch', 'Voidwatch'}, {'dynamis', 'Dynamis'}}
local WHITE, GREY, BLUE, GOLD, GREEN, RED = {230, 230, 235}, {105, 105, 120}, {170, 200, 240}, {255, 220, 120}, {140, 255, 140}, {255, 130, 130}
local COLS = 102        -- characters that fit on one row

--- Wrap text in Windower's inline colour tags.
-- @param c table {red, green, blue}
-- @param t string
local function cs(c, t) return ('\\cs(%d,%d,%d)%s\\cr'):format(c[1], c[2], c[3], t) end

--- Draw a rectangle, creating it on first use.
-- @param id string unique name
-- @param x,y,w,h number position and size in pixels
-- @param c table {alpha, red, green, blue}
function UI.rect(id, x, y, w, h, c)
    local n = 'procitwin_' .. id
    if not UI.prims[n] then windower.prim.create(n); UI.prims[n] = true; UI.created = true end
    windower.prim.set_color(n, c[1], c[2], c[3], c[4])
    windower.prim.set_position(n, x, y)
    windower.prim.set_size(n, math.max(w, 0), math.max(h, 0))
    windower.prim.set_visibility(n, true)
    UI.used[n] = true
end
--- Draw text, creating it on first use.
-- @param id string unique name
-- @param x,y number position in pixels
-- @param str string may contain colour tags from cs()
-- @param size number|nil font size, 9 if left out; only applies when the text is created
function UI.text(id, x, y, str, size)
    local t = UI.texts[id]
    if not t then
        t = texts.new('', {pos = {x = x, y = y}, bg = {visible = false},
            text = {font = 'Consolas', size = size or 9, red = 230, green = 230, blue = 230,
                    stroke = {width = 1, alpha = 190, red = 0, green = 0, blue = 0}},
            flags = {draggable = false}})
        UI.texts[id] = t; UI.created = true
    end
    t:pos(x, y); t:text(str); t:show()
    UI.used['t:' .. id] = true
end
--- Register a clickable area for this draw.
-- @param x,y,w,h number position and size in pixels
-- @param fn function called on release inside the area
function UI.hit(x, y, w, h, fn) UI.hits[#UI.hits + 1] = {x = x, y = y, w = w, h = h, fn = fn} end
--- Draw a labelled button.
-- @param id string unique name
-- @param x,y,w,h number position and size in pixels
-- @param c table {alpha, red, green, blue}
-- @param label string
-- @param fn function called when it is clicked
function UI.button(id, x, y, w, h, c, label, fn)
    UI.rect(id, x, y, w, h, c)
    UI.text(id, x + 6, y + math.floor((h - 15) / 2), label)
    UI.hit(x, y, w, h, fn)
end
--- Hide everything but keep the objects for the next open.
function UI.hide_all()
    for n in pairs(UI.prims) do windower.prim.set_visibility(n, false) end
    for _, t in pairs(UI.texts) do t:hide() end
    UI.hits = {}
end
--- Delete every object. Must run on unload, or they stay on screen.
function UI.destroy()
    for n in pairs(UI.prims) do windower.prim.delete(n) end
    for _, t in pairs(UI.texts) do t:destroy() end
    UI.prims, UI.texts = {}, {}
end

--- Add one row at UI.y and move UI.y down to the next.
-- @param str string may contain colour tags from cs()
-- @param c table|nil background colour
function UI.line(str, c)
    UI.n = UI.n + 1
    UI.rect('r' .. UI.n, UI.x + 6, UI.y, UI.w - 12, 18, c or P.row)
    UI.text('r' .. UI.n, UI.x + 11, UI.y + 2, str)
    UI.y = UI.y + 19
end
local LABEL = 15        -- width of the label column in characters
--- Write "label   a, b, c" over as many rows as needed, coloured by whether each item can be used.
-- Rows break on the plain text length, because colour tags take no room on screen.
-- @param label string shown on the first row only
-- @param items table array of {text to show, name in the game data, kind = 'ws'|'ma'|'ja'}
-- @param tried table|nil set of kind .. name that were already tried
-- @param only_mine boolean|nil leave out what the player cannot use, whatever the setting says
-- @return boolean true if at least one item was shown
function UI.list(label, items, tried, only_mine)
    local out, len, first, any = {}, 0, true, false
    local function flush()
        if #out == 0 then return end
        UI.line(cs(BLUE, ('%-' .. LABEL .. 's'):format(first and label or '')) .. table.concat(out, ', '))
        first, out, len = false, {}, 0
    end
    for _, it in ipairs(items) do
        local usable = CAN[it[3]] and CAN[it[3]][it[2]]
        if usable or not (only_mine or settings.mine) then
            if len + #it[1] + 2 > COLS - LABEL then flush() end
            local old = tried and tried[it[3] .. it[2]]
            out[#out + 1] = cs(old and GREY or usable and GOLD or WHITE, it[1])
            len = len + #it[1] + 2
            any = true
        end
    end
    flush()
    return any
end
--- Convert plain names to the {text, name, kind} items that UI.list takes.
-- @param l table array of names
-- @param kind string ws, ma or ja
local function named(l, kind) local t = {}; for k, n in ipairs(l) do t[k] = {n, n, kind} end return t end

render = function() if UI.visible and ready then UI.draw() end end
--- Open the window.
-- @param by_itself boolean true if opened automatically; only then is it closed automatically
local function open_window(by_itself) UI.visible = true; UI.auto = by_itself; render() end
--- Hide the window and forget how it was opened.
local function close_window() UI.visible = false; UI.auto = nil; UI.hide_all() end

--- Abyssea tab. With no claimed monster it shows what a claim right now would give.
function UI.abyssea()
    local r = aby_rec(CUR)
    local now = info()
    local min, day = now.time or 0, now.day or 0
    if r then
        UI.line(cs(WHITE, r.name) .. '   ' .. cs(GREY, (r.saw and 'claimed ' or 'first seen claimed ') .. clock(r.min) .. ' ' .. DAYS[r.day]), P.head)
        min, day = r.min, r.day
    else
        UI.line(cs(GREY, 'No monster claimed. This is what a claim right now would give: ') .. cs(WHITE, clock(min) .. ' ' .. DAYS[day]), P.head)
        r = {hint = {}, tried = {}, done = {}}
    end
    local any
    local function head(color, title, detail)
        local d = r.done[color]
        if d then UI.line(cs(GREEN, title .. ' DONE') .. '   ' .. d[1] .. ' by ' .. d[2], P.done) else UI.line(cs(WHITE, title) .. '   ' .. detail, P[color]) end
        any = false
        return not d
    end
    local function none() if not any then UI.line(cs(GREY, '  nothing you can use right now'), P.row) end end

    local red = r.hint.red
    if head('red', 'RED - elemental weapon skill, stops everything', red and cs(GOLD, 'hint: ' .. red) or cs(GREY, 'random, atma and key item')) then
        for _, el in ipairs(ELEMENTS) do
            local l = {}
            for _, e in ipairs(RED_WS) do if e[1] == el then l[#l + 1] = {e[2] .. ' (' .. e[3] .. ')', e[2], 'ws'} end end
            if #l > 0 and (not red or red == el) then any = UI.list(upper(el), l, r.tried) or any end
        end
        none()
    end

    local k = kind_at(min)
    local kind = r.hint.blue and kind_of_weapon(r.hint.blue) or k[1]
    if head('blue', 'BLUE - ' .. kind .. ' weapon skill, stops TP moves', r.hint.blue and cs(GOLD, 'hint: ' .. r.hint.blue) or cs(GREY, clock(k[2]) .. ' to ' .. clock(k[3]))) then
        for _, e in ipairs(BLUE_WS[kind]) do
            if not r.hint.blue or r.hint.blue == e[1] then any = UI.list(upper(e[1]), named(e[2], 'ws'), r.tried) or any end
        end
        none()
    end

    local y = r.hint.yellow
    if head('yellow', 'YELLOW - spell, stops casting', y and cs(GOLD, 'hint: ' .. y) or cs(GREY, 'the day of the claim, the day before and the day after')) then
        if y then any = UI.list(upper(y), named(YELLOW[y], 'ma'), r.tried)
        else for _, d in ipairs({day, (day + 7) % 8, (day + 1) % 8}) do any = UI.list(DAYS[d], named(YELLOW[ELEMENTS[d + 1]], 'ma'), r.tried) or any end end
        none()
    end
    if r.done.red then UI.help = 'Red is done. Do not use a red weapon skill again: a second red lowers the atma and key item chance.'
    else UI.help = 'Exactly one weapon skill or spell per colour works. No proc while the monster casts, is stunned or uses a move.' end
end

local LEVEL = {[5] = {'EXTREME', P.red}, [3] = {'HIGH', P.yellow}, [1] = {'NORMAL', P.head}}
--- Voidwatch tab: active hints, or what the player can use when there are none.
function UI.voidwatch()
    if #VW.landed > 0 then
        local l = {}
        for k = 1, math.min(#VW.landed, 3) do l[k] = VW.landed[k][1] .. ' (' .. VW.landed[k][2] .. ')' end
        UI.line(cs(GREEN, 'Hit so far: ') .. table.concat(l, ', '), P.done)
    end
    local function magic(el, typ)
        local any
        for _, m in ipairs(MAGIC) do
            local l = VW_MAGIC[el][m[1]]
            if l and (not typ or typ == m[1]) then any = UI.list(typ and upper(el) or m[2], named(l, 'ma'), VW.tried) or any end
        end
        return any
    end
    if #VW.hints > 0 then
        for _, h in ipairs(VW.hints) do
            UI.line(cs(WHITE, LEVEL[h.level][1]) .. '   ' .. cs(GOLD, h.raw), LEVEL[h.level][2])
            local any = true
            if h.kind == 'ws' then
                any = false
                for _, e in ipairs(VW_WS) do if e[1] == h.weapon then any = UI.list(upper(e[1]), named(e[2], 'ws'), VW.tried) end end
            elseif h.kind == 'ja' then
                any = false
                for _, e in ipairs(VW_JA) do if e[1] == h.job then any = UI.list(upper(e[1]), named(e[2], 'ja'), VW.tried) end end
            elseif h.kind == 'magic' then
                any = false
                for _, el in ipairs(ELEMENTS) do if not h.element or h.element == el then any = magic(el, h.magic) or any end end
            elseif h.kind == 'pact' then UI.line(h.element and VW_PACT[h.element] or 'The IV magic blood pacts, Holy Mist, Night Terror, Lunar Bay')
            elseif h.kind == 'jug' then UI.line('Any attack move from a beastmaster jug pet')
            elseif h.kind == 'auto' then UI.line('Any attack ability or weapon skill from an automaton') end
            if not any then UI.line(cs(GREY, '  nothing you can use right now')) end
        end
    else
        local ki, have = {}, windower.ffxi.get_key_items() or {}
        local own = {}
        for _, id in pairs(have) do own[id] = true end
        for k, p in ipairs(PERIAPTS) do ki[k] = cs(own[p[1]] and GREEN or RED, p[2]) end
        UI.line(cs(WHITE, 'No hints yet. ') .. cs(GREY, 'Any attack ability, weapon skill or spell can give one.'), P.head)
        UI.line(cs(BLUE, ('%-' .. LABEL .. 's'):format('Periapts')) .. table.concat(ki, ', '))
        UI.line(cs(WHITE, 'What you can hit with right now'), P.head)
        local any = false
        for _, e in ipairs(VW_WS) do any = UI.list(upper(e[1]), named(e[2], 'ws'), VW.tried, true) or any end
        for _, e in ipairs(VW_JA) do any = UI.list(upper(e[1]), named(e[2], 'ja'), VW.tried, true) or any end
        for _, el in ipairs(ELEMENTS) do
            local l = {}
            for _, m in ipairs(MAGIC) do for _, n in ipairs(VW_MAGIC[el][m[1]] or {}) do l[#l + 1] = {n, n, 'ma'} end end
            any = UI.list(upper(el), l, VW.tried, true) or any
        end
        if not any then UI.line(cs(GREY, '  nothing with this job and weapon')) end
    end
    UI.help = '6 normal, 2 high, 1 extreme. A hit one is swapped for a new one. After 5 min /fume changes them: press Clear.'
end

local DCOLOR = {[3] = {'BLUE', P.blue, 'low drop bonus'}, [4] = {'YELLOW', P.yellow, 'medium drop bonus'}, [5] = {'RED', P.red, 'high drop bonus'}}
--- Dynamis tab: proc type of the target, time extensions and the reference tables.
function UI.dynamis()
    local have, n = windower.ffxi.get_key_items() or {}, 0
    for _, id in pairs(have) do for _, g in ipairs(GRANULES) do if id == g then n = n + 1 end end end
    if DIV then UI.line(cs(RED, 'You are in Dynamis - Divergence. These tables are only for the old Dynamis zones.'), P.head) end
    local d = DCOLOR[n]
    if not DIV then UI.line(('Time extensions %d / 5   '):format(n) .. (d and cs(WHITE, 'procs are ' .. d[1] .. ', ' .. d[3]) or cs(RED, 'no procs until you have 3')) ..
        '   ' .. cs(GREEN, 'Procs this visit: ' .. DYN.count), d and d[2] or P.head) end

    local m = target()
    local name = m and m.name or nil
    local min = info().time or 0
    local slot = math.floor(min / 480) % 3 + 1
    local left = math.floor((480 - min % 480) * 2.4 / 60 + 0.5)       -- real minutes until the Nightmare types change
    local kind = name and not DIV and (NMOB[name:lower()] and NMOB[name:lower()][slot] or DMOB[name:lower()])
    if kind then
        local done = DYN.done[m.id]
        UI.line(cs(WHITE, name) .. '   ' .. (done and cs(GREEN, 'already procced by ' .. done) or cs(GOLD, DTYPE_LONG[kind])), done and P.done or P.on)
        if kind == 'ja' and not done then
            local l = {}
            for _, a in ipairs(CAN.pj) do l[#l + 1] = cs(a[2] and GOLD or GREY, a[1]) end
            for k = 1, #l, 6 do UI.line(cs(BLUE, ('%-' .. LABEL .. 's'):format(k == 1 and 'Yours' or '')) .. table.concat(l, ', ', k, math.min(k + 5, #l))) end
        end
    else UI.line(name and cs(WHITE, name) .. '   ' .. cs(GREY, 'not in the list') or cs(GREY, 'Target a monster to see its proc type'), P.head) end

    UI.line(cs(WHITE, 'Beastmen, Kindred, Hydra - by job'), P.head)
    UI.line(cs(BLUE, ('%-' .. LABEL .. 's'):format(DTYPE.ja)) .. 'THF, BST, MNK, NIN, RNG')
    UI.line(cs(BLUE, ('%-' .. LABEL .. 's'):format(DTYPE.ma)) .. 'WHM, BLM, RDM, BRD, SMN')
    UI.line(cs(BLUE, ('%-' .. LABEL .. 's'):format(DTYPE.ws)) .. 'WAR, PLD, DRK, SAM, DRG')
    UI.line(cs(WHITE, 'Nightmare monsters now ') .. cs(GREY, ('%s to %s, changes in about %d min'):format(clock((slot - 1) * 480), slot == 3 and '24:00' or clock(slot * 480), left)), P.head)
    for _, g in ipairs(NIGHT) do
        UI.line(cs(GOLD, ('%-' .. LABEL .. 's'):format(DTYPE[g[2][slot]])) .. table.concat(g[3], ', ') .. cs(GREY, '  ' .. g[1]))
    end
    UI.help = 'One proc per monster. NMs and Nightmare Taurus can proc from anything. The action must target the monster.'
end

--- Redraw the whole window from the current state.
function UI.draw()
    UI.used, UI.hits, UI.created, UI.n, UI.help = {}, {}, false, 0, ''
    refresh_can()
    local pos, w = settings.win, UI.w
    if not UI.drag then             -- keep the title bar on screen
        local ws = windower.get_windower_settings()
        if ws and ws.ui_x_res and ws.ui_y_res then
            pos.x = math.max(0, math.min(pos.x, ws.ui_x_res - w))
            pos.y = math.max(0, math.min(pos.y, ws.ui_y_res - 40))
        end
    end
    local x0, y0 = pos.x, pos.y
    local zone = info().zone
    local where = MODE == 'abyssea' and 'Abyssea - ' .. ABY_ZONE[zone] or MODE == 'dynamis' and 'Dynamis - ' .. DYN_ZONE[zone] or MODE == 'voidwatch' and 'Voidwatch'
    UI.rect('bg', x0, y0, w, UI.h, P.bg)            -- first prim = under everything
    UI.rect('title', x0, y0, w, 26, P.bar)
    UI.text('title', x0 + 8, y0 + 5, cs({255, 255, 255}, 'ProcIt') .. '   ' .. (where and cs(GREEN, where) or cs(GREY, 'not in Abyssea, Voidwatch or Dynamis')), 10)
    UI.button('mine', x0 + w - 206, y0 + 3, 106, 20, settings.mine and P.on or P.btn, settings.mine and 'Showing mine' or 'Showing all', function()
        settings.mine = not settings.mine; settings:save(); UI.draw()
    end)
    UI.button('clear', x0 + w - 94, y0 + 3, 58, 20, P.btn, ' Clear', function() UI.reset(); UI.draw() end)
    UI.button('x', x0 + w - 30, y0 + 3, 26, 20, P.x, ' X', close_window)
    local bw = math.floor((w - 12 - 4 * (#TABS - 1)) / #TABS)
    for k, t in ipairs(TABS) do
        UI.button('tab' .. k, x0 + 6 + (k - 1) * (bw + 4), y0 + 32, bw, 22, settings.tab == t[1] and P.on or P.btn, t[2] .. (MODE == t[1] and '  (here)' or ''),
            function() settings.tab = t[1]; settings:save(); UI.draw() end)
    end
    UI.x, UI.y = x0, y0 + 60
    UI[settings.tab]()
    UI.rect('help', x0 + 6, UI.y + 3, w - 12, 34, P.head)
    UI.text('help', x0 + 10, UI.y + 6, cs({190, 190, 200}, UI.help))
    UI.text('help2', x0 + 10, UI.y + 20, cs(GOLD, 'gold') .. ' = you can use it now   ' .. cs(WHITE, 'white') .. ' = possible   ' .. cs(GREY, 'grey') .. ' = tried or not ready')
    UI.h = UI.y + 43 - y0
    windower.prim.set_size('procitwin_bg', w, UI.h)
    for n in pairs(UI.prims) do if not UI.used[n] then windower.prim.set_visibility(n, false) end end
    for id, t in pairs(UI.texts) do if not UI.used['t:' .. id] then t:hide() end end
    -- something new was created on top of older parts: rebuild once so draw order is right
    if UI.created and not UI.fresh then
        UI.fresh = true; UI.destroy(); UI.draw(); UI.fresh = false
    end
end
--- Forget what was recorded for the open tab.
function UI.reset()
    if settings.tab == 'voidwatch' then reset_vw()
    elseif settings.tab == 'dynamis' then DYN = {done = {}, count = 0}
    elseif CUR then ABY[CUR] = nil; CUR = nil; track() end
end

-------------------------------------------------------------------------------
-- which content am I in?
-------------------------------------------------------------------------------
--- Work out which content the player is in.
-- Zones are checked first. Voidwatch takes place in normal zones, so it relies on the
-- Voidwatcher status, with the spawn message as a 30 minute fallback.
-- @return string|nil abyssea, dynamis or voidwatch
local function detect()
    local zone = info().zone
    if ABY_ZONE[zone] then return 'abyssea' end
    if DYN_ZONE[zone] then return 'dynamis' end
    local p = windower.ffxi.get_player()
    local buff = false
    for _, b in pairs(p and p.buffs or {}) do if b == VOIDWATCHER then buff = true end end
    if vw_buff and not buff then vw_until = 0 end       -- the status wore off: that fight is over
    vw_buff = buff
    if buff or os.time() < vw_until then return 'voidwatch' end
end
--- Apply the result of detect(): switch tab, and open or close the window if auto is on.
changed_mode = function()
    local new = detect()
    DIV = (info().zone or 0) >= DIVERGENCE_FIRST_ZONE and DYN_ZONE[info().zone] ~= nil
    if new == MODE then render_soon(); return end
    MODE = new
    LAST, BUSY, last_proc = {}, {}, {}
    if new then
        settings.tab = new
        if settings.auto and not UI.visible then open_window(true) end
        chat(('%s detected.'):format(new:gsub('^%l', string.upper)))
    elseif UI.auto and settings.auto then close_window() end
    render()
end

-- Mouse types: 0 move, 1 left down, 2 left up, 4 and 5 right button, 10 wheel.
-- Returning true keeps the event from reaching the game.
windower.register_event('mouse', function(mtype, x, y)
    if not UI.visible then return end
    local x0, y0 = settings.win.x, settings.win.y
    local inside = x >= x0 and x <= x0 + UI.w and y >= y0 and y <= y0 + UI.h
    if mtype == 0 and UI.drag then
        settings.win.x, settings.win.y = x - UI.drag[1], y - UI.drag[2]
        if os.clock() - (UI.last_drag or 0) > 0.03 then UI.last_drag = os.clock(); render() end
        return true
    elseif mtype == 1 and inside then
        for k = #UI.hits, 1, -1 do
            local h = UI.hits[k]
            if x >= h.x and x <= h.x + h.w and y >= h.y and y <= h.y + h.h then UI.press = h; return true end
        end
        if y <= y0 + 26 then UI.drag = {x - x0, y - y0} end
        return true
    elseif mtype == 2 then
        if UI.drag then UI.drag = nil; render(); settings:save(); return true end
        if UI.press then
            local h = UI.press
            UI.press = nil
            if x >= h.x and x <= h.x + h.w and y >= h.y and y <= h.y + h.h then h.fn() end
            return true
        end
        if inside then return true end
    elseif (mtype == 4 or mtype == 5 or mtype == 10) and inside then
        return true                 -- don't click the game through the window
    end
end)

local redraw = false            -- a redraw is already on its way
--- Redraw after 0.3 seconds, merging everything that happens until then.
render_soon = function()
    if redraw or not UI.visible then return end
    redraw = true
    coroutine.schedule(function() redraw = false; render() end, 0.3)
end

windower.register_event('time change', function()      -- every Vana'diel minute, about 2.4 seconds
    if not ready or not windower.ffxi.get_player() then return end
    changed_mode()
    if MODE == 'abyssea' then track() end
    for id in pairs(DYN.done) do          -- dead: the same id comes back as a fresh monster
        local m = windower.ffxi.get_mob_by_id(id)
        if m and (m.hpp or 0) == 0 then DYN.done[id] = nil end
    end
end)
windower.register_event('target change', function()
    if not ready or not MODE then return end
    if MODE == 'abyssea' then track() end
    render_soon()
end)
windower.register_event('gain buff', 'lose buff', function(id) if ready and id == VOIDWATCHER then changed_mode() end end)
windower.register_event('job change', function() CAN.at = -99; render_soon() end)
windower.register_event('zone change', function()
    ABY, CUR, DYN = {}, nil, {done = {}, count = 0}
    vw_until, vw_buff = 0, false
    reset_vw()
    if ready then changed_mode() end
end)

local TAB_CMD = {abyssea = 'abyssea', aby = 'abyssea', voidwatch = 'voidwatch', vw = 'voidwatch', dynamis = 'dynamis', dyna = 'dynamis', dyn = 'dynamis'}
windower.register_event('addon command', function(cmd, a, b)
    cmd = cmd and cmd:lower() or ''
    if not ready then chat('Not ready yet, try again in a moment.'); return end
    if TAB_CMD[cmd] then settings.tab = TAB_CMD[cmd]; settings:save(); open_window()
    elseif cmd == '' then if UI.visible then close_window() else open_window() end
    elseif cmd == 'show' or cmd == 'open' then open_window()
    elseif cmd == 'hide' or cmd == 'close' then close_window()
    elseif cmd == 'mine' then settings.mine = not settings.mine; settings:save(); render()
    elseif cmd == 'reset' or cmd == 'clear' then UI.reset(); render(); chat('Cleared.')
    elseif cmd == 'auto' then
        settings.auto = not settings.auto; settings:save()
        chat('Open and close by itself: ' .. (settings.auto and 'on' or 'off'))
    elseif cmd == 'status' then chat('You are doing: ' .. (MODE or 'none of the three') .. '. Zone ' .. tostring(info().zone) .. ', Voidwatcher status ' .. (vw_buff and 'yes' or 'no') .. '.')
    elseif cmd == 'pos' and tonumber(a) and tonumber(b) then settings.win.x, settings.win.y = tonumber(a), tonumber(b); settings:save(); render()
    else chat('//pi [abyssea|voidwatch|dynamis|mine|reset|auto|status|show|hide|pos x y]') end
end)

--- Start once a character is logged in. Runs from both load and login.
local function startup()
    if ready or not windower.ffxi.get_player() or not info().logged_in then return end
    if not UI[settings.tab] or not TAB_CMD[settings.tab] then settings.tab = 'abyssea' end
    ready = true
    changed_mode()
end
windower.register_event('load', function() if info().logged_in then coroutine.schedule(startup, 2) end end)
windower.register_event('login', function() coroutine.schedule(startup, 5) end)
windower.register_event('logout', function() ready, MODE = false, nil; close_window() end)
windower.register_event('unload', function() UI.destroy() end)
