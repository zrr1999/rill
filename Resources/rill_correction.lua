-- Use Wanxiang's spelling table only to look up candidates.
-- The composition, caret, English lookup and raw commits all keep the typed code.
local correction = {}
local rev_trie, longest = {}, 0
local byte, sub, find, max = string.byte, string.sub, string.find, math.max
local file = io.open(rime_api.get_user_data_dir() .. "/lua/data/typo_pinyin.txt", "r")
if file then
    for line in file:lines() do
        local spelling, typo = line:match("^([a-z]+)\t([a-z]+)%s*$")
        if spelling and #spelling <= 16 and #typo <= 16 and spelling ~= typo then
            local node = rev_trie
            for i = #typo, 1, -1 do
                local b = byte(typo, i)
                local child = node[b]
                if not child then
                    child = {}
                    node[b] = child
                end
                node = child
            end
            node[0] = spelling
            longest = max(longest, #typo)
        end
    end
    file:close()
end

-- Match on the original letters only. Replaying the whole segment makes edits
-- deterministic and prevents a replacement from triggering another rule.
local function alternative(input)
    local parts, start = nil, 1
    local len = #input
    for last = 1, len do
        local node = rev_trie
        local limit = max(start, last - longest + 1)
        for first = last, limit, -1 do
            node = node[byte(input, first)]
            if not node then break end
            local spelling = node[0]
            if spelling then
                if not parts then parts = {} end
                if first > start then
                    parts[#parts + 1] = sub(input, start, first - 1)
                end
                parts[#parts + 1] = spelling
                start = last + 1
                break
            end
        end
    end
    if start > 1 then
        if start <= len then
            parts[#parts + 1] = sub(input, start)
        end
        return table.concat(parts)
    end
end

local function hasTranslator(config, name)
    local translators = config:get_list("engine/translators")
    for index = 0, translators.size - 1 do
        local item = translators:get_value_at(index)
        if item and item.value == name then return true end
    end
    return false
end

function correction.init(env)
    local config = env.engine.schema.config
    local dictionary = config:get_string("translator/dictionary")
    if longest == 0 or not dictionary or not hasTranslator(config, "script_translator") then return end

    -- A second learning translator would also observe ordinary commits.
    config:set_string("rill_correction/dictionary", dictionary)
    local prism = config:get_string("translator/prism")
    if prism then config:set_string("rill_correction/prism", prism) end
    env.quality = config:get_double("translator/initial_quality") or 0
    config:set_double("rill_correction/initial_quality", env.quality)
    config:set_bool("rill_correction/enable_user_dict", false)
    config:set_bool("rill_correction/enable_completion", false)
    config:set_bool("rill_correction/enable_sentence", false)
    config:set_bool("rill_correction/strict_spelling", true)
    env.lookup = Component.Translator(env.engine, "rill_correction", "script_translator")
    if hasTranslator(config, "table_translator@wanxiang_en") and config:get_bool("wanxiang_en/enable_user_dict") == false then
        env.english = Component.Translator(env.engine, "wanxiang_en", "table_translator")
    end
end

local function firstMatch(translator, input, segment, exactText)
    local matches = translator:query(input, segment)
    if not matches then return end
    -- English aliases can precede the literal word. Limit the scan to six
    -- entries and stop as soon as the dictionary reaches prefix completions.
    local remaining = 6
    for word in matches:iter() do
        if word._end ~= segment.start + #input or word.type == "completion" then break end
        if not exactText or word.text == exactText then return word end
        remaining = remaining - 1
        if remaining == 0 then break end
    end
end

function correction.func(input, segment, env)
    if not env.lookup or not segment:has_tag("abc") or not env.engine.context:get_option("corrector")
        or #input > 64 or #input == 0 or find(input, "[^a-z]") then return end
    local spelling = alternative(input)
    if not spelling then return end

    -- Give an exact word priority over abbreviated pinyin, never a prefix completion.
    local english = env.english and firstMatch(env.english, input, segment, input)
    if english then
        english.quality = env.quality + 2
        yield(english)
        return
    end
    local word = firstMatch(env.lookup, spelling, segment)
    if not word or word.type ~= "phrase" then return end
    -- A correction can change length. Always commit the original segment's range.
    local candidate = Candidate("rill_correction", segment.start, segment._end, word.text, "")
    candidate.preedit = input
    candidate.quality = word.quality
    yield(candidate)
end

return correction
