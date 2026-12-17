# Mac Cursor Jump

Use the keyboard, Magic Mouse or trackpad to move the pointer between two Macs linked by Universal Control. Cycle local displays without leaving the Mac. A red border one backing pixel wide outlines each screen of the Mac without the shared pointer.

| Default control | Destination |
| --- | --- |
| Fn–← or left TipTap | Primary display on M3 |
| Fn–→ or right TipTap | Primary display on M5 |
| Fn–↑ | Center of the next display on this Mac |
| Fn–↓ | Center of the previous display on this Mac |
| Control–Option–Command–M | Center on the current display and flash a large ring for one second |

M3 and M5 are role names. Put M3 on the left and M5 on the right. Both Macs need the app for two-way handoff. Display cycling also works with one Mac.

## Install

Use macOS 14 or later and the Xcode command line tools. Set up Universal Control and confirm a manual crossing in both directions first.

https://support.apple.com/en-us/102650

Clone the project on each Mac and choose the matching role. On the left Mac run

```sh
git clone https://github.com/mithudso/mac-cursor-jump.git "$HOME/dev/mac-cursor-jump"
"$HOME/dev/mac-cursor-jump/scripts/build_and_run.sh" m3 --install
```

On the right Mac run

```sh
git clone https://github.com/mithudso/mac-cursor-jump.git "$HOME/dev/mac-cursor-jump"
"$HOME/dev/mac-cursor-jump/scripts/build_and_run.sh" m5 --install
```

The installer builds and tests a locally signed app, installs it in the current user's Applications folder and starts it at login. A rebuild can prompt macOS to request permission again. Use the two-display menu bar icon to open **Settings** or reopen the app.

## Customize shortcuts

Open **Settings → Hotkeys** on each Mac. Select an action, choose a key and modifiers, then click **Assign**. The new shortcut takes effect immediately and survives restarts. **Clear** frees the shortcut, **Default** restores just that action, and **Restore All Keyboard Defaults** resets the keyboard assignments on this Mac. Group switches in Controls and Displays remain in effect.

You can also assign shortcuts to center on the primary display, test connectivity, stop sharing or open settings. These start unassigned. Stop Sharing requests disconnection of all Universal Control devices. Use the menu to resume. The underlying macOS disconnect command stays reserved.

To swap two assignments, clear one first. The app checks for duplicates, enabled system shortcuts and registration conflicts before replacing a binding. For normal typing keys include Control, Option or Command. Function keys and Home, End, Page Up and Page Down can stand alone. Key names follow the US physical layout.

In **Settings → Controls**, choose a different action or **Off** for each TipTap. Existing BetterTouchTool mappings keep sending the same left and right signals. No reinstall is needed to change their actions.

## Controls and permissions

- **Controls** toggles Mac shortcuts and TipTap handling independently. Select **Set Up BetterTouchTool** on the Mac attached to the input device and allow Automation if prompted. The app checks for existing assignments before adding any. To TipTap, rest one finger and tap with another to its left or right. The menu can remove unmodified assignments created on this Mac. Turning off handling leaves the assignments in BetterTouchTool.
- **Displays** shows the local cycle. Starting at the display under the pointer, move through the primary display and the remaining displays sorted left to right, then top to bottom for ties. The cycle wraps. Reverse it, disable it, or preview the border here.
- **Connection** controls automatic crossing and optional SSH coordination. Pointer control permission lets the app try two outward mouse movements. If Universal Control stops at the edge, nudge the pointer in the same direction, then pause briefly. Clicking a window moves keyboard focus. The app never clicks for you.
- macOS translates Fn–arrows into Home, End, Page Up and Page Down. Dedicated navigation keys can also trigger jumps. Turning off the respective shortcut group releases those keys. Bare arrows stay available. Pointer jumps pause during drags.

BetterTouchTool is optional. The app uses the native one-finger-fixed gestures, with a background command that sends only a destination to the running app. No Hammerspoon configuration is required.

https://docs.folivora.ai/docs/json/trigger-definitions/

### Pointer control

Choose **Settings → Connection → Request Pointer Control**. If access is still missing, the app opens System Settings directly. Depending on your version of macOS, the pane is named **Accessibility**, **Device Control and Data Access**, or **System & App Protection Override**. This is a broad permission. You can keep using the nudge instead.

Enable Mac Cursor Jump on that Mac. If it is missing from the list, use **Show App in Finder** in the Connection tab and add that installed copy. Return to the app to refresh the status. Reopen it if macOS requests a restart.

### Conflicting gestures

Setup preserves existing gestures. If a gesture is already assigned, disable the old action in BetterTouchTool and run setup again. To undo a replacement, remove the new gesture in BetterTouchTool and re-enable the original entry. The app does not remove disabled backups.

## Find the pointer and check sharing

- **Find Pointer on Current Display** works independently of display cycling. Turn its shortcut off in Controls. Reduce Motion keeps the ring steady until it disappears.
- **Settings → Hotkeys** checks a key and modifiers against this app, enabled macOS shortcuts and a temporary global registration. The test releases the combination immediately. Keyboard event observers are possible listeners only. macOS does not reveal every owner or per-app shortcut.
- **Test Connectivity** opens Connection. Move across the shared edge within 20 seconds. A live Universal Control cursor event indicates activity but cannot identify the other device. A timeout is inconclusive. The separate SSH result checks delivery to the configured peer helper when coordination is enabled.
- **Break Connection and Stop Sharing** stops this Mac’s app handoffs, including TipTaps, queued requests and automatic arrivals, until **Resume App Sharing**, even after restart. Local display controls stay available. With posting permission it also sends Apple’s Control–Option–Command–Delete shortcut to disconnect **all** Universal Control devices. Otherwise press that shortcut yourself. Check Displays to confirm. To keep macOS from reconnecting independently, open Displays → Advanced and turn off sharing your pointer and keyboard between nearby devices. Resuming the app leaves macOS settings unchanged.

Apple’s Universal Control guide is at https://support.apple.com/en-us/102459

## Display calibration

With no calibration, the app uses complementary heights on the outer edge of the primary displays. For vertically offset Macs or a crossing on a different display, save a separate JSON file on each Mac at `$HOME/Library/Application Support/Mac Cursor Jump/layout.json` and restart the app. Keep this file local. This example describes a left Mac with a 1440 × 900 primary display.

```json
{
  "role": "m3",
  "primary": [[0, 0], [1440, 900]],
  "screen": [[0, 0], [1440, 900]],
  "minY": 0,
  "maxY": 900,
  "exitY": 396,
  "arrivalY": 504
}
```

Use Quartz global points. A rectangle contains an origin pair and a width-height pair. The primary origin is the top left, and positive y points down. Choose the screen that physically meets the other Mac, with the shared vertical range in minY and maxY. Match each exit height to the other Mac's arrival along the shared edge. Separate exit and arrival by more than 14 points. If the local screen no longer matches, the app pauses cross-Mac exits. Local display cycling stays available.

### Optional keyboard return

When keyboard focus stays behind, a paired Mac can ask the Mac holding the pointer to stage the return. Configure noninteractive SSH between your own Macs first. Add a `peerAlias` field containing the other Mac's existing SSH alias to each local calibration. An optional `peerHost` field overrides the host name. Enable coordination under **Connection** on both Macs, allow Local Network access if prompted, and select **Test Connectivity**. The optional `enableRelay` Boolean supplies the initial switch value. A saved preference takes precedence.

If your usual SSH configuration includes files on removable or network drives, set `useLocalSSHConfig` to true in the calibration to use a dedicated profile at `$HOME/Library/Application Support/Mac Cursor Jump/ssh_config`. Create that local file with just the peer's SSH settings and include the system configuration. It must belong to you and must not be writable by other users. The app skips the request if the profile is missing or unsafe. Compare the effective SSH options with your existing configuration before switching.

The app uses the system SSH client with strict host key checks and forwarding disabled. The only requests are arrival, departure and a connection check. It starts no network listener. The connection check confirms delivery to the helper. Actual pointer transfer is controlled by macOS.

## Border behavior

The app uses the Universal Control pointer hide and show messages in the local macOS unified log. It checks recent history at startup and wake, then listens for changes. It keeps the visibility state in memory and does not retain the event text. The overlay is click-through and does not take focus. The border uses one backing pixel per edge, including on Retina screens. macOS display scaling can resample the final image.

These messages are an implementation detail of macOS. If they are absent or unavailable, border state may be unknown or stale until another crossing. Moving a hidden pointer does not clear the border. Only a visibility change signals a handoff.

## Verify or remove

Use the role installed on the current Mac. The first command builds and tests without installing. The second checks the installed app, signature, tests, running process and login agent. The last command briefly draws the borders and verifies their geometry and click-through behavior on every connected display.

```sh
"$HOME/dev/mac-cursor-jump/scripts/build_and_run.sh" m5 --test
"$HOME/dev/mac-cursor-jump/scripts/build_and_run.sh" m5 --verify
"$HOME/Applications/Mac Cursor Jump.app/Contents/MacOS/MacCursorJump" --test-borders
```

For a live shortcut check, run the installed executable with `--test-hotkeys`. It temporarily registers Control–Option–Shift–Command with F17 and F18 using isolated preferences, without sending any keys.

For an optional live cycle check, keep the mouse still for two seconds. This briefly moves the pointer to the next and previous display centers, then restores the starting position. It stops if you start a drag or move the pointer.

```sh
"$HOME/Applications/Mac Cursor Jump.app/Contents/MacOS/MacCursorJump" --test-displays
```

Before removing the app, select **Remove TipTaps from BetterTouchTool** in the menu if you installed gestures. Review any preserved or synced mappings in BetterTouchTool. Then move the app and its login agent to the Trash with

```sh
"$HOME/dev/mac-cursor-jump/scripts/build_and_run.sh" m5 --remove
```

Local preferences and display calibration remain available for reinstallation.
