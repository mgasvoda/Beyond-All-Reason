## ADDED Requirements

### Requirement: Defense unit discovery
The system SHALL discover available defense building types by scanning constructor and commander build options at unit creation time. It SHALL classify discovered buildings into categories: ground turret, AA tower, and radar. Classification SHALL use unit properties (speed == 0, has weapons, weapon target categories) rather than hardcoded unit names.

#### Scenario: Ground turret discovered from constructor build options
- **WHEN** a constructor is created and its build options include a static building with weapons that target ground units
- **THEN** the system SHALL register that building as a ground turret defense option with its defId, metal cost, and max weapon range

#### Scenario: AA tower discovered from constructor build options
- **WHEN** a constructor is created and its build options include a static building whose weapons only target VTOL/air units
- **THEN** the system SHALL register that building as an AA tower defense option

#### Scenario: Non-defense buildings excluded
- **WHEN** a constructor build option is a factory, mex, energy structure, or nano turret
- **THEN** the system SHALL NOT classify it as a defense building

### Requirement: Threat-direction defense placement
The system SHALL place defenses between protected assets (base, mex clusters) and the direction of highest enemy threat. Placement SHALL use J2 threat grid data or estimated enemy position to determine the threat direction vector.

#### Scenario: Base defense placement toward enemy
- **WHEN** the system decides to build a base defense and J2 has an estimated enemy direction
- **THEN** the system SHALL place the turret on the side of the base facing the enemy, offset from the nearest factory or commander position toward the threat direction

#### Scenario: Mex cluster defense placement
- **WHEN** the system decides to defend a forward or isolated mex cluster
- **THEN** the system SHALL place a turret near the cluster centroid, offset toward the likely attack direction, within weapon range of the mexes

#### Scenario: Build position validation
- **WHEN** a defense placement position is selected
- **THEN** the system SHALL verify the position using `Spring.TestBuildOrder` and try offset positions (spiral pattern) if the primary position is blocked

### Requirement: Defense coverage tracking
The system SHALL track existing defense positions and their weapon ranges to avoid redundant placement. It SHALL NOT place a new turret whose weapon range substantially overlaps with an existing turret of the same type.

#### Scenario: Redundant turret avoided
- **WHEN** a candidate turret position is within 75% weapon range of an existing turret of the same category
- **THEN** the system SHALL skip that placement and evaluate the next candidate location

#### Scenario: Coverage updated on turret death
- **WHEN** a defense turret is destroyed
- **THEN** the system SHALL remove it from coverage tracking, potentially allowing a replacement to be built

### Requirement: Prioritized placement candidates
The system SHALL maintain a ranked list of placement candidates and build the highest-priority one first. Priority SHALL consider: (1) recently raided locations, (2) forward/exposed mex clusters, (3) base entry points, (4) general base perimeter.

#### Scenario: Recently raided location prioritized
- **WHEN** a friendly unit has been killed by an enemy near a mex or base within the last 60 seconds
- **THEN** the system SHALL increase the defense priority for that location

#### Scenario: Forward mex prioritized over base interior
- **WHEN** evaluating placement candidates and a mex cluster is closer to the enemy than the base center
- **THEN** the system SHALL rank that mex cluster higher than base interior positions
