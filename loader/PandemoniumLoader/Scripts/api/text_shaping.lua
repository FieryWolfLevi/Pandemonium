-- Pure-Lua text shaping & normalization helpers for Ukrainian (uk) and Arabic (ar).
-- No engine globals are touched here, so the module is unit-testable on its own.
local M = {}

local RTL_BASES = {
    ar = true, he = true, iw = true, fa = true, ur = true,
    yi = true, ps = true, sd = true, ug = true,
}

function M.isRtlLanguage(code)
    if type(code) ~= "string" or code == "" then return false end
    local base = code:gsub("_", "-"):lower():match("^(%a+)")
    return base ~= nil and RTL_BASES[base] == true
end

function M.hasArabic(str)
    if type(str) ~= "string" then return false end
    for _, cp in utf8.codes(str) do
        if (cp >= 0x0600 and cp <= 0x06FF)
            or (cp >= 0x0750 and cp <= 0x077F)
            or (cp >= 0x08A0 and cp <= 0x08FF)
            or (cp >= 0xFB50 and cp <= 0xFDFF)
            or (cp >= 0xFE70 and cp <= 0xFEFF) then
            return true
        end
    end
    return false
end

function M.hasCyrillic(str)
    if type(str) ~= "string" then return false end
    for _, cp in utf8.codes(str) do
        if (cp >= 0x0400 and cp <= 0x04FF) or (cp >= 0x0500 and cp <= 0x052F) then
            return true
        end
    end
    return false
end

-- Ukrainian NFC normalization for common decomposed Cyrillic sequences.
local UK_DECOMPOSED = {
    [0x0406] = { [0x0308] = 0x0407 }, -- І + ¨ -> Ї
    [0x0456] = { [0x0308] = 0x0457 }, -- і + ¨ -> ї
    [0x0418] = { [0x0306] = 0x0419 }, -- И + ˘ -> Й
    [0x0438] = { [0x0306] = 0x0439 }, -- и + ˘ -> й
}

function M.normalizeUkrainian(str)
    if type(str) ~= "string" or str == "" then return str end
    local cps = {}
    for _, cp in utf8.codes(str) do
        cps[#cps + 1] = cp
    end
    local out = {}
    local i = 1
    while i <= #cps do
        local cur = cps[i]
        local nxt = cps[i + 1]
        local combined = nxt and UK_DECOMPOSED[cur] and UK_DECOMPOSED[cur][nxt]
        if combined then
            out[#out + 1] = utf8.char(combined)
            i = i + 2
        else
            out[#out + 1] = utf8.char(cur)
            i = i + 1
        end
    end
    return table.concat(out)
end

-- Arabic Presentation Forms-B table: { isolated, final, initial, medial }
-- nil for initial/medial means right-joining only (does not connect to following letter).
local FORMS = {
    [0x0621] = { 0xFE80, nil,    nil,    nil },    -- HAMZA
    [0x0622] = { 0xFE81, 0xFE82, nil,    nil },    -- ALEF WITH MADDA ABOVE
    [0x0623] = { 0xFE83, 0xFE84, nil,    nil },    -- ALEF WITH HAMZA ABOVE
    [0x0624] = { 0xFE85, 0xFE86, nil,    nil },    -- WAW WITH HAMZA ABOVE
    [0x0625] = { 0xFE87, 0xFE88, nil,    nil },    -- ALEF WITH HAMZA BELOW
    [0x0626] = { 0xFE89, 0xFE8A, 0xFE8B, 0xFE8C }, -- YEH WITH HAMZA ABOVE
    [0x0627] = { 0xFE8D, 0xFE8E, nil,    nil },    -- ALEF
    [0x0628] = { 0xFE8F, 0xFE90, 0xFE91, 0xFE92 }, -- BEH
    [0x0629] = { 0xFE93, 0xFE94, nil,    nil },    -- TEH MARBUTA
    [0x062A] = { 0xFE95, 0xFE96, 0xFE97, 0xFE98 }, -- TEH
    [0x062B] = { 0xFE99, 0xFE9A, 0xFE9B, 0xFE9C }, -- THEH
    [0x062C] = { 0xFE9D, 0xFE9E, 0xFE9F, 0xFEA0 }, -- JEEM
    [0x062D] = { 0xFEA1, 0xFEA2, 0xFEA3, 0xFEA4 }, -- HAH
    [0x062E] = { 0xFEA5, 0xFEA6, 0xFEA7, 0xFEA8 }, -- KHAH
    [0x062F] = { 0xFEA9, 0xFEAA, nil,    nil },    -- DAL
    [0x0630] = { 0xFEAB, 0xFEAC, nil,    nil },    -- THAL
    [0x0631] = { 0xFEAD, 0xFEAE, nil,    nil },    -- REH
    [0x0632] = { 0xFEAF, 0xFEB0, nil,    nil },    -- ZAIN
    [0x0633] = { 0xFEB1, 0xFEB2, 0xFEB3, 0xFEB4 }, -- SEEN
    [0x0634] = { 0xFEB5, 0xFEB6, 0xFEB7, 0xFEB8 }, -- SHEEN
    [0x0635] = { 0xFEB9, 0xFEBA, 0xFEBB, 0xFEBC }, -- SAD
    [0x0636] = { 0xFEBD, 0xFEBE, 0xFEBF, 0xFEC0 }, -- DAD
    [0x0637] = { 0xFEC1, 0xFEC2, 0xFEC3, 0xFEC4 }, -- TAH
    [0x0638] = { 0xFEC5, 0xFEC6, 0xFEC7, 0xFEC8 }, -- ZAH
    [0x0639] = { 0xFEC9, 0xFECA, 0xFECB, 0xFECC }, -- AIN
    [0x063A] = { 0xFECD, 0xFECE, 0xFECF, 0xFED0 }, -- GHAIN
    [0x0640] = { 0x0640, 0x0640, 0x0640, 0x0640 }, -- TATWEEL
    [0x0641] = { 0xFED1, 0xFED2, 0xFED3, 0xFED4 }, -- FEH
    [0x0642] = { 0xFED5, 0xFED6, 0xFED7, 0xFED8 }, -- QAF
    [0x0643] = { 0xFED9, 0xFEDA, 0xFEDB, 0xFEDC }, -- KAF
    [0x0644] = { 0xFEDD, 0xFEDE, 0xFEDF, 0xFEE0 }, -- LAM
    [0x0645] = { 0xFEE1, 0xFEE2, 0xFEE3, 0xFEE4 }, -- MEEM
    [0x0646] = { 0xFEE5, 0xFEE6, 0xFEE7, 0xFEE8 }, -- NOON
    [0x0647] = { 0xFEE9, 0xFEEA, 0xFEEB, 0xFEEC }, -- HEH
    [0x0648] = { 0xFEED, 0xFEEE, nil,    nil },    -- WAW
    [0x0649] = { 0xFEEF, 0xFEF0, nil,    nil },    -- ALEF MAKSURA
    [0x064A] = { 0xFEF1, 0xFEF2, 0xFEF3, 0xFEF4 }, -- YEH
}

-- Lam + Alef ligatures: { isolated, final }
local LAM_ALEF = {
    [0x0622] = { 0xFEF5, 0xFEF6 }, -- LAM + ALEF MADDA
    [0x0623] = { 0xFEF7, 0xFEF8 }, -- LAM + ALEF HAMZA ABOVE
    [0x0625] = { 0xFEF9, 0xFEFA }, -- LAM + ALEF HAMZA BELOW
    [0x0627] = { 0xFEFB, 0xFEFC }, -- LAM + ALEF
}

local function isTransparent(cp)
    return (cp >= 0x064B and cp <= 0x065F)
        or cp == 0x0670
        or (cp >= 0x06D6 and cp <= 0x06ED)
end

local function joinsLeft(cp)
    local f = FORMS[cp]
    return f ~= nil and f[3] ~= nil
end

local function joinsRight(cp)
    local f = FORMS[cp]
    return f ~= nil and f[2] ~= nil
end

-- Contextual joining only (preserves logical order).
function M.shapeArabicLogical(str)
    if type(str) ~= "string" or str == "" then return str end
    local cps = {}
    for _, cp in utf8.codes(str) do
        cps[#cps + 1] = cp
    end

    -- First pass: collapse Lam + Alef (skipping transparent marks between them? No, keep marks after).
    local merged = {}
    local i = 1
    while i <= #cps do
        local cur = cps[i]
        if cur == 0x0644 and i < #cps then
            local nxt = cps[i + 1]
            if LAM_ALEF[nxt] then
                merged[#merged + 1] = { lamAlef = nxt }
                i = i + 2
            else
                merged[#merged + 1] = { cp = cur }
                i = i + 1
            end
        else
            merged[#merged + 1] = { cp = cur }
            i = i + 1
        end
    end

    local function prevBase(idx)
        for j = idx - 1, 1, -1 do
            local item = merged[j]
            if item.lamAlef then return nil end -- Lam-Alef does not join left
            if not isTransparent(item.cp) then return item.cp end
        end
        return nil
    end

    local function nextBase(idx)
        for j = idx + 1, #merged do
            local item = merged[j]
            if item.lamAlef then return 0x0644 end -- starts with Lam, which joins right
            if not isTransparent(item.cp) then return item.cp end
        end
        return nil
    end

    local out = {}
    for idx, item in ipairs(merged) do
        if item.lamAlef then
            local prev = prevBase(idx)
            local connPrev = prev ~= nil and joinsLeft(prev)
            local lig = LAM_ALEF[item.lamAlef]
            out[#out + 1] = utf8.char(connPrev and lig[2] or lig[1])
        else
            local cp = item.cp
            local f = FORMS[cp]
            if not f then
                out[#out + 1] = utf8.char(cp)
            else
                local prev = prevBase(idx)
                local nxt = nextBase(idx)
                local connPrev = prev ~= nil and joinsLeft(prev) and joinsRight(cp)
                local connNext = nxt ~= nil and joinsLeft(cp) and joinsRight(nxt)
                local shaped
                if connPrev and connNext and f[4] then
                    shaped = f[4]
                elseif connPrev and f[2] then
                    shaped = f[2]
                elseif connNext and f[3] then
                    shaped = f[3]
                else
                    shaped = f[1]
                end
                out[#out + 1] = utf8.char(shaped)
            end
        end
    end
    return table.concat(out)
end

local MIRROR = {
    ["("] = ")", [")"] = "(",
    ["["] = "]", ["]"] = "[",
    ["<"] = ">", [">"] = "<",
}

local function isArabicCp(cp)
    return (cp >= 0x0600 and cp <= 0x06FF)
        or (cp >= 0x0750 and cp <= 0x077F)
        or (cp >= 0x08A0 and cp <= 0x08FF)
        or (cp >= 0xFB50 and cp <= 0xFDFF)
        or (cp >= 0xFE70 and cp <= 0xFEFF)
end

local function isNeutralCp(cp)
    return cp == 0x20 or cp == 0x09
        or (cp >= 0x21 and cp <= 0x2F)
        or (cp >= 0x3A and cp <= 0x40)
        or (cp >= 0x5B and cp <= 0x60)
        or (cp >= 0x7B and cp <= 0x7E)
        or cp == 0x060C or cp == 0x061B or cp == 0x061F -- Arabic comma, semicolon, question mark
end

-- Simple BiDi visual-order pass for RTL lines: preserves LTR runs (Latin, digits, {tokens})
-- while reversing RTL character/word order.
function M.reorderRtlVisual(str)
    if type(str) ~= "string" or str == "" then return str end
    -- Tokenize into atomic pieces so {name} / {{name}} / %s / LTR runs stay intact.
    local tokens = {}
    local i = 1
    local n = #str
    while i <= n do
        local s, e = str:find("^%b{}", i)
        if s then
            tokens[#tokens + 1] = { kind = "ltr", text = str:sub(s, e) }
            i = e + 1
        else
            local cp = utf8.codepoint(str, i)
            local ch = utf8.char(cp)
            local nextPos = i + #ch
            if isArabicCp(cp) then
                tokens[#tokens + 1] = { kind = "rtl", text = ch }
            elseif isNeutralCp(cp) then
                tokens[#tokens + 1] = { kind = "neutral", text = MIRROR[ch] or ch }
            else
                -- Accumulate contiguous LTR characters (Latin, digits, etc.)
                local buf = { ch }
                while nextPos <= n do
                    if str:sub(nextPos, nextPos) == "{" then break end
                    local ncp = utf8.codepoint(str, nextPos)
                    if isArabicCp(ncp) or isNeutralCp(ncp) then break end
                    local nch = utf8.char(ncp)
                    buf[#buf + 1] = nch
                    nextPos = nextPos + #nch
                end
                tokens[#tokens + 1] = { kind = "ltr", text = table.concat(buf) }
            end
            i = nextPos
        end
    end

    -- Reverse whole token list, then un-reverse any contiguous LTR+neutral-between-LTR?
    -- Actually, each LTR token is already a contiguous run; only adjacent LTR tokens separated by spaces
    -- would need grouping, so group contiguous LTR tokens separated by single spaces first.
    local grouped = {}
    local idx = 1
    while idx <= #tokens do
        if tokens[idx].kind == "ltr" then
            local parts = { tokens[idx].text }
            local j = idx + 1
            while j + 1 <= #tokens and tokens[j].kind == "neutral" and tokens[j + 1].kind == "ltr" do
                parts[#parts + 1] = tokens[j].text
                parts[#parts + 1] = tokens[j + 1].text
                j = j + 2
            end
            grouped[#grouped + 1] = table.concat(parts)
            idx = j
        else
            grouped[#grouped + 1] = tokens[idx].text
            idx = idx + 1
        end
    end

    local out = {}
    for k = #grouped, 1, -1 do
        out[#out + 1] = grouped[k]
    end
    return table.concat(out)
end

function M.shapeArabic(str, opts)
    if type(str) ~= "string" or str == "" then return str end
    local shaped = M.shapeArabicLogical(str)
    if type(opts) == "table" and opts.visual == false then
        return shaped
    end
    return M.reorderRtlVisual(shaped)
end

function M.shape(str, lang, opts)
    if type(str) ~= "string" or str == "" then return str end
    local code = type(lang) == "string" and lang:gsub("_", "-"):lower() or ""
    if M.isRtlLanguage(code) or (code == "" and M.hasArabic(str)) then
        return M.shapeArabic(str, opts)
    end
    if code == "uk" or code:match("^uk%-") or (code == "" and M.hasCyrillic(str)) then
        return M.normalizeUkrainian(str)
    end
    return str
end

return M
