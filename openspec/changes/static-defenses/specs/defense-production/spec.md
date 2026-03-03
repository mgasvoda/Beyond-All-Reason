## ADDED Requirements

### Requirement: Defense build requests through unified allocation
The system SHALL issue defense build requests through J1's unified allocation system. Defense requests SHALL have a priority level of 4, below combat production (5-6) and constructors (7), but above excess energy builds.

#### Scenario: Defense request submitted to J1
- **WHEN** the defense system determines a turret should be built and a constructor is available
- **THEN** it SHALL submit a build request to J1 with priority 4, the target defId, and the placement position

#### Scenario: Defense request deferred when higher priority pending
- **WHEN** J1 has pending combat or constructor requests at higher priority
- **THEN** the defense build request SHALL wait until higher-priority requests are fulfilled or no builder is available for them

### Requirement: Defense type selection based on enemy composition
The system SHALL select defense type based on enemy composition reported by J2. Ground turrets SHALL be the default. AA towers SHALL be mixed in when J2 reports enemy air units.

#### Scenario: Default ground turret when no air threat
- **WHEN** J2 reports no enemy air units
- **THEN** the system SHALL request only ground turret defenses

#### Scenario: AA tower mixed in against air threat
- **WHEN** J2 reports enemy air units and existing AA defense count is less than 1 per 3 ground turrets
- **THEN** the system SHALL request an AA tower as the next defense build

#### Scenario: Cheapest turret preferred early game
- **WHEN** metal income is below 15 metal/s
- **THEN** the system SHALL prefer the cheapest available ground turret (LLT equivalent)

#### Scenario: Heavier turret when economy allows
- **WHEN** metal income exceeds 25 metal/s and cheap turrets already cover key positions
- **THEN** the system MAY request heavier turrets (HLT equivalent) for high-threat locations

### Requirement: Defense budget cap
The system SHALL limit total metal invested in static defenses to a configurable percentage of cumulative metal income. The default cap SHALL be 15% of total metal income.

#### Scenario: Defense spending within budget
- **WHEN** total metal spent on defenses is below 15% of cumulative metal income
- **THEN** the system SHALL allow new defense build requests

#### Scenario: Defense spending at cap
- **WHEN** total metal spent on defenses reaches or exceeds 15% of cumulative metal income
- **THEN** the system SHALL suppress new defense build requests until income grows

#### Scenario: Budget tracked across turret deaths
- **WHEN** a defense turret is destroyed
- **THEN** the spent metal SHALL still count toward the budget (no refund), but the coverage gap MAY trigger a replacement request if budget allows

### Requirement: Economy gate for defense builds
The system SHALL only request defense builds when the economy is stable. Defense builds SHALL NOT be requested when the AI is stalling metal or energy, or when metal income is below a minimum threshold.

#### Scenario: Defense suppressed during metal stall
- **WHEN** metal income is less than metal expense
- **THEN** the system SHALL not issue any defense build requests

#### Scenario: Defense suppressed below minimum income
- **WHEN** metal income is below 8 metal/s
- **THEN** the system SHALL not issue any defense build requests regardless of other conditions

#### Scenario: Defense allowed when economy stable
- **WHEN** metal income exceeds 8 metal/s and metal income exceeds metal expense and energy income exceeds 1.1x energy expense
- **THEN** the system SHALL evaluate and potentially issue defense build requests

### Requirement: Constructor allocation for defense tasks
The system SHALL assign defense build tasks to idle constructors. The nearest idle constructor to the build site SHALL be preferred. Constructors currently assigned to higher-priority tasks (mex, energy stall fix) SHALL NOT be reassigned to defense.

#### Scenario: Nearest idle constructor assigned
- **WHEN** a defense build is approved and multiple constructors are idle
- **THEN** the system SHALL assign the constructor nearest to the build position

#### Scenario: Busy constructor not interrupted
- **WHEN** a defense build is approved but all constructors are busy with mex or energy tasks
- **THEN** the system SHALL queue the defense request and wait for a constructor to become idle

### Requirement: Defense event logging
The system SHALL emit structured JSON log events for defense decisions, using the existing `[LLMAI]` logging pattern.

#### Scenario: Defense build ordered
- **WHEN** a constructor is ordered to build a defense structure
- **THEN** the system SHALL log a `defense_order` event with: defName, position, builderUnitId, reason (e.g., "base_protection", "mex_defense")

#### Scenario: Defense placement evaluation
- **WHEN** the system evaluates placement candidates each cycle
- **THEN** the system SHALL log a `defense_eval` event with: candidate count, top candidate location and reason, budget remaining
