#!/usr/bin/env bash
#
# End-to-end test: build the mod, launch a real dev client, and drive it through the CLI.
#
# The consumer under test is, in order of preference:
#   1. $CDB_CONSUMER_DIR, if set
#   2. a checkout of CyclopsMC/Flopper on the branch matching this one, when the CyclopsMC
#      GitHub Packages Maven is reachable (Flopper needs CyclopsCore, which lives there) and that
#      branch is on the same Minecraft version as this one
#   3. e2e/consumer, the minimal fixture in this repository
#
# Flopper is the better test bed — it is a real Cyclops multiloader mod, and its in-world fluid
# rendering gives golden screenshots something meaningful to catch. It cannot be built without
# package credentials, though, so the fixture is what keeps this runnable everywhere.
#
# Usage: scripts/e2e.sh [neoforge|fabric]

set -euo pipefail

LOADER="${1:-neoforge}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLOPPER_BRANCH="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
FLOPPER_DIR="$ROOT/e2e/flopper"
# A port only when one was asked for. Left to itself the CLI takes the first free one, so the suite
# does not fail on a port some other client on this machine already holds. That does not make the
# neoforge and fabric suites safe to overlap: both drive the same consumer, the CLI runs one client
# per project, and this script starts by stopping whatever client the consumer already has.
PORT_ARGS=()
if [[ -n "${CDB_PORT:-}" ]]; then
  PORT_ARGS=(--port "$CDB_PORT")
fi
# One scratch directory per run, so a run never reads captured output that another run wrote and
# fails on findings that belong to it.
RUNTMP="$(mktemp -d "${TMPDIR:-/tmp}/cdb-e2e-XXXXXX")"

cd "$ROOT"

log() { printf '\n=== %s ===\n' "$*"; }
fail() { printf '\nFAILED: %s\n' "$*" >&2; exit 1; }

# True when the CyclopsMC packages Maven answers for a CyclopsCore artifact.
cyclopscore_reachable() {
  local url="https://maven.pkg.github.com/CyclopsMC/packages/org/cyclops/cyclopscore/"
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -L --max-time 20 \
    -u "${MAVEN_USERNAME:-x}:${MAVEN_KEY:-${GITHUB_TOKEN:-}}" "$url" 2>/dev/null || echo 000)"
  [[ "$code" != "401" && "$code" != "403" && "$code" != "000" ]]
}

# The Minecraft version a project builds against, from its gradle.properties.
minecraft_version_of() {
  sed -n 's/^minecraft_version=//p' "$1/gradle.properties" 2>/dev/null | head -1 || true
}

# Flopper only tests this build when it is on the same Minecraft version. Its branch of the same
# name moves to a new version on its own schedule, and until it has, the CLI resolves the released
# bridge for Flopper's version instead of the one just published -- so every phase would pass or
# fail on a mod this commit did not build, and a new version's own test changes would fail against
# the old one.
flopper_matches() {
  local ours theirs
  ours="$(minecraft_version_of "$ROOT")"
  theirs="$(minecraft_version_of "$FLOPPER_DIR")"
  [[ -n "$ours" && "$ours" == "$theirs" ]] && return 0
  echo "Flopper's $FLOPPER_BRANCH is on Minecraft ${theirs:-unknown} and this branch on ${ours:-unknown}," \
    "so the suite runs against e2e/consumer until Flopper catches up." >&2
  return 1
}

resolve_consumer() {
  if [[ -n "${CDB_CONSUMER_DIR:-}" ]]; then
    echo "$CDB_CONSUMER_DIR"
    return
  fi
  # An existing checkout is only usable if CyclopsCore is still resolvable: a stale clone left
  # behind by a run that had credentials would otherwise poison every later run without them.
  if [[ -d "$FLOPPER_DIR" ]] && cyclopscore_reachable; then
    git -C "$FLOPPER_DIR" fetch --depth 1 origin "$FLOPPER_BRANCH" >/dev/null 2>&1 || true
    git -C "$FLOPPER_DIR" checkout -q "$FLOPPER_BRANCH" 2>/dev/null || true
    if flopper_matches; then
      echo "$FLOPPER_DIR"
      return
    fi
    echo "$ROOT/e2e/consumer"
    return
  fi
  # Only try Flopper when CyclopsCore is genuinely resolvable. Cloning Flopper always works -- it
  # is a public repository -- but building it needs CyclopsCore from the CyclopsMC GitHub Packages
  # Maven, which requires credentials. Probing the artifact itself is the only reliable check:
  # having a token in the environment says nothing about whether it can read packages.
  if cyclopscore_reachable && \
     git clone --depth 1 --branch "$FLOPPER_BRANCH" https://github.com/CyclopsMC/Flopper "$FLOPPER_DIR" >/dev/null 2>&1 && \
     flopper_matches; then
    echo "$FLOPPER_DIR"
    return
  fi
  echo "$ROOT/e2e/consumer"
}

CONSUMER="$(resolve_consumer)"
CLI="${CDB_CLI:-clientdevbridge}"

log "Configuration"
echo "loader:   $LOADER"
echo "consumer: $CONSUMER"
echo "branch:   $FLOPPER_BRANCH"
echo "cli:      $CLI"

log "Publishing the mod to mavenLocal"
./gradlew publishToMavenLocal --no-daemon --console=plain -q

cleanup() {
  "$CLI" --project "$CONSUMER" stop >/dev/null 2>&1 || true
  rm -rf "$RUNTMP"
}
trap cleanup EXIT

# A client left behind by an earlier run would make `start` refuse; a run should be able to
# begin from any state.
"$CLI" --project "$CONSUMER" stop >/dev/null 2>&1 || true

log "doctor"
"$CLI" --project "$CONSUMER" doctor --loader "$LOADER" --no-network || fail "doctor reported a problem"

log "start ($LOADER, headless)"
"$CLI" --project "$CONSUMER" start --loader "$LOADER" ${PORT_ARGS[@]+"${PORT_ARGS[@]}"} --timeout 900 \
  || fail "the client did not come up"

log "status"
"$CLI" --project "$CONSUMER" status

log "Phase 1: screenshot the title screen"
TITLE_PNG="$("$CLI" --project "$CONSUMER" screenshot --name e2e-title --quiet)"
[[ -f "$TITLE_PNG" ]] || fail "no screenshot was written"
# A single flat colour means nothing was rendered; a real title screen has many. Counting them
# needs a PNG decoder, and the only one around is the CLI's own `pngjs` -- this repository has no
# node_modules of its own. Node resolves from the CLI's installation directory, so point it there;
# when the CLI is a wrapper script or a checkout that resolution can fail, and the run falls back
# to the file size, which separates the two cases just as well: a flat 854x480 image deflates to
# well under a kilobyte, a rendered title screen to hundreds of them.
CLI_DIR="$(dirname "$(readlink -f "$(command -v "$CLI")" 2>/dev/null || echo "$CLI")")"
COLOURS="$(cd "$CLI_DIR" && node -e '
const fs = require("fs");
const { PNG } = require("pngjs");
const png = PNG.sync.read(fs.readFileSync(process.argv[1]));
const seen = new Set();
for (let i = 0; i < png.data.length; i += 4) {
  seen.add((png.data[i] << 16) | (png.data[i + 1] << 8) | png.data[i + 2]);
  if (seen.size > 200) break;
}
console.log(seen.size);
' "$TITLE_PNG" 2>/dev/null || echo "")"
if [[ -n "$COLOURS" ]]; then
  [[ "$COLOURS" -gt 50 ]] || fail "the title screenshot has only $COLOURS distinct colours, so nothing rendered"
  echo "title screen: $TITLE_PNG ($COLOURS+ distinct colours)"
else
  BYTES="$(wc -c < "$TITLE_PNG")"
  [[ "$BYTES" -gt 20000 ]] || fail "the title screenshot is only $BYTES bytes, so nothing rendered"
  echo "title screen: $TITLE_PNG ($BYTES bytes; no PNG decoder available, so size was checked instead)"
fi

log "Phase 4: pin the window for reproducible screenshots"
"$CLI" --project "$CONSUMER" resize --width 854 --height 480 --gui-scale 2 | tee "$RUNTMP"/cdb-resize.txt
grep -q "854x480px" "$RUNTMP"/cdb-resize.txt || fail "the window did not resize to 854x480"
grep -q "scale 2" "$RUNTMP"/cdb-resize.txt || fail "the GUI scale was not pinned to 2"
# What the resize reports is the framebuffer, and this is the capture that proves it was not the
# window: on a display that scales windows -- any Retina Mac, Windows above 100% -- there are more
# pixels behind an 854x480 window than 854x480, and a client sized by the window renders every
# screenshot, region and GUI coordinate at twice the size a headless runner produces.
PINNED_SHOT="$("$CLI" --project "$CONSUMER" screenshot --name e2e-pinned-size)"
grep -q "^854x480 px" <<< "$PINNED_SHOT" \
  || fail "the pinned window did not capture 854x480 pixels, but: $(head -1 <<< "$PINNED_SHOT")"

log "Phase 2: create a world and place blocks"
"$CLI" --project "$CONSUMER" world-reset
"$CLI" --project "$CONSUMER" setblock 0 4 2 minecraft:crafting_table
"$CLI" --project "$CONSUMER" setblock 2 4 2 minecraft:chest
"$CLI" --project "$CONSUMER" command "setblock -2 4 2 minecraft:lava"
"$CLI" --project "$CONSUMER" give minecraft:diamond 5
"$CLI" --project "$CONSUMER" block 0 4 2 | grep -q crafting_table || fail "the crafting table was not placed"

log "Phase 3: open and inspect the crafting GUI"
"$CLI" --project "$CONSUMER" open-gui 0 4 2
"$CLI" --project "$CONSUMER" wait --screen CraftingScreen --timeout 5000 || fail "the crafting screen did not open"
"$CLI" --project "$CONSUMER" snapshot | tee "$RUNTMP"/cdb-snapshot.txt
grep -q "CraftingScreen" "$RUNTMP"/cdb-snapshot.txt || fail "the snapshot does not report a CraftingScreen"
grep -q "46 slots" "$RUNTMP"/cdb-snapshot.txt || fail "the snapshot does not report the 46 CraftingMenu slots"
grep -q "minecraft:diamond x5" "$RUNTMP"/cdb-snapshot.txt || fail "the snapshot does not show the given diamonds"

log "Phase 3: tooltips"
"$CLI" --project "$CONSUMER" tooltip --at "$(grep -o 'minecraft:diamond x5 @([0-9]*,[0-9]*)' "$RUNTMP"/cdb-snapshot.txt | grep -o '[0-9]*,[0-9]*')" \
  | grep -qi diamond || fail "no diamond tooltip"

log "Phase 3: click a widget by path and confirm the screen reacted"
BEFORE_LEFT="$(grep -o 'at ([0-9]*,[0-9]*)' "$RUNTMP"/cdb-snapshot.txt | head -1)"
# The path is read out of the snapshot rather than written down. It used to be children[0], which
# stopped being the recipe-book button when Minecraft 26.4 put the slot groups among the screen's
# children ahead of it -- the click then landed on a slot group and did nothing. Finding it by its
# label keeps this testing a click by path without betting on where the path is. The "|| true"
# is what lets the line below say so when there is none: under pipefail a grep that matches
# nothing fails the assignment, and the suite would stop here without a word.
RECIPE_PATH="$(grep -F '"Recipe Book"' "$RUNTMP"/cdb-snapshot.txt | grep -o '/root/children\[[0-9]*\]' | head -1 || true)"
[[ -n "$RECIPE_PATH" ]] || fail "the snapshot has no Recipe Book widget to click"
"$CLI" --project "$CONSUMER" click --widget "$RECIPE_PATH"
"$CLI" --project "$CONSUMER" snapshot > "$RUNTMP"/cdb-snapshot2.txt
AFTER_LEFT="$(grep -o 'at ([0-9]*,[0-9]*)' "$RUNTMP"/cdb-snapshot2.txt | head -1)"
[[ "$BEFORE_LEFT" != "$AFTER_LEFT" ]] || fail "clicking the recipe-book button changed nothing (was $BEFORE_LEFT)"
echo "container moved $BEFORE_LEFT -> $AFTER_LEFT"

log "Phase 3: inspect-gui composite"
"$CLI" --project "$CONSUMER" close-screen
"$CLI" --project "$CONSUMER" inspect-gui 2 4 2 --name e2e-chest | tail -3

log "Phase 4: golden screenshot of the world"
"$CLI" --project "$CONSUMER" close-screen
# Lava's texture animates every frame, and no game rule stops it, so it is taken out of the golden
# scene entirely. Clearing the whole volume rather than the one block matters: lava spreads, so
# removing where it was placed leaves the flow behind. A scene that genuinely needs an animated
# block wants --threshold or a --region that excludes it; see docs/AGENT_WORKFLOW.md.
"$CLI" --project "$CONSUMER" command "fill -8 4 -8 8 8 8 minecraft:air"
"$CLI" --project "$CONSUMER" setblock 0 4 2 minecraft:crafting_table
"$CLI" --project "$CONSUMER" setblock 2 4 2 minecraft:chest
"$CLI" --project "$CONSUMER" wait --ticks 20
"$CLI" --project "$CONSUMER" teleport 0 5 6 --yaw 180 --pitch 20
"$CLI" --project "$CONSUMER" wait --ticks 10
# Advancement announcements are off, and command feedback never reaches chat because commands run
# through a collecting source -- but the server can still put a line there, and a chat line stays up
# for ten seconds. `compare --update` and the `compare` after it are two captures a moment apart, so
# anything transient in that window makes a golden fail against itself: seen once on 26 as
# "ClientDevBridge has made the advancement [Diamonds!]" landing between the two. Two hundred ticks
# is one chat lifetime, which is what it takes for the frame to be genuinely still.
# No assertion on a specific rule here: the names differ between branches -- 26 renamed every one --
# and `world-reset` above already proves the whole set applied, because applyDeterminism checks each
# rule and fails the reset on any that does not.
"$CLI" --project "$CONSUMER" wait --ticks 200
"$CLI" --project "$CONSUMER" compare e2e-scene --update
"$CLI" --project "$CONSUMER" compare e2e-scene || fail "a golden image did not match itself"
# And confirm the comparison can actually fail, so a passing run means something.
"$CLI" --project "$CONSUMER" look --yaw 0 --pitch 0
"$CLI" --project "$CONSUMER" wait --ticks 5
if "$CLI" --project "$CONSUMER" compare e2e-scene >/dev/null 2>&1; then
  fail "the comparison passed after the camera moved, so it proves nothing"
fi
echo "compare correctly detected a changed scene"

log "Phase 3: aiming an interaction at a point on a block"
# A chiseled bookshelf routes a right-click to one of six slots by where on its front face the hit
# landed, which is the same mechanism a multipart block uses to pick a part -- and vanilla, so this
# runs on every branch with no extra mod. Without --at every click would land dead centre and only
# ever reach one slot.
"$CLI" --project "$CONSUMER" setblock 4 4 2 "minecraft:chiseled_bookshelf[facing=south]"
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:book 6" >/dev/null
"$CLI" --project "$CONSUMER" use 4 4 2 --at 4.2,4.8,3
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:book 6" >/dev/null
"$CLI" --project "$CONSUMER" use 4 4 2 --at 4.8,4.2,3
"$CLI" --project "$CONSUMER" block 4 4 2 | tee "$RUNTMP"/cdb-shelf.txt
TOP="$(grep -oE 'slot_[012]_occupied=true' "$RUNTMP"/cdb-shelf.txt | wc -l)"
BOTTOM="$(grep -oE 'slot_[345]_occupied=true' "$RUNTMP"/cdb-shelf.txt | wc -l)"
[[ "$TOP" -ge 1 && "$BOTTOM" -ge 1 ]] \
  || fail "aiming at two different points filled $TOP top and $BOTTOM bottom slots; --at is not routing the click"
echo "two different aim points reached two different rows"

log "Phase 3: aiming at a face places against that face"
# Which face a placement lands on comes from the hit result, so this is the half of aiming that a
# multipart mod uses to choose which side of a cable a part goes on.
"$CLI" --project "$CONSUMER" setblock 6 4 2 minecraft:stone
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:torch 4" >/dev/null
"$CLI" --project "$CONSUMER" use 6 4 2 --face north
"$CLI" --project "$CONSUMER" block 6 4 1 | grep -q "minecraft:.*torch" \
  || fail "--face north did not place the torch on the north side"
# Standing on the right side is the half of aiming that a raytrace-resolved block depends on, and
# it is not visible in the placement alone -- so assert it directly rather than infer it.
"$CLI" --project "$CONSUMER" eval "player.getZ() < 2 && player.getXRot() > -45" | grep -q true \
  || fail "approach did not put the player north of the block, looking at it"
echo "the torch landed north, and the player stood north to put it there"
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:air" >/dev/null

log "Phase 3: --sneak reaches the server"
# Sneak is read on the *server* -- a block's use is skipped there when the player is sneaking and
# holding something -- so a sneak the client keeps to itself does nothing at all. It did nothing at
# all for a long time: the sneak state used to be written straight onto the player, and
# KeyboardInput.tick recomputes that from the sneak binding at the top of every tick, before the
# same tick decides whether to tell the server. The write was erased before anything read it.
#
# The assertion is the difference between the two clicks, because either one alone is explainable:
# a crafting table opens its screen for a plain right-click and places the held block instead for a
# sneaking one, and only the server can make that choice.
"$CLI" --project "$CONSUMER" setblock 8 4 2 minecraft:crafting_table
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:stone 64" >/dev/null
"$CLI" --project "$CONSUMER" use 8 4 2 --face north | tee "$RUNTMP"/cdb-nosneak.txt
grep -q "CraftingScreen" "$RUNTMP"/cdb-nosneak.txt \
  || fail "a plain right-click on the crafting table did not open its screen, so the sneak comparison proves nothing"
"$CLI" --project "$CONSUMER" close-screen >/dev/null
"$CLI" --project "$CONSUMER" block 8 4 1 | grep -q "minecraft:air" \
  || fail "a plain right-click placed a block, so the sneak comparison proves nothing"

"$CLI" --project "$CONSUMER" use 8 4 2 --face north --sneak | tee "$RUNTMP"/cdb-sneak.txt
if grep -q "CraftingScreen" "$RUNTMP"/cdb-sneak.txt; then
  fail "--sneak still opened the crafting screen, so the sneak never reached the server"
fi
"$CLI" --project "$CONSUMER" block 8 4 1 | grep -q "minecraft:stone" \
  || fail "--sneak did not place the held block against the crafting table"
# And it is released again on the way out, on the server as well as the client. Leaving the server
# believing sneak is held would silently change the next click someone makes.
"$CLI" --project "$CONSUMER" eval \
  "server.getPlayerList().getPlayer(player.getUUID()).isShiftKeyDown() || mc.options.keyShift.isDown()" \
  | grep -q false || fail "sneak was still held after the use returned"
echo "--sneak changed what the server did with the click, and let go afterwards"
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:air" >/dev/null

log "Phase 3: shift-clicking a slot moves the stack"
# A screen decides what a click meant from the real keyboard state, which synthetic input cannot
# reach, so the operation is named instead. This is the assertion that would have caught the gap:
# the item has to leave the player inventory and arrive in the chest, in one command.
"$CLI" --project "$CONSUMER" setblock 8 4 2 minecraft:chest
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:diamond 5" >/dev/null
"$CLI" --project "$CONSUMER" open-gui 8 4 2 >/dev/null
# The hotbar slot the held stack is in, as the container numbers it, read rather than assumed.
HELD_SLOT="$("$CLI" --project "$CONSUMER" --json snapshot \
  | python3 -c "import json,sys; print(next(s['index'] for s in json.load(sys.stdin)['container']['slots'] if s['item'] == 'minecraft:diamond'))")"
[[ -n "$HELD_SLOT" ]] || fail "the diamonds are not in the chest screen's slot list"
"$CLI" --project "$CONSUMER" slot-click "$HELD_SLOT" --type quick_move
MOVED="$("$CLI" --project "$CONSUMER" --json snapshot \
  | python3 -c "
import json,sys
# Looked up by 'index', not by position: --json omits the empty slots, so the array is not the
# dense grid it used to accidentally be.
s = {x['index']: x for x in json.load(sys.stdin)['container']['slots']}
print(s.get($HELD_SLOT, {}).get('item'), s.get(0, {}).get('item'))")"
[[ "$MOVED" == "None minecraft:diamond" ]] \
  || fail "quick_move left the slots as '$MOVED'; the stack did not move into the chest"
echo "quick_move moved the stack out of the inventory and into the container"
# --json omits the empty slots, which is most of a container: the same screen is an order of
# magnitude smaller than it used to be, and --include-empty still has every rectangle.
LEAN="$("$CLI" --project "$CONSUMER" --json snapshot | wc -c)"
FULL="$("$CLI" --project "$CONSUMER" --json snapshot --include-empty | wc -c)"
[[ "$LEAN" -lt "$FULL" ]] || fail "--json is not smaller than --include-empty ($LEAN vs $FULL)"
"$CLI" --project "$CONSUMER" --json snapshot \
  | python3 -c "import json,sys; c=json.load(sys.stdin)['container']; sys.exit(0 if c['slotCount'] > len(c['slots']) else 1)" \
  || fail "slotCount should say how many slots there are when the empty ones are omitted"
echo "the lean snapshot is $LEAN B against $FULL B with every empty slot"
"$CLI" --project "$CONSUMER" close-screen >/dev/null

log "Phase 3: using the item in your hand"
# Every other use command takes a block position, so a mod whose entry point is an item had no
# command at all. A writable book is the vanilla item that opens a screen on use.
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:writable_book 1" >/dev/null
# Aimed at the sky: a right-click at a block interacts with the block and never reaches the item,
# which is what a player gets and the likeliest reason an item looks like it did nothing.
"$CLI" --project "$CONSUMER" look --pitch -90 >/dev/null
"$CLI" --project "$CONSUMER" use-item --wait-screen | tee "$RUNTMP"/cdb-use-item.txt
grep -q "BookEditScreen" "$RUNTMP"/cdb-use-item.txt || fail "use-item did not open the book"
# The other side of --wait-screen: an item that opens nothing has to fail, after waiting, rather
# than passing. (No vanilla item opens a *server* container on use, so that half -- the one that
# made the flag look broken against Everlasting Abilities -- is only covered by hand.)
"$CLI" --project "$CONSUMER" close-screen >/dev/null
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:stone 1" >/dev/null
QUIET="$("$CLI" --project "$CONSUMER" use-item --wait-screen 2>&1 || true)"
grep -q "No screen opened" <<<"$QUIET" || fail "--wait-screen passed for an item that opens nothing: $QUIET"
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:writable_book 1" >/dev/null
"$CLI" --project "$CONSUMER" close-screen >/dev/null
# open-gui with no coordinates is the same thing, so the wait-for-screen composite works for items.
"$CLI" --project "$CONSUMER" open-gui | grep -q "BookEditScreen" || fail "open-gui with no block did not use the held item"
"$CLI" --project "$CONSUMER" close-screen >/dev/null
# And the in-world click has to report the screen it opened. It queues a key binding processed on
# the next tick, and reading before that reported 'screen: none' at the moment it opened one.
"$CLI" --project "$CONSUMER" click --at 213,120 --button 1 | grep -q "BookEditScreen" \
  || fail "an in-world click still reports the state before the game acted on it"
echo "an item opens its screen, by three routes, and each says so"
# And a use aimed at a block says why the item was not reached, rather than reporting nothing.
"$CLI" --project "$CONSUMER" close-screen >/dev/null
"$CLI" --project "$CONSUMER" look --at 8,4,2 >/dev/null
AIMED="$("$CLI" --project "$CONSUMER" use-item 2>&1 || true)"
grep -q "aimed at block" <<<"$AIMED" || fail "use-item did not report what took the click: $AIMED"
echo "a use aimed at a block says so"
"$CLI" --project "$CONSUMER" close-screen >/dev/null
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:air" >/dev/null

log "Phase 3: a container item says what is inside it"
# The components field is a toString, which for a container is unreadable -- so a full shulker box
# and an empty one used to describe identically. This is the item counterpart of BlockExtractors.
"$CLI" --project "$CONSUMER" command 'give @s minecraft:shulker_box[minecraft:container=[{slot:0,item:{id:"minecraft:diamond",count:3}}]] 1' >/dev/null
INSIDE="$("$CLI" --project "$CONSUMER" --json inventory \
  | python3 -c "import json,sys; print(next((json.dumps(s.get('details')) for s in json.load(sys.stdin)['slots'] if s['item'] == 'minecraft:shulker_box'), 'missing'))")"
grep -q "minecraft:diamond x3" <<<"$INSIDE" \
  || fail "the shulker box's contents are not described: $INSIDE"
grep -q '"places": "minecraft:shulker_box"' <<<"$INSIDE" \
  || fail "the block a BlockItem places is not described: $INSIDE"
echo "a container item reports its contents"

log "Phase 3: mining a block in survival, and picking up what it drops"
# The whole chain a player goes through, and the one that had no commands at all: attack is bound
# to a mouse button, so holding it -- which is how every block in the game is broken -- could not
# be expressed. Nor could holding use, which is eating, drinking, drawing a bow and shields.
# Into the hand, not just the inventory: `give` finds a free slot and leaves the selection alone,
# and mining cobblestone bare-handed works and drops nothing.
"$CLI" --project "$CONSUMER" command "item replace entity @s weapon.mainhand with minecraft:diamond_pickaxe 1" >/dev/null
"$CLI" --project "$CONSUMER" setblock 0 4 2 minecraft:cobblestone >/dev/null
"$CLI" --project "$CONSUMER" command "gamemode survival" >/dev/null
"$CLI" --project "$CONSUMER" teleport 0 4 0 >/dev/null
"$CLI" --project "$CONSUMER" break 0 4 2 | tee "$RUNTMP"/cdb-break.txt
# Either outcome counts, because which one happens is a race the caller does not control: a drop
# becomes collectable ten ticks after it spawns, which is exactly the settle the mod waits out, so
# mining within arm's reach ends with the item either on the ground or already in hand. Demanding
# the first is what failed on CI while passing here.
grep -qE "(dropped|picked up) minecraft:cobblestone" "$RUNTMP"/cdb-break.txt \
  || fail "breaking the cobblestone produced neither a drop nor a pickup"
# The tick count is what says this was mining rather than the block being removed: a diamond
# pickaxe takes a handful of ticks on cobblestone, and zero would mean something else happened.
BROKE_IN="$(grep -oE 'in [0-9]+ ticks' "$RUNTMP"/cdb-break.txt | grep -oE '[0-9]+')"
[[ "$BROKE_IN" -ge 2 ]] || fail "the block broke in $BROKE_IN ticks, which is not mining"
# And a diamond pickaxe is fast. Bare-handed cobblestone takes about two hundred ticks and drops
# nothing, so a large number here means the tool never reached the player's hand.
[[ "$BROKE_IN" -le 60 ]] || fail "$BROKE_IN ticks is bare-handed; the pickaxe was not held"
# The drop is thrown, so it lands a block or two away -- which is why its position is reported.
# When it was collected during the settle there is no position and nothing to walk to, and the
# assertion that matters -- the cobblestone reached the player -- is the same either way.
DROP_AT="$(grep -oE 'at [-0-9.]+, [-0-9.]+, [-0-9.]+' "$RUNTMP"/cdb-break.txt | sed 's/at //')"
if [[ -n "$DROP_AT" ]]; then
  "$CLI" --project "$CONSUMER" walk-to "$(cut -d, -f1 <<<"$DROP_AT")" "$(cut -d, -f3 <<<"$DROP_AT")"
  HOW="walked to the drop and picked it up"
else
  HOW="picked the drop up where it stood"
fi
"$CLI" --project "$CONSUMER" --json inventory \
  | python3 -c "import json,sys; sys.exit(0 if any(s['item'] == 'minecraft:cobblestone' for s in json.load(sys.stdin)['slots']) else 1)" \
  || fail "the cobblestone never reached the player's inventory"
echo "mined it in $BROKE_IN ticks, $HOW"
# broken and blockAfter describe the same fact and must be read from the same moment: broken used
# to come from the client's prediction ten ticks before blockAfter, which let a reply say it broke
# a block its own blockAfter still named.
"$CLI" --project "$CONSUMER" setblock 0 4 2 minecraft:bedrock >/dev/null
"$CLI" --project "$CONSUMER" --json break 0 4 2 --timeout-ticks 40 \
  | python3 -c "
import json,sys
d = json.load(sys.stdin)
gone = 'air' in d['blockAfter']
sys.exit(0 if d['broken'] == gone and not d['broken'] else 1)" \
  || fail "break disagreed with its own blockAfter on an unbreakable block"
echo "break agrees with the block it reports"

log "Phase 4: the registry is reachable from a script"
# "What does this mod register" is the first question about an unfamiliar mod, and naming
# BuiltInRegistries in a script throws -- the class loader wall dev exists to remove.
"$CLI" --project "$CONSUMER" registry namespaces | grep -qx "minecraft" \
  || fail "registry namespaces did not list minecraft"
"$CLI" --project "$CONSUMER" registry blocks minecraft --filter redstone --limit 5 | grep -q "minecraft:redstone" \
  || fail "registry blocks did not find the redstone blocks"
echo "the registries answer for themselves"

log "Phase 3: hold-key reaches the mouse bindings"
# The cause underneath the above: Keys answered a keyboard code, and attack is key.mouse.left.
"$CLI" --project "$CONSUMER" setblock 0 4 2 minecraft:cobblestone >/dev/null
"$CLI" --project "$CONSUMER" teleport 0 4 0 >/dev/null
"$CLI" --project "$CONSUMER" look --at 0,4,2 >/dev/null
"$CLI" --project "$CONSUMER" hold-key ATTACK --ticks 20 >/dev/null
"$CLI" --project "$CONSUMER" block 0 4 2 | grep -q "minecraft:air" \
  || fail "holding ATTACK did not mine the block"
"$CLI" --project "$CONSUMER" hold-key MOUSE_LEFT --ticks 2 >/dev/null || fail "MOUSE_LEFT is not a held input"
"$CLI" --project "$CONSUMER" hold-key USE --ticks 2 >/dev/null || fail "USE is not a held input"
echo "ATTACK, USE and the mouse buttons can all be held"
"$CLI" --project "$CONSUMER" command "gamemode creative" >/dev/null

log "Phase 2: a teleport reports where the player stays, not where they were dropped"
# The arrival condition used to be satisfied while the player was still falling, so the reply
# described a position they held for one tick and every screenshot after it was of somewhere else.
"$CLI" --project "$CONSUMER" teleport 0 12 0 | tee "$RUNTMP"/cdb-tp.txt
LANDED="$(grep -oE 'Player at [-0-9.]+, [-0-9.]+' "$RUNTMP"/cdb-tp.txt | grep -oE '[-0-9.]+$')"
"$CLI" --project "$CONSUMER" eval "Math.abs(player.getY() - $LANDED) < 0.5" | grep -q true \
  || fail "teleport reported y=$LANDED but the player is somewhere else a moment later"
echo "the reported position is the one the player keeps"

log "Phase 4: eval"
"$CLI" --project "$CONSUMER" eval "player.getY()" | grep -qE '^[0-9]' || fail "eval returned nothing usable"
"$CLI" --project "$CONSUMER" wait --expr "mc.level != null" --timeout 3000 || fail "wait --expr failed"
# dev builds the game objects a script cannot construct for itself, and reads the block properties
# that otherwise need a game class named. Both are the class loader boundary, so both are worth a check.
"$CLI" --project "$CONSUMER" eval "dev.blockId(8, 4, 2)" | grep -q "minecraft:chest" \
  || fail "dev.blockId did not see the chest"
"$CLI" --project "$CONSUMER" eval "dev.prop(8, 4, 2, 'facing')" | grep -qE 'north|south|east|west' \
  || fail "dev.prop did not read the chest's facing"
# Captured rather than piped: the CLI exits non-zero on a script error, and under `pipefail` that
# fails the pipeline however well grep matched.
MISSING="$("$CLI" --project "$CONSUMER" eval "dev.prop(8, 4, 2, 'nonesuch')" 2>&1 || true)"
grep -q "It has:" <<<"$MISSING" \
  || fail "dev.prop on a missing property should list the ones that exist, but said: $MISSING"

# A Boolean and the string "false" must not read the same, since telling them apart is the whole
# reason a wait expression compares against the right one.
"$CLI" --project "$CONSUMER" eval "'false'" | grep -q '"false"' \
  || fail "eval should quote a String so it cannot be mistaken for a Boolean"
"$CLI" --project "$CONSUMER" eval "1 == 2" | grep -qx "false" \
  || fail "eval should print a Boolean unquoted"

# A wait on an expression that is well-formed and simply never true used to report the screen and
# the world, which say nothing about it -- so a false expression, a throwing one and an unbound
# name all looked identical. The one that cost a cold start six minutes is the string comparison.
STALLED="$("$CLI" --project "$CONSUMER" wait --expr "dev.prop(8, 4, 2, 'type') == 'true'" --timeout 2000 2>&1 || true)"
grep -q "was evaluated" <<<"$STALLED" \
  || fail "a timed-out wait --expr should say how often it ran, but said: $STALLED"
grep -q "answered false every time" <<<"$STALLED" \
  || fail "a timed-out wait --expr should say what it answered, but said: $STALLED"
grep -q "typed value" <<<"$STALLED" \
  || fail "comparing dev.prop against a quoted string should be called out, but said: $STALLED"
# A throwing expression still fails at once rather than waiting out the timeout, which is what
# makes the message above safe to claim the expression is well-formed.
THROWS="$("$CLI" --project "$CONSUMER" wait --expr "dev.nosuchmethod()" --timeout 2000 2>&1 || true)"
grep -q "Groovy" <<<"$THROWS" \
  || fail "a failing script should name the language it is, but said: $THROWS"
echo "a wait that times out says what the expression actually did"

log "Phase 5: hotbar selection, the screen in focus after a close, and a region echo"
# Selecting a hotbar slot: the only way to hold a second item, since `give` fills the first free
# slot and everything that places, uses or mines acts on the selected one.
"$CLI" --project "$CONSUMER" teleport 0 4 0 >/dev/null
"$CLI" --project "$CONSUMER" command "clear" >/dev/null
"$CLI" --project "$CONSUMER" give minecraft:diamond_pickaxe 1 >/dev/null
"$CLI" --project "$CONSUMER" give minecraft:cobblestone 8 >/dev/null
"$CLI" --project "$CONSUMER" hold 1 | grep -q "minecraft:cobblestone" \
  || fail "hold 1 did not report the cobblestone in the second hotbar slot"
"$CLI" --project "$CONSUMER" inventory | grep -qE '^> \[ 1\]' || fail "hold 1 did not move the selection"
# The number row through the key path. Named, not typed as a digit: a bare "1" parses as the raw
# key code 1, which is bound to nothing -- which is the whole reason the HOTBAR_n names exist.
"$CLI" --project "$CONSUMER" key HOTBAR_1 >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 2 >/dev/null
"$CLI" --project "$CONSUMER" inventory | grep -qE '^> \[ 0\]' || fail "key HOTBAR_1 did not select hotbar slot 0"
UNBOUND="$("$CLI" --project "$CONSUMER" key 1 2>&1 || true)"
grep -q "HOTBAR_3" <<<"$UNBOUND" \
  || fail "an unbound in-world key should point at the action names, but said: $UNBOUND"
BAD_SLOT="$("$CLI" --project "$CONSUMER" hold 9 2>&1 || true)"
grep -q "0-8" <<<"$BAD_SLOT" || fail "hold should reject a slot outside the hotbar, but said: $BAD_SLOT"

# Giving an item while a container screen is open: reported as closing the screen, so it is pinned
# either way -- whichever it does, a change to it should be a deliberate one.
"$CLI" --project "$CONSUMER" inspect-gui 8 4 2 >/dev/null
"$CLI" --project "$CONSUMER" give minecraft:stone 1 >/dev/null
GIVE_SCREEN="$("$CLI" --project "$CONSUMER" status)"
grep -qi "ContainerScreen" <<<"$GIVE_SCREEN" \
  || fail "give closed the open container screen; status said: $GIVE_SCREEN"
echo "give leaves an open container screen alone"

# A capture has to show the frame rendered after its own input. screenshot --mouse moves the pointer
# and captures in one request, and a capture that read the framebuffer a frame early showed the
# hover state of wherever the pointer had been before -- on every branch, unnoticed, because
# separate commands are far enough apart for frames to pass between them. The slot's own pixels
# say which frame it was: highlighted in the capture that put the pointer on it, plain in the one
# that took it away. Slot 0 is the chest's, empty or not; only the highlight differs.
read -r SLOT_X SLOT_Y < <("$CLI" --project "$CONSUMER" --json snapshot --include-empty \
  | python3 -c "import json,sys; s=next(s for s in json.load(sys.stdin)['container']['slots'] if s['index'] == 0); print(s['x'], s['y'])")
capture_slot() {
  "$CLI" --project "$CONSUMER" screenshot --region "$SLOT_X,$SLOT_Y,16,16" --name "$@" | tail -1
}
"$CLI" --project "$CONSUMER" mouse-move 2,2 >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 3 >/dev/null
SLOT_PLAIN="$(capture_slot hover-plain)"
SLOT_HOVERED="$(capture_slot hover-on --mouse "$((SLOT_X + 8)),$((SLOT_Y + 8))")"
SLOT_LEFT="$(capture_slot hover-off --mouse 2,2)"
! cmp -s "$SLOT_PLAIN" "$SLOT_HOVERED" \
  || fail "screenshot --mouse onto a slot captured it without its hover highlight, so the frame predates the move"
cmp -s "$SLOT_PLAIN" "$SLOT_LEFT" \
  || fail "screenshot --mouse off a slot still captured its hover highlight, so the frame predates the move"
echo "screenshot --mouse captures the frame rendered after the pointer moved"

# Closing reports what is in focus afterwards, which is not always nothing.
"$CLI" --project "$CONSUMER" close-screen | grep -qi "world has input" \
  || fail "close-screen should say the world has input once nothing is in focus"

# A gui-space region comes back as a pixel-sized image, so the echo is the only way to tell a crop
# that landed on the widget from one that missed it by a gui scale factor.
"$CLI" --project "$CONSUMER" screenshot --region 10,10,40,20 --name region-echo | grep -q "cropped to gui 10,10,40,20" \
  || fail "screenshot --region did not echo the gui rectangle it captured"

log "Phase 5b: entity NBT, component serialisation and the cursor pin"
# block --nbt for things that are not blocks. The data is server-side, so a client-only read would
# answer confidently and wrongly.
"$CLI" --project "$CONSUMER" entity @s Pos | grep -qE '^\[' \
  || fail "entity @s Pos should answer the player's position list"
BADPATH="$("$CLI" --project "$CONSUMER" entity @s nosuchpath 2>&1 || true)"
grep -qiE "no|found|error" <<<"$BADPATH" \
  || fail "entity with a bad path should say so, but said: $BADPATH"

# A mod's own data component used to render as a class name and an identity hash. Vanilla components
# go through the same path, so a vanilla one with structure proves the codec is being used: a
# toString of the map would not contain the component's own field names.
"$CLI" --project "$CONSUMER" command "clear" >/dev/null
"$CLI" --project "$CONSUMER" give 'minecraft:written_book[minecraft:written_book_content={title:"T",author:"A",pages:[{raw:"hello"}]}]' 1 >/dev/null
"$CLI" --project "$CONSUMER" --json inventory \
  | python3 -c "import json,sys; d=json.load(sys.stdin); c=''.join(str(s.get('components','')) for s in d['slots']); sys.exit(0 if 'hello' in c else 1)" \
  || fail "components should serialise through their codec, so the book's own text is visible"
echo "components carry their real contents"

# The cursor changes what is rendered, so it has to be pinnable at capture time.
"$CLI" --project "$CONSUMER" screenshot --mouse 213,120 --name cursor-pinned >/dev/null \
  || fail "screenshot --mouse should park the cursor and capture"
OFFSCREEN="$("$CLI" --project "$CONSUMER" screenshot --mouse 9999,9999 2>&1 || true)"
grep -qi "outside\|off.screen\|must be" <<<"$OFFSCREEN" \
  || fail "screenshot --mouse off screen should be refused, but said: $OFFSCREEN"
echo "the cursor can be pinned before a capture"

log "Phase 5c: scrolling and dragging inside a scrollable screen"
# The creative inventory is the standard scrollable screen: a long list, a scrollbar, and a search
# tab. Both worked already; nothing tested them, so a change to how synthetic input reaches a
# screen could have broken either silently.
"$CLI" --project "$CONSUMER" close-screen >/dev/null 2>&1 || true
"$CLI" --project "$CONSUMER" command "gamemode creative" >/dev/null
"$CLI" --project "$CONSUMER" key E >/dev/null
"$CLI" --project "$CONSUMER" wait --screen CreativeModeInventoryScreen --timeout 5000 >/dev/null \
  || fail "pressing E in creative did not open the creative inventory"

first_creative_slot() {
  "$CLI" --project "$CONSUMER" --json snapshot \
    | python3 -c "import json,sys; print(next(s['item'] for s in json.load(sys.stdin)['container']['slots'] if s['index'] == 0))"
}
TOP="$(first_creative_slot)"
# The wheel moves the list.
"$CLI" --project "$CONSUMER" scroll --at 200,110 --dy -3 >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 2 >/dev/null
SCROLLED="$(first_creative_slot)"
[[ "$SCROLLED" != "$TOP" ]] \
  || fail "scrolling the creative list did not move it (still $TOP)"

# And the scrollbar can be dragged, which is a click, a run of drags and a release -- a screen that
# tracks its own drag state only follows if all three arrive.
"$CLI" --project "$CONSUMER" drag --from 298,72 --to 298,180 >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 2 >/dev/null
DRAGGED="$(first_creative_slot)"
[[ "$DRAGGED" != "$SCROLLED" && "$DRAGGED" != "$TOP" ]] \
  || fail "dragging the creative scrollbar did not move the list (still $DRAGGED)"
echo "the wheel and the scrollbar both move a scrollable list"

# With no screen open, scrolling is how a player changes hotbar slot.
"$CLI" --project "$CONSUMER" close-screen >/dev/null
"$CLI" --project "$CONSUMER" hold 0 >/dev/null
"$CLI" --project "$CONSUMER" scroll --dy -1 >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 2 >/dev/null
"$CLI" --project "$CONSUMER" inventory | grep -q "selected hotbar slot 1" \
  || fail "scrolling with no screen open should move the hotbar selection right"
"$CLI" --project "$CONSUMER" scroll --dy 1 >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 2 >/dev/null
"$CLI" --project "$CONSUMER" inventory | grep -q "selected hotbar slot 0" \
  || fail "scrolling up should move the hotbar selection back left"
echo "scrolling with no screen open changes the hotbar slot"

log "Phase 5d: toasts are suppressed, and can be turned back on"
# The suppression is what keeps a golden image reproducible -- a toast fades over several seconds --
# but it left no way to look at a toast at all, which matters for a mod whose feedback *is* one.
# Both halves are pinned: the default must stay quiet, and the flag must actually work.
"$CLI" --project "$CONSUMER" close-screen >/dev/null 2>&1 || true
# Revoked first: this suite mines cobblestone earlier on, so the advancement is already earned by
# now and granting it again reports zero granted -- a failed command, which aborts the run.
"$CLI" --project "$CONSUMER" command "advancement revoke @s only minecraft:story/mine_stone" >/dev/null 2>&1 || true
"$CLI" --project "$CONSUMER" wait --ticks 5 >/dev/null
# Only the corner a toast draws in. Comparing whole frames measured the player's hand instead: the
# held item is animated and, on a consumer whose item fills the bottom-right corner, its swing alone
# moved more than 1% of the window between two captures. The toast corner holds still.
TOAST_REGION="260,0,167,70"
"$CLI" --project "$CONSUMER" screenshot --name toasts-suppressed --region "$TOAST_REGION" >/dev/null
"$CLI" --project "$CONSUMER" command "advancement grant @s only minecraft:story/mine_stone" >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 5 >/dev/null
# --diff asserts the images *differ*, so expecting it to fail asserts they do not.
if "$CLI" --project "$CONSUMER" screenshot --name toasts-suppressed-2 --region "$TOAST_REGION" --diff \
    "$CONSUMER/.clientdevbridge/screenshots/toasts-suppressed.png" >/dev/null 2>&1; then
  fail "the toast corner changed when an advancement was earned, so a toast rendered"
fi
echo "toasts stay off by default, so a golden image is not at their mercy"

log "Phase 5e: commands run on the server thread"
# Commands belong to the server thread. Running them wherever the caller happened to be raced the
# tick: a mod's collision code threw ConcurrentModificationException mid-tick and took the client
# with it, and a command reading blocks straight back saw them half-built. The only evidence was a
# "[Render thread/ERROR] [minecraft/Commands]" line in a log after the crash, so the reply names
# the thread and this pins it.
# The probe is the placement below rather than a command of its own. It used to be
# `time set noon`, which 26.3 turned into a failure when the time is already noon -- as it is,
# because world-reset sets it. Several commands became strict that way (game rules too), so the
# probe is one whose effect cannot already have happened.
PLACED="$("$CLI" --project "$CONSUMER" --json command "setblock 3 4 3 minecraft:chest[facing=north]")"
THREAD="$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['thread'])" "$PLACED")"
[[ "$THREAD" == *Server* ]] || fail "commands ran on '$THREAD' rather than the server thread"
[[ "$THREAD" != *Render* ]] || fail "commands ran on the render thread, which races the tick"

# The symptom that bug produced: a block placed by one command not being there for the next.
"$CLI" --project "$CONSUMER" command "data get block 3 4 3" >/dev/null \
  || fail "a block placed by one command was not visible to the next"
"$CLI" --project "$CONSUMER" command "setblock 3 4 3 minecraft:air" >/dev/null
echo "commands run on $THREAD, and a placement is visible to the command after it"

log "Phase 5f: break reports its own drops, and tooltip says when it cannot read one"
# Breaking in creative drops nothing. Reporting whatever item entity happened to lie within four
# blocks meant a creative break still claimed a drop -- and named an unrelated item that had been
# on the floor since world-reset.
"$CLI" --project "$CONSUMER" close-screen >/dev/null 2>&1 || true
"$CLI" --project "$CONSUMER" command "gamemode creative" >/dev/null
"$CLI" --project "$CONSUMER" teleport 0 4 0 >/dev/null
# And nothing else on the ground. Phase 3 mines cobblestone at this same spot in survival, and its
# drop lands wherever it bounces; when that is close enough to drift into reach during this break,
# the player picks it up and the break rightly reports collecting it -- failing a check about a drop
# it never made. A kill with nothing to kill fails, which is fine here.
"$CLI" --project "$CONSUMER" command "kill @e[type=item]" >/dev/null 2>&1 || true
# Something on the ground near the block, which the break must not claim credit for.
"$CLI" --project "$CONSUMER" command "summon item 0 4 4 {Item:{id:\"minecraft:emerald\",count:1}}" >/dev/null
"$CLI" --project "$CONSUMER" setblock 0 4 2 minecraft:stone >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 5 >/dev/null
CREATIVE_BREAK="$("$CLI" --project "$CONSUMER" break 0 4 2)"
grep -q "nothing dropped" <<<"$CREATIVE_BREAK" \
  || fail "a creative break drops nothing, but it reported: $CREATIVE_BREAK"
# Negated properly: `grep -qv` succeeds whenever any single line fails to match, so it can never
# fail and would assert nothing at all.
if grep -q "emerald" <<<"$CREATIVE_BREAK"; then
  fail "the break claimed an item that was already lying there: $CREATIVE_BREAK"
fi
echo "a creative break reports no drops, and ignores what was already on the floor"

# A point with nothing modelled behind it must not read as "no tooltip": a mod painting its own
# tooltip there is indistinguishable, and saying there is none contradicts the screenshot.
# The player's own inventory, rather than placing a block: this suite already put a chest at 8,4,2
# earlier, and setblock fails when the block is already there -- which aborts the run.
"$CLI" --project "$CONSUMER" key E >/dev/null
"$CLI" --project "$CONSUMER" wait --ticks 3 >/dev/null
UNMODELLED="$("$CLI" --project "$CONSUMER" --json tooltip --at 5,5 \
  | python3 -c "import json,sys; print(json.load(sys.stdin)['source'])")"
[[ "$UNMODELLED" == "unmodelled" ]] \
  || fail "an empty point should report 'unmodelled', not '$UNMODELLED'"
"$CLI" --project "$CONSUMER" tooltip --at 5,5 | grep -qi "cannot be read from here" \
  || fail "tooltip should explain that a mod-drawn tooltip is unreachable"
"$CLI" --project "$CONSUMER" close-screen >/dev/null
echo "tooltip distinguishes 'nothing there' from 'nothing I can read'"

log "Phase 5g: a key press reaches a text field"
# A key event carries two codes -- the scancode (which key) and the keycode (what it means in this
# layout) -- and text fields act on the second: an edit box deletes on keycode 8, jumps to the start
# on Home's, and so on. A synthetic event with a placeholder keycode is delivered without complaint
# and matches nothing, so Backspace did nothing at all. Typing goes through charTyped and never
# exercised this, which is how the gap went unnoticed.
#
# Chat rather than a search box: T opens it with its edit box already focused, so nothing here
# depends on clicking a position.
"$CLI" --project "$CONSUMER" close-screen >/dev/null 2>&1 || true
"$CLI" --project "$CONSUMER" key T >/dev/null
"$CLI" --project "$CONSUMER" wait --screen ChatScreen --timeout 5000 >/dev/null \
  || fail "pressing T did not open chat"
"$CLI" --project "$CONSUMER" type "bridges" >/dev/null
"$CLI" --project "$CONSUMER" key BACKSPACE >/dev/null
"$CLI" --project "$CONSUMER" snapshot > "$RUNTMP"/cdb-chat.txt
grep -qF '= "bridge"' "$RUNTMP"/cdb-chat.txt \
  || fail "Backspace did not delete in a text field: $(grep -F 'EditBox' "$RUNTMP"/cdb-chat.txt | head -1)"
# And a key that only means something by its keycode, rather than one with a character of its own.
"$CLI" --project "$CONSUMER" key HOME >/dev/null
"$CLI" --project "$CONSUMER" type ">" >/dev/null
"$CLI" --project "$CONSUMER" snapshot > "$RUNTMP"/cdb-chat.txt
grep -qF '= ">bridge"' "$RUNTMP"/cdb-chat.txt \
  || fail "Home did not move the cursor to the start: $(grep -F 'EditBox' "$RUNTMP"/cdb-chat.txt | head -1)"
# Escape, not Enter: sending it would put a chat message into every later screenshot.
"$CLI" --project "$CONSUMER" key ESCAPE >/dev/null
"$CLI" --project "$CONSUMER" close-screen >/dev/null 2>&1 || true
echo "Backspace and Home both act on a text field"

log "logs"
"$CLI" --project "$CONSUMER" logs --lines 5 --level warn >/dev/null

log "stop"
"$CLI" --project "$CONSUMER" stop
"$CLI" --project "$CONSUMER" status | grep -q "Not running" || fail "status should report not running after stop"

log "PASSED ($LOADER against $(basename "$CONSUMER"))"
