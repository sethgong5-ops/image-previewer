-- Reading one file's text for the names it takes from elsewhere and where it
-- uses them. Pure text work: no buffers, no index, no language server.
-- index.lua runs it over the files of a project, refs.lua over the buffer on
-- screen, so both see a file the same way.
local M = {}

local IDENT = "[%a_$][%w_$]*"

-- ---------------------------------------------------------------------------
-- reading a text: which names come from elsewhere
-- ---------------------------------------------------------------------------

---@class image_preview.Parsed
---@field imports table<string, { name: string, from: string, cjs: boolean|nil }>  local name → what is imported ("*" = the whole module, "default")
---@field taken table<string, { base: string, segs: string[], key_pos: integer }>  names taken out of an object: const { hero } = IMG
---@field spans { [1]: integer, [2]: integer }[]   import and destructuring statements, as byte ranges: nothing is drawn for them

local function each_named(inner, fn)
  for part in (inner .. ","):gmatch("(.-),") do
    part = vim.trim(part)
    if part ~= "" and not part:match("^type%s") then
      local name, alias = part:match("^(" .. IDENT .. ")%s+as%s+(" .. IDENT .. ")$")
      name = name or part:match("^(" .. IDENT .. ")$")
      if name then
        fn(name, alias or name)
      end
    end
  end
end

---@param text string
---@return image_preview.Parsed
function M.parse(text)
  local imports, taken, spans = {}, {}, {}

  -- `import` is searched for as plain text and the statement matched from
  -- there: much faster on big files than one pattern over the whole text
  local from_pos = 1
  while true do
    local s = text:find("import", from_pos, true)
    if not s then
      break
    end
    from_pos = s + 6
    if not (s > 1 and text:sub(s - 1, s - 1):match("[%w_$.]")) then
      local _, e, clause, from = text:find("^import%s+([%w_$%s,{}*]-)%s*from%s*[\"']([^\"'\n]+)[\"']", s)
      if e then
        from_pos = e + 1
        spans[#spans + 1] = { s, e }
        if not clause:match("^type[%s{]") then
          local inner = clause:match("{(.-)}")
          if inner then
            each_named(inner, function(name, alias)
              imports[alias] = { name = name, from = from }
            end)
            clause = clause:gsub("{.-}", "")
          end
          local ns = clause:match("%*%s*as%s+(" .. IDENT .. ")")
          if ns then
            imports[ns] = { name = "*", from = from }
            clause = clause:gsub("%*%s*as%s+" .. IDENT, "")
          end
          local default = clause:match("^%s*(" .. IDENT .. ")")
          if default then
            imports[default] = { name = "default", from = from }
          end
        end
      end
    end
  end

  -- export { A, B as C } [from "..."]: names are passed on here, not used
  from_pos = 1
  while true do
    local s = text:find("export", from_pos, true)
    if not s then
      break
    end
    from_pos = s + 6
    local _, e = text:find("^export%s*{[%w_$%s,]-}", s)
    if e and not (s > 1 and text:sub(s - 1, s - 1):match("[%w_$.]")) then
      spans[#spans + 1] = { s, e }
      from_pos = e + 1
    end
  end

  if text:find("require", 1, true) then
    for s, name, from, e in text:gmatch("()%f[%w_$]%a+%s+(" .. IDENT .. ")%s*=%s*require%s*%(%s*[\"']([^\"'\n]+)[\"']%s*%)()") do
      spans[#spans + 1] = { s, e - 1 }
      imports[name] = { name = "*", from = from, cjs = true }
    end
    for s, inner, from, e in text:gmatch("()%f[%w_$]%a+%s*{([%w_$%s,:]-)}%s*=%s*require%s*%(%s*[\"']([^\"'\n]+)[\"']%s*%)()") do
      spans[#spans + 1] = { s, e - 1 }
      for part in (inner .. ","):gmatch("(.-),") do
        local name, alias = part:match("^%s*(" .. IDENT .. ")%s*:%s*(" .. IDENT .. ")%s*$")
        name = name or part:match("^%s*(" .. IDENT .. ")%s*$")
        if name then
          imports[alias or name] = { name = name, from = from }
        end
      end
    end
  end

  -- const { hero, avatar: face } = IMG
  local init = 1
  while true do
    -- plain searches first: "}" followed by "=" is rare, "}" alone is not
    local s1 = text:find("} =", init, true)
    local s2 = text:find("}=", init, true)
    local s = (s1 and s2) and math.min(s1, s2) or s1 or s2
    if not s then
      break
    end
    local _, e = text:find("^}%s*=%s*[%a_$]", s)
    init = s + 2
    local head_start = math.max(1, s - 400)
    local head = text:sub(head_start, s)
    local kw_pos, kw, inner_pos, inner = head:match("()%f[%w_$](%a+)%s*{()([%w_$%s,:.]*)}$")
    local rhs = e and text:match("^[%a_$][%w_$.]*", e)
    if kw_pos and rhs and (kw == "const" or kw == "let" or kw == "var") and rhs ~= "require" then
      local base, rest = rhs:match("^(" .. IDENT .. ")%.?(.*)$")
      local prefix = {}
      for seg in rest:gmatch("[^.]+") do
        prefix[#prefix + 1] = seg
      end
      for part_pos, part in (inner .. ","):gmatch("()([^,]*),") do
        local key_pos, key = part:match("^%s*()(" .. IDENT .. ")")
        if key and not part:match("^%s*%.%.%.") then
          local renamed = part:match(":%s*(" .. IDENT .. ")%s*$")
          local segs = vim.list_extend({}, prefix)
          segs[#segs + 1] = key
          taken[renamed or key] = { base = base, segs = segs, key_pos = head_start + inner_pos - 1 + part_pos - 1 + key_pos - 1 }
        end
      end
      spans[#spans + 1] = { head_start + kw_pos - 1, e + #rhs - 1 }
    end
  end

  table.sort(spans, function(a, b)
    return a[1] < b[1]
  end)
  return { imports = imports, taken = taken, spans = spans }
end

-- ---------------------------------------------------------------------------
-- reading a text: where are those names used
-- ---------------------------------------------------------------------------

local WORD = {}
for b = 0, 255 do
  WORD[b] = string.char(b):match("[%w_$]") ~= nil
end

-- the name after one of these is being declared (or is a type), not used
local DECLARES = {
  const = true, let = true, var = true, ["function"] = true, class = true, enum = true,
  interface = true, type = true, namespace = true, typeof = true, import = true,
  default = true, -- export default NAME passes a name on
}

--- Is the end of `before` (a line up to a name) inside a quoted string or a comment?
local function in_text(before)
  if before:match("^%s*/?%*") then
    return true
  end
  local quote
  local i, n = 1, #before
  while i <= n do
    local ch = before:sub(i, i)
    if quote then
      if ch == "\\" then
        i = i + 1
      elseif ch == quote then
        quote = nil
      end
    elseif ch == "'" and before:sub(i - 1, i - 1):match("%a") and before:sub(i + 1, i + 1):match("%a") then
      -- an apostrophe in JSX text (<p>Don't ...</p>), not the start of a string
    elseif ch == '"' or ch == "'" then
      quote = ch
    elseif ch == "/" and before:sub(i + 1, i + 1) == "/" and before:sub(i - 1, i - 1) ~= ":" then
      return true
    end
    i = i + 1
  end
  return quote ~= nil
end

---@class image_preview.Use
---@field name string       the local name
---@field segs string[]     keys after it
---@field expr string       as written: IMG.icons.cart
---@field lnum integer
---@field col integer       0-based start
---@field end_col integer
---@field pos integer       byte position in the text
---@field ask integer       byte position of the last name in the chain

--- Uses of the given names in a text.
---@param text string
---@param parsed image_preview.Parsed
---@param names table<string, boolean>
---@return image_preview.Use[]
function M.uses(text, parsed, names)
  local count = 0
  for _ in pairs(names) do
    count = count + 1
  end
  if count == 0 then
    return {}
  end

  -- where the names stand: a plain search per name when there are few, one
  -- pass over all words when there are many
  local hits = {}
  if count <= 24 then
    for name in pairs(names) do
      local init = 1
      while true do
        local s, e = text:find(name, init, true)
        if not s then
          break
        end
        init = e + 1
        local a = text:byte(e + 1)
        if not (s > 1 and WORD[text:byte(s - 1)]) and not (a and WORD[a]) then
          hits[#hits + 1] = { s, e, name }
        end
      end
    end
    table.sort(hits, function(x, y)
      return x[1] < y[1]
    end)
  else
    for s, word in text:gmatch("()([%a_$][%w_$]*)") do
      if names[word] then
        hits[#hits + 1] = { s, s + #word - 1, word }
      end
    end
  end

  local out = {}
  local spans, si = parsed.spans, 1
  local ls, lnum = 1, 1 -- start and number of the current line
  local covered = 0 -- end of the previous use
  for _, h in ipairs(hits) do
    local s, e, name = h[1], h[2], h[3]
    while spans[si] and spans[si][2] < s do
      si = si + 1
    end
    if s > covered and not (spans[si] and spans[si][1] <= s) then
      while true do
        local nl = text:find("\n", ls, true)
        if not nl or nl >= s then
          break
        end
        ls, lnum = nl + 1, lnum + 1
      end
      local before = text:sub(ls, s - 1)
      local prev = before:match("(%S)%s*$")
      local after = text:match("^%s*(.)", e + 1)
      local ok = true
      if prev == "." and not before:match("%.%.%.%s*$") then
        ok = false -- a member of something else
      elseif prev == "<" or (prev == "/" and before:match("<%s*/%s*$")) then
        ok = false -- a component: <Banner />
      elseif DECLARES[before:match("%f[%w_$](%a+)%s+$") or ""] then
        ok = false
      elseif after == "(" then
        ok = false -- a call is not a constant
      elseif after == ":" and (prev == "{" or prev == ",") then
        ok = false -- an object key that happens to have the same name
      elseif after == "=" and text:find("^%s*=[^=>]", e + 1) then
        ok = false -- assigned to
      elseif in_text(before) then
        ok = false
      end
      if ok then
        -- follow IMAGES.icons.cart, IMAGES["hero"], MAP.get("hero")
        local segs, pos, ask = {}, e, s
        while true do
          local ms, me, ident_s, ident = text:find("^%s*%??%.%s*()(" .. IDENT .. ")", pos + 1)
          if ms then
            if text:find("^%s*%(", me + 1) then
              if ident == "get" then
                local _, ge, key = text:find("^%s*%(%s*[\"']([^\"'\n]*)[\"']%s*%)", me + 1)
                if key then
                  segs[#segs + 1] = key
                  pos = ge
                end
              end
              break -- any other method (.map, .filter, ...) works on the whole group
            end
            segs[#segs + 1] = ident
            pos, ask = me, ident_s
          else
            local bs, be, key = text:find("^%s*%??%.?%[%s*[\"']([^\"'\n]*)[\"']%s*%]", pos + 1)
            if not bs then
              bs, be, key = text:find("^%s*%??%.?%[%s*(%d+)%s*%]", pos + 1)
            end
            if not bs then
              break -- IMAGES[key]: which one is only known at run time
            end
            segs[#segs + 1] = key
            pos = be
          end
        end
        local line_end = (text:find("\n", s, true) or (#text + 1)) - 1
        out[#out + 1] = {
          name = name,
          segs = segs,
          expr = (text:sub(s, pos):gsub("[%s?]", "")),
          lnum = lnum,
          col = s - ls,
          end_col = math.min(pos, line_end) - ls + 1,
          pos = s,
          ask = ask,
        }
        covered = pos
      end
    end
  end
  return out
end

return M
