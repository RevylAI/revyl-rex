-- revyl-rex for Rex: a Revyl cloud iPhone, Android device or Mac in a pane beside your agent.
--
-- The revyl-rex program starts the device with the revyl CLI and shows its live stream over
-- the pane. This module adds the actions that open that pane, attach revyl dev, and stop
-- what you started.
--
-- In ~/.config/rex/init.lua (the installer adds this line, with your home folder):
--
--   dofile("/Users/you/.local/share/revyl-rex/src/lua/revyl-rex/init.lua").setup{}
--
-- With Amber:  { "RevylAI/revyl-rex", opts = {} }
-- With rexd:   rexd install RevylAI/revyl-rex
--
-- setup options:
--   bin     the revyl-rex program (default: bin/revyl-rex beside this module)
--   width   the device pane's share of the width (default 0.42)
--   models  device models by platform, such as { ios = "iPhone 16" }
--   dev_flags  extra revyl dev flags for the dev action, such as { "--no-build" }
--   keys    keys for actions by short name, or false for none. The defaults are
--           Shift-Cmd-R and then a letter:
--           { device = "shift+cmd+r>r", ios = "shift+cmd+r>i", android = "shift+cmd+r>a",
--             mac = "shift+cmd+r>m", view = "shift+cmd+r>v", dev = "shift+cmd+r>d",
--             replay = "shift+cmd+r>p", atlas = "shift+cmd+r>t", stop = "shift+cmd+r>s" }

local M = {}

local SHELL = "com.superlogical.terminal.shell"
local TERMINAL = "com.superlogical.terminal"
local LABEL = "revyl"

local ROOT = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/lua/[^/]+/[^/]+$") or "."

local DEFAULT_KEYS = {
  device = "shift+cmd+r>r",
  ios = "shift+cmd+r>i",
  android = "shift+cmd+r>a",
  mac = "shift+cmd+r>m",
  view = "shift+cmd+r>v",
  dev = "shift+cmd+r>d",
  replay = "shift+cmd+r>p",
  atlas = "shift+cmd+r>t",
  stop = "shift+cmd+r>s",
}

M.options = { bin = ROOT .. "/bin/revyl-rex", width = 0.42, keys = DEFAULT_KEYS }

local function fail(message)
  error("revyl-rex: " .. tostring(message), 0)
end

local function check(result, err)
  if result == nil then fail(err) end
  return result
end

-- The focused terminal's directory, so the device and revyl dev use that project's .revyl config.
local function reported_cwd(block_id)
  local ok, result = pcall(rex.block.call, TERMINAL, "pwd", { block_id = block_id })
  if not ok or type(result) ~= "table" then return nil end
  local value = result.pwd or result.cwd or result.path or result.url
  if type(value) ~= "string" or value == "" then return nil end
  value = value:gsub("^file://[^/]*", "")
  return (value:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function process_cwd(block_id)
  local ok, result = pcall(rex.block.call, TERMINAL, "process", { block_id = block_id })
  if not ok or type(result) ~= "table" or type(result.foreground) ~= "table" then return nil end
  local value = result.foreground.cwd
  return type(value) == "string" and value ~= "" and value or nil
end

local function cwd_of(ctx)
  if not ctx.block_id then return nil end
  return reported_cwd(ctx.block_id) or process_cwd(ctx.block_id)
end

-- Runs revyl-rex through a login shell, so it finds revyl and rex on the user's PATH.
local function command(args)
  local shell = os.getenv("SHELL") or "/bin/zsh"
  local argv = { shell, "-lc", 'REVYL_REX_PANE=1 exec "$0" "$@"', M.options.bin }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return argv
end

local function pane(ctx, args, opts)
  opts = opts or {}
  local block = { flavor = SHELL, label = opts.label or LABEL, options = { command = command(args), cwd = cwd_of(ctx) } }
  local result, err
  if ctx.block_id and not opts.window then
    result, err = rex.session.new_split{
      anchor_id = ctx.block_id,
      direction = opts.direction or "horizontal",
      side = "after",
      ratio = opts.ratio or (1 - M.options.width),
      focus = opts.focus or false,
      layout = { block = block },
    }
  else
    result, err = rex.session.new_window{ layout = { block = block }, window_label = opts.label or "Revyl", focus = false }
  end
  check(result, err)
  return { block_id = result.block_ids and result.block_ids[1] }
end

local function with_model(platform)
  local model = M.options.models and M.options.models[platform]
  if model then return { platform, "--", "--device-model", model } end
  return { platform }
end

function M.ios(ctx) return pane(ctx, with_model("ios")) end
function M.android(ctx) return pane(ctx, with_model("android")) end
function M.mac(ctx, args) return pane(ctx, (args and args.name) and { "mac", "--name", args.name } or { "mac" }) end
function M.view(ctx, args) return pane(ctx, (args and args.session) and { "view", args.session } or { "view" }) end

-- revyl dev in a pane under the focused one, in the same folder.
function M.dev(ctx)
  local args = { "dev" }
  if M.options.dev_flags then
    args[#args + 1] = "--"
    for _, flag in ipairs(M.options.dev_flags) do args[#args + 1] = flag end
  end
  return pane(ctx, args, { direction = "vertical", ratio = 0.62, label = "revyl dev" })
end

function M.replay(ctx) return pane(ctx, { "replay" }, { label = "Session replay", window = true }) end
function M.atlas(ctx) return pane(ctx, { "atlas" }, { label = "Atlas", window = true }) end

function M.stop(ctx)
  check(rex.exec.start(command({ "stop", "--all" }), { detach = true }))
  return { stopping = true }
end

local function known()
  local r = rex.exec(command({ "list" }), { timeout = 20 })
  local items = {}
  if r and r.ok then
    for line in (r.stdout or ""):gmatch("[^\n]+") do
      local kind, platform, id, state = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
      if id and (state == "running" or state == "active") then
        items[#items + 1] = {
          id = "view:" .. id,
          title = (kind == "computer" and "Show cloud Mac " or "Show " .. platform .. " device ") .. id:sub(1, 8),
          subtitle = "Running",
          icon = "server",
        }
      end
    end
  end
  return items
end

function M.device(ctx)
  local items = {
    { id = "ios", title = "Cloud iPhone", subtitle = "Start an iOS device beside this pane", icon = "plus" },
    { id = "android", title = "Cloud Android device", subtitle = "Start an Android device beside this pane", icon = "plus" },
    { id = "mac", title = "Cloud Mac", subtitle = "Start a macOS computer beside this pane", icon = "plus" },
    { id = "dev", title = "revyl dev here", subtitle = "Attach this folder's dev loop to the device", icon = "terminal" },
    { id = "replay", title = "Session replay", subtitle = "The newest session's recording and steps", icon = "terminal" },
    { id = "atlas", title = "Atlas", subtitle = "The app's screen map, filtered to the newest session", icon = "terminal" },
    { id = "stop", title = "Stop all of mine", subtitle = "Stop the devices and Macs revyl-rex started", icon = "gear" },
  }
  for _, item in ipairs(known()) do items[#items + 1] = item end
  local choice = rex.ui.pick{ title = "Revyl", placeholder = "Cloud device", items = items }
  if choice == nil then return end
  if choice:sub(1, 5) == "view:" then return M.view(ctx, { session = choice:sub(6) }) end
  return M[choice](ctx)
end

local ACTIONS = {
  { "device", "Revyl: Cloud Device…", "Pick a cloud iPhone, Android device or Mac to open beside this pane" },
  { "ios", "Revyl: Open a Cloud iPhone", "Start a Revyl cloud iPhone and show it beside this pane" },
  { "android", "Revyl: Open a Cloud Android Device", "Start a Revyl cloud Android device and show it beside this pane" },
  { "mac", "Revyl: Open a Cloud Mac", "Start a Revyl cloud Mac and show it beside this pane", { name = "string?" } },
  { "view", "Revyl: Show My Device", "Show the newest device revyl-rex started beside this pane", { session = "string?" } },
  { "dev", "Revyl: Dev Loop Here", "Attach revyl dev in this pane's folder to the cloud device and run it" },
  { "replay", "Revyl: Session Replay", "Show the newest device session's replay and step list in a new window" },
  { "atlas", "Revyl: Atlas", "Show the app's Atlas, filtered to the newest device session, in a new window" },
  { "stop", "Revyl: Stop All of Mine", "Stop every device and Mac revyl-rex started" },
}

function M.setup(opts)
  opts = opts or {}
  for k, v in pairs(opts) do M.options[k] = v end
  if opts.keys ~= nil and opts.keys ~= false then
    local keys = {}
    for k, v in pairs(DEFAULT_KEYS) do keys[k] = v end
    for k, v in pairs(opts.keys) do keys[k] = v end
    M.options.keys = keys
  end
  for _, a in ipairs(ACTIONS) do
    local short, title, description, args = a[1], a[2], a[3], a[4]
    rex.action{
      name = "revyl_" .. short,
      title = title,
      description = description,
      category = "Revyl",
      keywords = "revyl device simulator phone iphone android mac cloud",
      args = args,
      run = function(ctx, args_) return M[short](ctx, args_) end,
    }
  end
  if M.options.keys then
    for short, key in pairs(M.options.keys) do
      if key and key ~= "" then rex.bind(key, "revyl_" .. short) end
    end
  end
  return M
end

return M
