# Windows' windows the Wayland way (a prototype)

`wl-agent.exe` shows the windows of a Windows qube in dom0, instead of `gui-agent.exe`. It works the way [qubes-wayland](https://github.com/DemiMarie/qubes-wayland) does in Linux qubes: each window has its own
pictures, and dom0 alone decides where it stands. It talks to the GUI daemon that dom0 already has. Nothing in dom0 is new, no driver changes, and the released agent isn't touched.

| File | What it does |
| --- | --- |
| `guest/agent.cpp` | Finds Windows' windows and pop-ups, takes their pictures, plays mouse and keyboard |
| `guest/capture-wgc.cpp`, `capture.cpp` | Pictures from Windows as they come (Windows.Graphics.Capture), or by asking the program to paint (PrintWindow) |
| `guest/screen.h` | The one interface between the agent and whatever brings its windows to the screen |
| `guest/guid.cpp`, `vchan.cpp` | That interface over Qubes' GUI protocol 1.8, a vchan and granted pages |
| `guest/wayland.cpp` | The same interface as a Wayland client, for virtio-gpu later. It needs a `Link` for the bytes and a `Memory` for the pictures |
| `test/` | A KWin with Qubes' real GUI daemon in a container or WSL (`lab`), a Windows program that writes down what reaches it, and `run.sh`, which clicks and compares |

How it fits together:

- **Places.** Windows has its own idea of where a window is. It isn't told dom0's, and dom0 isn't told Windows'. The GUI daemon counts the mouse from the window's corner, and the agent adds Windows' own place.
  Each window is kept wholly on Windows' desktop, so that the mouse reaches all of it.
- **Order.** The window under the mouse is raised in Windows without being activated, since dom0 may have another one on top.
- **Size.** dom0 asks, Windows resizes, and the answer goes back with the first picture of the new size, after a second at the latest.
- **Title bar.** Windows' own is cut out of the picture, the window itself isn't changed. A bar that a program draws itself stays. Dragging it moves the window in dom0, in steps, as the protocol has no "drag me".
- **Pictures.** A small change is written into the picture that is shown, a large one goes to another picture, because the daemon maps all pages again each time. Memory is reused and never given back: Windows' Xen driver
  never gives grants back.

Not there yet: clipboard, notifications, tray icons, full screen, several screens, and the screens where Windows asks for a login or an administrator. Each of these needs the released agent.

`wayland-agent.yml` builds the agent on GitHub and runs `test/run.sh` on GitHub's Windows. Nothing of it is signed, packaged or released.
