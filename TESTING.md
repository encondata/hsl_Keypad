# HSL Keypad agent — first load on a controller

Start with the **X4** controller, then repeat on **3.4**. Don't upgrade the 3.4
test controller to X4 (going back from 3.4.3+ needs a factory reset).

Download `HSLKeypad.c4z` from the GitHub release (or build it with
`scripts/package.sh`) and copy it to the Windows machine.

**OS 3.3.x controller:** use `HSLKeypad-legacy.c4z` instead (keep that file name;
`scripts/package.sh --legacy --dev` builds it as `HSLKeypad-legacy-dev.c4z`). The
steps are the same, with these differences: the agent is listed as
**HSL Keypad (Legacy)**, **Agent Version** reads `0.0.9 (build 9) · legacy · developer build`.
Pairing, rooms and sources are confirmed on 3.3.1; scenes, macros and fan speed names
aren't, so check those. Don't install it
alongside the standard agent.

## 1. Load it (Composer Pro)

1. Driver → **Add or Update Driver or Agent** → choose `HSLKeypad.c4z`.
2. Open **Agents** → add **HSL Keypad**.
   - Expected: it appears on the Agents tab with the striped **H** icon.
3. Select it and look at **Properties**:
   - **Pairing Code**: six digits.
   - **Status**: `Listening on port 8751 · 0 Macs connected · N lights, M fans`,
     where N and M roughly match the project.
   - **Agent Version**: `0.0.9 (build 9) · developer build`.
   - **Update Status**: within a minute, “Up to date (0.0.9)” — or which
     newer version is on GitHub. **Check for Updates** asks again now.
4. Set **Debug Mode** to **On** and keep the **Lua** output tab open.

## 2. Pair the Mac

1. On the Mac: HSL Toolbar → Settings → **Control4** → **+**.
2. Enter the controller's IP address, port **8751**, and the pairing code.
3. Click **Pair & Connect**.
   - Expected: "Connected · agent 0.0.9". **Paired Macs** in Composer shows the
     Mac's name. **Published by the agent** shows rooms, lights and fans.

## 3. Try the keypad

On the Mac, open the H → **Smart Home**. A "Main" page exists. Click **Edit**
and assign:

- a **dimmer**: click (toggle), hold (should ramp, and stop on release),
  right-click (level slider);
- a **switch** light: click;
- a **fan** (if the project has one): click, then check its speed shows.

Also try:

- Change one of those lights from a real keypad or the Control4 app. The
  Mac's button should update within a second.
- Rename a light in Composer. Within a few seconds it should show the new name
  in the Mac's button picker.

## 3b. New in 0.0.2

Assign and try:

- an **Advanced Lighting scene** (toggle it; also change it from a keypad and
  watch the Mac's button follow);
- a **macro** (run it);
- a **Watch** source and a **Listen** source in one room (select, then toggle
  again to turn the room off; also change the source with the Control4 app).

If any of these lists are empty in the Mac's button picker, that's the case
**Log Project Info** is for.

## 3c. Room transport and volume

Pick one room, and expect it to get louder, quieter or pause. With something playing:

1. Run **Log Project Info** and keep the output: the room variables, and the
   `source … play state` lines.
2. From the Mac, with Developer Mode and the developer relay on, try one command at
   a time and check what the room does (`12` = the room's ID):

   ```sh
   scripts/c4dev eval 'return DEV.agent.rooms:state(12)'
   scripts/c4dev eval 'return DEV.agent.rooms:command(12, "volumeUp", {})'
   scripts/c4dev eval 'return DEV.agent.rooms:command(12, "playPause", {})'
   ```
3. Repeat `playPause` with each kind of source you use: streaming box, music, cable box.
4. With a menu on the TV, try `right`, `left`, `down`, `up`, then `ok` on something harmless,
   then `back`. If only `back` does nothing, try `SendToDevice` with `BACK` instead of `CANCEL`.

## 4. Send back

- The **Status** property text, and whether the **H** icon showed.
- Anything that failed, with the Lua output around it.
- Run the agent's **Log Project Info** action and copy the whole Lua output
  between `==== HSL Keypad: project info ====` and `==== end ====`. It shows
  what this controller exposes for scenes, macros, fan speeds, and
  dimmer-vs-switch, which the public docs don't cover.

## Known limits

- Scenes, macros, Watch/Listen sources and fan speed names rely on behaviour
  Control4 doesn't document; it's confirmed on X4 (OS 4.3) only — see
  [docs/CONTROL4-NOTES.md](docs/CONTROL4-NOTES.md). Log Project Info shows what worked.
- Every light is treated as dimmable.
- The site name comes from the **Site Name** property, not the project.
