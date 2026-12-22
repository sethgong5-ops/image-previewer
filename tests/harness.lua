-- A very small test runner, so the tests need nothing but Neovim itself.
local H = {}

local suites = {}
local current

function H.describe(name, fn)
  current = { name = name, tests = {} }
  suites[#suites + 1] = current
  fn()
  current = nil
end

function H.it(name, fn)
  table.insert(current.tests, { name = name, fn = fn })
end

local function fmt(v)
  local s = vim.inspect(v)
  if #s > 600 then
    s = s:sub(1, 600) .. " …"
  end
  return s
end

function H.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(("%sexpected %s\n     got %s"):format(msg and (msg .. ": ") or "", fmt(expected), fmt(actual)), 2)
  end
end

function H.ok(v, msg)
  if not v then
    error(msg or "expected a true value", 2)
  end
end

function H.match(pattern, s, msg)
  if type(s) ~= "string" or not s:find(pattern) then
    error(("%s%s does not match %s"):format(msg and (msg .. ": ") or "", fmt(s), fmt(pattern)), 2)
  end
end

--- Wait until fn() is true. Fails the test on timeout.
function H.wait(fn, what, timeout)
  local ok = vim.wait(timeout or 8000, fn, 10)
  if not ok then
    error("timed out waiting for " .. (what or "condition"), 2)
  end
end

function H.run()
  local passed, failed = 0, 0
  for _, suite in ipairs(suites) do
    print(suite.name)
    for _, t in ipairs(suite.tests) do
      local ok, err = xpcall(t.fn, debug.traceback)
      if ok then
        passed = passed + 1
        print("  ok    " .. t.name)
      else
        failed = failed + 1
        print("  FAIL  " .. t.name)
        print("        " .. tostring(err):gsub("\n", "\n        "))
      end
    end
  end
  print(("\n%d passed, %d failed"):format(passed, failed))
  return failed
end

return H
