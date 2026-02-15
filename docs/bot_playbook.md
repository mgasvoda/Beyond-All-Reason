🛠️ The Bot Playbook: Strategic Commands
1. The "Shadow Strike" (Bomber Run)

Objective: Cripple enemy Energy production or Tech-2 (T2) labs in the backline.

    The Play: The bot pauses production of front-line units to mass 10–15 Bombers (Cortex Shadows or Armada Phoenixes).

    Execution: * Pathing: Units are ordered to fly along the extreme edges of the map to avoid radar and AA "porc" (static defense).

        Targeting: The bot uses the Wait (W) command to gather the fleet. Once the quota is met, it issues an Area Attack or Line Attack on the enemy's highest-value energy structures (Fusion Reactors or Afus).

        The Micro: If the bot detects AA fire, it triggers a "Split" command to minimize splash damage.

2. The "Lazarus Loop" (Combat Reclamation)

Objective: Maintain a resource advantage by "eating" the enemy’s graveyard.

    The Play: A dedicated squad of Resurrection Bots (Armada Lazarus or Cortex Rectifiers) is assigned to follow the main army.

    Execution: * Command: Set the Resurrection bots to Repeat + Area Reclaim/Resurrect.

        Tactics: As the front line advances, these bots immediately turn fallen enemy T2/T3 units into friendly assets or raw metal. This creates a "snowball" effect where the bot's economy grows the more it fights.

3. The "Sheldon Shovel" (Long-Range Kite)

Objective: Break entrenched "porcupine" (static defense) positions without losing expensive units.

    The Play: A mass of long-range skirmishers (Sheldons for Armada or Maces/Welder variants for Cortex) supported by Radar Jammers.

    Execution:

        Command: The bot maintains a strict "Attack-Move" leash, maintaining a distance of exactly R−50 (where R is the unit's max range).

        Intel: A Radar Jammer (Armada Eraser) is kept in the center of the formation to hide the exact unit count from the enemy, preventing them from timing a counter-artillery strike.

4. The "Tick/Pawn Swarm" (Distraction Raid)

Objective: Force the enemy to pull their Commander or main army away from the front line.

    The Play: Continuous production of the cheapest T1 units (Ticks or Pawns) sent to multiple different map quadrants simultaneously.

    Execution:

        Pathing: The bot calculates 3-4 separate paths to the enemy's furthest metal extractors (mex).

        Impact: Even if 80% of the units die, the remaining 20% can force the enemy to spend 500+ metal on static defense in the backline, slowing their T2 transition.

🛡️ Unit Counter & Strategy Matrix
Strategy	Primary Unit	Countered By	Map Type
Bomber Run	Shadow / Phoenix	Flak / Fighters	Large / Open
Porc & Push	Beamer / LLT	Artillery / Rockets	Choke Points
Stealth Raid	Hound / Fiend	Radar / Perimeter Cam	Forested / Hilly
T3 Juggernaut	Behemoth / Titan	Tactical Nukes / EMP	Late Game Flat
📈 Advanced Macro Logic

To make these commands effective, the bot should monitor specific "Triggers":

    Eco-Check: If Metal Income > 50/sec, trigger T3 Transition.

    Threat-Check: If enemy Air Lab detected, trigger AA-Creep (building mobile AA units into every squad).

    Stall-Check: If front line hasn't moved for 120 seconds, trigger Artillery Barrage or Bomber Run.