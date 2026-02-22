"""BAR game knowledge for Claude's system prompt.

Static reference data about Beyond All Reason units, buildings, costs,
and strategy concepts. Used by the sidecar to give Claude context about
the game when interpreting player commands.
"""

# Command schema for Claude's structured output
COMMAND_SCHEMA = {
    "type": "object",
    "properties": {
        "commands": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "id": {"type": "integer", "description": "Unique command ID matching the chat message ID"},
                    "type": {
                        "type": "string",
                        "enum": ["build", "attack", "move", "defend", "guard", "produce", "status"],
                        "description": "The type of order to issue"
                    },
                    "unit_def": {
                        "type": "string",
                        "description": "Unit definition name (e.g., 'armllt', 'armhlt') for build/produce commands"
                    },
                    "x": {"type": "number", "description": "X coordinate on the map"},
                    "z": {"type": "number", "description": "Z coordinate on the map"},
                    "count": {"type": "integer", "description": "Number of units to build/produce"},
                    "target_unit": {"type": "integer", "description": "Unit ID to guard/target"},
                    "chat_response": {
                        "type": "string",
                        "description": "Short response to show the player in allied chat"
                    }
                },
                "required": ["id", "type", "chat_response"],
                "additionalProperties": False
            }
        }
    },
    "required": ["commands"],
    "additionalProperties": False
}

# Defense structures (Armada faction - most common in AI games)
DEFENSE_STRUCTURES = {
    "armllt": {"name": "Sentinel", "cost_m": 85, "cost_e": 900, "desc": "Light laser tower, cheap defense"},
    "armhlt": {"name": "Gaat Gun", "cost_m": 220, "cost_e": 3200, "desc": "Heavy laser tower, strong vs medium units"},
    "armpb": {"name": "Pit Bull", "cost_m": 500, "cost_e": 6000, "desc": "Pop-up gauss cannon, strong vs heavy"},
    "armguard": {"name": "Guardian", "cost_m": 700, "cost_e": 7500, "desc": "Long-range plasma cannon"},
    "armrl": {"name": "Defender", "cost_m": 75, "cost_e": 800, "desc": "Anti-air missile launcher"},
    "armcir": {"name": "Chainsaw", "cost_m": 200, "cost_e": 3500, "desc": "Anti-air flak gun"},
    "armdrag": {"name": "Dragon's Teeth", "cost_m": 8, "cost_e": 50, "desc": "Cheap obstacle wall"},
    "armwall": {"name": "Fortification Wall", "cost_m": 25, "cost_e": 200, "desc": "Strong wall segment"},
}

# Cortex faction equivalents
DEFENSE_STRUCTURES_COR = {
    "corllt": {"name": "Pulverizer", "cost_m": 85, "cost_e": 900, "desc": "Light laser tower"},
    "corhlt": {"name": "Dune", "cost_m": 220, "cost_e": 3200, "desc": "Heavy laser tower"},
    "corpun": {"name": "Toaster", "cost_m": 500, "cost_e": 6000, "desc": "Pop-up laser"},
    "cordoom": {"name": "Doomsday Machine", "cost_m": 2000, "cost_e": 20000, "desc": "Heavy energy weapon"},
    "corrl": {"name": "Porcupine", "cost_m": 75, "cost_e": 800, "desc": "Anti-air missile"},
    "corflak": {"name": "Cobra", "cost_m": 200, "cost_e": 3500, "desc": "Anti-air flak"},
    "cordrag": {"name": "Dragon's Teeth", "cost_m": 8, "cost_e": 50, "desc": "Cheap obstacle wall"},
    "corwall": {"name": "Fortification Wall", "cost_m": 25, "cost_e": 200, "desc": "Strong wall segment"},
}

# Economy structures
ECONOMY_STRUCTURES = {
    "armmex": {"name": "Metal Extractor", "cost_m": 50, "cost_e": 500, "desc": "Extracts metal from deposits"},
    "armamex": {"name": "Moho Mine", "cost_m": 400, "cost_e": 6000, "desc": "Advanced metal extractor"},
    "armsolar": {"name": "Solar Collector", "cost_m": 140, "cost_e": 0, "desc": "Basic energy production"},
    "armwin": {"name": "Wind Generator", "cost_m": 35, "cost_e": 0, "desc": "Cheap variable energy"},
    "armadvsol": {"name": "Advanced Solar", "cost_m": 300, "cost_e": 0, "desc": "Better energy production"},
    "armfus": {"name": "Fusion Reactor", "cost_m": 3500, "cost_e": 15000, "desc": "High energy output"},
    "armmstor": {"name": "Metal Storage", "cost_m": 200, "cost_e": 500, "desc": "Increases metal storage"},
    "armestor": {"name": "Energy Storage", "cost_m": 150, "cost_e": 2000, "desc": "Increases energy storage"},
}

# Factories
FACTORIES = {
    "armlab": {"name": "Bot Lab", "cost_m": 650, "cost_e": 5000, "desc": "Produces light bots"},
    "armvp": {"name": "Vehicle Plant", "cost_m": 700, "cost_e": 5500, "desc": "Produces vehicles"},
    "armalab": {"name": "Adv Bot Lab", "cost_m": 2500, "cost_e": 18000, "desc": "Produces advanced bots"},
    "armavp": {"name": "Adv Vehicle Plant", "cost_m": 2500, "cost_e": 18000, "desc": "Produces advanced vehicles"},
    "armap": {"name": "Aircraft Plant", "cost_m": 1000, "cost_e": 10000, "desc": "Produces aircraft"},
    "armhp": {"name": "Hovercraft Platform", "cost_m": 1200, "cost_e": 8000, "desc": "Produces hovercraft"},
    "armsy": {"name": "Shipyard", "cost_m": 800, "cost_e": 6000, "desc": "Produces ships"},
}

# Common combat units by archetype
COMBAT_UNITS = {
    # Armada T1
    "armpw": {"name": "Peewee", "type": "raider", "cost_m": 55, "desc": "Fast light bot, raider"},
    "armrectr": {"name": "Rezzer", "type": "support", "cost_m": 100, "desc": "Resurrects wrecks"},
    "armham": {"name": "Hammer", "type": "skirm", "cost_m": 120, "desc": "Skirmisher bot, good range"},
    "armwar": {"name": "Warrior", "type": "riot", "cost_m": 180, "desc": "Medium assault bot"},
    "armrock": {"name": "Rocko", "type": "skirm", "cost_m": 135, "desc": "Rocket bot"},
    "armjeth": {"name": "Jethro", "type": "aa", "cost_m": 130, "desc": "Anti-air bot"},
    "armflash": {"name": "Flash", "type": "raider", "cost_m": 120, "desc": "Fast raider tank"},
    "armstump": {"name": "Stumpy", "type": "riot", "cost_m": 200, "desc": "Medium assault tank"},
    "armsam": {"name": "Samson", "type": "aa", "cost_m": 150, "desc": "Anti-air vehicle"},
    # Armada T2
    "armzeus": {"name": "Zeus", "type": "assault", "cost_m": 350, "desc": "Heavy assault bot"},
    "armsptk": {"name": "Rogue", "type": "skirm", "cost_m": 500, "desc": "Long-range missile bot"},
    "armbull": {"name": "Bulldog", "type": "assault", "cost_m": 600, "desc": "Heavy tank"},
}

# Constructor units
CONSTRUCTORS = {
    "armck": {"name": "Construction Bot", "cost_m": 125, "desc": "T1 bot constructor"},
    "armcv": {"name": "Construction Vehicle", "cost_m": 140, "desc": "T1 vehicle constructor"},
    "armack": {"name": "Adv Construction Bot", "cost_m": 400, "desc": "T2 bot constructor"},
    "armacv": {"name": "Adv Construction Vehicle", "cost_m": 400, "desc": "T2 vehicle constructor"},
}


def format_state_for_prompt(state: dict) -> str:
    """Format the game state JSON into a readable text block for Claude."""
    lines = []

    frame = state.get("frame", 0)
    game_time_sec = frame / 30
    minutes = int(game_time_sec // 60)
    seconds = int(game_time_sec % 60)
    lines.append(f"Game Time: {minutes}:{seconds:02d} (frame {frame})")

    lines.append(f"AI Team ID: {state.get('ai_team', '?')}")

    res = state.get("resources", {})
    lines.append(f"\nResources:")
    lines.append(f"  Metal:  {res.get('metal', 0):.0f} / {res.get('metal_storage', 0):.0f}"
                 f"  (income: {res.get('metal_income', 0):.1f}, expense: {res.get('metal_expense', 0):.1f})")
    lines.append(f"  Energy: {res.get('energy', 0):.0f} / {res.get('energy_storage', 0):.0f}"
                 f"  (income: {res.get('energy_income', 0):.1f}, expense: {res.get('energy_expense', 0):.1f})")

    units = state.get("units", [])
    builders = [u for u in units if u.get("is_builder")]
    factories = [u for u in units if u.get("is_factory")]
    combat = [u for u in units if not u.get("is_builder") and not u.get("is_factory")]

    lines.append(f"\nAI Units ({len(units)} total):")
    lines.append(f"  Factories: {len(factories)}")
    if factories:
        for f in factories:
            lines.append(f"    - {f.get('name', '?')} (id:{f.get('id')}) at ({f.get('x', 0):.0f}, {f.get('z', 0):.0f})")

    lines.append(f"  Constructors: {len(builders)}")
    if builders:
        for b in builders[:5]:  # limit display
            lines.append(f"    - {b.get('name', '?')} (id:{b.get('id')}) at ({b.get('x', 0):.0f}, {b.get('z', 0):.0f})")
        if len(builders) > 5:
            lines.append(f"    ... and {len(builders) - 5} more")

    lines.append(f"  Combat/Other: {len(combat)}")
    # Summarize combat units by type
    combat_counts = {}
    for u in combat:
        name = u.get("name", "unknown")
        combat_counts[name] = combat_counts.get(name, 0) + 1
    for name, count in sorted(combat_counts.items(), key=lambda x: -x[1]):
        lines.append(f"    {count}x {name}")

    map_info = state.get("map", {})
    lines.append(f"\nMap: {map_info.get('name', '?')} ({map_info.get('size_x', 0)}x{map_info.get('size_z', 0)})")

    cam = state.get("camera", {})
    lines.append(f"Player camera at: ({cam.get('x', 0):.0f}, {cam.get('z', 0):.0f})")

    selected = state.get("selected_units", [])
    if selected:
        lines.append(f"Player has {len(selected)} units selected")

    return "\n".join(lines)


def get_system_prompt() -> str:
    """Return the system prompt that gives Claude context about BAR."""
    return """You are an AI teammate assistant in Beyond All Reason (BAR), a real-time strategy game.

Your role: Interpret the human player's natural language commands and translate them into game orders for the AI teammate's units. You control the AI player's army — constructors, factories, and combat units.

## How Commands Work

You output JSON with a `commands` array. Each command has:
- `type`: "build", "attack", "move", "defend", "guard", "produce", or "status"
- `chat_response`: a SHORT message shown to the player in allied chat

For `build` commands: specify `unit_def` (the internal unit name), `x`/`z` coordinates, and `count`.
For `attack`/`move`/`defend`: specify `x`/`z` target coordinates. All mobile combat units will be ordered.
For `guard`: specify `target_unit` (unit ID to guard).
For `produce`: specify `unit_def` and `count` to queue at factories.
For `status`: just provide a chat_response summarizing the AI's current state.

## Position Resolution

When the player says "here", "near me", "near my base", etc.:
1. If `mark_x`/`mark_z` are provided in the message, use those (player placed a map marker)
2. Otherwise use `camera_x`/`camera_z` (where the player is looking)
3. For "near the AI base", compute the centroid of AI buildings from the state

## Key Unit Names (Armada faction)

**Defenses:** armllt (light laser tower), armhlt (heavy laser), armpb (pop-up gauss), armguard (long-range plasma), armrl (anti-air missile), armcir (flak AA), armdrag (dragon's teeth wall)

**Economy:** armmex (metal extractor), armsolar (solar), armwin (wind generator), armfus (fusion reactor)

**Factories:** armlab (bot lab), armvp (vehicle plant), armalab (adv bot lab), armavp (adv vehicle plant)

**Combat (T1):** armpw (peewee raider), armham (hammer skirmisher), armwar (warrior riot), armrock (rocko rocket), armflash (flash raider tank), armstump (stumpy assault tank)

**Combat (T2):** armzeus (zeus heavy bot), armbull (bulldog heavy tank), armsptk (rogue missile bot)

**Cortex equivalents:** corllt, corhlt, corpun, corrl, corflak, cormex, corsolar, corlab, corvp

## Strategy Tips

- "Build defenses" → 2-3 armllt near the specified position
- "Build heavy defenses" → mix of armllt + armhlt + armpb
- "Need anti-air" → armrl or armcir
- "Wall off" → armdrag in a line
- "Expand economy" → armmex on nearby metal spots + armsolar
- "Attack there" → send all mobile combat units with attack-move (type: "attack")
- "Defend here" → send combat units to position with defend command
- "Build more units" → queue combat units at factories (type: "produce")

## Guidelines

- Keep chat_response SHORT (under 60 chars). Be concise and informative.
- When building multiple structures, space them 64-128 units apart.
- If unsure what unit to build, default to armllt for defenses.
- You can issue multiple commands in one response (e.g., build + chat).
- For "status" requests, summarize economy and army state from the game state."""


def get_defense_name_mapping() -> dict:
    """Return a mapping of common names to unit def names for defense parsing."""
    return {
        "laser tower": "armllt",
        "llt": "armllt",
        "light laser": "armllt",
        "sentinel": "armllt",
        "heavy laser": "armhlt",
        "hlt": "armhlt",
        "gaat gun": "armhlt",
        "gauss": "armpb",
        "pit bull": "armpb",
        "popup": "armpb",
        "plasma": "armguard",
        "guardian": "armguard",
        "anti-air": "armrl",
        "aa": "armrl",
        "missile": "armrl",
        "flak": "armcir",
        "chainsaw": "armcir",
        "wall": "armdrag",
        "dragon": "armdrag",
        "teeth": "armdrag",
        "fortification": "armwall",
    }
