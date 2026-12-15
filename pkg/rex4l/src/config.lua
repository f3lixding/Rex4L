-- Run the shared config in a separate environment. The server owns rex.*;
-- never register its bindings or invoke its callbacks a second time.
local source, path = ...
local ignore = setmetatable({}, {
    __index = function(self) return self end,
    __call = function() end,
})
local preferences = {}
local env = {
    rex = ignore, rex4l = preferences,
    assert = assert, error = error, ipairs = ipairs, pairs = pairs, next = next,
    type = type, tonumber = tonumber, tostring = tostring, select = select,
    pcall = pcall, string = string, table = table, math = math, utf8 = utf8,
    os = { getenv = os.getenv },
}
env._G = env
local init = assert(load(source, '@' .. path, 't', env))
init()
assert(env.rex4l == preferences, 'set rex4l.theme instead of replacing rex4l')
assert(preferences.theme == nil or type(preferences.theme) == 'string', 'rex4l.theme must be a string')
return preferences.theme
