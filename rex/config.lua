-- Config code for rexd (rex-plugin.toml). Loads the revyl-rex module with rexd's options.
local plugin = rexd.plugin
dofile(plugin.dir .. "/lua/revyl-rex/init.lua").setup(plugin.options or {})
