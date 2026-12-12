# Changelog

All notable changes to ClientDevBridge are documented here.

## Unreleased

### Phase 19 — a capture waits for its own frame

- **`screenshot --mouse` captured where the pointer had been, not where it was put.** A capture
  is meant to read a frame rendered after the request, and waited for one by submitting to the
  client thread twice. But a task scheduled while another is running joins the drain already in
  progress, and the drain runs until the queue is empty -- so the pointer move, both hops and the
  framebuffer read all happened before a single frame was rendered, and every capture showed the
  hover highlight and tooltip of the previous pointer position. Separate commands are far enough
  apart for frames to pass between them, which is why nothing noticed; `--mouse` puts the input
  and the capture in one request, and it is the option whose whole purpose is to make the cursor
  deterministic. The wait is now on a rendered frame: the read is queued from the renderer's own
  per-frame hook, which puts it in the drain after that frame. The suite checks that a slot is
  highlighted in the capture that put the pointer on it, and plain in the one that took it away.

### Phase 18 — Minecraft 26.4

This branch now targets Minecraft 26.4 (NeoForge 26.4.0.19-beta, Fabric API 0.169.3+26.4, loader
0.20.1). The 26.3 line is frozen on `master-26.3`.

The toolchain had to move with it. 26.4 ships `lwjgl-jemalloc:3.4.3-mojang`, and Loom 1.15 parses
an LWJGL version by splitting on dots and reading the last part as a number, so it failed on
`"3-mojang"` before it could set Minecraft up at all. Every Loom that copes needs a newer Gradle, so
Loom is on 1.20.1, Gradle on 9.9.4 and ModDevGradle on 2.0.150, in the mod and the fixture alike.
ModDevGradle 2.0.150 runs NeoFormRuntime 2.0.31 by default, so the pin Phase 17 added for it is
gone; the resolved NeoFormRuntime and JavaSourceTransformer are the same versions as before.

26.4 gave every container slot a widget of its own, and most of the work followed from that:

- **A slot click still reaches the screen.** `slotClicked` takes the slot's `SlotWidget` now, not
  the `Slot`. It is found by reflection, so the old signature still compiled, found nothing, and
  would have failed every `slot-click` at runtime -- the one breakage here the compiler could not
  see. The widget also does work of its own on a click, so it is looked up and passed, not faked.
- **The hovered slot** is a method returning a widget rather than a field holding a slot, and it is
  overridden by the creative and recipe-book screens, so it is called -- by reflection, since an
  access transformer cannot widen an overridden method -- rather than reimplemented.
- **A snapshot no longer lists every slot twice.** The slot widgets sit among the screen's children,
  so the walk picked them up as widgets on top of the container section that already reports each
  slot in full. That cost more than space: the walk has a node budget, and a container with tens of
  thousands of slots would have spent it on slot widgets and truncated away the real widgets after
  them. They are skipped, but still counted, so every other widget keeps the path that resolves to
  it. The lean snapshot is the same 788 bytes it was on 26.3.

Two smaller changes:

- **A key press carries its keycode.** A key event holds both the scancode (which key) and the
  keycode (what it means in this layout), and text fields act on the second: an edit box deletes on
  keycode 8 and jumps to the start on Home's. The synthetic event used a placeholder keycode, so it
  was delivered and matched nothing -- Backspace did nothing in a text field. The keycode is derived
  the way SDL derives it for a real press. Typing never exercised this, so nothing caught it; the
  suite now presses Backspace and Home in the chat box. 26.4 also added a `repeat` flag, which a
  synthetic press never sets.
- `AbstractWidget.visible` is protected; `isVisible()` reads it instead.

And one fault that was not 26.4's but only surfaced with it: the Cyclops GitHub Packages Maven was
declared whether or not there were credentials for it, and Gradle answers a credentialed repository
with none set by failing the whole resolution -- including Fabric's own loader and API, which have
nothing to do with Cyclops. Every artifact had been cached until now; a version bump has to go to
the network, and that is what exposed it. The repository is only declared when credentials exist.

### Phase 17 — a slot click goes through the screen

- **A slot click goes through the screen's own `slotClicked`.** It went straight to
  `MultiPlayerGameMode` instead, which bypasses a screen that replaces vanilla's click handling —
  and ColossalChests replaces it for a reason: its menus run to tens of thousands of slots (a 9x9
  iron chest has 39402) and the vanilla container-click packet carries the slot index in a *short*,
  so it sends a packet of its own. Going round it meant the click was applied to the client's copy
  of the inventory and then discarded: on 26 with an `IllegalArgumentException: Out of range` after
  the menu had already been mutated, and on 1.21 silently, because the packet truncates there
  rather than range-checking — slot 39366 went out as -26170 and the server dropped it. Either way
  the client showed a move the server never made, until the screen was reopened. A click that
  still cannot be delivered now says so, and says the screen needs reopening, rather than surfacing
  as a handler that threw.

### Phase 16 — Minecraft 26.3

This branch now targets Minecraft 26.3 (NeoForge 26.3.0.3-beta, Fabric API 0.160.7+26.3, loader
0.19.5). The 26.2 line is frozen on `master-26.2`.

26.3 rewrote the client's windowing and input layer from GLFW to SDL, which is where nearly all of
the work went:

- **Every key was renumbered.** SDL scancodes are not GLFW key codes: `A` is 4 rather than 65, `F1`
  is 58 rather than 290, the left mouse button is 1 rather than 0, and the shift modifier bit is 3
  rather than 1. `Keys` resolved names against a hard-coded table of the old numbers, which still
  compiled and still answered every name — with the wrong key, silently. The table is gone; names
  are resolved through `InputConstants.getKey` against Minecraft's own, so the next renumbering
  does not need to be noticed. A raw integer key code still passes through and now means an SDL
  scancode, which is the reason to prefer a name.
- The protocol's mouse buttons stay 0 left, 1 right, 2 middle — that is a wire contract shared with
  every other branch — and are translated to SDL's numbering at the adapter boundary.
- `window.resize` goes through `Window.setWindowed` now that `glfwSetWindowSize` is gone, and the
  minimum size it accepts is Minecraft's own 320x240 rather than a number of ours it would have
  silently clamped.
- Mining passes the held item's own `SwingAnimation`, which 26.3 made an explicit argument; the
  default would make every tool swing like a bare hand in exactly the screenshot the swing is for.

Two behaviour changes outside the input layer:

- **A command that would not change anything is now a failure.** `gamerule x v` fails when the rule
  is already `v`, and `time set noon` fails when it is already noon. World resets applied their
  determinism rules with a checked command, so the first rule that was already right aborted the
  whole reset — which on a fresh world is most of them. Each rule is read before it is written now.
  The check still catches a renamed rule, because an unknown rule fails the query too.
- The narration collector implements `narrationTrigger()`, new on `NarrationElementOutput`.

Two problems that were not in this code at all, recorded because they will bite anyone else
building for 26.3:

- **No NeoForge 26.3 beta could be built.** ModDevGradle 2.0.141 runs NeoFormRuntime 2.0.18, which
  runs JavaSourceTransformer 2.0.6, which cannot apply an access transformer to an anonymous class.
  NeoForge 26.3 needs exactly that for `HolderSet`, and applying half of it leaves an override that
  narrows a public method to protected, so recompiling the patched sources fails. The NeoForge
  convention plugin pins NeoFormRuntime 2.0.31, which brings JST 2.0.11 and applies it.
- **The client could not start headless.** 26.3 asks SDL for an sRGB-capable framebuffer and Xvfb
  with llvmpipe offers no such config, so every render backend failed in turn and the client died
  before opening a window. The CLI now runs SDL on EGL, which does offer one.

### Phase 15 — sneak reaches the server

- **`--sneak` had never done anything.** The sneak state was written straight onto the player, but
  `KeyboardInput.tick()` recomputes it from the sneak binding at the top of every tick, and it runs
  before the same tick decides whether to tell the server about it — so the write was erased before
  anything read it, and no packet ever went out. Every block reads sneak on the server, so a
  sneaking right-click behaved exactly like a plain one: for a wrench, for a vanilla crafting
  table, for everything. `world.use` now presses the sneak binding, which is what vanilla itself
  reads, and waits for the server's copy of the player to agree before clicking — the same
  discipline the command already applied to position and rotation. It waits for the release too, so
  the command does not hand the next click a player the server still believes is sneaking.

### Phase 14 — what a smoke test of the release found

- `world.break` reports only the drops the break produced. It listed every item entity within four
  blocks, so a break in creative — where nothing can drop at all — still claimed one, naming
  whatever was lying on the floor.
- `screen.tooltip` distinguishes "there is no tooltip here" from "there is nothing here I can
  read". A tooltip a mod paints in its own `render()` is attached to nothing, so it read as absent
  while a screenshot of the same point showed it.

### Phase 13 — smaller things agents asked for

- **An end-to-end run no longer collides with other clients on the port or in `/tmp`.**
  `scripts/e2e.sh` pinned the client to port 25599 and captured output into fixed
  `/tmp/cdb-*.txt` paths, so it refused to start next to any other client and could read output
  another run wrote. The port is left to the CLI now (`CDB_PORT` still pins one), and each run gets
  its own scratch directory. The neoforge and fabric suites still run one after the other: both
  drive the same consumer, the CLI runs one client per project, and each suite begins by stopping
  that project's client.

- **`window.resize` sizes the framebuffer, not the window.** It was passing the request straight to
  GLFW, which sizes a window in screen coordinates — and on a display that scales windows, which is
  every Retina Mac and Windows above 100%, there are more framebuffer pixels behind a screen
  coordinate than one. Asking for 854x480 there produced a 1708x960 framebuffer, and with it
  screenshots, pixel coordinates and a GUI space all twice the size the same command produces on a
  headless runner: no golden image, region or documented coordinate meant the same thing on the two
  machines. The window's own two sizes give the factor, so the request is converted before GLFW
  sees it, and the wait for the resize watches the framebuffer rather than the window. The GUI
  scale limit is quoted in framebuffer pixels too, which is what it is computed from.

- **Commands run on the server thread.** They were running on whichever thread called them, which
  is the client thread for every caller here — a data race against the tick. It crashed a client
  through a `ConcurrentModificationException` in a mod's collision code, and made a command that
  read blocks back see them half-built ("No part state for part … Part container: null" for cables
  that had in fact been placed). `world.command` now reports the `thread` it ran on, because the
  only evidence of the old behaviour was a `[Render thread/ERROR]` line in a log after a crash.

- `hello` reports `toastsEnabled`. Toasts are suppressed so screenshots stay reproducible, and the
  CLI can now ask for them back — but a suppressed toast looks exactly like one that never fired,
  so the flag's state has to be readable rather than assumed.

### Phase 12 — what Everlasting Abilities found

- `input.scroll` with no screen open changes the hotbar slot instead of failing. Scrolling in the
  world has exactly one meaning and it was the one case the command refused.

- Item components are serialized through their registered codecs, the way `/data get` does. A mod's
  own data component used to render as `Object.toString` — a class name and an identity hash — which
  carries no information, and asserting on mod state is most of what a mod agent wants to do.
- `world.entity`: `world.block` for things that are not blocks. Abilities, attributes and capability
  data live on the server entity, so it goes through the same command source `/data get` uses; the
  client's own copy would answer confidently and wrongly. Takes a path, because a player's full NBT
  is tens of kilobytes.
- `screenshot` takes a `mouse` point and parks the cursor before capturing. The cursor is the one
  piece of render state `options.txt` cannot pin, and every input command moves it.

### Phase 11 — what the second cold start found

- A timed-out `wait.for expr` says what the expression actually did: how many times it ran, what it
  last answered, and its type. It used to report the screen and the world, which describe nothing an
  expression asked about — so a false expression, a throwing one and an unbound name were
  indistinguishable. An expression comparing `dev.prop` against a quoted string, which is false
  forever because `dev.prop` answers the property's own typed value, is called out by name.
- `eval` failures say **Groovy**. "Possible solutions: grep(), tap(Closure)" is baffling to someone
  who assumed the engine was JavaScript, and nothing else in the reply named the language.

### Phase 10 — what a cold start found

- `--face` and `--at` aim at the block's real voxel shape rather than at the unit cube. A slab, a
  cable or a panel occupies part of its block, so the centre of the "top face" of a unit cube is
  inside empty air above a slab — the click reached the block behind it, or nothing.
- `world.use` reports `blockEntityBefore` and `blockEntityAfter`, the block entity's synced NBT. A
  wrench turning a side, a variable card being written, a tank filling: none touch the block id or
  the block state, so every interaction that configures a machine used to read as no change at all.
- `player.hotbar` replies with what is now held, so selecting a slot does not have to be followed by
  an inventory read to find out whether it picked up the item it meant to.
- `Keys` accepts `HOTBAR_1`…`HOTBAR_9`, and `input.key` resolves through `toBinding` like
  `input.hold` already did — so the action names work for a tap as well as for a hold. A bare `"3"`
  cannot reach the number row, because it parses as a raw key code first.
- `screen.close` reports the screen in focus *after* closing rather than assuming null. A mod
  screen's `onClose` can hand focus back to the screen that opened it.
- `screenshot` echoes the region it captured, in pixels and in GUI space, when one was asked for.
- `world.break` reports `collected` beside `drops`. A drop becomes collectable ten ticks after it
  spawns, which is exactly the settle `world.break` waits out, so mining within arm's reach ends
  with the item in the player's inventory and nothing on the ground — and `drops` alone then said
  nothing dropped for a break that dropped and was picked up. It only went wrong when the timing was
  tight, which meant it went wrong on CI and not locally.

### Phase 9 — making the loop faster

- `ScriptHelpers.blocks`, `items` and `namespaces`: the registries, reachable from a script. Naming
  `BuiltInRegistries` throws — the class loader wall `dev` exists to remove — so "what does this mod
  register", the first question about an unfamiliar mod, could not be asked at all.
- `world.break` reads `broken` after the drop settle, from the same moment as `blockAfter`, so a
  reply cannot claim a break its own `blockAfter` contradicts. The mining loop's own conclusion
  survives as `predictedBroken`; a difference means the client predicted a break the server refused.
- A client kicked to a `DisconnectedScreen` says so, and quotes the reason, instead of answering
  every command with "Not in a world, run world-reset" — which is true and hides a server-side
  exception in the mod under test.

- `input.hold` reaches the mouse bindings. Attack is bound to `key.mouse.left` and `Keys` answered a
  keyboard code, so holding attack — which is how every block in the game is mined — could not be
  expressed at all, nor could holding use: eating, drinking, drawing a bow, raising a shield.
  `ATTACK`, `USE`, `PICK` and `MOUSE_LEFT`/`MOUSE_RIGHT`/`MOUSE_MIDDLE` all resolve now.
- `world.break`: mining as a composite, because how long a block takes depends on the block and the
  tool and that is the knowledge these composites exist to absorb. The destroy progress advances
  once per tick and not in a loop — looping breaks the block, since an integrated server validates
  loosely, but then the tool stops mattering. `ticks` and `drops` are reported, the latter with each
  item's position, since a drop is thrown rather than placed.
- `player.walkTo`: walking to a horizontal position, re-aimed each tick and leaving the pitch alone,
  for when the movement is the thing being tested rather than the destination.

- `player.useItem`: the right-click with nothing under the cursor, which is how a great many mods
  open an item's own screen and the one interaction that had no method — everything else takes a
  block position. It reports `aimedAt`, because a click aimed at a block interacts with the block
  and never reaches the item, and without saying so that is indistinguishable from the item doing
  nothing.
- An in-world `input.mouseClick` now settles for five ticks before reporting. It queues a key
  binding that Minecraft processes on the next tick, so reading immediately reported
  `screen: none` at the moment a click opened one.
- `ItemExtractors`: the item counterpart of `BlockExtractors`, merged into every stack description
  at once. A stack's components print through `toString`, which for a mod's own component type is a
  class name and an identity hash — so a container item full and empty described identically.
  ClientDevBridge registers the vanilla cases itself: what block a `BlockItem` places, what a
  container holds, and a damaged item's durability.

- `input.slotClick`: a container click with an explicit `ClickType`, which is the only way to
  express a shift-click. A screen works out what a click meant from the static
  `Screen.hasShiftDown()`, which reads the real GLFW keyboard state, and `Screen.mouseClicked` has
  nowhere to pass a modifier anyway — so the operation is named rather than the input it would be
  inferred from. It does not run a screen's own `slotClicked` override, which is `protected` and so
  unreachable; the alternative is a mixin on `hasShiftDown`, and this mod has none.
- `ScriptHelpers.prop` and `props`: a block's state properties by name, because the direct route
  names `BlockStateProperties` and so hits the class loader wall `dev` exists to remove. Asking for
  a property a block does not have lists the ones it does.
- `player.teleport` waits for the player to *settle*, not merely to arrive. The old condition was
  satisfied while they were still falling, so the reply described a position held for one tick and
  every screenshot after it was of somewhere else. `isAt` is unchanged — `Aim` puts the player in
  mid-air on purpose — and the new `falling` field says when the position in the reply is stale.

- `ScriptHelpers`, bound into `eval` as `dev`: `pos`, `vec`, `block`, `blockId`, `blockEntity`,
  `nbt` and `item`. The game is loaded by a transforming class loader and the script engine is not,
  so a script could not construct a `BlockPos` at all; now it does not have to name the class.
- `ScreenControl.close` presses escape rather than nulling the screen, so a screen's own exit
  handling runs: the container-close packet, and Integrated Dynamics' save-on-escape, which was
  silently discarding every value typed into an aspect settings screen.
- `EvalHandler` explains the two mistakes that are easy to make here — that the code is a script
  and not one expression, and that game classes come from `dev`.

### Phase 8 — interacting with a chosen side of a block

- `Aim`: where on a block an interaction is pointed, as both the hit result's point and face and
  the position and rotation the player needs for the ray from their eye to arrive through it.
  `screen.open` and the new `world.use` take `face` or `at`.
- `world.use`: the general right-click, for interactions that never open a screen — placing a block
  or a cable part, tools, wrenching with `sneak`. It reports the interaction's own outcome, in a
  vocabulary normalised across branches because `InteractionResult` is an enum on 1.21 and a sealed
  interface of records on 26.
- `BlockExtractors`: the counterpart of `SnapshotExtractors` for `world.block`, so a mod can say
  what distinguishes one instance of its block entity from another. A cable with a part on it and a
  bare one are otherwise identical in every field the description carries.
- `scripts/e2e-multipart.sh`: the end-to-end suite against Integrated Dynamics' cables, which is
  the only coverage of a block that resolves a click by raytracing rather than by hit result.

### Phase 1 — headless boot and screenshots

- `BridgeServer`: a localhost-only WebSocket endpoint, started from the client setup hook and only
  when `-Dclientdevbridge.enabled=true`. Implemented directly on `java.net` because Minecraft ships
  Netty without `netty-codec-http`, so `websocketx` is not on the classpath.
- A JSON-RPC 2.0 `Dispatcher` with a handler registry and the `hello` handshake.
- Handlers: `status`, `screenshot`, `wait.ticks`, `log.tail`.
- `mcadapter`: frame capture, the coordinate spaces, the tick clock, and the client-thread
  scheduling rule, isolated from the protocol and handler layers.

### Phase 0 — skeletons

- Multiloader project (Fabric and NeoForge) laid out like CyclopsMC/Flopper, for Minecraft 1.21.1.
- `e2e/consumer`: a minimal consumer mod used as the end-to-end test bed where Flopper cannot be built.

### Phase 2 — world, input and commands

- `world.reset` (programmatic creative superflat, or a committed template), `world.load`,
  `world.leave`, `world.list`, `world.command` with feedback capture, and `world.block`.
- `input.*` (mouse move/click/drag/scroll, key, type, hold), `player.*`, `screen.open` by block
  position and `screen.close`, `wait.for`.
- `screen.changed`, `world.joined` and `world.left` notifications, derived from a single per-tick
  state comparison rather than from loader-specific events.

### Phase 3 — structured snapshot and tooltips

- `screen.snapshot` with the `SnapshotExtractor` registry, extractors for the vanilla widget types,
  and `AbstractContainerScreen` slot extraction in absolute GUI space.
- `screen.tooltip`, reading the hovered slot's item tooltip or the hovered widget's attached one.

### Phase 4 — determinism and golden screenshots

- `window.resize` with GUI scale, and the determinism settings pinned in `options.txt` at launch.
- `eval` (Groovy through `javax.script`, gated behind `-Dclientdevbridge.eval=true`) and `wait --expr`.

### Phase 5 — fast iteration

- `hotswap`: recompiles the consumer and redefines changed classes in the running client over JDWP,
  distinguishing classes the JVM refused (a restart is needed) from ones not yet loaded (no action).

### Phase 6 — cloud support and agent documentation

- `docs/AGENT_WORKFLOW.md`, `docs/PROTOCOL.md`, `docs/cloud-setup.md`, a ready-to-paste consumer
  `CLAUDE.md` snippet, and a Claude Code skill.
- `scripts/cloud-setup.sh` and the verified network allowlist.
- `scripts/e2e.sh`, running the whole scenario against a real client on both loaders.
- CI: build and publish, the end-to-end suite on both loaders, and a guard that fails an
  unannounced `PROTOCOL_VERSION` change.

### Fixes from independent validation (see `validation/phase-1-6.md`)

- `world.command` now returns `success` and `value` alongside `output`, so a caller can tell a
  built scene from one that was never built; `setblock`, `give` and `command` exit non-zero when the
  game rejects them. Additive, so the protocol version is unchanged.
- `input.mouseMove` writes `MouseHandler`'s position directly instead of asking GLFW to move the
  cursor, which is ignored while the window is unfocused — as it always is under a virtual display.
  Hover highlights, hovered slots and rendered tooltips now follow synthetic mouse moves.
- `status` and `stop` probe the bridge port when no session is recorded, so an orphaned client is
  reported with its pid instead of being called "not running".
- `world.load` validates the world name before leaving the current world.
- A widget that reports an empty rectangle is marked `boundsUnknown` rather than claimed to be
  `0x0`.
- The CLI no longer prints `function toString()` for object and array `eval` results.

### Fixes found by porting forwards

Everything here was found by driving a newer Minecraft version and fixed on this branch first, as
the upmerge rule asks.

- No handler, protocol or snapshot file names a version-sensitive Minecraft member any more.
  `WorldHandler`, `WaitHandler` and `EvalHandler` were reaching into `Minecraft` directly;
  `ClientState` grew `isWorldReadyAt`, `isChunkLoaded`, `scriptBindings` and `vanillaClassLoader`,
  and they go through those. Two of the Minecraft 26.2 compile errors landed in `handler/`, which
  the layout exists to prevent.
- `screen.open` waits for its approach teleport to actually land instead of giving the round trip
  a fixed five ticks. Right after a world is created the integrated server has plenty else to do,
  and the interaction was silently rejected as out of reach.
- `status` reports `gameDir`. Which directory the client runs in is decided by the Gradle plugin
  rather than by the loader, so the CLI cannot know it before launch; this is how it checks the
  guess it pinned `options.txt` into.
- CI fails when the access widener exists and `fabric.mod.json` does not declare it. That
  combination has no runtime effect and nothing about the build says so — the mod loads, and the
  first sign is an `IllegalAccessError` from whichever widened field a caller reaches first.

### Fixes from independent validation (see `validation/phase-7.md`, `validation/phase-7-rerun.md`)

- `screen.open` skips the approach teleport when the block is already in reach. A teleport the
  player does not need is not merely wasted: the server ignores interactions from a client it is
  still waiting on a teleport confirmation from, so every repeated `open-gui` on the same block
  failed. It also compares the screen instance rather than its class name, so re-opening the same
  kind of screen is reported as having opened.
- `window.resize` applies the size and the GUI scale as separate steps, waiting for the window to
  actually change in between. GLFW delivers a resize asynchronously, so validating the scale in the
  same step measured the window that was being replaced — and rejected valid scales after having
  already applied the resize.
- `world.reset` checks the template exists before leaving and deleting the world. A typo'd name
  used to cost the caller the world they had.
- `input.mouseDrag` and `screen.tooltip` reject an off-screen point like every other input method.
  A drag dropped what it was carrying on the floor and reported success; a tooltip left the cursor
  parked outside the window, so every later snapshot reported an impossible position.
- The reported mouse position comes from the game rather than from the last position the bridge
  asked for. On a virtual display the real pointer starts at the centre of the window, so a fresh
  snapshot said "mouse at 0,0" and marked the centre slot hovered in the same breath.
- An out-of-bounds point is reported in the space the caller used, not converted into GUI space and
  then labelled "pixel".
- `world.load` says a run directory has no worlds at all rather than printing an empty list.
- `hello` carries `projectDir`, and `player.teleport` reports the position that was requested
  alongside the one the player ended up at.

## Minecraft 26.2 (`master-26`)

Upmerged from `master-26-lts`. The toolchain is unchanged; the client is not.

26.2 moved the screen, the overlay and the toasts off `Minecraft` and onto `Minecraft.gui`
(`net.minecraft.client.gui.Gui`), so `minecraft.screen` is `minecraft.gui.screen()`,
`setScreen` is `setScreenAndShow`, `getOverlay()` is `gui.overlay()` and `getToastManager()`
is `gui.toastManager()`. The main render target moved to `gameRenderer.mainRenderTarget()`, and
the GL renderer string is now `RenderSystem.getDevice().getDeviceInfo().name()`.

Two of those renames landed outside `mcadapter/` — `WorldHandler` and `EvalHandler` were reaching
into `Minecraft` themselves — which is the boundary failing, not the port. `ClientState` grew
`isWorldReadyAt`, `isChunkLoaded`, `scriptBindings` and `vanillaClassLoader`, the handlers now go
through them, and the fix was made on `master-1.21-lts` first and upmerged, as the rule says. No
handler, protocol or CLI file contains a version-sensitive Minecraft call any more.

## Minecraft 26.1.2 (`master-26-lts`)

Upmerged from `master-1.21-lts`. Everything outside `mcadapter/`, the build files and the access
widener compiled unchanged, which is what the layout exists to achieve.

The 26 toolchain: Gradle 9.3, Java 25, ModDevGradle 2 for both `loader-common` and
`loader-neoforge` (NeoGradle userdev is gone), Loom 1.15 under its new `net.fabricmc.fabric-loom`
plugin id, and access wideners in the `official` namespace.

The adapter changes the port needed:

- Reading a frame is now an asynchronous texture-to-buffer copy with a callback, and `NativeImage`
  no longer exposes PNG bytes, so encoding goes through a temporary file.
- Input arrives as `MouseButtonEvent`, `KeyEvent` and `CharacterEvent` records rather than loose
  parameters.
- `LevelSettings` is a record without game rules; difficulty and hardcore moved into
  `DifficultySettings`.
- `GameRules` moved package; `AbstractScrollWidget` became `AbstractScrollArea`;
  `AbstractWidget#getTooltip` is behind a holder; `Component.Serializer` became
  `ComponentSerialization`; `Window#getWindow` became `handle()`; `Minecraft#resizeDisplay` became
  `resizeGui()`; `Minecraft#getToasts` became `getToastManager()`; `Inventory#selected` is behind
  accessors; command permissions take a `PermissionSet`; `ResourceKey#location` became
  `identifier()`; and `GlUtil` gave way to the GPU device's implementation information.
