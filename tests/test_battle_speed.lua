local T = _G.T
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

local speedMod = require("api.battle_speed")
local battleMod = require("api.battle")
local animMod = require("api.anim")
local modenv = require("core.modenv")
local ownership = require("core.ownership")

local function uobj(fields)
    local t = fields or {}
    t.IsValid = t.IsValid or function() return true end
    t.GetAddress = t.GetAddress or function(self) return self._addr or tostring(self) end
    t.GetFullName = t.GetFullName or function(self) return self._fullName or "/Game/Test/Obj" end
    t.GetName = t.GetName or function(self) return self._name or "Obj" end
    return t
end

local function close(a, b)
    return type(a) == "number" and type(b) == "number" and math.abs(a - b) <= 1e-6
end

local function makeRateObj(kind, fullName, addr, rate)
    local o = uobj({ _fullName = fullName, _addr = addr })
    o.PlayRate = rate
    if kind ~= "property" then
        o.GetPlayRate = function(self) return self.PlayRate end
        o.SetPlayRate = function(self, v) self.PlayRate = v end
    end
    return o
end

local function makeTimeline(ownerName, addr, rate, owner)
    local comp = makeRateObj("method", "TimelineComponent /Game/Level/Actor.Timeline", addr, rate)
    if owner then comp.GetOwner = function() return owner end end
    if ownerName and not owner then
        comp.GetOwner = function() return uobj({ _fullName = ownerName, _addr = "owner_" .. addr }) end
    end
    return comp
end

local function makeController(opts)
    local env = {
        flipbooks = opts.flipbooks or {},
        timelines = opts.timelines or {},
        sequences = opts.sequences or {},
        movieScenes = opts.movieScenes or {},
        skeletal = opts.skeletal or {},
        media = opts.media or {},
    }
    local ctrl = speedMod.new({
        useNotify = false,
        isValid = function(o) return o ~= nil and type(o.IsValid) == "function" and o:IsValid() == true end,
        findAll = function(cls)
            if cls == "PaperFlipbookComponent" then return env.flipbooks end
            if cls == "TimelineComponent" then return env.timelines end
            if cls == "LevelSequencePlayer" then return env.sequences end
            if cls == "MovieSceneSequencePlayer" then return env.movieScenes end
            if cls == "SkeletalMeshComponent" then return env.skeletal end
            if cls == "MediaPlayer" then return env.media end
            return {}
        end,
    })
    return ctrl, env
end

test("battle speed: scales targeted battle playback components, clamps, and restores exact baselines", function()
    local drink = uobj({ _fullName = "BP_Drink_C /Game/Level/BP_Drink_C_1", _addr = "drink_actor" })
    local glass = uobj({ _fullName = "BP_Glass_C /Game/Level/BP_Glass_C_0", _addr = "glass_actor" })
    local timeline = makeTimeline(nil, "tl_drink", 0.5821, drink)
    local flipbook = makeRateObj("method", "PaperFlipbookComponent /Game/Level/BP_Glass_C_0.PaperFlipbook_Glass", "fb_glass", 0.75)
    flipbook.GetOwner = function() return glass end
    local sequence = makeRateObj("method", "LevelSequencePlayer /Game/Level/LevelSequenceActor.AnimationPlayer", "seq_shuffle", 1.0)
    sequence.Sequence = uobj({ _fullName = "/Game/Bacchus/Art/LevelSequence/LS_GlassShuffle.LS_GlassShuffle", _addr = "ls_seq" })
    local media = uobj({ _fullName = "MediaPlayer /Game/Bacchus/Gameplay/Character/Fam/MP_MainGame_Fam_00", _addr = "media_fam" })
    media.Rate = 1.25
    media.IsPlaying = function() return true end
    media.GetRate = function(self) return self.Rate end
    media.SetRate = function(self, v) self.Rate = v; return true end
    local skeletal = makeRateObj("method", "SkeletalMeshComponent /Game/Level/BP_Drinker_Player_C.CharacterMesh0", "sk_drinker", 1.0)
    skeletal.GetOwner = function() return uobj({ _fullName = "BP_Drinker_Player_C /Game/Level/BP_PL0000_C_0", _addr = "sk_owner" }) end
    local candle = makeRateObj("method", "PaperFlipbookComponent /Game/Level/BP_LPCandle_C_0.PF_FIRE", "fb_candle", 1.0)
    local unrelatedTimeline = makeTimeline("BP_OtherProp_C /Game/Level/Other", "tl_other", 0.9)
    local explicitActor = uobj({ _fullName = "BP_Custom_C /Game/Level/Custom", _addr = "explicit_actor", CustomTimeDilation = 1.25 })

    local ctrl, env = makeController({
        flipbooks = { flipbook, candle },
        timelines = { timeline, unrelatedTimeline },
        sequences = { sequence },
        movieScenes = { sequence },
        skeletal = { skeletal },
        media = { media },
    })

    local globalSetterCalls = 0
    local savedStatics = rawget(_G, "GameplayStatics")
    _G.GameplayStatics = {
        SetGlobalTimeDilation = function() globalSetterCalls = globalSetterCalls + 1 end,
    }

    local token, err = ctrl.setSpeed(2, { targets = { explicitActor } })
    truthy(token ~= nil, tostring(err))
    eq(token:active(), true)
    eq(token:value(), 2)
    truthy(close(timeline.PlayRate, 0.5821 * 2), "timeline scaled")
    truthy(close(flipbook.PlayRate, 0.75 * 2), "flipbook scaled")
    truthy(close(sequence.PlayRate, 2), "sequence scaled")
    truthy(close(media.Rate, 2.5), "media scaled")
    truthy(close(skeletal.PlayRate, 2), "skeletal scaled")
    truthy(close(explicitActor.CustomTimeDilation, 2.5), "explicit actor dilation scaled")
    truthy(close(candle.PlayRate, 1), "unrelated candle preserved")
    truthy(close(unrelatedTimeline.PlayRate, 0.9), "unrelated timeline preserved")
    eq(globalSetterCalls, 0, "global time dilation not used")

    ctrl.refresh()
    ctrl.refresh()
    truthy(close(timeline.PlayRate, 0.5821 * 2), "repeated refresh does not stack")
    truthy(close(flipbook.PlayRate, 0.75 * 2), "repeated refresh flipbook stays scaled")

    eq(token:set(0.5), true)
    eq(token:value(), 0.5)
    truthy(close(timeline.PlayRate, 0.5821 * 0.5), "token:set scales from original baseline")
    truthy(close(media.Rate, 1.25 * 0.5), "media rate scales from its original baseline")

    eq(token:set(99), true)
    eq(token:value(), 4)
    truthy(close(timeline.PlayRate, 0.5821 * 4), "high clamp 4x")
    eq(token:set(0.001), true)
    eq(token:value(), 0.25)
    truthy(close(timeline.PlayRate, 0.5821 * 0.25), "low clamp 0.25x")
    eq(token:set(1), true)
    truthy(close(timeline.PlayRate, 0.5821), "rate 1 restores baseline while active")
    truthy(close(explicitActor.CustomTimeDilation, 1.25), "rate 1 restores explicit dilation")

    eq(token:set(2), true)
    eq(token:clear(), true)
    eq(token:active(), false)
    eq(token:value(), nil)
    truthy(close(timeline.PlayRate, 0.5821), "timeline exact baseline restored")
    truthy(close(flipbook.PlayRate, 0.75), "flipbook exact baseline restored")
    truthy(close(sequence.PlayRate, 1.0), "sequence baseline restored")
    truthy(close(media.Rate, 1.25), "media exact baseline restored")
    truthy(close(skeletal.PlayRate, 1.0), "skeletal baseline restored")
    truthy(close(explicitActor.CustomTimeDilation, 1.25), "explicit dilation restored")
    eq(token:clear(), false, "second clear is a no-op")
    eq(globalSetterCalls, 0, "global time dilation still untouched")
    _G.GameplayStatics = savedStatics
end)

test("battle speed: rejects invalid multipliers/options and keeps active state intact", function()
    local timeline = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_1", "tl_invalid", 0.6)
    local ctrl = makeController({ timelines = { timeline } })

    for _, bad in ipairs({ nil, 0, -1, 0 / 0, math.huge, -math.huge, "2", {}, true }) do
        local tok, err = ctrl.setSpeed(bad)
        eq(tok, nil)
        truthy(type(err) == "string" and #err > 0, "invalid multiplier returns error")
    end
    local tokOpts, errOpts = ctrl.setSpeed(2, "bad")
    eq(tokOpts, nil)
    truthy(type(errOpts) == "string" and #errOpts > 0)

    truthy(close(timeline.PlayRate, 0.6), "invalid calls leave target at baseline")
    local tok = assert(ctrl.setSpeed(2))
    eq(tok:set("fast"), false)
    eq(tok:set(0 / 0), false)
    eq(tok:value(), 2)
    truthy(close(timeline.PlayRate, 1.2), "failed token:set keeps previous multiplier")
    eq(tok:clear(), true)
    truthy(close(timeline.PlayRate, 0.6), "clear restores after failed updates")
end)

test("battle speed: conflicting owners layer latest-wins and 0/1/2/3+ teardown", function()
    local timeline = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_1", "tl_owner", 0.55)
    local ctrl = makeController({ timelines = { timeline } })

    truthy(close(timeline.PlayRate, 0.55), "0 owners baseline")
    local a = assert(ctrl.setSpeed(2))
    truthy(close(timeline.PlayRate, 1.1), "1 owner 2x")
    local b = assert(ctrl.setSpeed(3))
    truthy(close(timeline.PlayRate, 1.65), "2 owners latest 3x wins")
    local c = assert(ctrl.setSpeed(4))
    truthy(close(timeline.PlayRate, 2.2), "3 owners latest 4x wins")

    eq(b:clear(), true)
    truthy(close(timeline.PlayRate, 2.2), "clearing middle owner keeps latest 4x")
    eq(c:set(0.5), true)
    truthy(close(timeline.PlayRate, 0.275), "latest owner update reaches its multiplier")
    eq(c:clear(), true)
    truthy(close(timeline.PlayRate, 1.1), "clearing latest falls back to earlier 2x owner")
    eq(a:clear(), true)
    truthy(close(timeline.PlayRate, 0.55), "clearing last owner restores exact non-default baseline")
end)

test("battle speed: external baseline changes are rebased and preserved, invalid targets dropped", function()
    local timeline = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_1", "tl_rebase", 0.5)
    local ctrl, env = makeController({ timelines = { timeline } })
    local tok = assert(ctrl.setSpeed(2))
    truthy(close(timeline.PlayRate, 1.0))

    timeline.PlayRate = 0.75
    ctrl.refresh()
    truthy(close(timeline.PlayRate, 1.5), "external change becomes the new baseline before scaling")
    eq(tok:clear(), true)
    truthy(close(timeline.PlayRate, 0.75), "clear restores the externally changed baseline")

    local tok2 = assert(ctrl.setSpeed(2))
    truthy(close(timeline.PlayRate, 1.5))
    timeline.PlayRate = 0.9
    eq(tok2:clear(), true)
    truthy(close(timeline.PlayRate, 0.9), "clear does not clobber an external change made after last refresh")

    local replacement = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_2", "tl_replacement", 0.4)
    local tok3 = assert(ctrl.setSpeed(2))
    truthy(close(timeline.PlayRate, 1.8), "active speed on current baseline")
    timeline.IsValid = function() return false end
    env.timelines[#env.timelines + 1] = replacement
    ctrl.refresh()
    truthy(close(replacement.PlayRate, 0.8), "replacement target discovered on refresh")
    truthy(#ctrl._state.lastErrors == 0, "invalid dropped target does not report a failed write")
    eq(tok3:clear(), true)
    truthy(close(replacement.PlayRate, 0.4), "replacement target restored independently")
    eq(tok3:clear(), false)
end)

test("battle speed: dynamic discovery retargets newly spawned objects and property-only targets", function()
    local existing = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_1", "tl_existing", 0.6)
    local ctrl, env = makeController({ timelines = { existing } })
    local token = assert(ctrl.setSpeed(2))
    truthy(close(existing.PlayRate, 1.2))

    local spawned = makeTimeline("BP_Glass_C /Game/Level/BP_Glass_C_9", "tl_spawned", 0.3)
    env.timelines[#env.timelines + 1] = spawned
    ctrl.refresh()
    truthy(close(spawned.PlayRate, 0.6), "newly spawned timeline scaled on refresh")
    eq(token:clear(), true)
    truthy(close(existing.PlayRate, 0.6))
    truthy(close(spawned.PlayRate, 0.3), "newly spawned timeline baseline restored")

    local prop = uobj({
        _fullName = "PaperFlipbookComponent /Game/Level/BP_Glass_C_9.PaperFlipbook",
        _addr = "fb_prop",
        PlayRate = 0.8,
    })
    local ctrlProp = makeController({ flipbooks = { prop } })
    local tok = assert(ctrlProp.setSpeed(2))
    truthy(close(prop.PlayRate, 1.6), "property-only PlayRate path is scaled")
    eq(tok:clear(), true)
    truthy(close(prop.PlayRate, 0.8), "property-only baseline restored")
end)

test("battle speed: rejected setters fail soft and do not leave records behind", function()
    local bad = makeRateObj("method", "TimelineComponent /Game/Level/BP_Drink_C_1.Timeline", "tl_bad", 0.7)
    bad.SetPlayRate = function() return false end
    local good = makeTimeline("BP_Glass_C /Game/Level/BP_Glass_C_1", "tl_good", 0.4)
    local ctrl = makeController({ timelines = { bad, good } })
    local tok = assert(ctrl.setSpeed(2))
    truthy(close(bad.PlayRate, 0.7), "rejected setter leaves original value")
    truthy(close(good.PlayRate, 0.8), "other target still scales")
    truthy(#ctrl._state.lastErrors >= 1, "failure recorded for diagnostics")
    eq(tok:clear(), true)
    truthy(close(good.PlayRate, 0.4))
end)

test("battle speed: MediaPlayer starts playing after activation and restores", function()
    local media = uobj({ _fullName = "MediaPlayer /Game/Bacchus/Gameplay/Character/Fam/MP_MainGame_Fam_01", _addr = "media_late" })
    media.Rate = 0
    media.playing = false
    media.IsPlaying = function(self) return self.playing end
    media.GetRate = function(self) return self.Rate end
    media.SetRate = function(self, v) self.Rate = v; return true end
    local ctrl = makeController({ media = { media } })
    local tok = assert(ctrl.setSpeed(2))
    eq(media.Rate, 0, "inactive media player untouched")
    media.playing = true
    media.Rate = 1
    ctrl.refresh()
    truthy(close(media.Rate, 2), "newly playing media scaled")
    eq(tok:clear(), true)
    truthy(close(media.Rate, 1), "media restores its playing baseline")
end)

test("battle speed: montage tracking scales Montage_SetPlayRate and restores baseline", function()
    local montageRate = { [1] = 1.0 }
    local montage = uobj({ _addr = "montage_1" })
    local instance = uobj({ _addr = "instance_1" })
    instance.Montage_GetPlayRate = function(_, m) return montageRate[m.IsValid and 1 or 0] or montageRate[1] end
    local setCalls = 0
    instance.Montage_SetPlayRate = function(_, m, v) setCalls = setCalls + 1; montageRate[1] = v end
    local ctrl = makeController({})
    local untrack = ctrl.trackMontage(instance, montage, 1.0)
    truthy(type(untrack) == "function")
    local tok = assert(ctrl.setSpeed(2))
    truthy(close(montageRate[1], 2), "active montage rate scales")
    tok:set(0.5)
    truthy(close(montageRate[1], 0.5), "montage follows token update")
    eq(untrack(), true)
    truthy(close(montageRate[1], 1.0), "untracking restores requested montage baseline")
    eq(untrack(), false)
    eq(tok:clear(), true)
    truthy(setCalls >= 2)

    local noMethods = uobj({ _addr = "no_methods" })
    eq(ctrl.trackMontage(noMethods, montage, 1.0), nil, "instances without montage play-rate API are ignored")
end)

test("battle speed: facade timer refresh, explicit clear, and automatic mod teardown are separate", function()
    battleMod._reset()
    speedMod._reset()
    local savedAll = _G.FindAllOf
    local timeline = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_1", "tl_facade", 0.6345)
    _G.FindAllOf = function(cls)
        if cls == "TimelineComponent" then return { timeline } end
        return {}
    end

    local function makeMod(id)
        local timers = {}
        local timerApi = {
            every = function(ms, fn)
                local h = { active = true, ms = ms, fn = fn }
                timers[#timers + 1] = h
                function h:cancel() self.active = false end
                return h
            end,
        }
        local m = {
            id = id, name = id, version = "1.0.0", dir = "/tmp/" .. id .. "/",
            enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
        }
        local _, Mod = modenv.create(m, {
            fs = { read = function() return nil end, write = function() return true end },
            getSetting = function() return nil end,
            setSetting = function() return true end,
        })
        return m, Mod, timers, timerApi
    end

    local ok, err = pcall(function()
        -- A: explicit token clear.
        local m1, Mod1, timers1 = makeMod("speed_a5_explicit")
        -- modenv creates its own timer in Mod1.timer; facade uses that. Track by inspecting behavior.
        local tok = assert(Mod1.battle.setSpeed(2))
        truthy(close(timeline.PlayRate, 0.6345 * 2))
        eq(tok:active(), true)
        eq(tok:value(), 2)
        eq(tok:set(3), true)
        truthy(close(timeline.PlayRate, 0.6345 * 3))
        eq(tok:clear(), true)
        truthy(close(timeline.PlayRate, 0.6345), "explicit clear restores original non-default rate")
        eq(tok:clear(), false)
        m1.enabled = false
        ownership.drain(m1.cleanups)
        eq(m1.cleanupFailed, nil, "cleanup after explicit clear does not fail")

        -- B: automatic owner disable while active.
        local m2, Mod2 = makeMod("speed_a5_auto")
        local tok2 = assert(Mod2.battle.setSpeed(2))
        truthy(close(timeline.PlayRate, 0.6345 * 2))
        m2.enabled = false
        ownership.drain(m2.cleanups)
        truthy(close(timeline.PlayRate, 0.6345), "owner disable restores original non-default rate")
        eq(tok2:active(), false)
        eq(m2.cleanupFailed, nil)

        -- C: conflicting owners through facades: disabling one keeps the other.
        local mA, ModA = makeMod("speed_a5_a")
        local mB, ModB = makeMod("speed_a5_b")
        local tA = assert(ModA.battle.setSpeed(2))
        local tB = assert(ModB.battle.setSpeed(3))
        truthy(close(timeline.PlayRate, 0.6345 * 3))
        mB.enabled = false
        ownership.drain(mB.cleanups)
        eq(tB:active(), false)
        eq(tA:active(), true)
        truthy(close(timeline.PlayRate, 0.6345 * 2), "remaining owner still applies")
        mA.enabled = false
        ownership.drain(mA.cleanups)
        truthy(close(timeline.PlayRate, 0.6345), "all owners gone restores baseline")

        -- D: Mod.anim.setPlayRate shares the same controller and cleanup.
        local mC, ModC = makeMod("speed_a5_anim")
        local tC = assert(ModC.anim.setPlayRate(0.5))
        truthy(close(timeline.PlayRate, 0.6345 * 0.5))
        mC.enabled = false
        ownership.drain(mC.cleanups)
        truthy(close(timeline.PlayRate, 0.6345))
        eq(tC:active(), false)
    end)

    battleMod._reset()
    speedMod._reset()
    _G.FindAllOf = savedAll
    if not ok then error(err) end
end)

test("battle speed: battle.new exposes setSpeed for isolated controller tests", function()
    local timeline = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_1", "tl_battle_new", 0.45)
    local ctrl = battleMod.new({
        isValid = function(o) return o ~= nil and o:IsValid() == true end,
        findAll = function(cls)
            if cls == "TimelineComponent" then return { timeline } end
            return {}
        end,
    })
    local tok = assert(ctrl.setSpeed(2))
    truthy(close(timeline.PlayRate, 0.9))
    eq(tok:clear(), true)
    truthy(close(timeline.PlayRate, 0.45))
end)

test("battle speed: Mod.anim.play tracks montage and restores on stop and owner disable", function()
    battleMod._reset()
    speedMod._reset()
    local montageRate = 1.0
    local montage = uobj({ _addr = "anim_montage" })
    montage.IsA = function(_, c) return c == "AnimMontage" end
    local instance = uobj({ _addr = "anim_instance" })
    instance.IsA = function(_, c) return c == "AnimInstance" end
    instance.Montage_Play = function(self, m, rate)
        montageRate = rate
        return 1.0
    end
    instance.Montage_IsActive = function() return true end
    instance.Montage_Stop = function() return true end
    instance.Montage_GetPlayRate = function() return montageRate end
    instance.Montage_SetPlayRate = function(_, m, v) montageRate = v end

    battleMod._reset()
    speedMod._reset()
    local m = {
        id = "anim_speed_test", name = "Anim speed", version = "1", dir = "/tmp/anim_speed_test/",
        enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
    }
    local _, Mod = modenv.create(m, {
        fs = { read = function() return nil end, write = function() return true end },
        getSetting = function() return nil end,
        setSetting = function() return true end,
    })
    local ok, err = pcall(function()
        local token = assert(Mod.anim.setPlayRate(2))
        local playback = assert(Mod.anim.play(instance, montage, { rate = 1.5 }))
        truthy(close(montageRate, 1.5 * 2), "tracked montage applies active speed after play")
        token:set(0.5)
        truthy(close(montageRate, 1.5 * 0.5))
        playback:stop()
        truthy(close(montageRate, 1.5), "stopping montage restores its requested baseline")
        token:clear()
        local directPlayback = assert(Mod.anim.play(instance, montage, { rate = 1.5 }))
        local stopped, stopErr = Mod.anim.stop(instance, montage)
        truthy(stopped, tostring(stopErr))
        truthy(close(montageRate, 1.5), "Mod.anim.stop restores montage baseline")
        local missingStop, missingErr = Mod.anim.stop(instance, montage)
        eq(missingStop, false); T.contains(missingErr, "has not started")
        local playback2 = assert(Mod.anim.play(instance, montage, { rate = 1.25 }))
        local token2 = assert(Mod.battle.setSpeed(3))
        truthy(close(montageRate, 1.25 * 3))
        m.enabled = false
        ownership.drain(m.cleanups)
        truthy(close(montageRate, 1.25), "owner disable restores montage baseline")
        eq(token2:active(), false)
        eq(playback2 ~= nil, true)
        eq(directPlayback ~= nil, true)
    end)
    battleMod._reset()
    speedMod._reset()
    if not ok then error(err) end
end)

test("battle speed: object notification path registers, scales a new component, and releases on destroy", function()
    local listeners = {}
    local unregistered = {}
    local nextId = 0
    local ctrl = speedMod.new({
        isValid = function(o) return o ~= nil and type(o.IsValid) == "function" and o:IsValid() == true end,
        findAll = function() return {} end,
        notifyOnNewObject = function(path, fn)
            nextId = nextId + 1
            listeners[path] = { id = nextId, fn = fn }
            return nextId
        end,
        unregisterNotify = function(id) unregistered[#unregistered + 1] = id end,
    })

    local tok = assert(ctrl.setSpeed(2))
    truthy(listeners["/Script/Engine.TimelineComponent"] ~= nil, "timeline notification registered")
    truthy(listeners["/Script/Paper2D.PaperFlipbookComponent"] ~= nil, "flipbook notification registered")
    truthy(listeners["/Script/MovieScene.MovieSceneSequencePlayer"] ~= nil, "sequence notification registered")
    truthy(listeners["/Script/MediaAssets.MediaPlayer"] ~= nil, "media notification registered")
    truthy(listeners["/Script/Engine.SkeletalMeshComponent"] ~= nil, "skeletal notification registered")

    local spawned = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_NEW", "tl_notified", 0.65)
    listeners["/Script/Engine.TimelineComponent"].fn(spawned)
    truthy(close(spawned.PlayRate, 1.3), "notified timeline scaled immediately")
    tok:set(0.5)
    truthy(close(spawned.PlayRate, 0.325), "notified timeline follows token updates")

    eq(tok:clear(), true)
    truthy(close(spawned.PlayRate, 0.65), "notified timeline restored")
    eq(#unregistered, 0, "listeners stay ready for the next token")
    ctrl._destroy()
    eq(#unregistered, 5, "all notification listeners unregistered on controller destroy")
end)

test("battle speed: includeAll option targets playback components outside battle actor filter", function()
    local candle = makeRateObj("method", "PaperFlipbookComponent /Game/Level/BP_LPCandle_C_0.PF_FIRE", "fb_candle_all", 1.0)
    local ctrl = makeController({ flipbooks = { candle } })
    local tok = assert(ctrl.setSpeed(2, { includeAll = true }))
    truthy(close(candle.PlayRate, 2.0), "includeAll scales otherwise unrelated playback component")
    eq(tok:clear(), true)
    truthy(close(candle.PlayRate, 1.0))
end)


local function makeExplicitFailureTarget(addr, baseline)
    local o = uobj({ _addr = addr, _fullName = "TimelineComponent /Game/Test/Explicit.Timeline" })
    o.Speed = baseline
    o.GetPlayRate = function(self) return self.Speed end
    o.SetPlayRate = function(self, v) self.Speed = v end
    local ctrl = speedMod.new({
        useNotify = false,
        isValid = function(x) return x ~= nil and type(x.IsValid) == "function" and x:IsValid() == true end,
        findAll = function() return {} end,
    })
    return ctrl, o
end

test("battle speed: persistent restore write failure keeps pending, reports clear false, and retries bounded", function()
    local ctrl, o = makeExplicitFailureTarget(55, 0.75)
    local failRestore = true
    local restoreAttempts = 0
    o.SetPlayRate = function(self, v)
        if failRestore and v == 0.75 then
            restoreAttempts = restoreAttempts + 1
            error("restore write boom")
        end
        self.Speed = v
    end
    local tok = assert(ctrl.setSpeed(2, { targets = { o } }))
    truthy(close(o.Speed, 1.5), "apply succeeded")
    local ok, err = tok:clear()
    eq(ok, false, "clear must report unresolved restore instead of true")
    truthy(type(err) == "string" and err:find("restore failed", 1, true) ~= nil, tostring(err))
    eq(tok:active(), false, "token is deactivated even when restore remains pending")
    truthy(close(o.Speed, 1.5), "failed restore leaves target at applied value")
    eq(restoreAttempts, 3, "first pass uses bounded attempts")
    truthy(ctrl.hasPending(), "pending restore is retained")
    truthy(ctrl.pendingError() ~= nil)

    ctrl.refresh()
    truthy(close(o.Speed, 1.5))
    eq(restoreAttempts, 6, "refresh retries a bounded batch")
    truthy(ctrl.hasPending())
    ctrl.refresh()
    eq(restoreAttempts, 8, "retry budget is bounded")
    truthy(ctrl.hasPending(), "exhausted pending record is not lost")
    truthy(ctrl.pendingError():find("retry limit", 1, true) ~= nil, "exhaustion is reported")
    ctrl.refresh()
    eq(restoreAttempts, 8, "exhausted record does not keep calling the setter")
    truthy(close(o.Speed, 1.5))

    failRestore = false
    local recovered, rerr = ctrl.retryPending(true)
    eq(recovered, true, tostring(rerr))
    truthy(close(o.Speed, 0.75), "explicit retry after healing restores exact baseline")
    eq(ctrl.hasPending(), false)
end)

test("battle speed: transient restore failures recover within budget and across refreshes", function()
    local ctrl, o = makeExplicitFailureTarget(56, 0.75)
    local failuresLeft = 2
    o.SetPlayRate = function(self, v)
        if v == 0.75 and failuresLeft > 0 then
            failuresLeft = failuresLeft - 1
            error("transient boom")
        end
        self.Speed = v
    end
    local tok = assert(ctrl.setSpeed(2, { targets = { o } }))
    truthy(close(o.Speed, 1.5))
    local ok, err = tok:clear()
    eq(ok, true, tostring(err))
    truthy(close(o.Speed, 0.75), "short transient recovered in same clear pass")
    eq(ctrl.hasPending(), false)

    local ctrl2, o2 = makeExplicitFailureTarget(57, 0.5)
    local transientLeft = 4
    o2.SetPlayRate = function(self, v)
        if v == 0.5 and transientLeft > 0 then
            transientLeft = transientLeft - 1
            error("transient across refresh")
        end
        self.Speed = v
    end
    local tok2 = assert(ctrl2.setSpeed(2, { targets = { o2 } }))
    truthy(close(o2.Speed, 1.0))
    local ok2, err2 = tok2:clear()
    eq(ok2, false, "clear reports pending while failure persists: " .. tostring(err2))
    truthy(close(o2.Speed, 1.0))
    truthy(ctrl2.hasPending())
    ctrl2.refresh()
    truthy(close(o2.Speed, 0.5), "later refresh recovers pending restore")
    eq(ctrl2.hasPending(), false)
    truthy(ctrl2.pendingError() == nil)
end)

test("battle speed: silent setter no-op is rejected on apply and restore", function()
    local ctrl, o = makeExplicitFailureTarget(58, 0.75)
    o.SetPlayRate = function() end
    local tok = assert(ctrl.setSpeed(2, { targets = { o } }))
    truthy(close(o.Speed, 0.75), "silent no-op setter is not recorded as scaled")
    eq(ctrl._state.records["rate:58"], nil, "no record for silent no-op apply")
    truthy(#ctrl._state.lastErrors >= 1)
    truthy(ctrl._state.lastErrors[1]:find("did not take effect", 1, true) ~= nil, tostring(ctrl._state.lastErrors[1]))
    eq(tok:clear(), true, "no pending restore when apply never changed the target")
    truthy(close(o.Speed, 0.75))

    local ctrl2, o2 = makeExplicitFailureTarget(59, 0.6)
    local silent = false
    o2.SetPlayRate = function(self, v)
        if not silent then self.Speed = v end
    end
    local tok2 = assert(ctrl2.setSpeed(2, { targets = { o2 } }))
    truthy(close(o2.Speed, 1.2))
    silent = true
    local ok, err = tok2:clear()
    eq(ok, false)
    truthy(type(err) == "string" and err:find("did not take effect", 1, true) ~= nil, tostring(err))
    truthy(close(o2.Speed, 1.2))
    truthy(ctrl2.hasPending())
    silent = false
    ctrl2.refresh()
    truthy(close(o2.Speed, 0.6), "silent restore no-op recovered after setter heals")
    eq(ctrl2.hasPending(), false)
end)

test("battle speed: read failures during update and restore keep pending and recover", function()
    local ctrl, o = makeExplicitFailureTarget(60, 0.8)
    local breakRead = false
    o.GetPlayRate = function(self)
        if breakRead then error("read boom") end
        return self.Speed
    end
    local tok = assert(ctrl.setSpeed(2, { targets = { o } }))
    truthy(close(o.Speed, 1.6))
    breakRead = true
    eq(tok:set(3), true, "token update remains active despite target read failure")
    truthy(close(o.Speed, 1.6), "failed read skips update without dropping record")
    truthy(#ctrl._state.lastErrors >= 1 and ctrl._state.lastErrors[1]:find("read failed", 1, true) ~= nil)
    breakRead = false
    ctrl.refresh()
    truthy(close(o.Speed, 2.4), "healed read allows the pending active update")
    breakRead = true
    local ok, err = tok:clear()
    eq(ok, false)
    truthy(type(err) == "string" and err:find("read failed", 1, true) ~= nil, tostring(err))
    truthy(close(o.Speed, 2.4))
    truthy(ctrl.hasPending())
    breakRead = false
    ctrl.refresh()
    truthy(close(o.Speed, 0.8), "healed read lets pending restore complete")
    eq(ctrl.hasPending(), false)
end)

test("battle speed: targets disappearing from discovery still restore or retain pending", function()
    local timeline = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_hidden", "tl_hidden", 0.6)
    local ctrl, env = makeController({ timelines = { timeline } })
    local tok = assert(ctrl.setSpeed(2))
    truthy(close(timeline.PlayRate, 1.2))
    env.timelines = {}
    ctrl.refresh()
    truthy(close(timeline.PlayRate, 0.6), "target missing from discovery is restored via stored record")
    eq(ctrl.hasPending(), false)
    tok:clear()

    local ctrl2, env2 = makeController({ timelines = {} })
    local hidden = makeTimeline("BP_Drink_C /Game/Level/BP_Drink_C_hidden2", "tl_hidden2", 0.7)
    local failing = true
    hidden.SetPlayRate = function(self, v)
        if failing and v == 0.7 then error("hidden restore boom") end
        self.PlayRate = v
    end
    env2.timelines = { hidden }
    local tok2 = assert(ctrl2.setSpeed(2))
    truthy(close(hidden.PlayRate, 1.4))
    env2.timelines = {}
    ctrl2.refresh()
    truthy(close(hidden.PlayRate, 1.4), "failed restore of vanished target is retained")
    truthy(ctrl2.hasPending())
    truthy(ctrl2.pendingError() ~= nil)
    failing = false
    ctrl2.refresh()
    truthy(close(hidden.PlayRate, 0.7), "pending restore recovers while target is still absent from discovery")
    eq(ctrl2.hasPending(), false)
    tok2:clear()
end)

test("battle speed: pending restoration preserves external changes", function()
    local ctrl, o = makeExplicitFailureTarget(61, 0.75)
    local failRestore = true
    o.SetPlayRate = function(self, v)
        if failRestore and v == 0.75 then error("persistent restore boom") end
        self.Speed = v
    end
    local tok = assert(ctrl.setSpeed(2, { targets = { o } }))
    truthy(close(o.Speed, 1.5))
    local ok, err = tok:clear()
    eq(ok, false, tostring(err))
    truthy(ctrl.hasPending())
    o.Speed = 0.9
    ctrl.refresh()
    truthy(close(o.Speed, 0.9), "external change is preserved instead of overwritten")
    eq(ctrl.hasPending(), false)
end)

test("battle speed: automatic mod teardown reports restore failure and still retains pending recovery", function()
    speedMod._reset()
    local savedAll = _G.FindAllOf
    _G.FindAllOf = function() return {} end
    local o = uobj({ _addr = "a5_fail_target", _fullName = "TimelineComponent /Game/Test/A5.Timeline" })
    o.Speed = 0.75
    o.GetPlayRate = function(self) return self.Speed end
    local failing = true
    o.SetPlayRate = function(self, v)
        if failing and v == 0.75 then error("teardown restore boom") end
        self.Speed = v
    end
    local m = {
        id = "speed_a5_fail", name = "Speed A5 fail", version = "1.0.0", dir = "/tmp/speed_a5_fail/",
        enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
    }
    local okAll, errAll = pcall(function()
        local _, Mod = modenv.create(m, {
            fs = { read = function() return nil end, write = function() return true end },
            getSetting = function() return nil end,
            setSetting = function() return true end,
        })
        local tok = assert(Mod.battle.setSpeed(2, { targets = { o }, refresh = false }))
        truthy(close(o.Speed, 1.5))
        m.enabled = false
        local okDrain, drainErr = ownership.drain(m.cleanups)
        eq(okDrain, false, "automatic teardown reports restore failure")
        truthy(type(drainErr) == "string" and drainErr:find("restore failed", 1, true) ~= nil, tostring(drainErr))
        eq(tok:active(), false)
        truthy(close(o.Speed, 1.5))
        truthy(speedMod.shared().hasPending())
        failing = false
        local recovered, rerr = speedMod.shared().retryPending(true)
        eq(recovered, true, tostring(rerr))
        truthy(close(o.Speed, 0.75), "pending restore recovered after teardown failure")
    end)
    speedMod._reset()
    _G.FindAllOf = savedAll
    if not okAll then error(errAll) end
end)

test("battle speed: scope covers pour, shuffle, drink and montage targets without unrelated media", function()
    local drink = uobj({ _fullName = "BP_Drink_C /Game/Level/BP_Drink_C_1", _addr = "scope_drink" })
    local glass = uobj({ _fullName = "BP_Glass_C /Game/Level/BP_Glass_C_1", _addr = "scope_glass" })
    local board = uobj({ _fullName = "BP_DrinkBoard_C /Game/Level/BP_DrinkBoard_C_1", _addr = "scope_board" })
    local fam = uobj({ _fullName = "BP_BT0000_C /Game/Level/BP_BT0000_C_1", _addr = "scope_fam" })
    local player = uobj({ _fullName = "BP_Drinker_Player_C /Game/Level/BP_PL0000_C_1", _addr = "scope_player" })
    local function flip(owner, addr, rate)
        local o = makeRateObj("method", "PaperFlipbookComponent /Game/Level/Flip", addr, rate)
        o.GetOwner = function() return owner end
        return o
    end
    local function tl(owner, addr, rate)
        local o = makeRateObj("method", "TimelineComponent /Game/Level/Timeline", addr, rate)
        o.GetOwner = function() return owner end
        return o
    end
    local pour = tl(drink, "scope_tl_pour", 0.5)
    local drinkFlip = flip(drink, "scope_fb_drink", 0.8)
    local glassFlip = flip(glass, "scope_fb_glass", 0.9)
    local boardTl = tl(board, "scope_tl_board", 0.7)
    local famFlip = flip(fam, "scope_fb_fam", 0.6)
    local playerFlip = flip(player, "scope_fb_player", 0.75)
    local shuffleSeq = makeRateObj("method", "LevelSequencePlayer /Game/Level/LevelSequenceActor.AnimationPlayer", "scope_seq", 1.0)
    shuffleSeq.Sequence = uobj({ _fullName = "/Game/Bacchus/Art/LevelSequence/LS_GlassShuffle.LS_GlassShuffle", _addr = "scope_ls" })
    local battleMedia = uobj({ _fullName = "MediaPlayer /Game/Bacchus/Gameplay/Character/Fam/MP_MainGame_Fam_00", _addr = "scope_media_battle" })
    battleMedia.Rate = 1.0
    battleMedia.playing = true
    battleMedia.GetRate = function(self) return self.Rate end
    battleMedia.SetRate = function(self, v) self.Rate = v; return true end
    battleMedia.IsPlaying = function(self) return self.playing end
    local unrelatedMedia = uobj({ _fullName = "MediaPlayer /Game/Bacchus/Movie/Unrelated/MP_Unrelated", _addr = "scope_media_unrelated" })
    unrelatedMedia.Rate = 1.0
    unrelatedMedia.playing = true
    unrelatedMedia.GetRate = function(self) return self.Rate end
    unrelatedMedia.SetRate = function(self, v) self.Rate = v; return true end
    unrelatedMedia.IsPlaying = function(self) return self.playing end
    local ctrl, env = makeController({
        flipbooks = { drinkFlip, glassFlip, famFlip, playerFlip },
        timelines = { pour, boardTl },
        sequences = { shuffleSeq },
        movieScenes = { shuffleSeq },
        media = { battleMedia, unrelatedMedia },
    })
    local tok = assert(ctrl.setSpeed(2))
    truthy(close(pour.PlayRate, 1.0), "pour timeline")
    truthy(close(drinkFlip.PlayRate, 1.6), "drink flipbook")
    truthy(close(glassFlip.PlayRate, 1.8), "glass/drink flipbook")
    truthy(close(boardTl.PlayRate, 1.4), "drink-board montage timeline")
    truthy(close(famFlip.PlayRate, 1.2), "fam animation flipbook")
    truthy(close(playerFlip.PlayRate, 1.5), "drinker montage flipbook")
    truthy(close(shuffleSeq.PlayRate, 2.0), "LS_GlassShuffle sequence")
    truthy(close(battleMedia.Rate, 2.0), "battle Fam media")
    truthy(close(unrelatedMedia.Rate, 1.0), "unrelated media is untouched")
    eq(tok:clear(), true)
    truthy(close(pour.PlayRate, 0.5))
    truthy(close(unrelatedMedia.Rate, 1.0))
end)

test("battle speed: disabled mod aliases and retained handles reject before side effects", function()
    speedMod._reset()
    battleMod._reset()
    local savedAll = _G.FindAllOf
    _G.FindAllOf = function() return {} end
    local o = uobj({ _addr = 55, _fullName = "TimelineComponent /Game/Test/Disabled.Timeline" })
    o.Speed = 0.75
    o.GetPlayRate = function(self) return self.Speed end
    o.SetPlayRate = function(self, v) self.Speed = v end
    local okAll, errAll = pcall(function()
        local direct = speedMod.forMod({ id = "disabled", enabled = false }, {}, {})
        local directToken, directErr = direct.setSpeed(2, { targets = { o }, refresh = false })
        eq(directToken, nil)
        eq(directErr, "mod is disabled")
        truthy(close(o.Speed, 0.75), "direct disabled forMod does not touch the target")
        local directAnim, directAnimErr = direct.setPlayRate(2, { targets = { o }, refresh = false })
        eq(directAnim, nil)
        eq(directAnimErr, "mod is disabled")
        truthy(close(o.Speed, 0.75), "direct disabled anim alias does not touch the target")

        local m = {
            id = "disabled_after_drain", name = "Disabled after drain", version = "1", dir = "/tmp/disabled_after_drain/",
            enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
        }
        local _, Mod = modenv.create(m, {
            fs = { read = function() return nil end, write = function() return true end },
            getSetting = function() return nil end,
            setSetting = function() return true end,
        })
        local tok = assert(Mod.battle.setSpeed(2, { targets = { o }, refresh = false }))
        truthy(close(o.Speed, 1.5))
        m.enabled = false
        local drained, drainErr = ownership.drain(m.cleanups)
        eq(drained, true, tostring(drainErr))
        truthy(close(o.Speed, 0.75), "automatic drain restored the baseline")
        eq(tok:active(), false)

        local tok2, tokErr = Mod.battle.setSpeed(2, { targets = { o }, refresh = false })
        eq(tok2, nil)
        eq(tokErr, "mod is disabled")
        truthy(close(o.Speed, 0.75), "disabled public battle alias has no side effect")

        local animTok, animErr = Mod.anim.setPlayRate(2, { targets = { o }, refresh = false })
        eq(animTok, nil)
        eq(animErr, "mod is disabled")
        truthy(close(o.Speed, 0.75), "disabled public anim alias has no side effect")

        local setOk, setErr = tok:set(2)
        eq(setOk, false)
        eq(setErr, "mod is disabled")
        local setSpeedOk, setSpeedErr = tok:setSpeed(2)
        eq(setSpeedOk, false)
        eq(setSpeedErr, "mod is disabled")
        truthy(close(o.Speed, 0.75), "retained set/setSpeed rejected without side effects")

        local clearOk, clearErr = tok:clear()
        eq(clearOk, false)
        eq(clearErr, "mod is disabled")
        truthy(close(o.Speed, 0.75), "retained clear rejected without side effects")
    end)
    speedMod._reset()
    battleMod._reset()
    _G.FindAllOf = savedAll
    if not okAll then error(errAll) end
end)

test("battle speed: owner-independent recovery retries a transient restore after mod drain", function()
    speedMod._reset()
    local savedAll, savedDelay, savedThread = rawget(_G, "FindAllOf"), rawget(_G, "ExecuteWithDelay"), rawget(_G, "ExecuteInGameThread")
    local delayed = {}
    _G.FindAllOf = function() return {} end
    _G.ExecuteWithDelay = function(ms, fn) delayed[#delayed + 1] = { ms = ms, fn = fn }; return true end
    _G.ExecuteInGameThread = function(fn) fn() end
    local o = uobj({ _addr = "detached_recovery", _fullName = "TimelineComponent /Game/Test/Detached.Timeline" })
    o.Speed = 0.75
    o.GetPlayRate = function(self) return self.Speed end
    local failuresLeft = 7
    local restoreAttempts = 0
    o.SetPlayRate = function(self, v)
        if v == 0.75 and failuresLeft > 0 then
            failuresLeft = failuresLeft - 1
            restoreAttempts = restoreAttempts + 1
            error("transient detached boom")
        end
        self.Speed = v
    end
    local m = {
        id = "detached_recovery", name = "Detached recovery", version = "1", dir = "/tmp/detached_recovery/",
        enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
    }
    local okAll, errAll = pcall(function()
        local _, Mod = modenv.create(m, {
            fs = { read = function() return nil end, write = function() return true end },
            getSetting = function() return nil end,
            setSetting = function() return true end,
        })
        local tok = assert(Mod.battle.setSpeed(2, { targets = { o }, refresh = false }))
        truthy(close(o.Speed, 1.5))
        m.enabled = false
        local drained, drainErr = ownership.drain(m.cleanups)
        eq(drained, false, "teardown reports the unresolved restore")
        truthy(type(drainErr) == "string" and drainErr:find("restore failed", 1, true) ~= nil, tostring(drainErr))
        eq(tok:active(), false)
        truthy(close(o.Speed, 1.5))
        eq(#delayed, 1, "owner-independent retry scheduled after drain")
        eq(delayed[1].ms, 100)

        delayed[1].fn()
        eq(restoreAttempts, 6, "first detached pass retries a bounded batch")
        truthy(close(o.Speed, 1.5))
        truthy(speedMod.shared().hasPending())
        eq(#delayed, 2, "second detached pass scheduled while the budget remains")

        delayed[2].fn()
        eq(restoreAttempts, 7, "second detached pass uses the remaining bounded attempts")
        truthy(close(o.Speed, 0.75), "transient failure lasting past drain recovered")
        eq(speedMod.shared().hasPending(), false)
        eq(#delayed, 2, "no extra retry scheduled after recovery")

        local stale = delayed[2].fn
        speedMod._reset()
        stale()
        truthy(close(o.Speed, 0.75), "stale detached callback after reset is inert")
    end)
    speedMod._reset()
    _G.FindAllOf, _G.ExecuteWithDelay, _G.ExecuteInGameThread = savedAll, savedDelay, savedThread
    if not okAll then error(errAll) end
end)

test("battle speed: anim cleanup propagates Montage_Stop failures without untracking", function()
    battleMod._reset()
    speedMod._reset()
    local montageRate = 1.0
    local stopCalls = 0
    local failStop = "throw"
    local montage = uobj({ _addr = "cleanup_montage" })
    montage.IsA = function(_, c) return c == "AnimMontage" end
    local instance = uobj({ _addr = "cleanup_instance" })
    instance.IsA = function(_, c) return c == "AnimInstance" end
    instance.Montage_Play = function(self, m, rate) montageRate = rate; return 1.0 end
    instance.Montage_IsActive = function() return true end
    instance.Montage_Stop = function()
        stopCalls = stopCalls + 1
        if failStop == "throw" then error("stop boom") end
        if failStop == "reject" then return false, "stop rejected" end
        return true
    end
    instance.Montage_GetPlayRate = function() return montageRate end
    instance.Montage_SetPlayRate = function(_, m, v) montageRate = v end
    local m = {
        id = "anim_cleanup_failure", name = "Anim cleanup failure", version = "1", dir = "/tmp/anim_cleanup_failure/",
        enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
    }
    local okAll, errAll = pcall(function()
        local api = animMod.forMod(m, {}, {})
        local playback = assert(api.play(instance, montage, { rate = 1.5 }))
        truthy(close(montageRate, 1.5))
        local cleanup = table.remove(m.cleanups)
        truthy(type(cleanup) == "function", "montage cleanup registered")
        m.enabled = false
        local ok, err = ownership.run(cleanup)
        eq(ok, false, "cleanup propagates thrown Montage_Stop")
        truthy(type(err) == "string" and err:find("stop boom", 1, true) ~= nil, tostring(err))
        eq(stopCalls, 1)
        local key = "montage:cleanup_instance:cleanup_montage"
        truthy(speedMod.shared()._state.trackedMontages[key] ~= nil,
            "failed stop leaves the montage speed track in place")

        m.enabled = true
        failStop = nil
        local stopped, stopErr = playback:stop()
        eq(stopped, true, tostring(stopErr))
        eq(stopCalls, 2)
        eq(speedMod.shared()._state.trackedMontages[key], nil, "successful stop untracks")

        montageRate = 1.0
        local playback2 = assert(api.play(instance, montage, { rate = 1.25 }))
        local cleanup2 = table.remove(m.cleanups)
        m.enabled = false
        failStop = "reject"
        local ok2, err2 = ownership.run(cleanup2)
        eq(ok2, false, "cleanup propagates rejected Montage_Stop")
        truthy(type(err2) == "string" and err2:find("stop rejected", 1, true) ~= nil, tostring(err2))
        eq(stopCalls, 3)
        truthy(speedMod.shared()._state.trackedMontages[key] ~= nil,
            "rejected stop does not untrack")

        m.enabled = true
        failStop = nil
        local stopped2, stopErr2 = playback2:stop()
        eq(stopped2, true, tostring(stopErr2))
        eq(speedMod.shared()._state.trackedMontages[key], nil)
    end)
    battleMod._reset()
    speedMod._reset()
    if not okAll then error(errAll) end
end)

test("battle speed: anim stop propagates montage play-rate restore failure", function()
    battleMod._reset()
    speedMod._reset()
    local montageRate = 1.0
    local failRestore = false
    local montage = uobj({ _addr = "restore_montage" })
    montage.IsA = function(_, c) return c == "AnimMontage" end
    local instance = uobj({ _addr = "restore_instance" })
    instance.IsA = function(_, c) return c == "AnimInstance" end
    instance.Montage_Play = function(self, m, rate) montageRate = rate; return 1.0 end
    instance.Montage_IsActive = function() return true end
    instance.Montage_Stop = function() return true end
    instance.Montage_GetPlayRate = function() return montageRate end
    instance.Montage_SetPlayRate = function(_, m, v)
        if failRestore and v == 1.5 then error("montage restore boom") end
        montageRate = v
    end
    local m = {
        id = "anim_restore_failure", name = "Anim restore failure", version = "1", dir = "/tmp/anim_restore_failure/",
        enabled = true, dependencies = {}, cleanups = {}, handlers = { config = {}, title = {} },
    }
    local okAll, errAll = pcall(function()
        local api = animMod.forMod(m, {}, {})
        local token = assert(api.setPlayRate(2))
        local playback = assert(api.play(instance, montage, { rate = 1.5 }))
        truthy(close(montageRate, 3.0))
        failRestore = true
        local stopped, stopErr = playback:stop()
        eq(stopped, false, "stop reports unresolved montage play-rate restore")
        truthy(type(stopErr) == "string" and stopErr:find("restore failed", 1, true) ~= nil, tostring(stopErr))
        truthy(close(montageRate, 3.0), "failed play-rate restore leaves the montage at the applied rate")
        truthy(speedMod.shared().hasPending())
        eq(speedMod.shared()._state.trackedMontages["montage:restore_instance:restore_montage"], nil,
            "the montage was stopped and untracked even though its rate restore is pending")
        failRestore = false
        local recovered, recoveryErr = speedMod.shared().retryPending(true)
        eq(recovered, true, tostring(recoveryErr))
        truthy(close(montageRate, 1.5), "healed montage setter restores the requested baseline")
        m.enabled = false
        local drained, drainErr = ownership.drain(m.cleanups)
        eq(drained, true, tostring(drainErr))
        eq(token:active(), false)
    end)
    battleMod._reset()
    speedMod._reset()
    if not okAll then error(errAll) end
end)

test("battle speed: refreshMs is validated before mutation and clamped", function()
    speedMod._reset()
    local savedAll = _G.FindAllOf
    _G.FindAllOf = function() return {} end
    local captured = {}
    local function makeFacade()
        local m = { id = "refresh_test", enabled = true, cleanups = {} }
        return speedMod.forMod(m, {}, {
            timer = {
                every = function(ms)
                    captured[#captured + 1] = ms
                    return { cancel = function() end }
                end,
            },
        })
    end
    local o = uobj({ _addr = 55, _fullName = "TimelineComponent /Game/Test/Refresh.Timeline" })
    o.Speed = 0.75
    o.GetPlayRate = function(self) return self.Speed end
    o.SetPlayRate = function(self, v) self.Speed = v end
    local okAll, errAll = pcall(function()
        local nan = 0 / 0
        for _, bad in ipairs({ math.huge, -math.huge, nan, "100", {}, true, false }) do
            local facade = makeFacade()
            local tok, err = facade.setSpeed(2, { targets = { o }, refreshMs = bad })
            eq(tok, nil)
            truthy(type(err) == "string" and err:find("finite number", 1, true) ~= nil, tostring(err))
            truthy(close(o.Speed, 0.75), "invalid refreshMs is rejected before mutation")
            eq(#captured, 0, "invalid refreshMs does not schedule a timer")
        end

        local facade = makeFacade()
        local tok = assert(facade.setSpeed(2, { targets = { o }, refreshMs = -5 }))
        eq(captured[#captured], 10, "negative finite refreshMs clamps to the minimum")
        truthy(close(o.Speed, 1.5))
        eq(tok:clear(), true)

        local tok2 = assert(facade.setSpeed(2, { targets = { o }, refreshMs = 10.9 }))
        eq(captured[#captured], 10, "fractional refreshMs floors before clamping")
        eq(tok2:clear(), true)

        local tok3 = assert(facade.setSpeed(2, { targets = { o }, refreshMs = 999999 }))
        eq(captured[#captured], 5000, "large finite refreshMs clamps to the maximum")
        truthy(close(o.Speed, 1.5))
        eq(tok3:clear(), true)

        local tok4 = assert(facade.setSpeed(2, { targets = { o }, refreshMs = 5000.9 }))
        eq(captured[#captured], 5000, "upper fractional bound clamps to 5000")
        eq(tok4:clear(), true)

        local beforeDisabled = #captured
        local offTok, offErr = facade.setSpeed(2, { targets = { o }, refreshMs = math.huge, refresh = false })
        eq(offTok, nil)
        truthy(type(offErr) == "string" and offErr:find("finite number", 1, true) ~= nil)
        eq(#captured, beforeDisabled, "invalid refreshMs is rejected even when refresh is false")
        truthy(close(o.Speed, 0.75))

        local noTimer = assert(facade.setSpeed(2, { targets = { o }, refreshMs = 200, refresh = false }))
        eq(#captured, beforeDisabled, "refresh = false does not schedule a timer")
        truthy(close(o.Speed, 1.5))
        eq(noTimer:clear(), true)

        local animFacade = makeFacade()
        local animTok, animErr = animFacade.setPlayRate(2, { targets = { o }, refreshMs = math.huge })
        eq(animTok, nil)
        truthy(type(animErr) == "string" and animErr:find("finite number", 1, true) ~= nil)
        truthy(close(o.Speed, 0.75), "invalid refreshMs through the anim alias is rejected before mutation")
        local animOk = assert(animFacade.setPlayRate(2, { targets = { o }, refreshMs = 999999 }))
        eq(captured[#captured], 5000, "anim alias clamps refreshMs")
        eq(animOk:clear(), true)

        local ctrl = speedMod.new({ useNotify = false, findAll = function() return {} end })
        local directTok, directErr = ctrl.setSpeed(2, { targets = { o }, refreshMs = math.huge })
        eq(directTok, nil)
        truthy(type(directErr) == "string" and directErr:find("finite number", 1, true) ~= nil)
        truthy(close(o.Speed, 0.75), "direct controller rejects invalid refreshMs before mutation")
    end)
    speedMod._reset()
    _G.FindAllOf = savedAll
    if not okAll then error(errAll) end
end)
