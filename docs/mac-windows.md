# iPhone simulators in Omarchy

*Experimental, off by default. OmacVM.app only.*

Open the iPhone, iPad and Apple Watch simulators of a Mac as regular windows
in Omarchy. They move between workspaces and go full screen like any other
window. A simulator floats in the shape of its device, turns with it and keeps
that shape when you resize it. Super+T tiles it. The picture comes at the
simulator's full sharpness and no app opens on the Mac. Simulators can come from
the Mac that runs the VM or from any other Mac with Xcode that the VM reaches
with `ssh`.

## Switch it on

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

To use another Mac instead, enable `mac-windows` as above and run
`omacvm-mac use HOST` in Omarchy. `HOST` is a name or address that `ssh HOST`
reaches in a terminal without asking for a password. That Mac needs Xcode 16
or newer. The first use takes about a minute while that Mac builds a small
helper in `~/Library/Caches/org.omacvm.mac-windows`. You can delete that
folder any time. Run `omacvm-mac use this` to go back to the Mac of the VM.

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

## Good to know

- Each simulator opens once. Opening it again brings its window to the front.
- Closing the window shuts the simulator down unless it was running before you
  opened it.
- When the connection breaks, the window says so and tries again on its own.
  The simulator waits 10 minutes with its apps open.
- There is no sound yet. The clipboard carries text only, not pictures or
  files.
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
- Tested with Xcode 27.3 on macOS 27.3. It uses parts of Xcode that Apple
  doesn't document, so a new Xcode version can break it.

## When it does not work

- Run `omacvm check --vm NAME` on the Mac and look at the "Mac windows" lines.
- Run `journalctl -t omacvm-mac` in Omarchy to see what the window and the
  helper said.
- If it says "does not let this VM in", try `ssh HOST` in a terminal.
- If it says "does not answer", check that the Mac is awake and Remote Login
  is on.
- If the list is empty, add iOS under **Xcode > Settings > Components**.
