-- LLM_AI modules.lua
-- Register J-staff modules following US military joint staff naming.
-- Module load order matters: J4 (eco foundation) → J2 (intel) → J1 (production) → J3 (combat).

shard_include("micro")
shard_include("j4_logistics")
shard_include("j2_intelligence")
shard_include("j1_production")
shard_include("j3_operations")

return {
	J4Logistics,
	J2Intelligence,
	J1Production,
	J3Operations,
}
