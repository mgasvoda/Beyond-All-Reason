Our building placement logic is weak and causing issues. We need to set out a full placement plan early on such that we can ensure consistently successful placement of buildings without overly course algorithms. Our base plan should consist of: 
    - Factories, with room for attached nano turrets
    - blocks of lightly space t1 energy collectors (ideally 6x3 wind turbines, falling back to 2x2 solars)
    - fusion reactors, close to a set of nanos for assisting with building
    - advanced fusions, also close to a set of nanos for assisting
    - advanced metal converters
    - Centralized anti-nuke
    - enough shields to cover the base
    - advanced aa towers

The prioritization logic for constructing building should remain as is - however, at the start of the game, we should pre-plan the placement of all of the requisit "blocks" of buildings. When a building comes up in the priority queue, we should select the planned position for placement. We should include fallback logic such that if placement fails due to a change since the initial planning, the block is adjusted to account for whatever popped up in place. 
    
Additional nuances: 
    - we must ensure a clear path for newly built units to leave the base
    - wind should be used over solar if the average wind speed on the map is > 14
    - I don't believe we have logic for shields yet. These are a late game thing, and can be added to the plan without adding prioritization logic for now. 