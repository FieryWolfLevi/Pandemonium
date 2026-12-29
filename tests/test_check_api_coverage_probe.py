import tempfile
import unittest
from pathlib import Path

import check_api_coverage as coverage

API = "Mod.world.projectToScreen"
PUBLIC = {API}
EVENT = "coinsChanged"


def evidence(*names):
    return {"test_probe.lua: " + name for name in names}


def write_probe(root: Path, source: str) -> Path:
    tests = root / "tests"
    tests.mkdir(parents=True, exist_ok=True)
    probe = tests / "test_probe.lua"
    probe.write_text(source, encoding="utf-8")
    return probe


class ApiCoverageProbeTests(unittest.TestCase):
    def test_comments_strings_titles_and_trailing_are_not_references(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local W = require("api.world").forMod({}, {}, {})
test("real", function()
    Mod.world.projectToScreen()
end)
test("comment", function()
    -- Mod.world.projectToScreen()
end)
test("long comment", function()
    --[==[ Mod.world.projectToScreen() ]==]
end)
test("Mod.world.projectToScreen", function() end)
test("title prose projectToScreen", function() end)
test("incidental", function()
    print("Mod.world.projectToScreen()")
end)
test("long string", function()
    local s = [=[Mod.world.projectToScreen()]=]
end)
test("alias", function()
    W.projectToScreen()
end)
test("trailing", function() end)
Mod.world.projectToScreen()
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("real", "alias")},
            )

    def test_aliases_are_scope_aware_and_supported(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local W = require("api.world").forMod({}, {}, {})
local B = require("api.battle")
local F = W
local Direct = Mod.world
test("aliases", function()
    W.projectToScreen()
    F.projectToScreen()
    Direct.projectToScreen()
    local localW = require("api.world").forMod({}, {}, {})
    localW.projectToScreen()
end)
test("shadow assignment", function()
    local W = {}
    W.projectToScreen()
end)
test("outer restored", function()
    W.projectToScreen()
end)
test("unrelated alias", function()
    B.projectToScreen()
end)
test("unknown receiver", function()
    U.projectToScreen()
end)
test("rebound alias", function()
    local X = require("api.world")
    X = {}
    X.projectToScreen()
end)
''')
            actual = dict(coverage.collect_test_coverage(root, PUBLIC))
            self.assertEqual(
                actual,
                {API: evidence("aliases", "outer restored")},
            )

    def test_events_require_a_real_event_argument(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local game = Mod.game
test("subscription", function()
    Mod.game.on("coinsChanged", function() end)
end)
test("alias", function()
    game.on("coinsChanged", function() end)
end)
test("generic bus", function()
    Mod.events.on("coinsChanged", function() end)
    local E = require("api.events")
    E.emit("coinsChanged")
end)
test("pcall event", function()
    local ok = pcall(Mod.game.on, "coinsChanged", function() end)
end)
test("pcall unrelated", function()
    local ok = pcall(print, "coinsChanged")
end)
test("unrelated print", function()
    print("coinsChanged")
end)
test("event comment", function()
    -- "coinsChanged"
end)
test("event long comment", function()
    --[==[ Mod.events.on("coinsChanged", function() end) ]==]
end)
test("event long string", function()
    local s = [=["coinsChanged"]=]
end)
test("coinsChanged prose", function() end)
test("event local", function()
    local name = "coinsChanged"
end)
test("event table", function()
    local names = { "coinsChanged" }
end)
test("event return", function()
    return "coinsChanged"
end)
test("trailing", function() end)
Mod.events.on("coinsChanged", function() end)
''')
            self.assertEqual(
                coverage.event_test_blocks(root, EVENT),
                sorted(evidence("subscription", "alias", "pcall event")),
            )

    def test_adjacent_shadowing_aliasing_and_block_scopes(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local W = require("api.world").forMod({}, {}, {})
local B = require("api.battle")
local Direct = Mod.world
local Alias = Direct.projectToScreen
test("repeated real and alias calls", function()
    Mod.world.projectToScreen()
    Mod.world.projectToScreen()
    W.projectToScreen()
    W.projectToScreen()
    Alias()
end)
test("shadow local function", function()
    local function W() end
    W.projectToScreen()
end)
test("shadow do block restores after", function()
    do
        local W = {}
        W.projectToScreen()
    end
    W.projectToScreen()
end)
test("shadow local Mod table", function()
    local Mod = {}
    Mod.world.projectToScreen()
end)
test("nested function keeps outer alias", function()
    local function inner()
        W.projectToScreen()
    end
    inner()
end)
test("shadow assigned table", function()
    W = {}
    W.projectToScreen()
end)
test("unrelated module alias and unknown", function()
    B.projectToScreen()
    Unknown.projectToScreen()
end)
test("escaped and long bracket comments and strings", function()
    local a = "quote \" Mod.world.projectToScreen()"
    local b = [==[ Mod.world.projectToScreen() ]==]
    --[=[ Mod.world.projectToScreen() ]=]
    print("Mod.world.projectToScreen()")
end)
test("trailing", function() end)
Mod.world.projectToScreen()
''')
            actual = dict(coverage.collect_test_coverage(root, PUBLIC))
            self.assertEqual(
                actual,
                {API: evidence("repeated real and alias calls", "shadow do block restores after",
                                "nested function keeps outer alias")},
            )

    def test_event_adjacent_aliases_and_non_arguments(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("direct subscription and repeated subscription", function()
    Mod.game.on("coinsChanged", function() end)
    Mod.game.on("coinsChanged", function() end)
    Mod.events.on("coinsChanged", function() end)
end)
test("event comment and long bracket levels", function()
    local x = [==[ "coinsChanged" ]==]
    --[=[ Mod.events.on("coinsChanged", function() end) ]=]
    -- Mod.events.on("coinsChanged", function() end)
end)
test("title only coinsChanged", function() end)
test("event in unrelated calls and values", function()
    print("coinsChanged")
    tostring("coinsChanged")
    local e = "coinsChanged"
    return { "coinsChanged" }
end)
test("trailing event", function() end)
Mod.events.on("coinsChanged", function() end)
''')
            self.assertEqual(
                coverage.event_test_blocks(root, EVENT),
                sorted(evidence("direct subscription and repeated subscription")),
            )

    def test_event_api_receivers_and_argument_positions(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local peer = "76561198000000002"
test("false roles", function()
    Mod.net.broadcast("coinsChanged", {})
    Mod.net.send(peer, "coinsChanged", {})
    Mod.net.onMessage("coinsChanged", function() end)
    Mod.events.on("coinsChanged", function() end)
    Mod.events.emit("custom", "coinsChanged")
    Mod.events.on("custom", "coinsChanged")
    Mod.bridge.emit("coinsChanged", {})
    Mod.bridge.onMessage("coinsChanged", function() end)
    pcall(Mod.net.send, "coinsChanged", {})
    Mod.effects.on("drink", function() end)
    Mod.world.on("coinsChanged", function() end)
    Mod.endings.on("coinsChanged", function() end)
    Mod.endings.trigger("ending")
    Mod.game.souls.on("drink", function() end)
    Mod.game.on("lobbyCreated", function() end)
    Mod.net.on("coinsChanged", function() end)
    Mod.game.famRules.trigger("coinsChanged")
    local shadowBus = { on = function() end, emit = function() end }
    shadowBus.on("coinsChanged", function() end)
    shadowBus.emit("coinsChanged")
end)
test("shadowed Mod", function()
    local Mod = { game = { on = function() end }, net = { broadcast = function() end } }
    Mod.game.on("coinsChanged", function() end)
    Mod.net.broadcast("coinsChanged", {})
end)
test("genuine roles", function()
    Mod.game.on("coinsChanged", function() end)
    pcall(Mod.game.on, "coinsChanged", function() end)
end)
''')
            self.assertEqual(
                coverage.event_test_blocks(root, EVENT),
                sorted(evidence("genuine roles")),
            )

    def test_event_receiver_families_for_real_event_apis(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local lifecycle = require("api.lifecycle")
test("net event", function()
    Mod.net.on("lobbyJoined", function() end)
    Mod.net.on("coinsChanged", function() end)
end)
test("world event", function()
    Mod.world.on("interact", function() end)
    Mod.world.on("coinsChanged", function() end)
end)
test("dialogue reactions", function()
    Mod.dialogue.react("barTalk", function() end)
    Mod.dialogue.emit("soul", {})
    Mod.dialogue.react("coinsChanged", function() end)
end)
test("effects lifecycle", function()
    Mod.effects.on("applied", function() end)
    Mod.effects.on("coinsChanged", function() end)
end)
test("endings only", function()
    Mod.endings.on("ending", function() end)
    Mod.endings.on("coinsChanged", function() end)
end)
test("lifecycle module", function()
    lifecycle.on("newGame", function() end)
    lifecycle.trigger("ending")
    lifecycle.on("coinsChanged", function() end)
end)
test("game souls swallow", function()
    Mod.game.souls.on("swallow", function() end)
    Mod.game.souls.on("coinsChanged", function() end)
end)
test("game event", function()
    Mod.game.on("coinsChanged", function() end)
end)
test("unrelated generic bus", function()
    Mod.events.on("coinsChanged", function() end)
    Mod.events.emit("custom", "coinsChanged")
end)
''')
            expected = {
                "lobbyJoined": ["net event"],
                "interact": ["world event"],
                "barTalk": ["dialogue reactions"],
                "soul": ["dialogue reactions"],
                "applied": ["effects lifecycle"],
                "ending": ["endings only", "lifecycle module"],
                "newGame": ["lifecycle module"],
                "swallow": ["game souls swallow"],
                "coinsChanged": ["game event"],
            }
            for event, names in expected.items():
                with self.subTest(event=event):
                    self.assertEqual(coverage.event_test_blocks(root, event), sorted(evidence(*names)))

    def test_event_exact_qualified_receivers_and_real_bindings(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local lifecycle = require("api.lifecycle")
local lc = require("api.lifecycle")
local life = require("api.lifecycle")
test("false exact", function()
    Mod.game.bogus.on("coinsChanged", function() end)
    Mod.game.player.on("drink", function() end)
    Mod.dialogue.lines.react("barTalk", function() end)
    Mod.events.on("coinsChanged", function() end)
    Mod.events.on("gameOver", function() end)
    local lifecycle = {}
    lifecycle.on("gameOver", function() end)
    lifecycle.on("newGame", function() end)
    local bus = {}
    bus.on("coinsChanged", function() end)
    local game = require("api.game")
    game.on("coinsChanged", function() end)
    local net = require("api.net")
    net.on("lobbyJoined", function() end)
    local gameEvents = require("api.game_events")
    gameEvents.emit("coinsChanged")
    require("api.game_events").emit("coinsChanged")
    local events = require("api.events")
    events.on("coinsChanged", function() end)
    require("api.events").on("coinsChanged", function() end)
    local E = require("api.events")
    local Mod = E
    Mod.world.on("interact", function() end)
end)
test("genuine exact", function()
    Mod.game.on("coinsChanged", function() end)
    local game = Mod.game
    game.on("coinsChanged", function() end)
    Mod.net.on("lobbyJoined", function() end)
    Mod.dialogue.react("barTalk", function() end)
    Mod.world.on("interact", function() end)
    Mod.effects.on("applied", function() end)
    Mod.endings.on("ending", function() end)
    Mod.game.souls.on("swallow", function() end)
    Mod.game.famRules.on("ruleChanged", function() end)
    lifecycle.on("newGame", function() end)
    lifecycle.trigger("gameOver")
    lc.on("newGame", function() end)
    life.on("newGame", function() end)
end)
''')
            expected = {
                "coinsChanged": ["genuine exact"],
                "gameOver": ["genuine exact"],
                "lobbyJoined": ["genuine exact"],
                "barTalk": ["genuine exact"],
                "interact": ["genuine exact"],
                "applied": ["genuine exact"],
                "ending": ["genuine exact"],
                "swallow": ["genuine exact"],
                "ruleChanged": ["genuine exact"],
                "newGame": ["genuine exact"],
            }
            for event, names in expected.items():
                with self.subTest(event=event):
                    self.assertEqual(coverage.event_test_blocks(root, event), sorted(evidence(*names)))

    def test_helper_fallbacks_and_uncalled_helper_mutation_are_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local W = require("api.world").forMod({}, {}, {})
local function unrelated() return {} end
local value = unrelated()
test("helper return shadow", function()
    value.projectToScreen()
end)
local function factory() return require("api.world").forMod({}, {}, {}) end
test("genuine factory", function()
    local made = factory()
    made.projectToScreen()
end)
local W2 = {}
local function setup() W2 = require("api.world").forMod({}, {}, {}) end
test("uncalled helper mutation", function()
    W2.projectToScreen()
end)
local W3 = require("api.world").forMod({}, {}, {})
test("outer alias still works", function()
    W3.projectToScreen()
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("genuine factory", "outer alias still works")},
            )

    def test_helper_definitions_are_lexical_parameter_aware_and_mod_reassignment_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local world = require("api.world").forMod({}, {}, {})
local other = require("api.dialogue").forMod({}, {}, {})
local top = world
local function getTop() return top end
local function identity(x) return x end
local function returnMod(Mod) return Mod end
test("first same helper", function()
    local function make() return world end
    local value = make()
    value.projectToScreen()
end)
test("second same helper", function()
    local function make() return other end
    local value = make()
    value.projectToScreen()
end)
test("lexical definition scope", function()
    local top = {}
    local value = getTop()
    value.projectToScreen()
end)
test("parameter identity", function()
    local value = identity(world)
    value.projectToScreen()
end)
test("parameter shadows Mod", function()
    local value = returnMod({})
    value.projectToScreen()
end)
test("reassigned Mod api", function()
    Mod = {}
    Mod.world.projectToScreen()
end)
test("uncalled nested api helper", function()
    local function install()
        Mod.world.projectToScreen()
    end
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("first same helper", "lexical definition scope", "parameter identity")},
            )

    def test_nested_uncalled_helper_events_and_reassigned_mod_are_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("reassigned Mod event", function()
    Mod = {}
    Mod.world.on("interact", function() end)
end)
test("nested uncalled event", function()
    local function install()
        Mod.game.on("coinsChanged", function() end)
    end
end)
test("nested uncalled local helper event", function()
    local install = function()
        Mod.net.on("lobbyJoined", function() end)
    end
end)
test("called nested helper event", function()
    local function install()
        Mod.world.on("interact", function() end)
    end
    install()
end)
test("genuine event", function()
    Mod.events.on("coinsChanged", function() end)
end)
''')
            # Mod.events is a generic bus and must not credit typed events either.
            self.assertEqual(
                coverage.event_test_blocks(root, "interact"),
                sorted(evidence("called nested helper event")),
            )
            for event in ("coinsChanged", "lobbyJoined"):
                with self.subTest(event=event):
                    self.assertEqual(coverage.event_test_blocks(root, event), [])

    def test_title_without_call_and_empty_test_have_no_evidence(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, 'test("Mod.world.projectToScreen", function() end)\n')
            self.assertEqual(dict(coverage.collect_test_coverage(root, PUBLIC)), {})
            self.assertEqual(coverage.event_test_blocks(root, EVENT), [])


    def test_closure_binding_reassignment_before_helper_call_rejects_credit(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local W = require("api.world").forMod({}, {}, {})
local function helper() W.projectToScreen() end
test("positive no reassignment", function()
    helper()
end)
local W2 = require("api.world").forMod({}, {}, {})
W2 = {}
local function helper2() W2.projectToScreen() end
test("reassigned before definition", function()
    helper2()
end)
local W3 = require("api.world").forMod({}, {}, {})
local function helper3() W3.projectToScreen() end
W3 = {}
test("reassigned after definition before call", function()
    helper3()
end)
test("positive local binding", function()
    local localW = require("api.world").forMod({}, {}, {})
    local function localHelper() localW.projectToScreen() end
    localHelper()
end)
test("reassigned local binding before call", function()
    local localW = require("api.world").forMod({}, {}, {})
    local function localHelper() localW.projectToScreen() end
    localW = {}
    localHelper()
end)
test("reassigned local binding before definition", function()
    local localW = require("api.world").forMod({}, {}, {})
    localW = {}
    local function localHelper() localW.projectToScreen() end
    localHelper()
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("positive no reassignment", "positive local binding")},
            )

    def test_parallel_assignment_targets_do_not_credit_and_rebind(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local A = require("api.world").forMod({}, {}, {})
local B = require("api.world").forMod({}, {}, {})
local C = require("api.world").forMod({}, {}, {})
local D = require("api.world").forMod({}, {}, {})
local E = {}
test("positive valid second target", function()
    local other
    other, A = {}, require("api.world").forMod({}, {}, {})
    A.projectToScreen()
end)
test("negative first target", function()
    local other
    B, other = {}, {}
    B.projectToScreen()
end)
test("negative second target", function()
    local other
    other, C = {}, {}
    C.projectToScreen()
end)
test("negative alias target", function()
    local X = D
    local other
    X, other = {}, {}
    X.projectToScreen()
end)
test("positive alias switch", function()
    local Y = E
    local other
    other, Y = {}, require("api.world").forMod({}, {}, {})
    Y.projectToScreen()
end)
test("negative Mod second target", function()
    local other
    Mod, other = {}, {}
    Mod.world.projectToScreen()
end)
test("positive Mod first target", function()
    local other
    Mod, other = require("api.world").forMod({}, {}, {}), {}
    Mod.projectToScreen()
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("positive valid second target", "positive alias switch",
                               "positive Mod first target")},
            )

    def test_dotted_indexed_and_function_targets_are_not_api_use(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("dotted write", function()
    Mod.world.projectToScreen = function() end
end)
test("nil write", function()
    Mod.world.projectToScreen = nil
end)
test("function definition", function()
    function Mod.world.projectToScreen() end
end)
test("colon function definition", function()
    function Mod.world:projectToScreen() end
end)
test("indexed write", function()
    Mod.world["projectToScreen"] = function() end
end)
test("dotted event write", function()
    Mod.world.on = function() end
end)
test("positive calls", function()
    Mod.world.projectToScreen()
    Mod.world.on("interact", function() end)
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(
                    root, {"Mod.world.projectToScreen", "Mod.world.on"})),
                {"Mod.world.projectToScreen": evidence("positive calls"),
                 "Mod.world.on": evidence("positive calls")},
            )
            self.assertEqual(
                coverage.event_test_blocks(root, "interact"),
                sorted(evidence("positive calls")),
            )

    def test_called_helper_mutations_propagate_and_valid_assignments_credit(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local W = require("api.world").forMod({}, {}, {})
local function clearAlias() W = {} end
local P = require("api.world").forMod({}, {}, {})
local function readOnly() return P end
local S = {}
local function setup() S = require("api.world").forMod({}, {}, {}) end
local T = require("api.world").forMod({}, {}, {})
local function clearNested() T = {} end
local function wrapper() clearNested() end
test("mutating helper invalidates", function()
    clearAlias()
    W.projectToScreen()
end)
test("read-only helper positive", function()
    local before = readOnly()
    P.projectToScreen()
end)
test("helper assigning valid facade", function()
    setup()
    S.projectToScreen()
end)
test("nested mutating helper invalidates", function()
    wrapper()
    T.projectToScreen()
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("read-only helper positive", "helper assigning valid facade")},
            )

    def test_callback_arguments_are_only_credited_when_actually_called(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local function ignoreCallback(cb) end
local function callCallback(cb) cb() end
local function subscribe(cb) Mod.game.on("coinsChanged", cb) end
test("ignored callback", function()
    ignoreCallback(function() Mod.world.projectToScreen() end)
end)
test("called callback", function()
    callCallback(function() Mod.world.projectToScreen() end)
end)
test("event handler callback", function()
    subscribe(function() Mod.world.projectToScreen() end)
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("called callback", "event handler callback")},
            )
            self.assertEqual(
                coverage.event_test_blocks(root, EVENT),
                sorted(evidence("event handler callback")),
            )

    def test_xpcall_credits_main_but_not_handler_and_pcall_rejects_expected_failure(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("xpcall main api", function()
    xpcall(function() Mod.world.projectToScreen() end, function() error("handler") end)
end)
test("xpcall handler only api", function()
    xpcall(function() end, function() Mod.world.projectToScreen() end)
end)
test("xpcall main event", function()
    xpcall(Mod.game.on, function() end, "coinsChanged", function() end)
end)
test("xpcall handler-only event", function()
    xpcall(function() end, function() Mod.game.on("interact", function() end) end)
end)
test("pcall expected-failure dialogue", function()
    eq(pcall(Mod.dialogue.react, "drink", "nope"), false)
    eq(pcall(Mod.game.on, "turnStart", "nope"), false)
end)
test("pcall positive dialogue", function()
    pcall(Mod.dialogue.react, "drink", function() end)
end)
test("pcall positive game", function()
    pcall(Mod.game.on, "turnStart", function() end)
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("xpcall main api")},
            )
            self.assertEqual(coverage.event_test_blocks(root, "coinsChanged"),
                             sorted(evidence("xpcall main event")))
            self.assertEqual(coverage.event_test_blocks(root, "interact"), [])
            self.assertEqual(coverage.event_test_blocks(root, "drink"),
                             sorted(evidence("pcall positive dialogue")))
            self.assertEqual(coverage.event_test_blocks(root, "turnStart"),
                             sorted(evidence("pcall positive game")))

    def test_event_receiver_specific_evidence_and_missing_one_receiver(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local lifecycle = require("api.lifecycle")
test("game drink", function() Mod.game.on("drink", function() end) end)
test("dialogue drink", function() Mod.dialogue.react("drink", function() end) end)
test("game turnStart", function() Mod.game.on("turnStart", function() end) end)
test("dialogue turnStart", function() Mod.dialogue.react("turnStart", function() end) end)
test("game ruleChanged", function() Mod.game.on("ruleChanged", function() end) end)
test("famRules ruleChanged", function() Mod.game.famRules.on("ruleChanged", function() end) end)
test("dialogue ruleChange", function() Mod.dialogue.react("ruleChange", function() end) end)
test("endings ending", function() Mod.endings.on("ending", function() end) end)
test("lifecycle ending", function() lifecycle.on("ending", function() end) end)
''')
            expected = {
                ("Mod.game", "drink"): ["game drink"],
                ("Mod.dialogue", "drink"): ["dialogue drink"],
                ("Mod.game", "turnStart"): ["game turnStart"],
                ("Mod.dialogue", "turnStart"): ["dialogue turnStart"],
                ("Mod.game", "ruleChanged"): ["game ruleChanged"],
                ("Mod.game.famRules", "ruleChanged"): ["famRules ruleChanged"],
                ("Mod.dialogue", "ruleChange"): ["dialogue ruleChange"],
                ("Mod.endings", "ending"): ["endings ending"],
                ("api.lifecycle", "ending"): ["lifecycle ending"],
            }
            for (receiver, event), names in expected.items():
                with self.subTest(receiver=receiver, event=event):
                    self.assertEqual(
                        coverage.event_receiver_test_blocks(root, receiver, event),
                        sorted(evidence(*names)),
                    )
            for receiver, event in (("Mod.game", "barTalk"),
                                    ("Mod.dialogue", "ruleChanged"),
                                    ("Mod.game.famRules", "turnStart"),
                                    ("Mod.endings", "newGame"),
                                    ("api.lifecycle", "interact"),
                                    ("Mod.world", "drink")):
                with self.subTest(missing=receiver + "/" + event):
                    self.assertEqual(coverage.event_receiver_test_blocks(root, receiver, event), [])
            self.assertEqual(coverage.event_test_blocks(root, "drink"),
                             sorted(evidence("game drink", "dialogue drink")))
            self.assertEqual(coverage.event_test_blocks(root, "ending"),
                             sorted(evidence("endings ending", "lifecycle ending")))
            self.assertEqual(coverage.event_test_blocks(root, "ruleChanged"),
                             sorted(evidence("game ruleChanged", "famRules ruleChanged")))

    def test_event_receiver_obligations_are_derived_from_declarations(self):
        import check_api_surface as surface
        from pathlib import Path as _Path
        root = _Path(__file__).resolve().parents[1]
        stubs = surface.parse_stubs(sorted((root / "api/types").glob("*.lua")))
        obligations = surface.event_receiver_obligations(stubs)
        self.assertEqual(sum(len(events) for events in obligations.values()), 64)
        self.assertEqual(len(obligations["Mod.game"]), 19)
        self.assertEqual(len(obligations["Mod.game.famRules"]), 19)
        self.assertEqual(len(obligations["Mod.dialogue"]), 9)
        self.assertEqual(len(obligations["Mod.net"]), 6)
        self.assertEqual(sorted(obligations["Mod.effects"]),
                         ["applied", "expired", "removed"])
        self.assertEqual(sorted(obligations["Mod.world"]), ["enterRoom", "interact"])
        self.assertEqual(sorted(obligations["Mod.endings"]), ["ending"])
        self.assertEqual(sorted(obligations["Mod.game.souls"]), ["swallow"])
        self.assertEqual(sorted(obligations["api.lifecycle"]),
                         ["ending", "gameOver", "newGame", "runReset"])
        self.assertIn("ruleChanged", obligations["Mod.game"])
        self.assertIn("ruleChanged", obligations["Mod.game.famRules"])
        self.assertIn("drink", obligations["Mod.game"])
        self.assertIn("drink", obligations["Mod.dialogue"])


    def test_helper_callback_parameters_are_lexically_scoped_and_reassignment_checked(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local function localShadow(cb)
    local cb = function() end
    cb()
end
local function reassignParam(cb)
    cb = function() end
    cb()
end
local function nestedShadowRestores(cb)
    do
        local cb = function() end
        cb()
    end
    cb()
end
local function nestedReassignPersists(cb)
    do
        cb = function() end
    end
    cb()
end
local function repeatedReassign(cb)
    cb = function() end
    cb = function() end
    cb()
end
local function callNow(cb) cb() end
local function subNow(cb) Mod.game.on("drink", cb) end
test("local shadow callback", function()
    localShadow(function() Mod.world.projectToScreen() end)
end)
test("reassigned callback", function()
    reassignParam(function() Mod.world.projectToScreen() end)
end)
test("nested local shadow restores", function()
    nestedShadowRestores(function() Mod.world.projectToScreen() end)
end)
test("nested reassign persists", function()
    nestedReassignPersists(function() Mod.world.projectToScreen() end)
end)
test("repeated reassign", function()
    repeatedReassign(function() Mod.world.projectToScreen() end)
end)
test("positive called callback", function()
    callNow(function() Mod.world.projectToScreen() end)
end)
test("positive event handler callback", function()
    subNow(function() Mod.world.projectToScreen() end)
end)
test("local shadow event callback", function()
    localShadow(function() Mod.game.on("drink", function() end) end)
end)
test("reassigned event callback", function()
    reassignParam(function() Mod.game.on("drink", function() end) end)
end)
test("nested local shadow event callback", function()
    nestedShadowRestores(function() Mod.game.on("drink", function() end) end)
end)
test("repeated reassign event callback", function()
    repeatedReassign(function() Mod.game.on("drink", function() end) end)
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("nested local shadow restores", "positive called callback",
                               "positive event handler callback")},
            )
            self.assertEqual(
                coverage.event_test_blocks(root, "drink"),
                sorted(evidence("positive event handler callback",
                                "nested local shadow event callback")),
            )

    def test_shadowed_pcall_and_xpcall_are_resolved_by_binding(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("shadowed pcall event", function()
    local pcall = function() return true end
    pcall(Mod.game.on, "drink", function() end)
end)
test("shadowed xpcall event", function()
    local xpcall = function() return true end
    xpcall(Mod.game.on, function() end, "turnStart", function() end)
end)
test("shadowed pcall api", function()
    local pcall = function() end
    pcall(function() Mod.world.projectToScreen() end)
end)
test("shadowed xpcall api", function()
    local xpcall = function() end
    xpcall(function() Mod.world.projectToScreen() end, function() end)
end)
test("local function pcall event", function()
    local function pcall() end
    pcall(Mod.game.on, "drink", function() end)
end)
test("local function xpcall api", function()
    local function xpcall() end
    xpcall(function() Mod.world.projectToScreen() end, function() end)
end)
test("builtin pcall event", function()
    pcall(Mod.world.on, "interact", function() end)
end)
test("builtin xpcall api", function()
    xpcall(function() Mod.world.projectToScreen() end, function() end)
end)
test("builtin xpcall event", function()
    xpcall(Mod.game.on, function() end, "coinsChanged", function() end)
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("builtin xpcall api")},
            )
            self.assertEqual(coverage.event_test_blocks(root, "interact"),
                             sorted(evidence("builtin pcall event")))
            self.assertEqual(coverage.event_test_blocks(root, "coinsChanged"),
                             sorted(evidence("builtin xpcall event")))
            for event in ("drink", "turnStart"):
                with self.subTest(event=event):
                    self.assertEqual(coverage.event_test_blocks(root, event), [])

    def test_top_level_shadowed_pcall_xpcall_and_require(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("builtin before declaration", function()
    pcall(Mod.world.on, "interact", function() end)
    xpcall(function() Mod.world.projectToScreen() end, function() end)
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end)
local pcall = function() return true end
local xpcall = function() return true end
local require = nil
test("shadowed after declaration", function()
    pcall(Mod.game.on, "drink", function() end)
    xpcall(Mod.game.on, function() end, "turnStart", function() end)
    pcall(function() Mod.world.projectToScreen() end)
    xpcall(function() Mod.world.projectToScreen() end, function() end)
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("builtin before declaration")},
            )
            self.assertEqual(coverage.event_test_blocks(root, "interact"),
                             sorted(evidence("builtin before declaration")))
            for event in ("drink", "turnStart"):
                with self.subTest(event=event):
                    self.assertEqual(coverage.event_test_blocks(root, event), [])

    def test_shadowed_require_does_not_construct_facade_roots(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("shadowed require nil callback", function()
    local require = nil
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end)
test("shadowed require function callback", function()
    local require = function() return nil end
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end)
test("local function require callback", function()
    local function require() return nil end
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end)
local function helperWithRequireParam(require)
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end
test("parameter require callback", function()
    helperWithRequireParam(nil)
end)
test("shadowed require unresolved callback", function()
    local require
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end)
test("assigned global require callback", function()
    require = nil
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end)
test("assigned pcall callback", function()
    pcall = function() return true end
    pcall(Mod.game.on, "turnStart", function() end)
    pcall(function() Mod.world.projectToScreen() end)
end)
test("builtin require positive", function()
    local W = require("api.world").forMod({}, {}, {})
    W.projectToScreen()
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("builtin require positive")},
            )
            self.assertEqual(coverage.event_test_blocks(root, "turnStart"), [])


    def test_invalid_event_literals_do_not_credit_handlers_or_callbacks(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local function registerBad(fn) return Mod.game.on("bogus", fn) end
local function registerBadPcall(fn) return pcall(Mod.game.on, "bogus", fn) end
local function registerBadDialogue(fn) return Mod.dialogue.react("bogus", fn) end
local function installBad() Mod.game.on("bogus", function() Mod.world.projectToScreen() end) end
test("direct invalid event", function()
    Mod.game.on("bogus", function() Mod.world.projectToScreen() end)
end)
test("pcall invalid event", function()
    pcall(Mod.game.on, "bogus", function() Mod.world.projectToScreen() end)
end)
test("xpcall invalid event", function()
    xpcall(Mod.game.on, function() end, "bogus", function() Mod.world.projectToScreen() end)
end)
test("helper forwarding invalid event", function()
    registerBad(function() Mod.world.projectToScreen() end)
    registerBadPcall(function() Mod.world.projectToScreen() end)
    registerBadDialogue(function() Mod.world.projectToScreen() end)
end)
test("helper direct invalid event", function()
    installBad()
end)
test("wrong receiver event", function()
    Mod.world.on("coinsChanged", function() Mod.world.projectToScreen() end)
end)
test("positive direct events", function()
    Mod.game.on("drink", function() Mod.world.projectToScreen() end)
    Mod.world.on("interact", function() Mod.world.projectToScreen() end)
    Mod.dialogue.react("barTalk", function() Mod.world.projectToScreen() end)
end)
test("positive pcall xpcall events", function()
    pcall(Mod.game.on, "turnStart", function() Mod.world.projectToScreen() end)
    xpcall(Mod.game.on, function() end, "lineup", function() Mod.world.projectToScreen() end)
end)
test("positive helper forwarded events", function()
    local function registerGood(fn) return Mod.game.on("drink", fn) end
    local function registerGoodPcall(fn) return pcall(Mod.game.on, "turnStart", fn) end
    local function registerGoodDialogue(fn) return Mod.dialogue.react("barTalk", fn) end
    registerGood(function() Mod.world.projectToScreen() end)
    registerGoodPcall(function() Mod.world.projectToScreen() end)
    registerGoodDialogue(function() Mod.world.projectToScreen() end)
end)
test("positive helper direct event", function()
    local function installGood() Mod.game.on("drink", function() Mod.world.projectToScreen() end) end
    installGood()
end)
''')
            actual = dict(coverage.collect_test_coverage(
                root, {"Mod.world.projectToScreen", "Mod.world.on"}))
            self.assertEqual(
                actual.get(API),
                evidence("positive direct events", "positive pcall xpcall events",
                         "positive helper forwarded events"),
            )
            self.assertEqual(coverage.event_test_blocks(root, "bogus"), [])
            self.assertEqual(coverage.event_test_blocks(root, "coinsChanged"), [])
            self.assertEqual(coverage.event_test_blocks(root, "interact"),
                             sorted(evidence("positive direct events")))
            self.assertEqual(coverage.event_test_blocks(root, "drink"),
                             sorted(evidence("positive direct events",
                                             "positive helper direct event")))
            self.assertEqual(coverage.event_test_blocks(root, "turnStart"),
                             sorted(evidence("positive pcall xpcall events")))
            self.assertEqual(coverage.event_test_blocks(root, "lineup"),
                             sorted(evidence("positive pcall xpcall events")))
            self.assertEqual(coverage.event_receiver_test_blocks(root, "Mod.dialogue", "barTalk"),
                             sorted(evidence("positive direct events")))

    def test_duplicate_terminal_alias_chains_are_not_credited(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local Mod = require("api.world").forMod({}, {}, {})
local W = require("api.world").forMod({}, {}, {})
local X = W
local worldMod = require("api.world")
local B = worldMod.forMod({}, {}, {})
local Y = B
local localMod = require("api.game")
local G = localMod.forMod({}, {}, {})
test("direct require duplicate terminal rejects", function()
    Mod.world.projectToScreen()
    Mod.world.on("interact", function() end)
    W.world.projectToScreen()
    X.world.projectToScreen()
end)
test("direct facade alias positive", function()
    W.projectToScreen()
    W.on("interact", function() end)
end)
test("module bundle field positive", function()
    B.world.projectToScreen()
    B.world.on("interact", function() end)
    Y.world.projectToScreen()
end)
test("module game bundle duplicate rejects", function()
    G.game.on("drink", function() end)
end)
test("module game facade positive", function()
    B.world.projectToScreen()
    G.on("drink", function() end)
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(
                    root, {"Mod.world.projectToScreen", "Mod.world.on", "Mod.game.on"})),
                {"Mod.world.projectToScreen": evidence("direct facade alias positive",
                                                       "module bundle field positive",
                                                       "module game facade positive"),
                 "Mod.world.on": evidence("direct facade alias positive",
                                          "module bundle field positive"),
                 "Mod.game.on": evidence("module game facade positive")},
            )
            self.assertEqual(coverage.event_receiver_test_blocks(root, "Mod.world", "interact"),
                             sorted(evidence("direct facade alias positive",
                                             "module bundle field positive")))
            self.assertEqual(coverage.event_receiver_test_blocks(root, "Mod.game", "drink"),
                             sorted(evidence("module game facade positive")))

    def test_chained_and_parenthesized_assignment_targets_are_not_api_use(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("chained dotted second target", function()
    local x
    x = Mod.world.projectToScreen = function() end
end)
test("chained indexed second target", function()
    local x
    x = Mod.world["projectToScreen"] = function() end
end)
test("chained dotted first and second targets", function()
    Mod.world.projectToScreen = Mod.world.on = function() end
end)
test("parenthesized first target chain", function()
    local x
    (x) = Mod.world.projectToScreen = function() end
end)
test("parenthesized second target chain", function()
    local x
    x = (Mod.world.projectToScreen) = function() end
end)
test("chained Mod target rebinding", function()
    local x
    x = Mod = {}
    Mod.world.projectToScreen()
end)
test("positive calls", function()
    Mod.world.projectToScreen()
    Mod.world.on("interact", function() end)
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(
                    root, {"Mod.world.projectToScreen", "Mod.world.on"})),
                {"Mod.world.projectToScreen": evidence("positive calls"),
                 "Mod.world.on": evidence("positive calls")},
            )
            self.assertEqual(
                coverage.event_test_blocks(root, "interact"),
                sorted(evidence("positive calls")),
            )

    def test_parenthesized_prefix_assignment_targets_and_genuine_calls(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
test("parenthesized prefix dotted field target", function()
    (Mod.world.projectToScreen).foo = function() end
end)
test("parenthesized prefix dotted indexed target", function()
    (Mod.world.projectToScreen)["foo"] = function() end
end)
test("parenthesized prefix dotted colon target", function()
    (Mod.world.projectToScreen):foo = function() end
end)
test("parenthesized prefix field target", function()
    (Mod.world).projectToScreen = function() end
end)
test("parenthesized prefix indexed target", function()
    (Mod.world)["projectToScreen"] = function() end
end)
test("parenthesized prefix colon target", function()
    (Mod.world):projectToScreen = function() end
end)
test("parenthesized prefix event field target", function()
    (Mod.world).on = function() end
end)
test("parenthesized prefix chained target", function()
    local x
    x = (Mod.world).projectToScreen = function() end
end)
test("whole parenthesized target", function()
    (Mod.world.projectToScreen) = function() end
end)
test("genuine parenthesized prefix call", function()
    (Mod.world).projectToScreen()
end)
test("genuine parenthesized prefix indexed call", function()
    (Mod.world)["projectToScreen"]()
end)
test("genuine parenthesized prefix colon call", function()
    (Mod.world):projectToScreen()
end)
test("positive calls", function()
    Mod.world.projectToScreen()
    Mod.world.on("interact", function() end)
end)
''')
            actual = dict(coverage.collect_test_coverage(
                root, {"Mod.world", "Mod.world.projectToScreen", "Mod.world.on"}))
            genuine = evidence("genuine parenthesized prefix call",
                               "genuine parenthesized prefix indexed call",
                               "genuine parenthesized prefix colon call",
                               "positive calls")
            self.assertEqual(
                actual,
                {"Mod.world.projectToScreen": genuine,
                 "Mod.world": genuine,
                 "Mod.world.on": evidence("positive calls")},
            )
            self.assertEqual(
                coverage.event_test_blocks(root, "interact"),
                sorted(evidence("positive calls")),
            )

    def test_forwarded_helper_callbacks_ignored_and_invoked_controls(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_probe(root, r'''
local function otherIgnored(cb) end
local function otherInvoked(cb) cb() end
local function otherEvent(cb) Mod.game.on("drink", cb) end
local function otherEventIgnored(cb) Mod.game.on("turnStart", function() end) end
local function forwardIgnored(cb) otherIgnored(cb) end
local function forwardInvoked(cb) otherInvoked(cb) end
local function forwardEventIgnored(cb) otherEventIgnored(cb) end
local function forwardEventInvoked(cb) otherEvent(cb) end
local function forwardPcallIgnored(cb) pcall(otherIgnored, cb) end
local function forwardPcallInvoked(cb) pcall(otherInvoked, cb) end
local function forwardNestedIgnored(cb) forwardIgnored(cb) end
local function forwardNestedInvoked(cb) forwardInvoked(cb) end
test("forwarded ignored callback", function()
    forwardIgnored(function() Mod.world.projectToScreen() end)
end)
test("forwarded invoked callback", function()
    forwardInvoked(function() Mod.world.projectToScreen() end)
end)
test("forwarded event ignored callback", function()
    forwardEventIgnored(function()
        Mod.world.projectToScreen()
        Mod.game.on("interact", function() end)
    end)
end)
test("forwarded event invoked callback", function()
    forwardEventInvoked(function()
        Mod.world.projectToScreen()
        Mod.game.on("dialogue", function() end)
    end)
end)
test("forwarded pcall ignored callback", function()
    forwardPcallIgnored(function() Mod.world.projectToScreen() end)
end)
test("forwarded pcall invoked callback", function()
    forwardPcallInvoked(function() Mod.world.projectToScreen() end)
end)
test("forwarded nested ignored callback", function()
    forwardNestedIgnored(function() Mod.world.projectToScreen() end)
end)
test("forwarded nested invoked callback", function()
    forwardNestedInvoked(function() Mod.world.projectToScreen() end)
end)
''')
            self.assertEqual(
                dict(coverage.collect_test_coverage(root, PUBLIC)),
                {API: evidence("forwarded invoked callback",
                               "forwarded event invoked callback",
                               "forwarded pcall invoked callback",
                               "forwarded nested invoked callback")},
            )
            self.assertEqual(
                coverage.event_test_blocks(root, "drink"),
                sorted(evidence("forwarded event invoked callback")),
            )
            self.assertEqual(
                coverage.event_test_blocks(root, "dialogue"),
                sorted(evidence("forwarded event invoked callback")),
            )
            self.assertEqual(coverage.event_test_blocks(root, "interact"), [])
            self.assertEqual(
                coverage.event_test_blocks(root, "turnStart"),
                sorted(evidence("forwarded event ignored callback")),
            )


if __name__ == "__main__":
    unittest.main()
