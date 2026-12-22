-- Names for definitions.
--
-- scan.lua says "there is an image on line 12". To show that image where it
-- is *used*, we need to know what it is called: the constant it belongs to
-- and the keys that lead to it, e.g. IMAGES + "icons.cart" for
--
--   export const IMAGES = {
--     icons: { cart: "2f1c..." },
--   }
--
-- This is read from the text with a few rules, not with a real parser. It
-- covers how constants are normally written (const, objects, arrays, enums,
-- new Map([...]), wrappers such as Object.freeze) and gives up quietly on
-- anything else: such an image simply has no name and cannot be referred to.
local scan = require("image_preview.scan")

local M = {}

local IDENT = "[%a_$][%w_$]*"

local QUOTE = { [34] = true, [39] = true, [96] = true } -- " ' `

--- The line with the insides of strings and comments blanked out, byte for
--- byte, so that brackets and keywords found in it are real ones.
---@param line string
---@param st { block: boolean|nil }  carries an open /* comment to the next line
local function mask(line, st)
  if not line:find("[\"'`/*]") then
    return st.block and string.rep(" ", #line) or line
  end
  local out, n, i = {}, #line, 1
  local from = 1 -- start of the stretch that is copied as it is
  local function blank(s, e)
    out[#out + 1] = line:sub(from, s - 1)
    out[#out + 1] = string.rep(" ", e - s + 1)
    from = e + 1
  end
  if st.block then
    local e = line:find("*/", 1, true)
    if not e then
      return string.rep(" ", n)
    end
    blank(1, e + 1)
    i = e + 2
    st.block = false
  end
  while i <= n do
    local b = line:byte(i)
    if QUOTE[b] then
      local j = i + 1
      while j <= n do
        local c = line:byte(j)
        if c == 92 then
          j = j + 1
        elseif c == b then
          break
        end
        j = j + 1
      end
      if j > i + 1 then
        blank(i + 1, math.min(j - 1, n))
      end
      i = j + 1
    elseif b == 47 and line:byte(i + 1) == 47 then -- //
      blank(i, n)
      break
    elseif b == 47 and line:byte(i + 1) == 42 then -- /*
      local e = line:find("*/", i + 2, true)
      if not e then
        blank(i, n)
        st.block = true
        break
      end
      blank(i, e + 1)
      i = e + 2
    else
      i = i + 1
    end
  end
  out[#out + 1] = line:sub(from)
  return table.concat(out)
end

M._mask = mask

local BARRIER = {
  ["function"] = true, class = true, async = true, interface = true, type = true,
  abstract = true, namespace = true, ["if"] = true, ["for"] = true, ["while"] = true,
  ["switch"] = true, ["return"] = true,
}

--- Does a statement start on this line that names what follows?
---@return { name: string|nil, exported: boolean, barrier: boolean|nil }|nil
local function declaration(masked)
  local rest = masked:match("^%s*export%s+(.*)$")
  local exported = rest ~= nil
  rest = rest or masked:match("^%s*(.*)$")
  if exported then
    local after = rest:match("^default%f[^%w_$]%s*(.*)$")
    if after then
      if after:match("^" .. IDENT .. "%s*;?%s*$") then
        return nil -- export default NAME: another name for something declared elsewhere
      end
      if after:match("^function") or after:match("^class") or after:match("^async") or after:find("=>", 1, true) then
        return { exported = true, barrier = true }
      end
      return { name = "default", exported = true }
    end
  end
  rest = rest:gsub("^declare%s+", "")
  local enum = rest:match("^const%s+enum%s+(" .. IDENT .. ")") or rest:match("^enum%s+(" .. IDENT .. ")")
  if enum then
    return { name = enum, exported = exported }
  end
  local kw, name = rest:match("^(%a+)%s+(" .. IDENT .. ")")
  if kw == "const" or kw == "let" or kw == "var" then
    local rhs = rest:match("=(.*)$")
    if rhs and (rhs:find("=>", 1, true) or rhs:match("^%s*function") or rhs:match("^%s*async")) then
      return { exported = exported, barrier = true } -- a function: what is inside is not its value
    end
    return { name = name, exported = exported }
  end
  if kw and BARRIER[kw] then
    return { exported = exported, barrier = true }
  end
  if BARRIER[rest:match("^%a+") or ""] then
    return { exported = exported, barrier = true }
  end
  if masked:match("^%s*module%.exports%s*=") then
    return { name = "default", exported = true }
  end
  local cjs = masked:match("^%s*module%.exports%.(" .. IDENT .. ")%s*=") or masked:match("^%s*exports%.(" .. IDENT .. ")%s*=")
  if cjs then
    return { name = cjs, exported = true }
  end
  return nil
end

--- The key that the text before a value or an opening bracket ends with:
--- `hero:` or `"hero-banner":`. `before` is masked text, `line` the original.
---@return string|nil key, boolean found_separator
local function key_before(before, line, allow_eq)
  local b = before:gsub("%s+$", "")
  -- hero: cdn("...")  /  icons: Object.freeze({  /  new Map([
  while true do
    local nb = b:gsub("[%w_$.]+%s*%($", ""):gsub("%f[%w_$]new%s*$", ""):gsub("%s+$", "")
    if nb == b then
      break
    end
    b = nb
  end
  local last = b:sub(-1)
  if last == ":" or (allow_eq and last == "=") then
    local head = line:sub(1, #b - 1):gsub("%s+$", "")
    local key = head:match("(" .. IDENT .. ")$") or head:match("[\"']([^\"']*)[\"']$")
    return key, true
  end
  return nil, b == ""
end

local CONTINUES = { ["="] = true, [":"] = true, ["("] = true, [","] = true, ["+"] = true, ["?"] = true, ["|"] = true, ["&"] = true, ["["] = true, ["{"] = true }

---@class image_preview.Root
---@field name string         the constant, or "default" for `export default {...}`
---@field lnum integer        line of its declaration
---@field exported boolean
---@field defs image_preview.Match[]   the images in it, in file order (each has .root and .path)

--- Give every match its name: `m.root` (the constant) and `m.path` (the keys
--- below it joined with ".", "" when the constant is the image itself).
--- Matches that belong to no constant keep root = nil.
---@param lines string[]
---@param items { lnum: integer, matches: image_preview.Match[] }[]  from scan
---@return table<string, image_preview.Root> roots
---@return table<integer, table<string, image_preview.Match[]>> anchors  line → name written there → images below it
function M.structure(lines, items)
  local roots, anchors = {}, {}
  if #items == 0 then
    return roots, anchors
  end
  local by_line = {}
  for _, item in ipairs(items) do
    by_line[item.lnum] = item.matches
  end
  local last = items[#items].lnum

  local stack = {} -- frames: { ch, key, n, lnum, pos, first }
  local root -- { name, depth, lnum, exported, barrier }
  local mstate = {}
  local prev_key, prev_key_lnum

  local function anchor(lnum, name, m)
    local at = anchors[lnum]
    if not at then
      at = {}
      anchors[lnum] = at
    end
    at[name] = at[name] or {}
    table.insert(at[name], m)
  end

  local function name_match(m, lnum, line, masked)
    if not root or root.barrier or not root.name then
      return
    end
    local keys = {}
    local top = stack[#stack]
    local outer = stack[#stack - 1]
    -- ["hero", "..."] inside another array: an entry of new Map([...])
    local tuple = top and top.ch == "[" and top.n == 1 and top.first ~= nil and outer and outer.ch == "[" and #stack - 1 > root.depth
    for i = root.depth + 1, #stack do
      local f = stack[i]
      if f.key and not (tuple and i == #stack) then
        keys[#keys + 1] = f.key
        if f.named then
          anchor(f.lnum, f.key, m)
        end
      end
    end
    local before = masked:sub(1, m.col):gsub("[\"'`]%s*$", "")
    local key, sep = key_before(before, line, #stack > root.depth)
    local key_lnum = lnum
    if not key and sep and before:match("^%s*$") and prev_key and #stack > root.depth then
      key, key_lnum = prev_key, prev_key_lnum -- the value stands on the line after its key
    end
    if key and #stack > root.depth then
      keys[#keys + 1] = key
      anchor(key_lnum, key, m)
    elseif tuple then
      keys[#keys + 1] = top.first -- new Map([["hero", "..."]])
    elseif top and top.ch == "[" and #stack > root.depth then
      keys[#keys + 1] = tostring(top.n)
    end
    m.root = root.name
    m.path = table.concat(keys, ".")
    -- a name for lists: the last key, LIST[0] for an array, else the constant
    local last = keys[#keys]
    if last and last:match("^%d+$") then
      m.label = ("%s[%s]"):format(keys[#keys - 1] or root.name, last)
    elseif last then
      m.label = last
    elseif root.name ~= "default" then
      m.label = root.name
    end
    local r = roots[root.name]
    if not r then
      r = { name = root.name, lnum = root.lnum, exported = root.exported, defs = {} }
      roots[root.name] = r
    end
    r.defs[#r.defs + 1] = m
    anchor(root.lnum, root.name == "default" and "default" or root.name, m)
  end

  for lnum = 1, last do
    local line = lines[lnum] or ""
    local masked = mask(line, mstate)
    local decl = declaration(masked)
    if decl then
      root = { name = decl.name, depth = #stack, lnum = lnum, exported = decl.exported, barrier = decl.barrier }
    end
    local arrow = root and not root.barrier and masked:find("=>", 1, true)

    local ms = by_line[lnum]
    local mi, skip_to = 1, 0
    for pos, ch in masked:gmatch("()([{}%[%](),])") do
      while ms and ms[mi] and ms[mi].col < pos do
        name_match(ms[mi], lnum, line, masked)
        skip_to = math.max(skip_to, ms[mi].end_col)
        mi = mi + 1
      end
      if pos > skip_to then
        if arrow and pos > arrow and root and #stack == root.depth then
          root.barrier = true -- `const Banner = (props) => {`: a function, not a value
          arrow = nil
        end
        local top = stack[#stack]
        if ch == "{" or ch == "[" then
          local key, named = key_before(masked:sub(1, pos - 1), line, false)
          if key then
            named = true
          elseif masked:sub(1, pos - 1):match("^%s*$") and prev_key then
            key, named = prev_key, true
          elseif top and top.ch == "[" then
            key, named = tostring(top.n), false
          else
            named = false
          end
          stack[#stack + 1] = { ch = ch, key = key, named = named, n = 0, lnum = (key == prev_key and masked:sub(1, pos - 1):match("^%s*$")) and prev_key_lnum or lnum, pos = pos }
        elseif ch == "(" then
          stack[#stack + 1] = { ch = ch, n = 0, lnum = lnum, pos = pos }
        elseif ch == "," then
          if top and top.ch == "[" then
            if top.n == 0 and top.lnum == lnum then
              top.first = line:sub(top.pos + 1, pos - 1):match("^%s*[\"']([^\"']*)[\"']%s*$")
            end
            top.n = top.n + 1
          end
        else
          if #stack > 0 then
            stack[#stack] = nil
          end
          if root and #stack < root.depth then
            root = nil
          end
        end
      end
    end
    while ms and ms[mi] do
      name_match(ms[mi], lnum, line, masked)
      mi = mi + 1
    end
    if arrow and root and #stack == root.depth then
      root.barrier = true
    end

    local tail = masked:match("(%S)%s*$")
    if tail == ":" then
      local head = line:sub(1, #(masked:gsub("%s+$", "")) - 1):gsub("%s+$", "")
      prev_key = head:match("(" .. IDENT .. ")$") or head:match("[\"']([^\"']*)[\"']$")
      prev_key_lnum = lnum
    elseif tail ~= nil then
      prev_key = nil
    end
    if root and #stack <= root.depth and tail ~= nil and not CONTINUES[tail] then
      root = nil -- the statement is over
    end
  end
  return roots, anchors
end

--- Definitions of a text with their names.
---@param text string
---@param file string|nil
---@return { lnum: integer, matches: image_preview.Match[] }[] items
---@return table<string, image_preview.Root> roots
---@return table anchors
function M.of_text(text, file)
  local items, lines = scan.scan_text(text, file)
  if #items == 0 then
    return items, {}, {}
  end
  local roots, anchors = M.structure(lines, items)
  return items, roots, anchors
end

--- The images of a constant that a chain of keys leads to: IMAGES + {"icons"}
--- gives everything below `icons`. Keys that lead nowhere are ignored from
--- that point on (IMAGES.hero.length is still IMAGES.hero).
---@param root image_preview.Root
---@param segs string[]
---@return image_preview.Match[]
function M.walk(root, segs)
  local defs = root.defs
  local prefix = ""
  for _, seg in ipairs(segs) do
    local want = prefix == "" and seg or (prefix .. "." .. seg)
    local narrowed = {}
    for _, m in ipairs(defs) do
      if m.path == want or m.path:sub(1, #want + 1) == want .. "." then
        narrowed[#narrowed + 1] = m
      end
    end
    if #narrowed == 0 then
      break
    end
    defs, prefix = narrowed, want
  end
  return defs
end

return M
