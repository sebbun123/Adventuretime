-- AdventureTime module: CoTH (1.22.2). Call of the Hero gathers - the group cascade (/atcoth), the solo gather
-- (/atcoth group). The emblem is clicked straight from the bag (no charm swap since 1.24.8). Moved out of init.lua as it was; loaded in place with at_module('coth').
-- Shares state with init.lua through globals (COTH, COTHG, myName, log, rezlog...).
local mq = require('mq')
local ImGui = require('ImGui')

-- ===== Call of the Hero: gather the group by CASCADE ===== CoTH summons the target TO the caster, so
-- anyone already gathered who holds an emblem becomes a new summoner.
COTH = {
    ITEM   = 'Wayfarers Brotherhood Emblem',
    OPTS   = '/CastType|Item/NoInterrupt',   -- it has a cast time, so it can be interrupted
    RANGE  = 50,           -- within this of the anchor POINT counts as gathered
    JUMPED = 75,           -- moving further than this in one go is a summon, not walking
    active = false,
    state  = {},           -- name -> { emblem, dist, updated } : emblem timer + distance to the anchor
    at     = nil,          -- { x, y, z, zone, who } : the anchor POINT, and who set it (for LOS)
    skip   = {},           -- name -> when I may consider them again, after they told me no
    grey   = {},           -- name -> when I cast at them: assumed arrived until they say otherwise
    absent = {},           -- summoner -> when they first read as away, so a blip does not lose their job
    startedAt = 0, lastPush = 0, lastPoll = 0,
    pending = nil,         -- { name, at, cast } : who I am summoning and how it is going
}

-- Am I standing at the anchor point AND able to see it?
function coth_here(nm)
    -- HOLD THE TABLE, do not keep reading the global.
    local anchor = COTH.at
    if not anchor then return false end
    if nm and nm:lower() ~= myName:lower() then
        -- THEIR VERDICT, not our arithmetic on their numbers.
        local st = COTH.state[nm]
        if not st then return false end
        if st.here ~= nil then return st.here == 1 end
        return (st.dist or -1) >= 0 and st.dist <= COTH.RANGE and (st.los or 0) == 1
    end
    local z = 0
    pcall(function() z = tonumber(mq.TLO.Zone.ID()) or 0 end)
    if anchor.zone ~= 0 and z ~= anchor.zone then return false end
    local d = coth_dist_to_anchor()
    if d > COTH.RANGE then return false end
    -- CLOSE ENOUGH IS CLOSE ENOUGH.
    if d <= COTH_LOS_FREE then return true end
    return coth_los() == 1
end

-- 1 = I can see the anchor character, or there is nobody to check against. 0 = they are there and I
-- cannot see them.
function coth_los()
    local anchor = COTH.at
    local by = anchor and anchor.by
    if not by or by == '' or by:lower() == myName:lower() then return 1 end
    local id = 0
    pcall(function() id = tonumber(mq.TLO.Spawn('pc =' .. by).ID()) or 0 end)
    if id <= 0 then return 1 end                      -- not in zone: cannot tell, do not block on it
    local los = false
    pcall(function() los = tlo_true(mq.TLO.Spawn('pc =' .. by).LineOfSight()) end)
    return los and 1 or 0
end

function coth_dist_to_anchor()
    local anchor = COTH.at
    if not anchor then return 99999 end
    local x, y, z = 0, 0, 0
    pcall(function() x = tonumber(mq.TLO.Me.X()) or 0 end)
    pcall(function() y = tonumber(mq.TLO.Me.Y()) or 0 end)
    pcall(function() z = tonumber(mq.TLO.Me.Z()) or 0 end)
    local dx, dy, dz = x - anchor.x, y - anchor.y, z - anchor.z
    return math.floor(math.sqrt(dx*dx + dy*dy + dz*dz))
end

-- Can I actually click the emblem?
function coth_emblem()
    local id = 0
    pcall(function() id = tonumber(mq.TLO.FindItem('=' .. COTH.ITEM).ID()) or 0 end)
    if id <= 0 then return -1 end
    local t = -1
    pcall(function() t = tonumber(mq.TLO.FindItem('=' .. COTH.ITEM).TimerReady()) or -1 end)
    if t < 0 then t = 0 end
    return t
end

function coth_read_self()
    local em = coth_emblem()
    local d  = COTH.at and coth_dist_to_anchor() or -1
    return em, d, coth_los()
end

-- Everyone still away from the anchor point, emblem holders first: each one we pull becomes a summoner,
-- so pulling them first is what turns one summoner into three.
function coth_targets()
    local hold, rest, now = {}, {}, mq.gettime()
    for _, nm in ipairs(group_members()) do
        if nm:lower() ~= myName:lower() then
            local st = COTH.state[nm]
            -- Fresh evidence only.
            local skipped = COTH.skip[nm] and now < COTH.skip[nm]
            local grey    = COTH.grey[nm] and (now - COTH.grey[nm]) < COTH_GREY_MS
            if st and (now - (st.updated or 0)) < 6000 and not coth_here(nm)
               and not skipped and not grey then
                if (st.emblem or -1) >= 0 then hold[#hold + 1] = nm else rest[#rest + 1] = nm end
            end
        end
    end
    -- EMBLEM HOLDERS IN CASTING-SPEED ORDER.
    table.sort(hold, function(a, b)
        local ra, rb = coth_rank(a), coth_rank(b)
        if ra ~= rb then return ra < rb end
        return a < b
    end)
    table.sort(rest)
    for _, nm in ipairs(rest) do hold[#hold + 1] = nm end
    -- A BARD GOES TO THE BACK.
    local ordered, bards = {}, {}
    for _, nm in ipairs(hold) do
        if (member_class(nm) or ''):upper() == 'BRD' then bards[#bards + 1] = nm
        else ordered[#ordered + 1] = nm end
    end
    for _, nm in ipairs(bards) do ordered[#ordered + 1] = nm end
    return ordered
end

-- NOBODY REASSIGNS.

-- IS EVERYBODY ACTUALLY HERE?
function coth_all_here()
    for _, nm in ipairs(group_members()) do
        if nm:lower() == myName:lower() then
            if not coth_here() then return false, nm end
        else
            local st = COTH.state[nm]
            if not st then return false, nm end
            if not coth_here(nm) then return false, nm end
        end
    end
    return true
end

-- Everyone at the anchor with a ready emblem, in one order every client computes identically.
function coth_summoners()
    local out, now = {}, mq.gettime()
    for _, nm in ipairs(group_members()) do
        local st = COTH.state[nm]
        if nm:lower() == myName:lower() then
            if coth_here() and coth_emblem() == 0 then out[#out + 1] = nm end
        elseif st and (now - (st.updated or 0)) < 6000 and coth_here(nm) and (st.emblem or -1) == 0 then
            out[#out + 1] = nm
        end
    end
    table.sort(out)
    return out
end

-- HOW MANY EMBLEMS ARE IN THIS GROUP AT ALL?
function coth_emblem_holders()
    local n, now = 0, mq.gettime()
    for _, nm in ipairs(group_members()) do
        if nm:lower() == myName:lower() then
            if coth_emblem() >= 0 then n = n + 1 end
        else
            local st = COTH.state[nm]
            if st and (st.emblem or -1) >= 0 and (now - (st.updated or 0)) < 60000 then n = n + 1 end
        end
    end
    return n
end

function coth_set(on, at)
    if on then
        -- CAPTURE THE POINT, not the person. Whoever starts it fixes the spot; if they wander off
        -- afterwards the gather still means the same place.
        if at then
            COTH.at = at
        else
            local x, y, z, zn = 0, 0, 0, 0
            pcall(function() x = tonumber(mq.TLO.Me.X()) or 0 end)
            pcall(function() y = tonumber(mq.TLO.Me.Y()) or 0 end)
            pcall(function() z = tonumber(mq.TLO.Me.Z()) or 0 end)
            pcall(function() zn = tonumber(mq.TLO.Zone.ID()) or 0 end)
            COTH.at = { x = x, y = y, z = z, zone = zn, by = myName }
            pcall(function() peer_bcast('/at_cothat %d %d %d %d %s', x, y, z, zn, myName) end)
        end
        COTH.active, COTH.startedAt, COTH.pending = true, mq.gettime(), nil
        COTH.skip, COTH.grey, COTHW = {}, {}, nil
        COTH.saidDone, COTH.quietAt, COTH.saidWait = nil, nil, nil
        COTH.saidScarce = nil
        COTH.mine = 0
        pcall(function() peer_bcast('/at_cothgo on') end)
        rezlog('[coth] gather started - anchor point %d,%d,%d',
               COTH.at and COTH.at.x or 0, COTH.at and COTH.at.y or 0, COTH.at and COTH.at.z or 0)
        -- SAY SO IF I CANNOT HELP. A gather where nobody can summon looks identical to one that is simply
        -- slow, and that is worth ten seconds of nobody understanding why nothing happened.
        local em = coth_emblem()
        if em < 0 then
            -- ASK TWICE BEFORE SAYING NO.
            local c = coth_find_charm()
            if c then
                log('[coth] my emblem is in %s - clicking it from there', c)
            else
                log('\\ay[coth] I have no %s - I cannot summon anybody\\ax', COTH.ITEM)
            end
        elseif em > 0 then
            log('[coth] my emblem is %ds into reuse - I will summon when it is ready', em)
        end
    else
        COTH.active, COTH.pending, COTH.at, COTHW = false, nil, nil, nil
        COTH.dbg = ''
        pcall(function() peer_bcast('/at_cothgo off') end)
        rezlog('[coth] gather stopped')
    end
end

-- Runs on the SUMMONED character: has my own position jumped?
COTHW = nil
function coth_watch_tick()
    local w = COTHW
    if not w then return end
    local x, y, z = 0, 0, 0
    pcall(function() x = tonumber(mq.TLO.Me.X()) or 0 end)
    pcall(function() y = tonumber(mq.TLO.Me.Y()) or 0 end)
    pcall(function() z = tonumber(mq.TLO.Me.Z()) or 0 end)
    local dx, dy, dz = x - w.x, y - w.y, z - w.z
    local moved = math.floor(math.sqrt(dx*dx + dy*dy + dz*dz))
    -- ARRIVED IS A PLACE, NOT A DISTANCE.
    local here = false
    pcall(function() here = (coth_dist_to_anchor() <= COTH.RANGE) and (coth_los() == 1) end)
    if moved >= COTH.JUMPED or here then
        -- MY WHOLE PICTURE AT THE MOMENT I LAND. If I am about to decide I am NOT with the group, this
        -- line says which half failed - too far from the point, or no line of sight to the anchor.
        local a = COTH.at
        rezlog('[coth] arrived after %s cast - moved %d, now %d from the anchor (limit %d, los=%d to %s)%s',
               w.by, moved, coth_dist_to_anchor(), COTH.RANGE, coth_los(), a and a.by or '?',
               (moved < COTH.JUMPED) and ' [short summon - counted by position, not distance]' or '')
        -- Arrival is the expected case and does not need announcing to five other people; the summoner
        -- hears it directly and the log has it.
        pcall(function() peer_bcast('/at_cotharrived %s', myName) end)
        COTHW = nil
        return
    end
    -- Not moved yet.
    if not w.cast then return end
    if (mq.gettime() - w.castAt) > COTH_SETTLE then
        rezlog('[coth] %s finished casting and I did not move - telling them', w.by)
        pcall(function() mq.cmdf('/gsay CoTH: %s cast but I did NOT move - still %d away',
                                 w.by, coth_dist_to_anchor()) end)
        pcall(function() peer_cmdf(w.by, '/at_cothhere %s no failed', myName) end)
        COTHW = nil
    end
end


-- How long to leave a target alone after it says no.
COTH_BARD_CAST = 11000
-- How many summons a bard does before handing over, if anyone else can take it.
COTH_BARD_MAX  = 2
-- ...UNLESS THE EMBLEM IS SCARCE.
COTH_BARD_SCARCE = 2

-- WHO SHOULD SPEND THE EMBLEM WHEN MORE THAN ONE COULD.
COTH_CLASS_RANK = {
    DRU = 1, CLR = 1, SHM = 1,                 -- healers: beneficial spell haste is near universal
    ENC = 2, NEC = 2, WIZ = 2, MAG = 2,        -- pure casters
    RNG = 3, BST = 3, SHD = 3, PAL = 3,        -- hybrids
    BRD = 4,                                   -- already stands back on its own; last if it does not
}
COTH_RANK_DEFAULT = 4
-- How many the anchor takes before class order applies to it.
COTH_ANCHOR_CASTS = 2

-- MY OWN CLASS, read locally, which is the one read that cannot fail for want of a spawn.
function coth_my_class()
    local c = ''
    pcall(function() c = tostring(mq.TLO.Me.Class.ShortName() or '') end)
    return (c ~= '' and c ~= 'NULL') and c:upper() or '?'
end

-- THE REPORT FIRST, the local read second. What the character said about itself beats what we can see of
-- it from here - and during a gather we can usually see nothing at all.
function coth_rank(nm)
    local st = COTH.state[nm]
    local c = st and st.class or ''
    if c == '' then c = (member_class(nm) or ''):upper() end
    return COTH_CLASS_RANK[c] or COTH_RANK_DEFAULT
end
COTH_LOS_FREE  = 25
-- How long to keep reporting after deciding the gather is over. Covers the gap where somebody else has
-- not reached the same conclusion and is still deciding from my last report.
COTH_LINGER    = 15000
COTH_GREY_MS   = 8000
COTH_ASK_MS    = 400
COTH_SKIP_BUSY = 15000
COTH_SKIP_FAIL = 4000
COTH_SETTLE  = 3000    -- after the cast lands, how long to allow for the client to actually move me
COTH_GIVE_UP = 25000   -- backstop for a target that never answers at all: crashed, zoned, gone
-- AND A BACKSTOP FOR THE WHOLE GATHER.
COTH_RUN_MAX = 300000

-- THE SUMMON IN STEPS (1.21.2). Ask, cast, see it start, see it land - each looked at once a tick instead of
-- waited out inside one (it used to hold the whole loop: the ask 400ms, the start up to 3s, the cast up to 20s,
-- and a bard 11s - no rez, DI or burn work while it waited). Returns true while a summon is in hand.
function coth_cast_step(now)
    local c = COTH.cast
    if not c then return false end
    local function done()
        COTH.grey[c.name] = mq.gettime()
        COTH.pending = nil
        COTH.mine = (COTH.mine or 0) + 1
        COTH.cast = nil
    end
    if c.phase == 'ask' then
        if COTH.pending == nil then COTH.cast = nil; return true end   -- they said no while we asked: nothing spent
        if now < c.untilT then COTH.dbg = 'asking ' .. c.name; return true end
        -- AND LOOK AGAIN BEFORE SPENDING IT.
        if coth_here(c.name) then
            rezlog('[coth] %s got here while I was asking - not summoning them', c.name)
            COTH.pending, COTH.cast = nil, nil
            return true
        end
        -- TELL EVERYONE THEY ARE MINE, now that the target has agreed.
        pcall(function() peer_bcast('/at_cothmine %s', c.name) end)
        local ts = COTH.state[c.name] or {}
        rezlog('[coth] summoning %s (their report: dist=%s los=%s here=%s, %.1fs old)',
               c.name, tostring(ts.dist), tostring(ts.los), tostring(ts.here),
               (mq.gettime() - (ts.updated or mq.gettime())) / 1000)
        -- IN GROUP CHAT, not just the log.
        pcall(function() mq.cmdf('/gsay CoTH: summoning %s', c.name) end)
        -- NOTHING ON THE CURSOR, OR NOTHING HAPPENS.
        local clear, stuck = cursor_stow('coth')
        if not clear then
            rezlog('\\ar[coth] NOT casting - "%s" is stuck on the cursor and casting with a held item '
                .. 'disconnects the client. Clear it and the next pass will summon %s.\\ax',
                   tostring(stuck or '?'), c.name)
            COTH.pending, COTH.cast = nil, nil
            return true
        end
        at_cast(COTH.ITEM .. COTH.OPTS, c.tid)
        -- BARDS GET NO CAST BAR FROM THE EMBLEM.
        if c.bard then
            rezlog('[coth] bard: no cast bar to watch, firing blind and assuming it lands')
            c.phase, c.untilT = 'bard', now + COTH_BARD_CAST
            return true
        end
        -- WAIT FOR IT TO START BEFORE WAITING FOR IT TO END.
        c.phase, c.castFrom, c.untilT = 'start', now, now + 3000
        return true
    end
    if c.phase == 'bard' then
        if now < c.untilT then COTH.dbg = 'bard casting on ' .. c.name; return true end
        pcall(function() peer_cmdf(c.name, '/at_cothcast %s', myName) end)
        local nm = c.name
        done()
        rezlog('[coth]   cast sent for %s - assuming they made it, moving on', nm)
        return true
    end
    local casting = 0
    pcall(function() casting = tonumber(mq.TLO.Me.Casting.ID()) or 0 end)
    if c.phase == 'start' then
        local t = -1
        pcall(function() t = tonumber(mq.TLO.FindItem('=' .. COTH.ITEM).TimerReady()) or -1 end)
        if casting <= 0 and t <= 0 then
            if now < c.untilT then COTH.dbg = 'emblem going out for ' .. c.name; return true end
            rezlog('\\ay[coth] the emblem never went out for %s (no cast bar, timer still ready) - releasing\\ax', c.name)
            COTH.pending, COTH.cast = nil, nil
            COTH.skip[c.name] = mq.gettime() + COTH_SKIP_FAIL
            return true
        end
        -- Now wait for it to LAND.
        c.sawBar = casting > 0
        if c.sawBar then
            c.untilT = now + 20000
        else
            rezlog('[coth] no cast bar on this character - waiting out the emblem cast time instead')
            local ms = 0
            pcall(function()
                ms = (tonumber(mq.TLO.FindItem('=' .. COTH.ITEM).Clicky.CastTime.TotalSeconds()) or 0) * 1000
            end)
            if ms <= 0 then ms = 10000 end
            c.untilT = now + ms
        end
        c.phase = 'cast'
        return true
    end
    -- c.phase == 'cast'
    if now < c.untilT and not (c.sawBar and casting <= 0) then COTH.dbg = 'summoning ' .. c.name; return true end
    if COTH.pending then
        pcall(function() peer_cmdf(c.name, '/at_cothcast %s', myName) end)
    end
    -- ASSUME IT LANDED AND CARRY ON.
    local nm, sawBar = c.name, c.sawBar
    local took = (mq.gettime() - (c.castFrom or mq.gettime())) / 1000
    done()
    -- Only meaningful when a cast bar was seen: without one the wait above was the cast time, not a measure.
    if sawBar then
        COTH.castSecs = took
        rezlog('[coth]   cast finished for %s in %.1fs - assuming they made it, moving on', nm, took)
    else
        rezlog('[coth]   cast finished for %s - assuming they made it, moving on', nm)
    end
    return true
end

function coth_tick()
    -- GIVE UP ON THE WHOLE RUN, not just on one target. See COTH_RUN_MAX.
    if COTH.active and COTH.startedAt and (mq.gettime() - COTH.startedAt) > COTH_RUN_MAX then
        local left = {}
        for _, nm in ipairs(group_members()) do
            local st = COTH.state[nm]
            if st and (st.here or 0) == 0 and nm:lower() ~= myName:lower() then left[#left + 1] = nm end
        end
        rezlog('\\ay[coth] gather ran %ds without finishing - stopping%s\\ax', COTH_RUN_MAX / 1000,
               (#left > 0) and (' (still out: ' .. table.concat(left, ', ') .. ')') or '')
        COTH.active, COTH.pending = false, nil
        if (COTH.at and COTH.at.by or ''):lower() == myName:lower() then
            pcall(function() peer_bcast('/at_cothgo off') end)
        end
        return
    end
    -- Still reporting after the gather ends, briefly: see COTH.quietAt below.
    local now = mq.gettime()
    if not COTH.active then
        COTH.cast = nil   -- a summon in hand ends with the gather (1.21.2)
        if COTH.quietAt and (now - COTH.quietAt) < COTH_LINGER then
            local em, d, los = coth_read_self()
            if (now - COTH.lastPush) > 1000 then
                COTH.lastPush = now
                pcall(function()
                    peer_bcast('/at_coth %s %d %d %d %d %s', myName, em, d, los,
                               coth_here() and 1 or 0, coth_my_class())
                end)
            end
        end
        return
    end

    -- Report my own emblem and distance so the others can plan.
    if (now - COTH.lastPush) > 1000 then
        COTH.lastPush = now
        -- Send the VERDICT alongside the parts. The parts stay for the panel and for diagnosing a
        -- disagreement; the verdict is what everyone actually acts on.
        local em, d, los = coth_read_self()
        local here = coth_here() and 1 or 0
        -- SAY WHEN MY OWN VERDICT CHANGES, with the numbers behind it.
        if here ~= COTH.saidHere then
            COTH.saidHere = here
            local a = COTH.at
            rezlog('[coth] I am now %s: %d from the anchor (limit %d), los=%d to %s, zone %s',
                   (here == 1) and 'WITH THE GROUP' or 'AWAY', d, COTH.RANGE, los,
                   a and a.by or '?', a and tostring(a.zone) or '?')
        end
        COTH.state[myName] = { emblem = em, dist = d, los = los, here = here, updated = now }
        pcall(function() peer_bcast('/at_coth %s %d %d %d %d %s', myName, em, d, los, here,
                                    coth_my_class()) end)
    end

    -- A SUMMON IN HAND GOES ON FIRST (1.21.2: in steps, one a tick).
    if coth_cast_step(now) then return end

    -- Am I waiting on somebody? Nothing else happens until that resolves.
    if COTH.pending then
        local p = COTH.pending
        if (now - p.at) > COTH_GIVE_UP then
            rezlog('\\ay[coth] %s never answered in %ds - giving up on them\\ax', p.name, COTH_GIVE_UP / 1000)
            COTH.pending = nil
        end
        COTH.dbg = 'waiting on ' .. p.name
        return
    end

    -- FINISHED ONLY WHEN EVERY MEMBER SAYS THEY ARE HERE, not when the queue happens to be empty.
    local left = coth_targets()
    local allHere, waitingOn = coth_all_here()
    if allHere then
        COTH.active, COTH.dbg = false, 'group gathered'
        -- KEEP REPORTING FOR A MOMENT.
        COTH.quietAt = now
        -- ONCE. Every character reached this and logged it on its own pass, so one finished gather
        -- produced six identical lines.
        if not COTH.saidDone then
            COTH.saidDone = true
            -- HOW LONG IT TOOK, from the moment the gather started.
            local secs = (now - (COTH.startedAt or now)) / 1000
            rezlog('[coth] gather complete in %.1fs - everyone is with the group', secs)
            if (COTH.at and COTH.at.by or ''):lower() == myName:lower() then
                pcall(function()
                    mq.cmdf('/gsay CoTH: Everyone is here. Took %.0f seconds to summon the group.', secs)
                end)
            end
        end
        return
    end
    -- NOT finished.
    if #left == 0 then
        COTH.dbg = 'waiting on ' .. tostring(waitingOn)
        if not COTH.saidWait or (now - COTH.saidWait) > 5000 then
            COTH.saidWait = now
            rezlog('[coth] nobody to summon right now - still waiting on %s', tostring(waitingOn))
        end
        return
    end

    -- Can I summon at all?
    if not coth_here() then COTH.dbg = 'not at the anchor myself'; return end
    local em = coth_emblem()
    if em ~= 0 then COTH.dbg = (em < 0) and 'no emblem' or ('emblem ' .. em .. 's'); return end

    -- WHO COULD BE HELPING, AND WHO IS NOT. A gather where one character does all the work while three
    -- stand there able-bodied is the symptom; this says which of the two tests each one failed.
    if not COTH.saidWho or (now - COTH.saidWho) > 10000 then
        COTH.saidWho = now
        local parts = {}
        for _, nm in ipairs(group_members()) do
            if nm:lower() ~= myName:lower() then
                local st = COTH.state[nm]
                parts[#parts + 1] = string.format('%s[%s/%s]', nm,
                    st and tostring(st.here) or '?', st and tostring(st.emblem) or '?')
            end
        end
        rezlog('[coth] group (here/emblem): %s', table.concat(parts, ' '))
    end

    -- Am I a bard? Needed twice below - for the always-casting exemption and for the blind cast - so it
    -- is read once here rather than derived at each site.
    local iAmBard = (member_class(myName) or ''):upper() == 'BRD'

    -- A BARD THAT STARTED THIS STEPS BACK ONCE OTHERS CAN CARRY IT.
    if iAmBard and (COTH.mine or 0) >= COTH_BARD_MAX then
        -- ONE OTHER SUMMONER IS NOT ENOUGH WHEN IT IS THE ONLY OTHER SUMMONER.
        local holders = coth_emblem_holders()
        if holders > COTH_BARD_SCARCE then
            local others = 0
            for _, nm in ipairs(coth_summoners()) do
                if nm:lower() ~= myName:lower() then others = others + 1 end
            end
            if others > 0 then
                COTH.dbg = string.format('bard: %d others can summon now, standing back', others)
                return
            end
        else
            COTH.dbg = string.format('bard: only %d emblem(s) in the group - carrying on', holders)
            if not COTH.saidScarce then
                COTH.saidScarce = true
                rezlog('[coth] only %d emblem(s) between us - the bard keeps summoning rather than standing back',
                       holders)
            end
        end
    end

    -- LET THE FASTER CASTER TAKE IT.
    do
        local iAmAnchor = ((COTH.at and COTH.at.by) or ''):lower() == myName:lower()
        if not (iAmAnchor and (COTH.mine or 0) < COTH_ANCHOR_CASTS) then
            local myRank, better = coth_rank(myName), nil
            for _, nm in ipairs(coth_summoners()) do
                if nm:lower() ~= myName:lower() and coth_rank(nm) < myRank then
                    better = nm; break
                end
            end
            if better then
                COTH.dbg = string.format('%s casts faster and is ready - standing back', better)
                if not COTH.saidRank or (now - COTH.saidRank) > 8000 then
                    COTH.saidRank = now
                    rezlog('[coth] %s (%s) is ready and casts faster than me (%s) - letting them take it',
                           better, member_class(better) or '?', member_class(myName) or '?')
                end
                return
            end
        end
    end

    -- TAKE THE FIRST ONE NOBODY HAS. coth_targets is already ordered - emblem holders first - and skip
    -- holds anyone who has told me no recently, whether that was 'busy' or a failed summon.
    local mine
    for _, tgt in ipairs(left) do
        if not (COTH.skip[tgt] and now < COTH.skip[tgt]) then mine = tgt; break end
    end
    if not mine then COTH.dbg = 'everyone left is spoken for'; return end

    -- NOT WHILE ALREADY CASTING.
    if not iAmBard then
        local busy = 0
        pcall(function() busy = tonumber(mq.TLO.Me.Casting.ID()) or 0 end)
        if busy > 0 then COTH.dbg = 'already casting'; return end
    end

    local tid = 0
    pcall(function() tid = tonumber(mq.TLO.Spawn('pc =' .. mine).ID()) or 0 end)
    if tid <= 0 then COTH.dbg = mine .. ' is not in zone'; return end

    -- ASK FIRST, THEN SPEND THE EMBLEM. The answer is read on later ticks (coth_cast_step), not waited for.
    pcall(function() peer_cmdf(mine, '/at_cothwatch %s', myName) end)
    COTH.pending = { name = mine, at = now }
    COTH.cast = { phase = 'ask', name = mine, tid = tid, bard = iAmBard, untilT = now + COTH_ASK_MS }
end


COTH_SPELL = 'Call of the Hero'

function coth_item_has_emblem(item)
    local nm = ''
    pcall(function() nm = tostring(item.Name() or '') end)
    if nm == '' or nm == 'NULL' then return false end
    for a = 1, 6 do
        local stype = 0
        pcall(function() stype = tonumber(item['AugSlot' .. a]()) or 0 end)
        if stype > 0 and stype ~= 20 and stype ~= 30 then
            local an = ''
            pcall(function() an = tostring(item.AugSlot(a).Item.Name() or '') end)
            if an == COTH.ITEM then return true end
        end
    end
    -- Fallback: the item itself is the clicky rather than hosting an aug that is.
    local sp, cl = '', ''
    pcall(function() sp = tostring(mq.TLO.FindItem('=' .. nm).Spell.Name() or '') end)
    pcall(function() cl = tostring(mq.TLO.FindItem('=' .. nm).Clicky.Name() or '') end)
    local want = COTH_SPELL:lower()
    return sp:lower() == want or cl:lower() == want
end

-- Returns: name, alreadyWorn. nil when this character has no such item at all.
function coth_find_charm()
    local worn = ''
    pcall(function() worn = tostring(mq.TLO.Me.Inventory('charm').Name() or '') end)
    if worn ~= '' and worn ~= 'NULL' then
        local hit = false
        pcall(function() hit = coth_item_has_emblem(mq.TLO.Me.Inventory('charm')) end)
        if hit then return worn, true end
    end
    -- Twelve, not ten: augcheck walks pack1..12 and there is no reason to look at fewer.
    for pk = 1, 12 do
        local slots = 0
        pcall(function() slots = tonumber(mq.TLO.Me.Inventory('pack' .. pk).Container()) or 0 end)
        for s = 1, slots do
            local id = 0
            pcall(function() id = tonumber(mq.TLO.Me.Inventory('pack' .. pk).Item(s).ID()) or 0 end)
            if id > 0 then
                local hit, nm = false, ''
                pcall(function()
                    hit = coth_item_has_emblem(mq.TLO.Me.Inventory('pack' .. pk).Item(s))
                    nm  = tostring(mq.TLO.Me.Inventory('pack' .. pk).Item(s).Name() or '')
                end)
                if hit and nm ~= '' then return nm, false end
            end
        end
    end
    return nil, false
end

-- =========================================================================== SOLO GATHER - /atcoth
-- group.
COTHG = { active = false, at = nil, castAt = 0, done = 0, saidWait = 0, startedAt = 0 }
COTHG_GIVE_UP = 300000   -- a whole run cannot outlast this, however stubborn the list is

-- Everyone in the group except me, with what the CLIENT can see: spawn id and how far away they are.
-- A member with no spawn is in another zone and cannot be summoned - said once rather than retried.
function cothg_targets()
    local out = {}
    local n = 0
    pcall(function() n = tonumber(mq.TLO.Group.Members()) or 0 end)
    for i = 1, n do
        local nm, id, dist = '', 0, -1
        pcall(function() nm = tostring(mq.TLO.Group.Member(i).Name() or '') end)
        pcall(function() id = tonumber(mq.TLO.Group.Member(i).Spawn.ID()) or 0 end)
        pcall(function() dist = tonumber(mq.TLO.Group.Member(i).Spawn.Distance3D()) or -1 end)
        -- Distance3D exists (checked against MacroQuest's own MQ2SpawnType), but a failed read would
        -- come back -1 and read as 'far', which summons somebody standing next to me.
        if dist < 0 then
            pcall(function() dist = tonumber(mq.TLO.Group.Member(i).Spawn.Distance()) or -1 end)
        end
        if nm ~= '' and nm:lower() ~= myName:lower() then
            out[#out + 1] = { name = nm, id = id, dist = dist }
        end
    end
    return out
end

function cothg_set(on)
    if on then
        local x, y, z = 0, 0, 0
        pcall(function() x = tonumber(mq.TLO.Me.X()) or 0 end)
        pcall(function() y = tonumber(mq.TLO.Me.Y()) or 0 end)
        pcall(function() z = tonumber(mq.TLO.Me.Z()) or 0 end)
        COTHG.active, COTHG.at = true, { x = x, y = y, z = z }
        COTHG.castAt, COTHG.done, COTHG.saidWait = 0, 0, 0
        COTHG.startedAt = mq.gettime()
        rezlog('[cothg] solo gather started - I am the only summoner')
        -- SAY IT OUT LOUD.
        pcall(function() mq.cmd('/gsay CoTH: Gathering the group') end)
    else
        COTHG.active = false
        rezlog('[cothg] solo gather stopped after %d summon(s)', COTHG.done or 0)
    end
end

function cothg_tick()
    if not COTHG.active then COTHG.cast = nil; return end
    local now = mq.gettime()
    -- A SUMMON IN HAND, in steps (1.21.2): see the cast start, then see it finish - looked at once a tick, not
    -- waited out inside it (it held the whole loop up to 3s, then up to 20s).
    local c = COTHG.cast
    if c then
        local casting = 0
        pcall(function() casting = tonumber(mq.TLO.Me.Casting.ID()) or 0 end)
        if c.phase == 'start' then
            local tr = -1
            pcall(function() tr = tonumber(mq.TLO.FindItem('=' .. COTH.ITEM).TimerReady()) or -1 end)
            if casting <= 0 and tr <= 0 then
                if now < c.untilT then return end
                rezlog('\\ay[cothg] the emblem never went out for %s\\ax', c.name)
                COTHG.cast = nil
                return
            end
            c.sawBar = casting > 0
            c.phase, c.untilT = 'cast', now + (c.sawBar and 20000 or 11000)
            return
        end
        if now < c.untilT and not (c.sawBar and casting <= 0) then return end
        COTHG.cast = nil
        COTHG.done = (COTHG.done or 0) + 1
        rezlog('[cothg]   cast finished for %s in %.1fs', c.name, (mq.gettime() - c.castFrom) / 1000)
        return
    end
    if (now - (COTHG.startedAt or now)) > COTHG_GIVE_UP then
        rezlog('\\ay[cothg] giving up after %ds\\ax', COTHG_GIVE_UP / 1000)
        pcall(function() mq.cmd('/gsay CoTH: giving up - some of you will need to make your own way.') end)
        cothg_set(false)
        return
    end
    local far, missing = {}, {}
    for _, m in ipairs(cothg_targets()) do
        if m.id <= 0 then missing[#missing + 1] = m.name
        elseif m.dist < 0 or m.dist > COTH.RANGE then far[#far + 1] = m end
    end
    if #far == 0 then
        rezlog('[cothg] everyone is here after %d summon(s)%s', COTHG.done or 0,
               (#missing > 0) and (' - not in zone: ' .. table.concat(missing, ', ')) or '')
        local secs = (now - (COTHG.startedAt or now)) / 1000
        -- Only worth saying if something actually happened - announcing a gather where nobody needed
        -- summoning is noise in somebody else's chat window.
        if (COTHG.done or 0) > 0 then
            pcall(function()
                mq.cmdf('/gsay CoTH: everyone is here - %d summoned in %.0f seconds.', COTHG.done, secs)
            end)
        end
        -- NAME WHO IS STILL OUT. This is the one thing a person can act on and the script cannot: a
        -- member in another zone has to walk or gate, and nobody knows that unless they are told.
        if #missing > 0 then
            pcall(function()
                mq.cmdf('/gsay CoTH: cannot reach %s - not in this zone.', table.concat(missing, ', '))
            end)
        end
        cothg_set(false)
        return
    end
    -- FURTHEST FIRST. With one summoner the order is only about not wasting a cast on somebody who was
    -- about to walk in anyway.
    table.sort(far, function(a, b) return (a.dist or 0) > (b.dist or 0) end)

    local em = coth_emblem()
    if em ~= 0 then
        if em > 0 and (now - (COTHG.saidWait or 0)) > 10000 then
            COTHG.saidWait = now
            rezlog('[cothg] emblem back in %ds - %d still out', em, #far)
        elseif em < 0 then
            rezlog('\\ay[cothg] I have no %s - stopping\\ax', COTH.ITEM)
            pcall(function() mq.cmd('/gsay CoTH: I cannot find my emblem - stopping.') end)
            cothg_set(false)
        end
        return
    end

    local t = far[1]
    -- SAME CURSOR GUARD AS THE GROUP GATHER. This path had none at all - it cast straight into whatever
    -- was held, and casting with an item on the cursor disconnects the client.
    local clear, stuck = cursor_stow('cothg')
    if not clear then
        rezlog('\\ar[cothg] NOT casting - "%s" is stuck on the cursor. Clear it and the next pass '
            .. 'will summon %s.\\ax', tostring(stuck or '?'), t.name)
        return
    end
    rezlog('[cothg] summoning %s (%d away)', t.name, t.dist or -1)
    pcall(function() mq.cmdf('/gsay CoTH: summoning %s now.', t.name) end)
    at_cast(COTH.ITEM .. COTH.OPTS, t.id)
    -- SAME TWO-PART WATCH AS THE GROUP GATHER: see the cast start, then see it finish (the steps at the top). A bard
    -- gets no bar from the emblem, so the reuse timer starting counts as proof it went out.
    COTHG.cast = { phase = 'start', name = t.name, castFrom = now, untilT = now + 3000 }
end
