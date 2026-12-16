-- Run the shared config in a separate environment. The server owns rex.*;
-- never register its bindings or invoke its callbacks a second time.
local source, path = ...
local ignore = setmetatable({}, {
  __index = function(self) return self end,
  __call = function() end,
})
local match = string.match
local border = {}
local preferences = {}
local scroll_background

function preferences.set_scroll_background(color)
  assert(type(color) == 'string' and match(color, '^#%x%x%x%x%x%x$'), 'scroll background must be #RRGGBB')
  scroll_background = color
end

function preferences.set_border(options)
  assert(type(options) == 'table', 'rex4l.set_border expects a table')
  for key, value in pairs(options) do
    if key == 'width' or key == 'active_width' then
      assert(type(value) == 'number' and value % 1 == 0 and value >= 1 and value <= 32,
        key .. ' must be an integer from 1 to 32')
    elseif key == 'color' or key == 'active_color' then
      assert(type(value) == 'string' and match(value, '^#%x%x%x%x%x%x$'), key .. ' must be #RRGGBB')
    else
      error('unknown border option: ' .. tostring(key))
    end
    border[key] = value
  end
end

local env = {
  rex = ignore,
  rex4l = preferences,
  assert = assert,
  error = error,
  ipairs = ipairs,
  pairs = pairs,
  next = next,
  type = type,
  tonumber = tonumber,
  tostring = tostring,
  select = select,
  pcall = pcall,
  string = string,
  table = table,
  math = math,
  utf8 = utf8,
  os = { getenv = os.getenv },
}

env._G = env

local init = assert(load(source, '@' .. path, 't', env))
init()
assert(env.rex4l == preferences, 'set rex4l.theme instead of replacing rex4l')
assert(preferences.theme == nil or type(preferences.theme) == 'string', 'rex4l.theme must be a string')

local hidden = preferences.session_picker_hidden
assert(hidden == nil or type(hidden) == 'boolean', 'rex4l.session_picker_hidden must be a boolean')

return preferences.theme, border.width, border.color, border.active_width, border.active_color, scroll_background, hidden
