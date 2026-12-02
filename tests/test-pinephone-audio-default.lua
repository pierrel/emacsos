-- Invoke the installed native policy hook, replacing only its device/event I/O.
local fallback = assert(tonumber(arg[1]), "native setting was not available")
assert(math.abs(fallback - 0.063095734) < 0.000001, "shipped default not loaded")
package.preload["device-info-cache"] = function()
  return {
    get_device_info = function() return { name = "synthetic-card" } end,
    find_route_info = function(_, route) return { direction = route.direction } end,
  }
end
Log = { open_topic = function() return { info = function() end, debug = function() end } end }
Json = { Raw = function(value) return { parse = function() return value end } end }
Pod = { Array = function(value) return value end,
        Object = function(value) return value end }
Settings = { get_float = function(key)
  return key == "device.routes.default-source-volume" and fallback or 0.064
end }
Core = { sync = function(callback) callback() end }
local hook
Constraint = function(value) return value end
EventInterest = function(value) return value end
AsyncEventHook = function(value)
  hook = value
  return { register = function() end }
end
dofile(arg[2])
for _, case in ipairs({
  { name = "fresh", props = {}, expected = fallback },
  { name = "user adjustment", props = { channelVolumes = { 0.125, 0.25 } }, expected = 0.125, right = 0.25 },
  { name = "existing 100 percent", props = { channelVolumes = { 1.0, 1.0 } }, expected = 1.0 },
}) do
  local applied
  local device = { set_param = function(_, _, value) applied = value end }
  local event = {
    get_subject = function() return device end,
    get_data = function() return { ["0"] = { index = 0, direction = "Input", props = case.props } } end,
  }
  hook.steps.start.execute(event, { advance = function() end })
  assert(applied.props.channelVolumes[2] == case.expected, case.name)
  if case.right then assert(applied.props.channelVolumes[3] == case.right, "channel balance changed") end
  print(case.name .. ": native route volume preserved/defaulted correctly")
end
