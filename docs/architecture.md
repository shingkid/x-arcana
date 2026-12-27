# Runtime architecture

The Mac owns the scene, simulation clock, enemies, allies, resources, and saved records.
The iPhone owns touch, motion, speech recognition, and controller feedback.
The Air 2 receives video directly from the Mac.
The Mac also accepts local keyboard movement and optional ARKit phone-position samples.

```mermaid
flowchart LR
    Phone[iPhone touch, motion, voice] -->|Bonjour + TCP| Host[Mac Encounter]
    Host --> Catalog[SpellCatalog]
    Catalog -->|validated effect| Combat[Combat + SurvivalState]
    Combat -->|snapshot + events| HUD[HUD and feedback]
    Catalog -->|accepted animation + sound| Scene[GameWorld + GameStage]
    Env[Environment JSON + scene asset] --> Scene
    Env --> Combat
    Head[Air 2 sensor helper] -->|orientation| Scene
    Scene -->|USB-C video| Glasses[Air 2 lenses]
    Host -->|state + readiness| Phone
```

## Ownership

| Module | Responsibility |
| --- | --- |
| `ControllerLink` | Framed transport, validation, stale-input rejection, reconnection |
| `ControllerSession` | Phone input lifecycle and host snapshots |
| `Encounter` | Run/setup transitions and spell dispatch |
| `SpellCatalog` | Required spell components and shared invocation metadata |
| `Combat` | Spawn timing, contacts, projectiles, damage, rewards, simulation time |
| `SurvivalState` | HP, MP, stage level, score, persistent best records |
| `SummonCombat` | Explicit allies, health, attack timing, exclusivity, status effects |
| `GameWorld` | Environment, camera, head pose, AR visibility, room effects |
| `GameStage` | SceneKit rendering, wand, HUD, setup, game-over views |
| `SpellAudio` | Mixing and simulation-timed music |
| `CharacterAnimation` | Weighted rigs and independent skeletal playback |
| `PlayerMovement` | Keyboard movement, measured phone translation, calibration, and jump rejection |
| `PhonePositionTracking` | Opt-in ARKit session, camera permission, tracking quality, and gesture suspension |

## Simulation rules

Damage occurs at simulation contact time after a reach check.
Animations never independently decide damage.
The controller cannot set health, mana, score, or enemy state.
Reconnection resumes the same run and cancels stale held gestures.
Game-over stops combat while head tracking continues.
Each zombie awards 100 score once and does not grant XP.
A stage contains eight zombies with 2 HP each, spawning eight seconds apart at level 1.
Each later level multiplies the interval by 0.9, with a two-second minimum.
Clearing a stage awards 250 score and starts a twenty-second break.
The level counts stages, starting at level 1.
At the beginning of each subsequent stage, both resource maximums increase by 10 and HP and MP refill completely.
Clearing the stage does not trigger that refill.
The run starts with 100 HP and 100 MP.
Mana regenerates at 4 MP per simulation second after a two-second delay from spending.
Touch-down captures the current wand aim as the drawing origin, without moving it to the centre.
Zombie health retains fractions so fireball can divide its 5-damage budget among all blast victims.
Distance-based weights give nearer victims a larger share.
Zombie swipes and bites each deal 1 damage at level 1, increasing by 0.5 each level.
Wand melee deals 0.5 damage; physical ally attacks deal 1 damage.
Each arrow deals 1 damage, so a full-health 2 HP zombie needs two arrows.
Lightning, ice, and devil fire breath each deal 2 damage.
Fireball divides 5 total damage across victims within a 3-metre blast.
Shield health absorbs damage before player health and has no duration.
A shield starts with 20 HP, costs 20 MP, and has a ten-second cooldown.
An active shield cannot be recast for a refill, and stage transitions do not refill it.
The devil is a winged flying ally.
The wand grip and Patronus entry share the selected casting side.
The Mac toolbar selects left or right explicitly and saves the choice locally.
Changing the hand cancels a held rune before updating the grip.
Aiming, restart, and controller reconnection preserve the setting.
Patronus runs on a curved path from that side of the foreground, applies a fifteen-second slow, then vanishes.
Idle wand motion triggers a short-range melee contact through the same authoritative combat state.
Held drawing, setup, countdowns, pauses, and weapon changes suppress or reset melee recognition.
An incompatible summon removes existing allies only after availability and mana checks pass.

Rune and voice input share one dispatcher.
Combat effects remain in the authoritative simulation.
Accepted casts trigger animation and sound.
Rejected casts do not perform the accepted animation.
Timed music follows simulation duration so pauses and restarts cannot leave it playing.

## Voice feedback

The phone uses Apple's `SFSpeechRecognizer` with the `en-US` locale.
The catalog supplies canonical phrases and recognition hints.
`VoiceCommandParser` matches these phrases in partial results and uses audio timestamps to suppress duplicate dispatch.
Additional Nyan transcription variants require a final result or a partial result that stays unchanged for 700 milliseconds.
The phone displays a bounded transcript excerpt and the last matched command separately from authoritative cast feedback.
This feature does not save transcripts or send them to the Mac.
See [voice recognition](voice-recognition.md) for matching limits and alternative engines.

## Player movement

The Mac polls Apple's Game Controller keyboard profile only while its window is active.
Without head tracking, WASD moves at 1.4 metres per second and arrow keys rotate the view.
Diagonal input is normalized, eye height stays fixed, and movement stays inside the configured floor bounds extended to include the initial camera position.
The same camera position drives enemy pursuit, melee reach, projectile origins, and shield placement.
Restart restores the camera's configured position.
Paused or restarted keyboard input requires a release before movement resumes.

Phone walking is off by default and controlled by a Mac toolbar toggle.
The host advertises optional `supportsPhonePosition` and `phoneWalkingEnabled` fields.
The phone sends the new `position` command only when the host advertises support and enables it.
Older peers therefore keep their existing commands and service identifiers.
Continuous position and idle wand samples are coalesced separately, preserving gesture and tracking-state barriers.

ARKit uses the rear camera and motion sensors to measure phone translation at approximately 30 updates per second.
Images are neither transmitted nor saved by this feature.
The host aligns the initial camera heading with the game view and applies smoothed horizontal deltas at one metre per metre.
It suppresses small jitter and rejects stale packets, large jumps, and invalid coordinates.
Limited or interrupted tracking, gestures, pauses, new origins, and reconnects rebase the position before movement resumes.
Drawing and the following 0.8 seconds suspend translation.
Head turns do not rotate an existing positional calibration.

The phone is a handheld tracking reference, so arm motion outside gesture capture can still affect position.
It is not a substitute for independently measured head position or obstacle detection.
Air 2 alone supplies no walking translation.

## Environments and AR

The environment defines its scene, floor, camera, lights, bounds, and spawn points.
Combat and companions use the same definition.
Only roots loaded from the environment asset are hidden in AR.
Runtime actors, lights, spells, and HUD remain visible.
Transparent scene pixels are presented over a black optical canvas.
The Air 2 has no camera feed in this configuration.

## Names and compatibility

The project, scheme, Swift module, helper, UI, launchers, and documentation use X Arcana or `XArcana`.
These old identifiers intentionally remain for upgrades:

- `local.emberarchive.wand` identifies the installed app and saved-data container.
- `_ember-wand._tcp` connects existing phone controllers.
- `_ember-head._tcp` connects installed head trackers.
- The helper's lock filename stays stable during an update.

Changing these identifiers requires a migration plan and paired device installation.
They are protocol and storage identifiers, not product names.
`RuntimeIdentifiers.swift` centralizes app service strings.
Original third-party titles and attribution are not renamed.

Player-facing levels identify stages, not XP progression.
Internal `wave` and `bestWave` wire and storage keys remain unchanged for compatibility.

## Build layout

One target selects the Mac host or phone controller at compile time.
Mac-only resource filters exclude models, textures, rigs, and game audio from the phone bundle.
`SyncProject.py` synchronizes source membership and resource folders without an external project-generator dependency.
Its `--check` mode fails when a new file is not registered.

## Revised summon and bow balance

The demon is invoked only by drawing a star.
It needs at least 20 MP to appear, has no upfront charge, and drains 20 MP per simulation second.
Mana regeneration pauses while it is active.
It disappears after five simulation seconds or when mana runs out.
Nyan needs 20 zombie defeats before every cast, including the first, and still costs 80 MP.
One living zombie becomes one cat; queued zombies do not produce extra cats.
Zombie spawning pauses during the 27-second curse, then resumes after the current level's spawn interval.
King arrivals and attacks continue during the curse.
Only transformed zombies disappear at the song boundary.
The glasses show Nyan progress out of 20.
The bow has a 0.5-second reload and uses tighter hitboxes and less aim assistance.

Zombie health bars sit below their names and face the player.
The two sections each represent 1 HP and one bow hit.
Spell and ally damage also update the bars, including partial sections.
Bars disappear on death and during Nyan transfiguration.

## Demon King and later levels

Levels 1 to 9 contain zombie stages.
Level 10 replaces the horde with one winged demon boss with 30 HP.
Entering level 10 grants 20 maximum HP and MP instead of 10.
Both resources refill to 200 for the boss fight.
He flies slowly around the arena and signals attacks before contact.
Each claw deals 4 damage, the ground slam deals 8, and fire breath deals 6.
The boss has a continuous health bar and numeric HP above him.
Arrows always deal 1 damage, including against the boss (30 hits from full health).
Nyan transforms zombies only; kings remain hostile during the curse.
The first king defeated permanently unlocks the star summon.
Each king awards 1,000 score; clearing all live and queued enemies awards another 250.
The run continues after level 10.
Dying, reaching level 10, and drawing a star do not unlock it.
Restart and Reset scores retain this unlock.
After unlocking, the friendly demon keeps its 20 MP per second drain and five-second lifetime.

| Level | Demon Kings | Zombies |
| --- | ---: | ---: |
| 10 | 1 | 0 |
| 11 | 1 | 2 |
| 12 | 1 | 4 |
| 13 | 1 | 6 |
| 14 | 1 | 8 |
| 15 to 19 | 2 | 8 |
| 20 to 24 | 3 | 8 |
| 25 to 29 | 4 | 8 |

Add one king every five levels after level 10.
Up to three kings are active together; further kings wait in the spawn queue.
King arrivals are at least four seconds apart, and the existing zombie spawn interval still applies.
A level clears only after every live and queued enemy is defeated.
The twenty-second break and full resource refill then lead into the next level.
Each resource maximum increases by 10 again after level 10: level 11 starts at 210 HP and MP.
