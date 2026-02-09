-- LLM_AI boot.lua
-- Bootstrap for the LLM-powered AI.
-- Loaded by AILoader.lua when a player selects "LLM_AI" in lobby.

if ShardSpringLua then
	-- We're in Spring Lua (loaded via AILoader gadget)
end

shard_include("ai")

if ShardSpringLua then
	return LLM_AI()
elseif game_engine then
	ai = LLM_AI()
else
	ai = LLM_AI()
	ai:Init()
end
