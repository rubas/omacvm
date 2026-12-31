# iPhone simulators and Mac apps in Omarchy

*Experimental, off by default. OmacVM.app only.*

Open the iPhone, iPad and Apple Watch simulators of a Mac, or the apps of
another Mac such as Safari or TextEdit, as regular windows in Omarchy. They
move between workspaces and go full screen like any other window. An app tiles.
A simulator floats in the shape of its device, turns with it and keeps that
shape when you resize it. Super+T tiles it.
Simulators come from the Mac that runs the VM or another Mac with Xcode over
`ssh`, at full sharpness with no app open on the Mac. Mac apps come from
another Mac only. The apps of the VM's Mac stay there. Swipe over to them.

## Switch it on

For another Mac only, run step 3 and then set `HOST` below.

1. Make sure the Mac has Xcode 16 or newer with a simulator system under
   **Xcode > Settings > Components > iOS**.
2. Turn on Remote Login for your user under **System Settings > General >
   Sharing > Remote Login**.
3. Run `omacvm enable mac-windows --vm NAME` in a terminal on the Mac. A VM
   can't give itself this access, so only the Mac can turn it on. The control
   centre in Omarchy shows the feature and can turn it off.
4. Shut the VM down and start it again once. You don't need this step on the
   fast network.

If Xcode or Remote Login came later, run `omacvm apply` on the Mac.

To use another Mac, run `omacvm-mac use HOST` in Omarchy after step 3. `HOST`
is a name or address that `ssh HOST` reaches in a terminal without asking for
a password. For simulators that Mac needs Xcode 16 or newer. For apps it needs
macOS 14 or newer and the Command Line Tools 16 or newer (`xcode-select
--install`), not Xcode. The first use takes about a minute while that Mac builds a small helper in
`~/Library/Caches/org.omacvm.mac-windows`. You can delete that folder any
time. Run `omacvm-mac use this` to go back to the VM's Mac for simulators.

## Use a simulator

Pick **iPhone Simulator** in Omarchy's app launcher for a menu of all
simulators with the last one first. In a terminal, `omacvm-mac open simulator`
opens the last one. Add a name like `omacvm-mac open simulator iPhone Air` to
open a specific device, or run `omacvm-mac simulators` to list them. A device
type that the Mac has no simulator of yet appears in the list too and is created
when you open it.

A click is a touch. Scroll with the trackpad or mouse wheel. Hold Alt and drag
to pinch. Drag up from the bar at the bottom to go to the Home Screen. Type
with the keyboard, including umlauts and emoji. Ctrl works as the simulator's
Cmd, so Ctrl+C, Ctrl+V and Ctrl+A work as in Omarchy. Text you copy goes both
ways.

| Key | Action |
|---|---|
| Ctrl+Shift+H | Home button |
| Ctrl+Shift+L | Side button |
| Ctrl+Shift+S | Screenshot |
| Ctrl+Shift+Left | Turn left |
| Ctrl+Shift+Right | Turn right |

Right-click the window for a menu with the same actions, plus **Open another**
and **Shut down**. A screenshot captures every pixel of the device. It goes to
Omarchy's screenshot folder and the clipboard.

## Use a Mac app

Pick **Mac Apps** in Omarchy's app launcher for a menu of the Mac's apps with
the last one first. In a terminal, `omacvm-mac open app Safari` opens Safari,
`omacvm-mac open app` opens the last one and `omacvm-mac apps` lists them.
The user that `ssh` logs in as must be logged in at that Mac's screen and the
screen must not be locked. A Mac without a monitor works.

Once per Mac, the first app you open needs two permissions on that Mac's own
screen. They let **OmacVM Mac Windows** see that Mac's screen and use its
pointer and keyboard. Grant both under **System Settings > Privacy & Security**.

1. Switch on OmacVM Mac Windows in "Screen & System Audio Recording". One
   switch covers all apps.
2. Let it control apps. On macOS 27.3 or newer, open "System & App Protection
   Override" and pick one of two options for OmacVM Mac Windows. "Override
   System Protections" allows every app. Confirm the five points macOS shows,
   click "Allow System & App Protection Override" and enter the Mac's password.
   "Choose Apps" allows only the apps you add there and set to "Always". There
   is no switch from "Choose Apps" to "Override System Protections" later.
   Remove OmacVM Mac Windows from the list with "-", add
   `~/Library/Caches/org.omacvm.mac-windows/OmacVM Mac Windows.app` again with
   "+" and pick the other option. The app is usually in the list already after
   the first try, so you only need "+" after a removal. On macOS 27 before
   27.3, switch on OmacVM Mac Windows in "Device Control and Data Access".
   Before macOS 27, use "Accessibility". Both older lists use one switch for
   every app.

Everything works with "Override System Protections". We recommend it on a
separate Mac that only builds or tests. macOS itself says such an app can read,
change, delete and export all data, including data in other user accounts. It
can see hidden photos, browse as you on websites and see everything that is
typed. It can also control the Mac, its apps and settings. macOS stores both
permissions for the whole Mac and ties them to the helper app, not to who
starts it. Any program in any user account on that Mac can use them through
OmacVM Mac Windows. So on a Mac with private data or other users, "Choose Apps"
or no Mac apps at all is the safer pick.

With "Choose Apps", clicks, keys, scrolling, menus, copy and paste work in the
apps you add. But macOS draws its dialogs for opening and saving files in
another program and ignores clicks and keys from OmacVM there. From Omarchy,
you can't save a new document or answer whether to keep it. A window gets stuck
at the first save prompt because those dialogs work only at the Mac itself.
It's fine for apps like a browser but bad for apps that save files.

At first start, macOS also shows a dialog inside the app's window in Omarchy
asking whether OmacVM Mac Windows may "bypass the system private window
picker". Click Allow right there and the app goes on by itself. That dialog can
come back about once a month. Other questions that macOS asks about the app
show up in the window in Omarchy too. Whoever controls the VM can answer them.

To take the permissions back, select OmacVM Mac Windows in the same two lists
and remove it with "-". Deleting the folder in `~/Library/Caches` does not take
them back. Simulators need none of this.

The app gets a display of its own on the Mac that exists only in memory, at the
exact size and sharpness of the window in Omarchy. A window smaller than about
800 x 540 points shows the app a bit smaller so everything still fits. The same
happens when a window is narrower than a dialog of the app needs, such as Open
or Save in half a screen. The Mac's menu bar is at the top of the window and
the app's windows fill the rest. When you resize the window in Omarchy, they
follow. Nothing on the Mac covers the app. Click, right-click, scroll and type
as usual. Ctrl works as Cmd, so Ctrl+C, Ctrl+V, Ctrl+S and Ctrl+T work as in
Omarchy. Ctrl+Tab and Ctrl+Space stay Control on the Mac. Text you copy goes
both ways.

## Good to know

- Each simulator opens once. Opening it again brings its window to the front.
- Closing the window shuts the simulator down unless it was running before you
  opened it.
- Closing a Mac app's window in Omarchy closes its windows on the Mac. When
  something isn't saved, the app asks in the window first. Closing the window
  a second time without an answer leaves the app open on the Mac. When the
  app's last window closes, the window in Omarchy goes too. An app that wasn't
  running before quits.
- Open and Save dialogs ignore your clicks and keys when you use "Choose Apps"
  because macOS draws them in another program. From Omarchy, you can't save a
  new document or answer whether to keep it. Answer the dialog at the Mac
  itself. To change to "Override System Protections", remove OmacVM Mac Windows
  from "System & App Protection Override" and add it again.
- When the connection breaks, the window says so and tries again on its own.
  The simulator waits 10 minutes with its apps open. A Mac app stays open on
  the Mac.
- There is no sound yet. The clipboard carries text only, not pictures or
  files. Passwords copied in a Mac app that marks them as passwords, like a
  password manager, do not come to Omarchy because it keeps a clipboard
  history. Passwords copied in Omarchy still go to the Mac. For Mac apps, there
  is no file drag and drop and the pointer keeps Omarchy's shape.
- A Mac has one pointer and one keyboard. While you click and type in a Mac
  app's window, the pointer moves and keys type for anyone at that Mac too.
  The Mac shows its recording indicator while an app is open.
- If you run OmacVM on the other Mac, keep its VM in a window or shut it down.
  In full screen, OmacVM takes the app's display and the app's window in
  Omarchy closes after a few seconds.
- While a Mac app starts or when you close its last window, you can see the
  desktop picture of the other Mac for a moment.
- If Xcode's Device Hub already had a simulator before you opened it here,
  iOS 27.3 takes no clicks or keys from Omarchy. The window says so. Shut the
  simulator down in Device Hub and open it again in Omarchy.
- For the Mac of the VM, OmacVM adds a key to `~/.ssh/authorized_keys` that
  can only run its helper to list, create, open and shut down simulators. It
  gives no shell and no file access. The key works only from the Mac's own VM
  networks. `omacvm disable mac-windows` removes the key on the Mac right
  away, even if the VM doesn't answer. Open simulator windows lose their
  connection. The Mac's Remote Login port stays reachable until the VM shuts
  down.
- Remote Login also accepts your Mac user's password from the VM as long as
  its port is reachable. Someone who controls the VM and knows or guesses that
  password gets a full login on the Mac. Use a different password in Omarchy
  than on the Mac.
- While `mac-windows` is on, programs in the VM can use what is in your
  simulators, such as an account you signed in to there. A simulator also uses
  its Mac's network. When simulators come from the Mac that runs the VM, a
  program in the VM can open any web page in the simulator's Safari that this
  Mac can reach. That includes pages that only listen on the Mac itself
  (`127.0.0.1` or `localhost`), such as development servers, admin pages and
  notebooks without a login. OmacVM normally keeps those away from a VM.
- For another Mac, `omacvm-mac` uses your own `ssh` login with all of its
  rights.
- We tested simulators with Xcode 27.3 on macOS 27.3. For Mac apps, we tested
  TextEdit, Safari and Xcode on macOS 27.3. On macOS 15, we tested TextEdit and
  Safari. Simulators use parts of Xcode that Apple doesn't document. Mac apps
  do the same with macOS for the display in memory. A new Xcode or macOS
  version can break them.

## When it does not work

- Run `omacvm check --vm NAME` on the Mac and look at the "Mac windows" lines.
- Run `journalctl -t omacvm-mac` in Omarchy to see what the window and the
  helper said.
- If it says "does not let this VM in", try `ssh HOST` in a terminal.
- If it says "does not answer", check that the Mac is awake and Remote Login
  is on.
- If the simulator list is empty, add iOS under **Xcode > Settings >
  Components**.
