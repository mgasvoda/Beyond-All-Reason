# Playbook System Design

Our current implementation is basically functional, but lacks strategic flexibility. We need the ability to handle complex game situations in a reliable way. I believe the best way to do this is by implementing a robust API that exposes a basic set of high level commands to the LLM, and translates them across more deterministic scripted logic for implementation. This reduces the amount of game knowledge the LLM has to have, increases responsiveness by keeping token outputs lower, and improves the reliability of implementations. 

There are a few types of commands I expect to want to give: 

## Movement / tactical commands

## attack here
Given a pointer (ping or camera position), immediately transition the army to "attack" state, and keep attacking that area using the standard micro methods. Optionally, focus decisionmaking on that area for determining unit counters / composition to optimize the attack. 

## defend here
Move the army into defense mode in a given area. Should probably include static defense buildup

## raid
Build a small harassing force and send them to attack a given weak point. This should be independent of the main army. 


## Macro commands

## go t2
Focus on booming eco to get up to t2, until an advanced constructor can be shared with the player

## build arty base here
Set up a strong position focused on reaching powerful long-range artillery, like rattlesnakes in t1 or lrpcs in t2.  

## shift resources to me
Concentrate on booming eco and overflow units to teammate at a low threshold

## go air
change construction to focus on mass production of fighters, add in bombers at a certain limit. 


We should build a "playbook" of these commands that wraps the complex execution between a high level API that can be called by our sidecar. Crucially, these "plays" should be complimentary to our current bot design - when not used, we should be able to smoothly fall back to default, reasonably good behavior. 


---

Enabling these requires a few changes in our current system: 
1. We should separate build order queuing into a space that can be modified by both the external sidecar adding orders and our standard bot "joint staff". This can also enable saving alternate build orders for more default plays - i.e. immediately start by focusing on hitting t2 early vs our standard t1 play. 

2. As we explore t2, we need a better system for allocating resources. Especially in the late game, resources need to be split between big projects like an lrpc, fusion, or t2 factory, continuous eco expansion, and unit production, generally in that order of priority. Our current sytem handles a continuous iteration loop of energy and build power. We need to expand this to cover when things should be turned off to enable more efficient construction of a big project, when to move to t2, build priorities in t2, and evnetually adding in t2 metal converters as a sink for extra energy. 

3. To handle game with multiple players and opponents, we need to capture the concept of a "lane" particularly for the intelligence functions of determining enemy army strength and unit composition for attack/defend logic and counters