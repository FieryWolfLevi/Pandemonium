-- modders-tools/LuaConsole/main.lua
-- Developer in-process Lua REPL, watched eval.lua runner, and debug overlay.

local baseEnv = _ENV

local function safeToString(v)
    local ok, s = pcall(tostring, v)
    if ok then return s end
    return "<tostring error: " .. tostring(s) .. ">"
end

local function isArray(t)
    local count = 0
    local maxIdx = 0
    for k in pairs(t) do
        if type(k) == "number" and k >= 1 and k % 1 == 0 then
            if k > maxIdx then maxIdx = k end
            count = count + 1
        else
            return false, 0
        end
    end
    return maxIdx == count, count
end

local function sortedKeys(t)
    local keys = {}
    for k in pairs(t) do
        keys[#keys + 1] = k
    end
    table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        if ta == tb then
            if ta == "number" or ta == "string" then
                return a < b
            end
            return safeToString(a) < safeToString(b)
        end
        return ta < tb
    end)
    return keys
end

local function formatUserdata(v)
    local okName, fullName = pcall(function()
        if type(v.GetFullName) == "function" then
            return v:GetFullName()
        end
        return nil
    end)
    if okName and type(fullName) == "string" and fullName ~= "" then
        return "<UObject " .. fullName .. ">"
    end
    return safeToString(v)
end

local function prettyPrint(val, depth, seen, maxDepth)
    depth = depth or 0
    maxDepth = maxDepth or 4
    seen = seen or {}

    local t = type(val)
    if t == "nil" then
        return "nil"
    elseif t == "boolean" or t == "number" then
        return tostring(val)
    elseif t == "string" then
        return string.format("%q", val)
    elseif t == "userdata" then
        return formatUserdata(val)
    elseif t ~= "table" then
        return safeToString(val)
    end

    if seen[val] then
        return "<cycle>"
    end
    if depth >= maxDepth then
        return "{...}"
    end

    seen[val] = true
    local arr, arrLen = isArray(val)
    if arr and arrLen == 0 then
        seen[val] = nil
        return "{}"
    end

    local indent = string.rep("  ", depth + 1)
    local closeIndent = string.rep("  ", depth)
    local parts = {}

    if arr then
        for i = 1, arrLen do
            parts[#parts + 1] = indent .. prettyPrint(val[i], depth + 1, seen, maxDepth)
        end
    else
        for _, k in ipairs(sortedKeys(val)) do
            local keyStr
            if type(k) == "string" and k:match("^[A-Za-z_][A-Za-z0-9_]*$") then
                keyStr = k
            else
                keyStr = "[" .. prettyPrint(k, depth + 1, seen, maxDepth) .. "]"
            end
            parts[#parts + 1] = indent .. keyStr .. " = " .. prettyPrint(val[k], depth + 1, seen, maxDepth)
        end
    end

    seen[val] = nil
    return "{\n" .. table.concat(parts, ",\n") .. "\n" .. closeIndent .. "}"
end

local function readFile(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local data = f:read("*a")
    f:close()
    return data, nil
end

local function writeFile(path, content)
    local f, err = io.open(path, "wb")
    if not f then return false, err end
    f:write(content)
    f:close()
    return true, nil
end

local function countScratchVars(scratch, reserved)
    local n = 0
    for k in pairs(scratch) do
        if not reserved[k] then
            n = n + 1
        end
    end
    return n
end

local function truncateForPanel(text, maxLines, maxChars)
    maxLines = maxLines or 16
    maxChars = maxChars or 1200
    if not text or text == "" then return "(no output yet)" end
    local lines = {}
    for line in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        lines[#lines + 1] = line
    end
    if #lines > maxLines then
        local sliced = { "... (" .. (#lines - maxLines) .. " earlier lines omitted)" }
        for i = #lines - maxLines + 1, #lines do
            sliced[#sliced + 1] = lines[i]
        end
        lines = sliced
    end
    local out = table.concat(lines, "\n")
    if #out > maxChars then
        out = "...\n" .. out:sub(#out - maxChars + 1)
    end
    return out
end

local function createConsole(mod, envParent)
    local M = mod or Mod
    local parent = envParent or baseEnv
    local modDir = (M and M.dir) or ""
    local evalPath = modDir .. "eval.lua"
    local outPath = modDir .. "eval_out.txt"

    local state = {
        destroyed = false,
        autoWatch = false,
        watchIntervalMs = 500,
        lastOutput = "",
        lastOk = nil,
        lastSource = nil,
        panel = nil,
        panelVisible = false,
        watchTimer = nil,
        runKeyHandle = nil,
        panelKeyHandle = nil,
    }

    local activePrints = nil
    local reservedKeys = { G = true, _ENV = true, reset = true, print = true }

    local scratch = {}
    scratch.G = scratch
    scratch._ENV = scratch

    function scratch.print(...)
        local n = select("#", ...)
        local cols = {}
        for i = 1, n do
            cols[i] = safeToString(select(i, ...))
        end
        local line = table.concat(cols, "\t")
        if activePrints then
            activePrints[#activePrints + 1] = line
        end
        if M and M.log and M.log.info then
            M.log.info("[LuaConsole] %s", line)
        end
    end

    function scratch.reset()
        for k in pairs(scratch) do
            if not reservedKeys[k] then
                scratch[k] = nil
            end
        end
        scratch.print("[LuaConsole] scratch environment reset")
    end

    setmetatable(scratch, { __index = parent })

    local function logInfo(fmt, ...)
        if M and M.log and M.log.info then
            M.log.info(fmt, ...)
        end
    end

    local function logError(fmt, ...)
        if M and M.log and M.log.error then
            M.log.error(fmt, ...)
        end
    end

    local function toast(msg, seconds)
        if M and M.ui and type(M.ui.toast) == "function" then
            pcall(M.ui.toast, msg, seconds or 3)
        end
    end

    local function formatEvalReport(res)
        local statusStr = res.ok and "OK" or ("ERROR (" .. tostring(res.stage or "runtime") .. ")")
        local stamp = os.date("%Y-%m-%d %H:%M:%S")
        local sections = {
            string.format("-- LuaConsole eval_out.txt | status: %s | %s", statusStr, stamp),
        }
        if res.prints and #res.prints > 0 then
            sections[#sections + 1] = "[print]\n" .. table.concat(res.prints, "\n")
        end
        if res.ok then
            if res.results and #res.results > 0 then
                sections[#sections + 1] = "[return]\n" .. table.concat(res.results, "\n")
            end
        else
            sections[#sections + 1] = "[error]\n" .. tostring(res.error or "unknown error")
        end
        return table.concat(sections, "\n\n") .. "\n"
    end

    local function evalCode(code, chunkName)
        chunkName = chunkName or "=eval.lua"
        local prevPrints = activePrints
        local prints = {}
        activePrints = prints

        local chunk, compileErr = load(code, chunkName, "t", scratch)
        if not chunk then
            activePrints = prevPrints
            return {
                ok = false,
                stage = "syntax",
                error = tostring(compileErr),
                prints = prints,
                results = {},
            }
        end

        local packed = table.pack(xpcall(chunk, debug.traceback))
        activePrints = prevPrints

        if not packed[1] then
            return {
                ok = false,
                stage = "runtime",
                error = tostring(packed[2]),
                prints = prints,
                results = {},
            }
        end

        local formatted = {}
        for i = 2, packed.n do
            formatted[#formatted + 1] = prettyPrint(packed[i])
        end
        return {
            ok = true,
            stage = "ok",
            prints = prints,
            results = formatted,
        }
    end

    local rebuildPanel

    local function applyOutput(report, ok, toastMsg, silent)
        state.lastOutput = report
        state.lastOk = ok
        local wrote, writeErr = writeFile(outPath, report)
        if not wrote then
            logError("LuaConsole: failed writing %s: %s", outPath, tostring(writeErr))
        end
        if ok then
            logInfo("LuaConsole: eval OK (%d bytes)", #report)
        else
            if M and M.log and M.log.warn then
                M.log.warn("LuaConsole: eval failed:\n%s", report)
            else
                logInfo("LuaConsole: eval failed:\n%s", report)
            end
        end
        if not silent and toastMsg then
            toast(toastMsg, ok and 3 or 5)
        end
        if state.panelVisible and rebuildPanel then
            rebuildPanel()
        end
    end

    local function executeEvalNow(opts)
        if state.destroyed then return nil end
        opts = opts or {}
        local src, readErr = readFile(evalPath)
        if not src then
            local res = {
                ok = false,
                stage = "io",
                error = "Could not read " .. evalPath .. ": " .. tostring(readErr),
                prints = {},
                results = {},
            }
            local report = formatEvalReport(res)
            applyOutput(report, false, "LuaConsole: eval.lua not found", opts.silent)
            return res
        end

        state.lastSource = src
        local res = evalCode(src, "@" .. evalPath)
        local report = formatEvalReport(res)
        local msg = res.ok and "LuaConsole: eval.lua OK" or "LuaConsole: eval.lua ERROR (see panel/eval_out.txt)"
        applyOutput(report, res.ok, msg, opts.silent)
        return res
    end

    local function runEvalFile(opts)
        if state.destroyed then return nil end
        opts = opts or {}
        if opts.sync or not (M and type(M.gameThread) == "function") then
            return executeEvalNow(opts)
        end
        return M.gameThread(function()
            if not state.destroyed then
                executeEvalNow(opts)
            end
        end)
    end

    local function dumpGameState(opts)
        if state.destroyed then return nil end
        opts = opts or {}
        local function doDump()
            if state.destroyed then return nil end
            local ok, result = xpcall(function()
                if M and M.game and type(M.game.state) == "function" then
                    return M.game.state()
                end
                error("Mod.game.state is unavailable")
            end, debug.traceback)
            local res = {
                ok = ok,
                stage = ok and "ok" or "runtime",
                prints = { "[LuaConsole] Mod.game.state() dump" },
                results = ok and { prettyPrint(result) } or {},
                error = not ok and tostring(result) or nil,
            }
            local report = formatEvalReport(res)
            applyOutput(report, ok, ok and "LuaConsole: dumped game.state()" or "LuaConsole: game.state() ERROR", opts.silent)
            return res
        end
        if opts.sync or not (M and type(M.gameThread) == "function") then
            return doDump()
        end
        return M.gameThread(doDump)
    end

    local function stopWatcher()
        if state.watchTimer and type(state.watchTimer.cancel) == "function" then
            pcall(state.watchTimer.cancel, state.watchTimer)
        end
        state.watchTimer = nil
    end

    local function startWatcher()
        stopWatcher()
        if state.destroyed or not state.autoWatch then return end
        if not (M and M.timer and type(M.timer.every) == "function") then return end

        local initial = readFile(evalPath)
        if initial then state.lastSource = initial end

        local interval = tonumber(state.watchIntervalMs) or 500
        if interval < 100 then interval = 100 end
        state.watchTimer = M.timer.every(interval, function()
            if state.destroyed or not state.autoWatch then return end
            local src = readFile(evalPath)
            if src and src ~= "" and src ~= state.lastSource then
                state.lastSource = src
                runEvalFile()
            end
        end)
    end

    local function setAutoWatch(enabled)
        state.autoWatch = enabled and true or false
        if M and M.config and type(M.config.set) == "function" then
            pcall(M.config.set, "autoWatch", state.autoWatch)
        end
        if state.autoWatch then
            startWatcher()
        else
            stopWatcher()
        end
        if state.panelVisible and rebuildPanel then
            rebuildPanel()
        end
    end

    local function destroyPanel()
        if state.panel and type(state.panel.destroy) == "function" then
            pcall(state.panel.destroy, state.panel)
        end
        state.panel = nil
    end

    rebuildPanel = function()
        if state.destroyed then return end
        if not (M and M.ui and type(M.ui.panel) == "function") then return end
        destroyPanel()

        local statusTag = state.lastOk == nil and "NONE" or (state.lastOk and "OK" or "ERROR")
        local watchTag = state.autoWatch and "ON" or "OFF"
        local varCount = countScratchVars(scratch, reservedKeys)

        local p = M.ui.panel({
            title = "Lua Console",
            x = 40,
            y = 40,
            width = 560,
            height = 460,
            hidden = not state.panelVisible,
            input = true,
            pause = false,
            z = 1100,
        })
        p:text(string.format("Auto-Watch: %s | Last: %s | Scratch vars: %d", watchTag, statusTag, varCount))
        p:text(truncateForPanel(state.lastOutput))
        p:button("Run eval.lua", function() runEvalFile() end)
        p:button("Clear output", function()
            state.lastOutput = ""
            state.lastOk = nil
            rebuildPanel()
        end)
        p:button("Toggle auto-watch", function()
            setAutoWatch(not state.autoWatch)
            toast("LuaConsole Auto-Watch: " .. (state.autoWatch and "ON" or "OFF"), 2)
        end)
        p:button("Dump game.state()", function() dumpGameState() end)
        p:button("Reset env", function()
            scratch.reset()
            state.lastOutput = "[LuaConsole] scratch environment reset\n"
            state.lastOk = true
            rebuildPanel()
        end)
        p:button("Close", function()
            state.panelVisible = false
            if state.panel and type(state.panel.hide) == "function" then
                pcall(state.panel.hide, state.panel)
            end
        end)
        state.panel = p
    end

    local function showPanel()
        if state.destroyed then return end
        state.panelVisible = true
        rebuildPanel()
        if state.panel and type(state.panel.show) == "function" then
            pcall(state.panel.show, state.panel)
        end
    end

    local function hidePanel()
        state.panelVisible = false
        if state.panel and type(state.panel.hide) == "function" then
            pcall(state.panel.hide, state.panel)
        end
    end

    local function togglePanel()
        if state.destroyed then return end
        if state.panelVisible then
            hidePanel()
        else
            showPanel()
        end
    end

    local function bindKeys()
        if state.runKeyHandle and type(state.runKeyHandle.unbind) == "function" then
            pcall(state.runKeyHandle.unbind, state.runKeyHandle)
        end
        if state.panelKeyHandle and type(state.panelKeyHandle.unbind) == "function" then
            pcall(state.panelKeyHandle.unbind, state.panelKeyHandle)
        end
        state.runKeyHandle = nil
        state.panelKeyHandle = nil

        if not (M and M.keys and type(M.keys.bind) == "function") then return end
        state.runKeyHandle = M.keys.bind("runKey", function()
            if not state.destroyed then runEvalFile() end
        end)
        state.panelKeyHandle = M.keys.bind("panelKey", function()
            if not state.destroyed then togglePanel() end
        end)
    end

    local function shutdown()
        if state.destroyed then return end
        state.destroyed = true
        state.panelVisible = false
        stopWatcher()
        if state.runKeyHandle and type(state.runKeyHandle.unbind) == "function" then
            pcall(state.runKeyHandle.unbind, state.runKeyHandle)
        end
        if state.panelKeyHandle and type(state.panelKeyHandle.unbind) == "function" then
            pcall(state.panelKeyHandle.unbind, state.panelKeyHandle)
        end
        state.runKeyHandle = nil
        state.panelKeyHandle = nil
        destroyPanel()
        if M and M.timer and type(M.timer.cancelAll) == "function" then
            pcall(M.timer.cancelAll)
        end
    end

    local function init()
        if M and M.config and type(M.config.get) == "function" then
            state.autoWatch = M.config.get("autoWatch") == true
            state.watchIntervalMs = tonumber(M.config.get("watchIntervalMs")) or 500
        end
        bindKeys()
        if state.autoWatch then
            startWatcher()
        end
        if M and type(M.onConfigChanged) == "function" then
            M.onConfigChanged(function(key, value)
                if state.destroyed then return end
                if key == "autoWatch" then
                    state.autoWatch = value == true
                    if state.autoWatch then startWatcher() else stopWatcher() end
                    if state.panelVisible then rebuildPanel() end
                elseif key == "watchIntervalMs" then
                    state.watchIntervalMs = tonumber(value) or 500
                    if state.autoWatch then startWatcher() end
                elseif key == "runKey" or key == "panelKey" then
                    bindKeys()
                end
            end)
        end
        if M and type(M.export) == "function" then
            pcall(M.export, {
                eval = evalCode,
                runFile = runEvalFile,
                dumpGameState = dumpGameState,
                reset = scratch.reset,
                togglePanel = togglePanel,
                showPanel = showPanel,
                hidePanel = hidePanel,
                setAutoWatch = setAutoWatch,
                shutdown = shutdown,
                prettyPrint = prettyPrint,
            })
        end
        logInfo("LuaConsole ready (dir=%s, autoWatch=%s)", modDir, tostring(state.autoWatch))
    end

    init()

    return {
        evalCode = evalCode,
        runEvalFile = runEvalFile,
        dumpGameState = dumpGameState,
        reset = scratch.reset,
        scratch = scratch,
        togglePanel = togglePanel,
        showPanel = showPanel,
        hidePanel = hidePanel,
        setAutoWatch = setAutoWatch,
        shutdown = shutdown,
        prettyPrint = prettyPrint,
        state = state,
    }
end

return createConsole(Mod, baseEnv)
