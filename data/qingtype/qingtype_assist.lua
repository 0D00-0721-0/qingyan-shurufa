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
  for c in tr:iter() do
    if c._end ~= #code or (wordOnly and c.type ~= "phrase") then return end
    if c.comment:gsub(" ", "") == code then return c.text, c.quality end
    return
  end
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

local function correction(env, code, valid)
  local seen = {[code]=true}
  local count, best, score, repeated = 0, nil, 0, false
  local function try(variant, preference)
    if count >= 12 or seen[variant] or spelling(variant) == 0 then return end
    seen[variant] = true
    count = count+1
    local text, weight = lookup(env, variant, true)
    if text and utf8.len(text) >= 2 and weight*preference > score then
      repeated = preference > 1
      best, score = text, weight*preference
    end
  end
  for i=1,#code-1 do
    local a,b = code:sub(i,i), code:sub(i+1,i+1)
    if a == b then
      try(code:sub(1,i)..code:sub(i+2), 1.1)
    else
      try(code:sub(1,i-1)..b..a..code:sub(i+2), 1)
    end
  end
  if best or valid then return best, repeated end
  for i=1,#code do
    for key in neighbors[code:sub(i,i)]:gmatch(".") do
      if count >= 12 then return best end
      try(code:sub(1,i-1)..key..code:sub(i+1), 1)
    end
  end
  if best or #code > 9 then return best end
  for i=1,#code do
    local left = code:sub(1,i-1)
    if spelling(left) > 0 then
      for j=i,math.min(i+4,#code) do
        local options = missing[code:sub(i,j)]
        if options and spelling(code:sub(j+1)) > 0 then
          for _,syllable in ipairs(options) do
            if count >= 12 then return best end
            try(left..syllable..code:sub(j+1), 1)
          end
        end
      end
    end
  end
  return best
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
  local doubleVowel = code:find("([aeiou])%1")
  -- Avoid overriding full pinyin. A doubled vowel may still parse (e.g.
  -- kaao splits into ka ao), but a native dictionary match takes priority.
  if #code <= 14 and (not text or code:find("(.)%1")) and
      (valid < 2 or doubleVowel) and (valid == 0 or not lookup(env, code, true)) then
    local fixed, repeated = correction(env, code, valid > 0)
    if fixed and (repeated or (valid < 2 and not text)) and not englishWord(env, code) then
      local c = Candidate("qingtype_correction", 0, seg._end, fixed, "纠错")
      -- Rime Ice assigns 2.2 to ordinary exact phrases and 99 to shortcuts.
      c.quality = 2.1
      yield(c)
      if not text then return end
    end
  end
  if not text and valid == 0 and #code >= 5 and not englishWord(env, code) then
    text = mixed(env, code, true)
  end
  if text then
    local c = Candidate("qingtype_mixed", 0, seg._end, text, "")
    -- Retain native phrases such as USB接口 and unambiguous Chinese sentences.
    c.quality = valid == 2 and -0.1 or 0.95
    yield(c)
  end
end
return M
