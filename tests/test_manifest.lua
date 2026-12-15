local manifest = require("core.manifest")
local test, eq = T.test, T.eq

local function good()
    return '{"format":1,"id":"My_Mod","name":"My Mod","version":"1.0.0","settings":[{"key":"x","type":"bool","default":true}],"dependencies":["Other"],"lua":"main.lua","paks":true}'
end

test("valid manifest", function()
    local m, err = manifest.parse(good(), "My_Mod")
    T.truthy(m, err)
    eq(m.name, "My Mod"); eq(m.settings[1].key, "x"); eq(m.dependencies[1], "Other"); eq(m.author, "")
end)

test("invalid JSON", function()
    local m, err = manifest.parse("{oops", "A")
    eq(m, nil); T.contains(err, "not valid JSON")
end)

test("id must match folder", function()
    local m, err = manifest.parse(good(), "Else")
    eq(m, nil); T.contains(err, "folder name")
end)

test("required fields", function()
    local _, e = manifest.parse('{"format":1,"id":"A","version":"1"}', "A"); T.contains(e, "name")
    _, e = manifest.parse('{"format":1,"id":"A","name":"A"}', "A"); T.contains(e, "version")
    _, e = manifest.parse('{"id":"A","name":"A","version":"1"}', "A"); T.contains(e, "format")
    _, e = manifest.parse('{"format":1,"id":"A b","name":"A","version":"1"}', "A b"); T.contains(e, "id")
    _, e = manifest.parse('[1]', "A"); T.contains(e, "object")
end)

test("lua path cannot escape the folder", function()
    local _, e = manifest.parse('{"format":1,"id":"A","name":"A","version":"1","lua":"../x.lua"}', "A")
    T.contains(e, "lua")
end)

test("settings problems are reported with index", function()
    local _, e = manifest.parse('{"format":1,"id":"A","name":"A","version":"1","settings":[{"key":"a","type":"bool"},{"key":"a","type":"bool"}]}', "A")
    T.contains(e, "duplicate")
    _, e = manifest.parse('{"format":1,"id":"A","name":"A","version":"1","settings":[{"key":"a","type":"zzz"}]}', "A")
    T.contains(e, "settings[1]")
end)

test("dependency checks", function()
    local _, e = manifest.parse('{"format":1,"id":"A","name":"A","version":"1","dependencies":["A"]}', "A")
    T.contains(e, "itself")
end)

test("icon field", function()
    local m, err = manifest.parse('{"format":1,"id":"A","name":"A","version":"1","icon":"img/icon.png"}', "A")
    T.truthy(m, err); eq(m.icon, "img/icon.png")
    local _, e = manifest.parse('{"format":1,"id":"A","name":"A","version":"1","icon":"../x.png"}', "A"); T.contains(e, "icon")
    _, e = manifest.parse('{"format":1,"id":"A","name":"A","version":"1","icon":5}', "A"); T.contains(e, "icon")
end)

local function modWith(fields)
    local base = '{"format":1,"id":"A","name":"A","version":"1"'
    if fields then base = base .. "," .. fields end
    return base .. "}"
end

test("update.github and asset", function()
    local m, err = manifest.parse(modWith('"update":{"github":"owner/repo"}'), "A")
    T.truthy(m, err)
    eq(m.update.github, "owner/repo")
    eq(m.update.asset, "A-*.zip")
    m, err = manifest.parse(modWith('"update":{"github":"Owner-1/repo.name","asset":"Custom-*.zip"}'), "A")
    T.truthy(m, err); eq(m.update.asset, "Custom-*.zip")
    eq(m.update.url, nil)
end)

test("update.url is https only", function()
    local m, err = manifest.parse(modWith('"update":{"url":"https://example.com/update.json"}'), "A")
    T.truthy(m, err); eq(m.update.url, "https://example.com/update.json"); eq(m.update.github, nil)
    local _, e = manifest.parse(modWith('"update":{"url":"http://example.com/update.json"}'), "A")
    T.contains(e, "https")
    _, e = manifest.parse(modWith('"update":{"url":"ftp://example.com/x"}'), "A")
    T.contains(e, "https")
    _, e = manifest.parse(modWith('"update":{"url":5}'), "A")
    T.contains(e, "https")
end)

test("update source is exactly one of github or url", function()
    local _, e = manifest.parse(modWith('"update":{}'), "A"); T.contains(e, "either")
    _, e = manifest.parse(modWith('"update":{"github":"a/b","url":"https://x.example/m.json"}'), "A")
    T.contains(e, "either")
    _, e = manifest.parse(modWith('"update":"a/b"'), "A"); T.contains(e, "object")
end)

test("update.github rejects malformed owner/repo", function()
    for _, repo in ipairs({ "owner", "owner/", "/repo", "owner/repo/extra", "own er/repo",
        "-owner/repo", "owner/re po", "owner/..", "owner/." }) do
        local _, e = manifest.parse(modWith('"update":{"github":"' .. repo .. '"}'), "A")
        T.truthy(e, repo .. " should be rejected")
        T.contains(e, "owner/repo")
    end
end)

test("update.asset cannot contain a path", function()
    for _, asset in ipairs({ "", "../x.zip", "sub/x.zip", "sub\\\\x.zip" }) do
        local _, e = manifest.parse(modWith('"update":{"github":"a/b","asset":"' .. asset .. '"}'), "A")
        T.truthy(e, asset .. " should be rejected")
        T.contains(e, "asset")
    end
end)

test("homepage, issues, license and authors", function()
    local m, err = manifest.parse(modWith('"homepage":"https://example.com/m","issues":"https://example.com/m/issues","license":"MIT","authors":["Ada","Grace"]'), "A")
    T.truthy(m, err)
    eq(m.homepage, "https://example.com/m"); eq(m.issues, "https://example.com/m/issues")
    eq(m.license, "MIT"); eq(#m.authors, 2); eq(m.authors[2], "Grace")
    eq(#assert(manifest.validate({ format = 1, id = "A", name = "A", version = "1" })).authors, 0)

    local _, e = manifest.parse(modWith('"homepage":"http://example.com"'), "A"); T.contains(e, "homepage")
    _, e = manifest.parse(modWith('"issues":"nope"'), "A"); T.contains(e, "issues")
    _, e = manifest.parse(modWith('"license":5'), "A"); T.contains(e, "license")
    _, e = manifest.parse(modWith('"authors":"Ada"'), "A"); T.contains(e, "authors")
    _, e = manifest.parse(modWith('"authors":["Ada",5]'), "A"); T.contains(e, "authors")
    _, e = manifest.parse(modWith('"authors":[""]'), "A"); T.contains(e, "authors")
end)

test("loadStage defaults to ready and validates early/ready", function()
    local def = assert(manifest.parse(modWith(), "A"))
    eq(def.loadStage, "ready")

    local early = assert(manifest.parse(modWith('"loadStage":"early"'), "A"))
    eq(early.loadStage, "early")

    local ready = assert(manifest.parse(modWith('"loadStage":"ready"'), "A"))
    eq(ready.loadStage, "ready")

    local _, e1 = manifest.parse(modWith('"loadStage":"late"'), "A"); T.contains(e1, "loadStage")
    local _, e2 = manifest.parse(modWith('"loadStage":123'), "A"); T.contains(e2, "loadStage")
end)

test("apiVersion and loadAfter and duplicate dependency gates", function()
    local av = assert(manifest.parse(modWith('"apiVersion":"^1.0"'), "A"))
    eq(av.api, "^1.0"); eq(av.apiVersion, "^1.0")

    local avExact = assert(manifest.parse(modWith('"apiVersion":"1.2.0"'), "A"))
    eq(avExact.api, "1.2.0"); eq(avExact.apiVersion, "1.2.0")

    local avSame = assert(manifest.parse(modWith('"api":"^1.0","apiVersion":"^1.0"'), "A"))
    eq(avSame.api, "^1.0")

    local _, eConflict = manifest.parse(modWith('"api":"^1.0","apiVersion":"^2.0"'), "A")
    T.contains(eConflict, "disagree")

    local _, eBadAv = manifest.parse(modWith('"apiVersion":"not-a-ver"'), "A")
    T.contains(eBadAv, "apiVersion")

    local la = assert(manifest.parse(modWith('"loadAfter":["Dep_1","Dep_2"]'), "A"))
    eq(#la.loadAfter, 2); eq(la.loadAfter[1], "Dep_1"); eq(la.loadAfter[2], "Dep_2")

    local _, eSelfLa = manifest.parse(modWith('"loadAfter":["A"]'), "A")
    T.contains(eSelfLa, "itself")

    local _, eDupLa = manifest.parse(modWith('"loadAfter":["B","B"]'), "A")
    T.contains(eDupLa, "duplicate")

    local _, eDupDep = manifest.parse(modWith('"dependencies":["B","B"]'), "A")
    T.contains(eDupDep, "duplicate")
end)
