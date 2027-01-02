-- Additional whole-input candidates for Rime Ice full pinyin. The Latin
-- lexicon supplies case only. Chinese text always comes from the active prism.
local latin = {}
for name in ([[
  CPU GPU TPU FPGA RAM ROM SSD HDD USB HDMI VGA PCI PC BIOS CMOS ARM AMD Intel NVIDIA
  WiFi WLAN LAN WAN IP DNS TCP UDP HTTP HTTPS VPN SSH FTP URL CDN SSL TLS GPS NFC
  SIM LTE OLED LED LCD HDR VR AR XR TV DVD SD RGB DPI FPS GUI UI UX CAD PS
  PDF DOC DOCX PPT PPTX XLS XLSX JPG JPEG PNG GIF SVG TIFF ZIP RAR CSV TXT
  HTML CSS JSON XML YAML SQL API SDK IDE CLI JVM GCC CUDA PHP Java JavaScript TypeScript
  Python Swift Kotlin Rust Ruby Scala Lua Node React Vue Git GitHub GitLab Docker
  MySQL SQLite Redis Linux Ubuntu Windows Android iOS macOS iPadOS Chrome Safari Edge
  iPhone iPad Mac MacBook AirPods Watch Apple Xiaomi Huawei Samsung Sony Canon
  Word Excel Office PowerPoint Outlook Teams Google Bing Gmail Adobe Photoshop Figma
  Zoom Skype Discord Steam YouTube Twitter Instagram Facebook WhatsApp Telegram
  QQ VIP SVIP APP NBA CBA FIFA DNA RNA MRI CT BGM MV DJ KTV AI GPT ChatGPT
  OpenAI DeepSeek Claude Gemini LLM NLP OCR Siri Xcode VSCode Notion Markdown Obsidian
]]):gmatch("%a+") do latin[name:lower()] = name end

-- Accept only complete syllables when testing a spelling. The engine then
-- checks that the entire spelling matches the reading in its dictionary.
local syllables = {}
local missing = {}
for s in ([[
  a ai an ang ao e ei en eng er o ou
  ba bai ban bang bao bei ben beng bi bian biao bie bin bing bo bu
  pa pai pan pang pao pei pen peng pi pian piao pie pin ping po pou pu
  ma mai man mang mao me mei men meng mi mian miao mie min ming miu mo mou mu
  fa fan fang fei fen feng fo fou fu
  da dai dan dang dao de dei den deng di dia dian diao die ding diu dong dou du duan dui dun duo
  ta tai tan tang tao te teng ti tian tiao tie ting tong tou tu tuan tui tun tuo
  na nai nan nang nao ne nei nen neng ni nian niang niao nie nin ning niu nong nou nu nuan nuo nv nve
  la lai lan lang lao le lei leng li lia lian liang liao lie lin ling liu lo long lou lu luan lun luo lv lve
  ga gai gan gang gao ge gei gen geng gong gou gu gua guai guan guang gui gun guo
  ka kai kan kang kao ke ken keng kong kou ku kua kuai kuan kuang kui kun kuo
  ha hai han hang hao he hei hen heng hong hou hu hua huai huan huang hui hun huo
  ji jia jian jiang jiao jie jin jing jiong jiu ju juan jue jun
  qi qia qian qiang qiao qie qin qing qiong qiu qu quan que qun
  xi xia xian xiang xiao xie xin xing xiong xiu xu xuan xue xun
  zha zhai zhan zhang zhao zhe zhei zhen zheng zhi zhong zhou zhu zhua zhuai zhuan zhuang zhui zhun zhuo
  cha chai chan chang chao che chen cheng chi chong chou chu chua chuai chuan chuang chui chun chuo
  sha shai shan shang shao she shei shen sheng shi shou shu shua shuai shuan shuang shui shun shuo
  ran rang rao re ren reng ri rong rou ru ruan rui run ruo
  za zai zan zang zao ze zei zen zeng zi zong zou zu zuan zui zun zuo
  ca cai can cang cao ce cen ceng ci cong cou cu cuan cui cun cuo
  sa sai san sang sao se sen seng si song sou su suan sui sun suo
  ya yan yang yao ye yi yin ying yo yong you yu yuan yue yun
  wa wai wan wang wei wen weng wo wu
]]):gmatch("%a+") do
  syllables[s] = true
  -- Index one missing key once, instead of trying every letter at every
  -- position during typing. Preserve the order above for deterministic ties.
  for i=1,#s do
    local stem = s:sub(1,i-1)..s:sub(i+1)
    if #stem > 0 then
      missing[stem] = missing[stem] or {}
      table.insert(missing[stem], s)
    end
  end
end

-- 0: impossible, 1: requires a standalone vowel, 2: normal full pinyin.
local function spelling(code)
  local scores = {[0]=2}
  for i=1,#code do
    local prefix = scores[i-1]
    if prefix then
      for j=i,math.min(i+5,#code) do
        if syllables[code:sub(i,j)] then
          local score = i == j and 1 or prefix
          if j == #code and score == 2 then return 2 end
          scores[j] = math.max(score, scores[j] or 0)
        end
      end
    end
  end
  return scores[#code] or 0
end

local function query(translator, code)
  if not translator then return end
  local seg = Segment(0, #code)
  seg.tags = Set{"abc"}
  return translator:query(code, seg)
end

local function lookup(env, code, wordOnly)
  local tr = query(env.lookup, code)
  if not tr then return end
  local text, quality
  for c in tr:iter() do
    if c._end ~= #code or (wordOnly and c.type ~= "phrase") or
        c.comment:gsub(" ", "") ~= code then break end
    if not wordOnly then return c.text, c.quality, c.type end
    -- A repair can have two common words with the same pinyin. Reuse the
    -- same translation and never take a partial match as the alternative.
    if text then return text, quality, "phrase", c.text end
    text, quality = c.text, c.quality
  end
  return text, quality
end

local function englishWord(env, code)
  local tr = query(env.english, code)
  if tr then
    for c in tr:iter() do
      if c._end == #code and c.text:lower() == code then return c.text end
      return
    end
  end
end

-- Prefer longer names (MacBook before Mac). Outside the case list, only
-- accept a complete dictionary hit with explicit capitalization. Do not
-- promote completions or infer brand names from ordinary English words.
local function mixed(env, code, fallback)
  local budget, segments = 8, {}
  local function usable(part)
    if segments[part] == nil then segments[part] = spelling(part) > 0 end
    return segments[part]
  end
  local minimum = fallback and 3 or 2
  for len = math.min(12, #code-2), minimum, -1 do
    for i = 1, #code-len+1 do
      local part = code:sub(i,i+len-1)
      local name = latin[part]
      if name or fallback then
        local left, right = code:sub(1,i-1), code:sub(i+len)
        if usable(left) and usable(right) then
          if fallback then
            if budget == 0 then return end
            budget = budget-1
            name = englishWord(env, part)
          end
          if name and name:find("%u") then
            local a = left == "" and "" or lookup(env, left)
            local b = right == "" and "" or lookup(env, right)
            if a and b then return a .. name .. b end
          end
        end
      end
    end
  end
end

local neighbors = {}
for row in ("qwertyuiop asdfghjkl zxcvbnm"):gmatch("%a+") do
  for i=1,#row do
    neighbors[row:sub(i,i)] = row:sub(math.max(i-1,1),i-1) .. row:sub(i+1,i+1)
  end
end

-- Long fragments usually have fewer possible repairs than a bare initial.
-- Enumerate from longest to shortest, checking the untouched parts only once.
local function omissions(code, visit)
  local cache = {[""]=true}
  local function complete(part)
    if cache[part] == nil then cache[part] = spelling(part) > 0 end
    return cache[part]
  end
  for width=math.min(5,#code),1,-1 do
    for i=1,#code-width+1 do
      local options = missing[code:sub(i,i+width-1)]
      if options then
        local left, right = code:sub(1,i-1), code:sub(i+width)
        if complete(left) and complete(right) then
          for _,syllable in ipairs(options) do
            if not visit(left..syllable..right) then return end
          end
        end
      end
    end
  end
end

local function bestOmissions(code, original, probe)
  local top, second, topWeight, secondWeight = nil, nil, 0, 0
  omissions(code, function(variant)
    local text, weight, exhausted = probe(variant)
    if text and text ~= original and text ~= top then
      -- ScriptTranslator's exact match includes the matched length divided
      -- by the actual input length. Remove the extra key's advantage when
      -- comparing with same-length edits. Keep index order for near ties.
      local frequency = math.max(1e-9, weight - #variant / #code)
      if frequency > topWeight * 1.002 then
        second, secondWeight = top, topWeight
        top, topWeight = text, frequency
      elseif frequency > secondWeight then
        second, secondWeight = text, frequency
      end
    end
    return not exhausted
  end)
  return top, topWeight, second
end

-- When the original already matches a word, leave z/zh, c/ch, s/sh and
-- nasal-final pairs to the scheme's optional fuzzy rules. Block the whole
-- spelling so a different syllable split cannot reintroduce the same pair.
local function excludeFuzzyPairs(code, seen)
  for i in code:gmatch("[zcs]()") do
    seen[code:sub(1,i-1).."h"..code:sub(i)] = true
  end
  for i in code:gmatch("[aei]n()") do
    seen[code:sub(1,i-1).."g"..code:sub(i)] = true
  end
end

local function correction(env, code, valid, mixedText)
  if syllables[code] then return end
  local original, rawWeight, kind
  if valid > 0 then original, rawWeight, kind = lookup(env, code) end
  local exact = kind == "phrase"
  -- Frequent native words need no additional probes. Less frequent
  -- dictionary hits still outrank suggestions for missing letters.
  if exact and rawWeight > 1.002 then return end
  local seen = {[code]=true}
  if exact then excludeFuzzyPairs(code, seen) end
  local alternatives = {}
  local remaining = 12
  local function probe(variant)
    if remaining == 0 or seen[variant] then return nil, nil, remaining == 0 end
    seen[variant] = true
    remaining = remaining - 1
    local text, weight, _, other = lookup(env, variant, true)
    if text and utf8.len(text) < 2 then text = nil end
    if text and other and other ~= text and other ~= original and utf8.len(other) >= 2 then
      alternatives[text] = other
    end
    return text, weight, remaining == 0
  end

  local pronoun = original and ("我你他她它您咱谁"):find(original:match(utf8.charpattern), 1, true)
  local protected = valid == 2 and original and (utf8.len(original) >= 4 or pronoun)
  local best, score, repeated = nil, 0, false
  local function try(variant, preference)
    if remaining == 0 or spelling(variant) < (valid == 2 and 2 or 1) then return end
    local text, weight = probe(variant)
    if text and weight*preference > score then
      repeated = preference > 1
      best, score = text, weight*preference
    end
  end
  -- A swap can still spell legal syllables (hu na jing vs huan jing).
  -- Avoid treating ordinary sentence boundaries as keyboard mistakes.
  local particle = original and ("呢吗吧呀了"):find(original:match(utf8.charpattern.."$"), 1, true)
  local checkSwap = valid < 2 or (not protected and not mixedText and not particle)
  if not exact and (not mixedText or code:find("(.)%1")) then
    for i=1,#code-1 do
      local a,b = code:sub(i,i), code:sub(i+1,i+1)
      if a == b then
        if valid < 2 or a:find("[aeiou]") then try(code:sub(1,i)..code:sub(i+2), 1.1) end
      elseif checkSwap then
        try(code:sub(1,i-1)..b..a..code:sub(i+2), 1)
      end
    end
    if not best and valid == 0 then
      for i=1,#code do
        for key in neighbors[code:sub(i,i)]:gmatch(".") do
          try(code:sub(1,i-1)..key..code:sub(i+1), 1)
        end
      end
    end
  end
  -- Rime Ice uses 2.2 for ordinary exact matches and 99 for shortcuts.
  if repeated then return best, 2.1, alternatives[best] end
  if mixedText then return end

  -- For legal syllables allow up to two extra swap probes, so a swap
  -- need not crowd out a missing key. At most 14 lookups in total.
  if valid == 2 and checkSwap then remaining = math.min(12, remaining + 2) end
  local top, topWeight, second = bestOmissions(code, original, probe)
  if best and valid == 2 and score <= 1.0001 then
    if top and topWeight > 0.0001 then return top, 2.1, best end
    return best, -0.1, top or alternatives[best]
  end
  if best then
    -- Only displace a swap/neighbor hit for a much stronger dictionary word.
    if top and top ~= best and topWeight > math.max(0.0002, (score - 1) * 3) then
      return top, 2.1, best
    end
    return best, 2.1, (top ~= best and top or second) or alternatives[best]
  end
  if not top then return end
  -- Do not fill the first page of native words and ordinary dialogue
  -- with low-frequency insertions (e.g. 车票 -> 车皮薄).
  if topWeight <= 0.0001 and (exact or (valid == 2 and (pronoun or particle))) then return end
  if exact then return top, 1.15, second end
  -- Keep weak repairs behind valid native sentences, including 他要去.
  if protected or (valid == 2 and topWeight <= 0.0001) then return top, -0.1 end
  return top, 2.1, second or alternatives[top]
end

local M = {}
function M.init(env)
  env.english = Component.Translator(env.engine, "melt_eng", "table_translator@melt_eng")
  env.lookup = Component.Translator(env.engine, "qingtype_lookup", "script_translator@qingtype_lookup")
end

function M.func(code, seg, env)
  if #code < 4 or #code > 24 or seg.start ~= 0 or seg._end ~= #code or not seg:has_tag("abc")
      or code ~= env.engine.context.input or code:find("[^a-z]") or latin[code] then return end
  local valid = spelling(code)
  local text = mixed(env, code, false)
  local english = (#code <= 14 or (not text and valid == 0)) and englishWord(env, code)
  if #code <= 14 and not english then
    local fixed, quality, alternative = correction(env, code, valid, text)
    if fixed then
      local c = Candidate("qingtype_correction", 0, seg._end, fixed, "纠错")
      c.quality = quality
      yield(c)
      if alternative then
        local other = Candidate("qingtype_correction", 0, seg._end, alternative, "纠错")
        other.quality = math.min(quality, 0.8)
        yield(other)
      end
      if not text then return end
    end
  end
  if not text and valid == 0 and #code >= 5 and not english then
    text = mixed(env, code, true)
  end
  if text then
    local c = Candidate("qingtype_mixed", 0, seg._end, text, "")
    -- Retain native phrases such as USB接口 and unambiguous Chinese sentences.
    c.quality = valid == 2 and -0.1 or 0.95
    yield(c)
  end
end

-- The model supplies one sentence. Compare it with a word-frequency path
-- over its exact syllables, using the same read-only dictionary as spelling.
M.sentence = {}
function M.sentence.init(env)
  local config = env.engine.schema.config
  if (config:get_string("grammar/language") or "") ~= "" and
      config:get_bool("qingtype_lookup/enable_user_dict") == false then
    env.lookup = Component.Translator(env.engine, "qingtype_lookup", "script_translator@qingtype_lookup")
  end
end

function M.sentence.tags_match(seg, env)
  if not env.lookup or seg.start ~= 0 or not seg:has_tag("abc") then return false end
  local ctx = env.engine.context
  local code = ctx.input
  return #code >= 15 and #code <= 96 and seg._end == #code and ctx.caret_pos == #code
      and not code:find("[^a-z]") and not ctx:get_option("traditionalization")
      and not ctx:get_option("search_single_char")
end

-- A higher total score elsewhere in the sentence must not be enough
-- to replace a word. Check the dictionary evidence at each changed Hanzi.
local function checkedSentence(first, entries, path, n)
  local words, original = {}, {}
  for _, entry in ipairs(entries) do
    local word = {length=utf8.len(entry.text), weight=entry.weight}
    for _=1,word.length do original[#original+1] = word end
  end
  if #original ~= n then return end
  local chars = {utf8.codepoint(first.text, 1, -1)}
  local start, index = nil, 1
  local particles = "吗吧呢啊"
  while index <= n do
    local word = path[index]
    words[#words+1] = word.text
    for _, char in utf8.codes(word.text) do
      local old = chars[index]
      if char < 0x3400 or char > 0x9fff or old < 0x3400 or old > 0x9fff then return end
      if char ~= old then
        start = start or index
        if index - start >= 4 then return end
        if index == n and particles:find(utf8.char(old), 1, true) then return end
        -- Prefer more context or a fourfold advantage at equal length.
        -- A separate final particle can complete a longer replacement.
        if not (index == n and start < n and particles:find(utf8.char(char), 1, true)) then
          local previous = original[index]
          if word.length < previous.length or
              (word.length == previous.length and word.weight < previous.weight + math.log(4)) then return end
        end
      end
      index = index + 1
    end
  end
  if start then return table.concat(words) end
end

local function alternative(first, env)
  local units = {}
  for part in first.preedit:gmatch("%S+") do
    if not syllables[part] then return end
    units[#units+1] = part
  end
  local n = #units
  if n < 7 or n > 24 or utf8.len(first.text) ~= n or
      table.concat(units) ~= env.engine.context.input then return end

  -- A fixed cost per word keeps a run of common single characters from
  -- beating a phrase. Compare both paths on the same scale.
  local sentence = first:to_sentence()
  if not sentence then return end
  local cost = 12
  local entries, base = sentence.entrys, 0
  for _, entry in ipairs(entries) do
    base = base + entry.weight - cost
  end
  local score, path = {[n+1]=0}, {}
  for i=n,1,-1 do
    -- One bounded prefix lookup per position. Apostrophes prevent a
    -- spelling from swallowing the first letter of the next syllable.
    local last = math.min(n, i+4)
    local tr = query(env.lookup, table.concat(units, "'", i, last))
    if tr then
      local count = 0
      for word in tr:iter() do
        count = count + 1
        if word.type == "phrase" then
          local nextPos = i + utf8.len(word.text)
          if nextPos > i and nextPos <= last+1 and score[nextPos] and
              word.comment == table.concat(units, " ", i, nextPos-1) then
            local weight = word:to_phrase().weight
            local value = score[nextPos] + weight - cost
            if not score[i] or value > score[i] then
              score[i] = value
              path[i] = {text=word.text, weight=weight, length=nextPos-i}
            end
            if nextPos == i+1 then break end
          end
        end
        if count >= 14 then break end
      end
    end
  end
  if not score[1] or score[1] <= base then return end
  local text = checkedSentence(first, entries, path, n)
  if text then return Candidate("qingtype_sentence", 0, first._end, text, "备选整句") end
end

function M.sentence.func(input, env)
  local position, first = 0, nil
  for c in input:iter() do
    position = position + 1
    if position == 1 and c.type == "sentence" and c.start == 0 and c._end == #env.engine.context.input then
      first = c
    elseif position == 2 and first and c._end < first._end then
      -- Leave any existing full-input alternatives ahead of partial words.
      -- A failed optional lookup must never interrupt the native menu.
      local ok, other = pcall(alternative, first, env)
      if ok and other then yield(other) end
    end
    yield(c)
  end
end

return M
