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

local status = {}
local positions = { top = 'top', bottom = 'bottom', left = 'left', right = 'right', up = 'top', down = 'bottom' }
function preferences.set_status_line(options)
  assert(type(options) == 'table', 'rex4l.set_status_line expects a table')
  assert(options.height == nil or options.thickness == nil, 'use height or thickness, not both')
  for key, value in pairs(options) do
    if key == 'position' then
      value = assert(positions[value], 'status line position must be top, bottom, left or right')
    elseif key == 'height' or key == 'thickness' then
      assert(type(value) == 'number' and value % 1 == 0 and value >= 12 and value <= 256,
        'status line thickness must be an integer from 12 to 256')
    elseif key == 'font_size' then
      assert(type(value) == 'number' and value % 1 == 0 and value >= 6 and value <= 64,
        'status line font_size must be an integer from 6 to 64')
    elseif key == 'accent' or key == 'background' or key == 'segment' then
      assert(type(value) == 'string' and match(value, '^#%x%x%x%x%x%x$'), key .. ' must be #RRGGBB')
    elseif key == 'css_file' then
      assert(type(value) == 'string' and match(value, '%S') and not match(value, '%z'), 'css_file must be a path')
    else
      error('unknown status line option: ' .. tostring(key))
    end
    status[key == 'height' and 'thickness' or key] = value
  end
end

local font = {}
local font_keys = {
  size = 'size', feature = 'list', codepoint_map = 'list', synthetic_style = 'string',
  thicken = 'boolean', thicken_strength = 'byte', shaping_break = 'string', freetype_load_flags = 'string',
}
for _, suffix in ipairs({'', '_bold', '_italic', '_bold_italic'}) do
  font_keys['family' .. suffix] = 'list'
  font_keys['style' .. suffix] = 'style'
  font_keys['variation' .. suffix] = 'list'
end
for _, metric in ipairs({'cell_width', 'cell_height', 'font_baseline', 'underline_position',
  'underline_thickness', 'strikethrough_position', 'strikethrough_thickness', 'overline_position',
  'overline_thickness', 'cursor_thickness', 'cursor_height', 'box_thickness', 'icon_height'}) do
  font_keys['adjust_' .. metric] = 'metric'
end

function preferences.set_font(options)
  assert(type(options) == 'table', 'rex4l.set_font expects a table')
  for key, value in pairs(options) do
    local kind = assert(font_keys[key], 'unknown font option: ' .. tostring(key))
    local msg = 'invalid font option: ' .. key
    if kind == 'size' then
      assert(type(value) == 'number' and value >= 1 and value <= 128, msg)
    elseif kind == 'metric' then
      local n = tonumber((tostring(value):gsub('%%$', '')))
      assert(n and n % 1 == 0 and n >= -99 and n <= 500, msg)
      value = tostring(math.tointeger(n)) .. (match(tostring(value), '%%$') or '')
    elseif kind == 'byte' then
      assert(type(value) == 'number' and value % 1 == 0 and value >= 0 and value <= 255, msg)
      value = math.tointeger(value)
    elseif kind == 'boolean' then
      assert(type(value) == 'boolean', msg)
    elseif kind == 'list' and type(value) == 'table' then
      assert(#value > 0, msg)
    else
      assert(type(value) == 'string' or (kind == 'style' and value == false), msg)
    end
    local name = key:gsub('_', '-')
    if not match(key, '^adjust_') and key ~= 'freetype_load_flags' then name = 'font-' .. name end
    local entries = {}
    for _, item in ipairs(type(value) == 'table' and value or {tostring(value)}) do
      assert(type(item) == 'string' and match(item, '%S') and not match(item, '%z'), msg)
      entries[#entries + 1] = name .. '=' .. item .. '\0'
    end
    font[key] = table.concat(entries)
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

local function opacity(value, name)
  if value == nil then return 1 end
  assert(type(value) == 'number' and value >= 0 and value <= 1, name .. ' must be between 0 and 1')
  return value
end
local shader = preferences.cursor_shader
assert(shader == nil or shader == 'off' or shader == 'glow' or shader == 'ring', 'cursor_shader must be off, glow or ring')
local image = preferences.background_image
assert(image == nil or (type(image) == 'string' and match(image, '%S') and not match(image, '%z')), 'background_image must be a path')
local background = preferences.background
assert(background == nil or (type(background) == 'string' and match(background, '^#%x%x%x%x%x%x$')), 'background must be #RRGGBB')
local shell_mode = preferences.shell_mode
assert(shell_mode == nil or shell_mode == 'vi' or shell_mode == 'emacs', "rex4l.shell_mode must be 'vi' or 'emacs'")
local radius = preferences.window_corner_radius
assert(radius == nil or (type(radius) == 'number' and radius % 1 == 0 and radius >= 0 and radius <= 256),
  'window_corner_radius must be an integer from 0 to 256')
local decorations = preferences.window_decorations
assert(decorations == nil or type(decorations) == 'boolean', 'rex4l.window_decorations must be a boolean')
local hidden = preferences.session_picker_hidden
assert(hidden == nil or type(hidden) == 'boolean', 'rex4l.session_picker_hidden must be a boolean')

local entries = {}
for _, entry in pairs(font) do entries[#entries + 1] = entry end
local settings = table.concat(entries)
assert(#settings <= 8192, 'font settings exceed 8192 bytes')
return preferences.theme, border.width, border.color, border.active_width, border.active_color, scroll_background, hidden, settings,
  status.position, status.thickness, status.font_size, status.accent, status.background, status.segment, status.css_file, decorations, shell_mode, background,
  opacity(preferences.block_opacity, 'block_opacity'), radius, image, opacity(preferences.background_image_opacity, 'background_image_opacity'), shader,
  opacity(preferences.block_background_opacity, 'block_background_opacity')
