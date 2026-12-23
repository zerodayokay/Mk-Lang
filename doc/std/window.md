# std.window

`std.window` opens native windows and delivers their input as timestamped events: size, position, scale, focus, keys by position and by layout, text, IME composition/commit, pointer and multi-touch IDs, buttons and wheel, plus clipboard and monitor queries. One OS thread owns every window and answers the OS, and any task may own a window. A `Window` is what [`std.gpu`](gpu.md) presents into. The module is Experimental: its API may change before it is stabilised.

Read the [library guide](README.md) first.

```mk
// verdict: parse
import std.window
```

## Contents

- [The main pieces](#the-main-pieces)
- [Requirements](#requirements)
- [Events](#events)
- [Sizes, scale, monitor and clipboard](#sizes-scale-monitor-and-clipboard)
- [Changing a window](#changing-a-window)
- [Surfaces](#surfaces)
- [Errors](#errors)
- [Examples](#examples): [an event loop](#an-event-loop), [held keys after a drop](#held-keys-after-a-drop), [IME, touch and clipboard](#ime-touch-and-clipboard)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Open and close a window | `Open` with `WindowOptions` (`DefaultWindowOptions`), `Window.Close` |
| Read input | `Window.Poll` (never waits, borrows `self` exclusively while the event lives), `Window.Next` (waits for one, borrows the same way), `Window.Wait` (waits, takes none) |
| Know what is held | `Window.Held` returning `InputState` (`IsDown`, `IsButtonDown`) |
| Read the window and monitor state | `Window.Size`, `Window.Scale`, `Window.MonitorInfo` (`MonitorInfo`), `Window.CloseRequested` |
| Change the window and IME anchor | `SetTitle`, `SetSize`, `SetFullscreen`, `SetCursor`, `SetCursorMode`, `SetImeRect`, `Show` |
| Read and write the clipboard | `Window.GetClipboard`, `Window.SetClipboard` |
| Hand the native window to a renderer | `Window.Surface`, `Surface.Native`, `Surface.Close` |

## Requirements

- **Windows.** The first `Open` starts a dedicated Win32 message thread. The native handle is an HWND. Moving to a monitor of another DPI preserves the logical size. IME uses IMM32 (`WM_IME_*`), pointer/touch IDs use `WM_POINTER*` / `WM_TOUCH`, clipboard uses `CF_UNICODETEXT`, and monitor queries use DPI + `EnumDisplaySettingsW`.
- **Linux.** Build in [system-libc mode](libc.md#system-libc-mode-on-linux) and make GLFW 3.3 or newer (`libglfw.so.3`) available to the dynamic loader. The first `Open` starts a dedicated event thread. The installed GLFW build determines whether the window uses X11 (XIM preedit/commit loaded via `libX11.so.6`) or Wayland (`wl_touch` and `zwp_text_input_v3` protocols).
- **macOS.** Run a standalone Mk executable with GLFW 3.3 or newer (`libglfw.3.dylib`) next to the executable, on dyld's search path, or installed in either standard Homebrew prefix. The runtime pumps events on the process's initial OS thread between tasks. IME (`NSTextInputClient`), touch (`NSEvent`), and `NSScreen` DPI/refresh queries attach via `libobjc.A.dylib`.
- **DPI.** Sizes are framebuffer pixels. `Window.Scale` reports the monitor's content scale, with 1.0 the default. `Window.MonitorInfo` queries the window's current monitor (`dpi`, `scale`, `refresh_hz`, `width`, `height`). The window reports `ScaleChanged` when its content scale changes.
- **Ownership.** `Window` is `Send` with one event reader at a time, and borrows nothing: its record, event ring and IME text come from the process heap, which the window thread frees into once the window and its last `Surface` are closed. Other targets return `Unsupported` from `Open` and from simulated-`Io` clipboard/monitor queries.

## Events

Each `Event` holds `at`, the monotonic time the window thread received it, and its `kind`, an `EventKind`:

| Kind | Reports |
|---|---|
| `CloseRequested` | The user asked to close (the title bar's button, Alt+F4); the window stays open until `Close` |
| `Resized(width, height)`, `Moved(x, y)`, `ScaleChanged(scale)` | The client area's new size in physical pixels, its position in desktop coordinates where the window system supplies it, and the monitor's scale |
| `Minimized`, `Restored` | The window was minimised, or restored from it |
| `Focus(on)` | Keyboard focus gained or lost; on a loss, every held key and button is released |
| `Key(key, layout, scancode, down, repeat, mods)` | `key` names the key by position (the US-layout key at that place), `layout` by what the current layout puts there; `repeat` marks auto-repeat |
| `Text(ch)` | One character of text input, after the layout and dead keys; never a control character |
| `ImePreedit(text, cursor_start, cursor_end)` | Active IME composition text in UTF-8 with UTF-8 byte cursor offsets (`cursor_start`, `cursor_end`) |
| `ImeCommit(text)` | Finalized IME composition text in UTF-8 |
| `Pointer(x, y, id)`, `Button(button, down, x, y, mods, id)` | Pointer position in client pixels and pointer/mouse `id` (`0` for standard mouse, OS pointer ID otherwise), button changes (Win32 captures the pointer while a button is held) |
| `Touch(phase, x, y, id)` | Multi-touch contact (`TouchPhase`: `Begin`, `Move`, `End`, `Cancel`) in client pixels with OS touch/pointer `id` |
| `Wheel(dx, dy)`, `Hover(inside)` | Wheel notches (fractional on precise touchpads), entering and leaving the client area |
| `Dropped(count)` | `count` events were lost because the ring was full |

Events queue in a ring of `WindowOptions.events` entries (4,096 by default). On the window thread, consecutive `Pointer` events of the same `id`, `Touch.Move` events of the same `id`, `Wheel`, `Hover`, `Resized`, `Moved` or `ScaleChanged` events of one kind merge before entering the ring, so motion never floods it; keys, buttons, touch `Begin`/`End`/`Cancel`, `Text` and IME events are never merged. When the ring fills, motion, wheel, `Touch.Move` and hover events are dropped first; key, button, touch `Begin`/`End`/`Cancel` and IME events only once a reserve kept for them is full too. A `Dropped` event then says how many were lost, and `Window.Held` gives the true state of every key and button to resynchronise from.

`ImePreedit` and `ImeCommit` carry `str` payloads that the window frees when the next IME event is polled. So `Window.Poll(mut self): ?Event from self` and `Window.Next(mut self, io): Error!Event from self` borrow the window exclusively while the returned `Event`, or text taken from it, lives: finish with `ev` before the next `Poll` or `Next`, before any other use of `win`, and before `Close`. Copy the text out to keep it.

A key press usually produces both a `Key` event and a `Text` event; a text field uses `Text` plus `ImePreedit`/`ImeCommit`, a game uses `Key`.

## Sizes, scale, monitor and clipboard

`Window.Size()` returns the client area's size as the window thread last saw it; it is 0 by 0 when minimisation is reported by the window system. A swapchain sizes itself from it: after a `Resized` event, or when `Device.Acquire` reports `Outdated`, call `Device.Resize` with the new size. While the user drags the window's edge the thread keeps reporting `Resized`, so a program that draws on each one redraws during the drag.

`Window.MonitorInfo(io)` queries the window thread for the monitor currently holding the window, returning `MonitorInfo(dpi, scale, refresh_hz, width, height)`. `Window.GetClipboard(a, io)` and `Window.SetClipboard(io, text)` read and write UTF-8 clipboard text across tasks via the window thread (`Unsupported` under simulated `Io`).

`WindowOptions.width` and `height` are physical pixels; 0 opens at 1280 by 720 times the scale of the monitor the window opens on.

## Changing a window

On Wayland the compositor controls window positions and GLFW may not report move or minimisation events. GLFW 3.3 uses the default cursor for `Cursor.NotAllowed`.

GLFW 3.3.10 and 3.4 can crash during `Open` if the Wayland compositor does not advertise an input seat, as with Weston's headless backend. For headless testing, run Weston nested in Xvfb or use a GLFW build with the [upstream no-seat fix](https://github.com/glfw/glfw/commit/3573c5a).

The setters (`SetTitle`, `SetSize`, `SetFullscreen`, `SetCursor`, `SetCursorMode`, `SetImeRect`, `Show`) never wait: each records the newest value and wakes the window thread, which applies it soon after. Their effects arrive as events like any other change: a `SetSize` or a switch to `Fullscreen.Borderless` (a borderless window covering its monitor) reports `Resized` once applied. `SetCursorMode(CursorMode.Hidden)` hides the cursor over the client area only, and `SetImeRect(x, y, width, height)` places the OS composition/candidate popup at client coordinates.

`WindowOptions.focus` says whether the window takes the keyboard focus when it is shown, by `Open` or by `Show(true)`. With `false` it appears while the user goes on typing elsewhere, as fits a preview or a tool that a program opens on its own.

## Surfaces

`Window.Surface()` returns a `Surface`, a claim on the native window that a renderer keeps: the OS window is not destroyed while a surface lives, even after `Window.Close` (it is hidden instead). `Surface.Native()` gives the native handle as `Native.Win32(hwnd, hinstance)` on Windows or `Native.Unix(handle)` on Linux and macOS. The Unix handle is the address of a live `GLFWwindow`. `Surface.Size()` returns the client size. A `std.gpu` swapchain holds one, so a program may close the window and its swapchain in either order: the swapchain first is the usual one, and the window first hides it at once. A surface is plain words and `Send`; end it with `Close`.

## Errors

| Error | When |
|---|---|
| `Unsupported` | The target or runtime has no window backend, or the required GLFW library is unavailable |
| `Closed` | The window was closed |
| `Os(code)` | Window creation failed. `code` comes from Win32 or GLFW. |
| `Canceled` | The task was canceled while waiting |
| `OutOfMemory` | The event ring or the window's record could not be allocated |

## Examples

### An event loop

Opens a window and prints the scan code of each key pressed, and the text typed, until it is closed:

```mk
// verdict: ok
import std.window

Run(sys: &System): window.Error!void {
    var o := window.DefaultWindowOptions
    o.title = "keys"
    o.width = 640
    o.height = 480
    var win := try window.Open(sys.io, o)
    defer win.Close()
    for {
        ev := try win.Next(sys.io)
        match ev.kind {
            .CloseRequested { return }
            .Key(key: _, layout: _, scancode, down, repeat, mods: _) {
                if down && !repeat {
                    _ = sys.Print("key {s}\n", (s: scancode)) else {}
                }
            }
            .Text(ch) { _ = sys.Print("text {c}\n", (c: ch)) else {} }
            _ {}
        }
    }
}
```

### Held keys after a drop

A game reads the held state each frame rather than tracking every press, and so never misses a release, even after `Dropped`:

```mk
// verdict: ok
import std.window

// Step returns the player's horizontal move this frame: -1, 0 or 1.
Step(win: mut window.Window): int {
    for ev := win.Poll() {
        _ = ev
    }
    held := win.Held()
    var dx := 0
    if held.IsDown(window.Key.ArrowLeft) || held.IsDown(window.Key.KeyA) {
        dx -= 1
    }
    if held.IsDown(window.Key.ArrowRight) || held.IsDown(window.Key.KeyD) {
        dx += 1
    }
    return dx
}
```

The dogfood [sketch](../../Dogfoods/sketch) drives a window by script: it posts real messages to the window and waits for each event, and checks the program does the same as when the events are made up.

### IME, touch and clipboard

Position the IME popup, handle `Touch` and `ImePreedit`/`ImeCommit` events, and query monitor DPI/refresh or the UTF-8 clipboard:

```mk
// verdict: ok
import std.window

HandleShell(sys: &System, win: mut window.Window): window.Error!void {
    try win.SetImeRect(120, 80, 12, 24)
    mon := try win.MonitorInfo(sys.io)
    _ = mon.dpi
    _ = mon.refresh_hz
    clip := try win.GetClipboard(sys.arena.Alloc(), sys.io)
    _ = clip.Len()
    try win.SetClipboard(sys.io, "hello")
    for {
        ev := win.Poll() else { break }
        match ev.kind {
            .Touch(phase, x, y, id) {
                _ = phase
                _ = x
                _ = y
                _ = id
            }
            .ImePreedit(text, cursor_start, cursor_end) {
                _ = text.Len()
                _ = cursor_start + cursor_end
            }
            .ImeCommit(text) { _ = text.Len() }
            _ {}
        }
    }
}
```

## API

<!-- api:begin -->
Stability: Experimental (its API may change before stabilisation).

### `Button`

```
export open enum Button
```

A mouse button.

Variants:

- `Left`
- `Right`
- `Middle`
- `Back`
- `Forward`

### `CreateUnixVulkanSurface`

```
export CreateUnixVulkanSurface(
    io: Io,
    handle: uint,
    instance: uint,
    loader: uint,
): Unsupported!(code: i32, surface: uint)
```

- Errors: Unsupported

Creates a Vulkan surface on the Unix window owner. Call in `unsafe`.
Keep the `Surface` that owns the GLFW handle and the `VkInstance` live
until the call returns. Supply the `vkGetInstanceProcAddr` address from
the Vulkan 1.3 loader that created the instance. On success, the caller
owns the resulting `VkSurfaceKHR`. Returns `Unsupported` outside native
Unix or if the loader differs, and otherwise returns GLFW's `VkResult`
and handle.
O(1) besides the owner wait and native call. Allocates nothing.

### `Cursor`

```
export open enum Cursor
```

A cursor shape.

Variants:

- `Arrow`
- `Text`
- `Hand`
- `Crosshair`
- `ResizeHorizontal`
- `ResizeVertical`
- `NotAllowed`

### `CursorMode`

```
export open enum CursorMode
```

Whether the cursor shows over the client area.

Variants:

- `Normal`
- `Hidden`

### `DefaultWindowOptions`

```
export const DefaultWindowOptions: WindowOptions
```

No title, 1280 by 720 scaled, resizable, windowed, visible with the focus,
4,096 events.

### `Error`

```
export open type Error = Unsupported | Closed | Os | OutOfMemory | Canceled
```

Every error std.window returns.

### `Event`

```
export view struct Event
```

One event, stamped when the window thread received it.

Fields:

- `at: time.Instant`: The monotonic clock time.Now reads under the native Io.
- `kind: EventKind`

### `EventKind`

```
export enum EventKind
```

What happened.

Variants:

- `CloseRequested`
- `Resized(width: int, height: int)`
- `Moved(x: int, y: int)`
- `ScaleChanged(scale: f32)`
- `Minimized`
- `Restored`
- `Focus(on: bool)`
- `Key(key: Key, layout: Key, scancode: u32, down: bool, repeat: bool, mods: Mods)`: key: by position (the US-layout key at the scancode); layout: the key
  the current layout puts there.
- `Text(ch: char)`: One character of text input; never a control character.
- `Pointer(x: f32, y: f32, id: u32)`: Pointer motion in client physical pixels; id is 0 for the core mouse.
- `Button(button: Button, down: bool, x: f32, y: f32, mods: Mods, id: u32)`: Button press or release in client physical pixels; id is 0 for the core mouse.
- `Touch(phase: TouchPhase, x: f32, y: f32, id: u32)`: Touch contact lifecycle update in client physical pixels.
- `ImePreedit(text: str, cursor_start: int, cursor_end: int)`: Active IME preedit text with UTF-8 byte cursor/selection offsets.
- `ImeCommit(text: str)`: Committed IME text.
- `Wheel(dx: f32, dy: f32)`: Wheel notches; fractional from precise touchpads.
- `Hover(inside: bool)`
- `Dropped(count: int)`: count events were lost because the ring was full: motion, wheel and
  hover first; key and button events only once the reserve is full.
  Window.Held then gives the held state.

### `Fullscreen`

```
export open enum Fullscreen
```

Windowed or covering its monitor.

Variants:

- `Windowed`
- `Borderless`: A borderless window covering the monitor the window is on.

### `InputState`

```
export struct InputState
```

Keys and buttons held: built by applying events, or read from
Window.Held. Plain.

### `InputState.Apply`

```
export InputState.Apply(mut self, e: &Event)
```

Applies one event; Focus(false) clears everything held. O(1).

### `InputState.IsButtonDown`

```
export InputState.IsButtonDown(&self, b: Button): bool
```

Whether b is held. O(1).

### `InputState.IsDown`

```
export InputState.IsDown(&self, k: Key): bool
```

Whether k is held. O(1).

### `InputState.New`

```
export InputState.New(): InputState
```

Nothing held. O(1).

### `Key`

```
export open enum Key
```

Keys by position, named as W3C UI Events code values are.

Variants:

- `Unknown`
- `KeyA`
- `KeyB`
- `KeyC`
- `KeyD`
- `KeyE`
- `KeyF`
- `KeyG`
- `KeyH`
- `KeyI`
- `KeyJ`
- `KeyK`
- `KeyL`
- `KeyM`
- `KeyN`
- `KeyO`
- `KeyP`
- `KeyQ`
- `KeyR`
- `KeyS`
- `KeyT`
- `KeyU`
- `KeyV`
- `KeyW`
- `KeyX`
- `KeyY`
- `KeyZ`
- `Digit0`
- `Digit1`
- `Digit2`
- `Digit3`
- `Digit4`
- `Digit5`
- `Digit6`
- `Digit7`
- `Digit8`
- `Digit9`
- `Escape`
- `Enter`
- `Tab`
- `Backspace`
- `Space`
- `Minus`
- `Equal`
- `BracketLeft`
- `BracketRight`
- `Backslash`
- `Semicolon`
- `Quote`
- `Backquote`
- `Comma`
- `Period`
- `Slash`
- `CapsLock`
- `F1`
- `F2`
- `F3`
- `F4`
- `F5`
- `F6`
- `F7`
- `F8`
- `F9`
- `F10`
- `F11`
- `F12`
- `PrintScreen`
- `ScrollLock`
- `Pause`
- `Insert`
- `Home`
- `PageUp`
- `Delete`
- `End`
- `PageDown`
- `ArrowRight`
- `ArrowLeft`
- `ArrowDown`
- `ArrowUp`
- `NumLock`
- `NumpadDivide`
- `NumpadMultiply`
- `NumpadSubtract`
- `NumpadAdd`
- `NumpadEnter`
- `NumpadDecimal`
- `Numpad0`
- `Numpad1`
- `Numpad2`
- `Numpad3`
- `Numpad4`
- `Numpad5`
- `Numpad6`
- `Numpad7`
- `Numpad8`
- `Numpad9`
- `IntlBackslash`
- `ContextMenu`
- `ShiftLeft`
- `ShiftRight`
- `ControlLeft`
- `ControlRight`
- `AltLeft`
- `AltRight`
- `MetaLeft`
- `MetaRight`

### `Mods`

```
export struct Mods
```

Modifier keys held.

Fields:

- `shift: bool`
- `ctrl: bool`
- `alt: bool`
- `meta: bool`

### `MonitorInfo`

```
export struct MonitorInfo
```

Display metrics for the monitor containing a window.

Fields:

- `dpi: int`
- `scale: f32`
- `refresh_hz: int`
- `width: int`
- `height: int`

### `Native`

```
export open enum Native
```

The OS's handles for a window.

Variants:

- `Win32(hwnd: uint, hinstance: uint)`
- `Unix(handle: uint)`: Address of a live GLFWwindow on Linux and macOS.

### `Open`

```
export Open(io: Io, o: WindowOptions): Error!Window
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Opens a window on std's window thread (started by the first call).
Errors: Unsupported without window support, Os(code), OutOfMemory, Canceled
(repeatable: a window made meanwhile is destroyed by the thread).
Suspends until the thread answers. Allocates the event ring
(events × 32 bytes) and the shared record from the process heap, which
the window thread frees once it and the last Surface are done.

### `Os`

```
export error Os(code: i64)
```

The OS or GLFW refused the request, with its error code.

### `Surface`

```
export linear struct Surface
```

A claim on a window's native window: it is not destroyed while a
Surface lives, even after Window.Close (it is hidden instead). What a
renderer, std.gpu's swapchain or a program's own, holds. Plain words, so
it borrows nothing and is Send. Linear: end it with Close.

### `Surface.Close`

```
export Surface.Close(self)
```

Ends the claim; the last one after Window.Close destroys the native
window. Never fails. O(1).

### `Surface.Native`

```
export Surface.Native(&self): Native
```

The OS's handles, valid while s lives. O(1).

### `Surface.Size`

```
export Surface.Size(&self): (width: int, height: int)
```

The client size the window thread last saw. O(1).

### `TouchPhase`

```
export enum TouchPhase
```

Phase of a touch contact lifecycle.

Variants:

- `Begin`
- `Move`
- `End`
- `Cancel`

### `Unsupported`

```
export error Unsupported
```

The target or runtime has no available window backend.

### `Window`

```
export linear struct Window
```

A window. Linear: end it with Close. Send, not Share: one task reads its
events. It borrows nothing.

### `Window.Close`

```
export Window.Close(self)
```

Asks the window thread to destroy the window; the ring and record go
once the thread and the last swapchain on it are done. A swapchain may be
closed before the window or after it: until then the window is hidden and
not destroyed. Never waits, never fails. O(1).

### `Window.CloseRequested`

```
export Window.CloseRequested(&self): bool
```

Whether a close was requested and not yet seen as an event. O(1).

### `Window.GetClipboard`

```
export Window.GetClipboard(&self, a: &Alloc, io: Io): Error!str from a
```

- Flows: The result borrows from a.
- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Reads UTF-8 text from the OS clipboard into a, returning "" when empty or
non-text. Errors: Unsupported, Closed, OutOfMemory, Canceled, Os(code).

### `Window.Held`

```
export Window.Held(&self): InputState
```

The keys and buttons held now, from the bitmap the window thread keeps:
the state to resynchronise from after Dropped. O(1): nine atomic loads.

### `Window.MonitorInfo`

```
export Window.MonitorInfo(&self, io: Io): Error!MonitorInfo
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Queries the DPI, scale factor, refresh rate (Hz) and physical pixel mode of
the monitor hosting the window. Errors: Unsupported, Closed, OutOfMemory,
Canceled, Os(code).

### `Window.Next`

```
export Window.Next(mut self, io: Io): Error!Event from self
```

- Flows: The result borrows from self.
- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Waits for the next event; the Event borrows the window as Poll's does.
Errors: Closed, Canceled (repeatable: nothing taken). Suspends on a
Waker.

### `Window.Poll`

```
export Window.Poll(mut self): ?Event from self
```

- Flows: The result borrows from self.

The next queued event, or none. The Event borrows the window
exclusively: an ImePreedit or ImeCommit text stays valid until the next
Poll, Next or Close, which the borrow rules out while the Event lives.
O(1); frees the previous IME text, allocates nothing.

### `Window.Scale`

```
export Window.Scale(&self): f32
```

Physical pixels per logical pixel: 1.0 at 96 dpi. O(1).

### `Window.SetClipboard`

```
export Window.SetClipboard(&self, io: Io, text: str): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Writes UTF-8 text to the OS clipboard. Errors: Unsupported, Closed,
OutOfMemory, Canceled, Os(code).

### `Window.SetCursor`

```
export Window.SetCursor(&self, c: Cursor): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Sets the cursor shape. Errors: Closed. Never waits.

### `Window.SetCursorMode`

```
export Window.SetCursorMode(&self, m: CursorMode): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Shows or hides the cursor over the client area. Errors: Closed.

### `Window.SetFullscreen`

```
export Window.SetFullscreen(&self, f: Fullscreen): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Enters or leaves borderless fullscreen. Errors: Closed. Never waits.

### `Window.SetImeRect`

```
export Window.SetImeRect(&self, x: int, y: int, width: int, height: int): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Sets the IME cursor/candidate rectangle in client physical pixels. Errors:
Unsupported, Closed. Never waits; coalesced on the window thread.

### `Window.SetSize`

```
export Window.SetSize(&self, width: int, height: int): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Sets the client size in physical pixels. Errors: Closed. Never waits.

### `Window.SetTitle`

```
export Window.SetTitle(&self, title: str): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Sets the title; the thread applies the newest value. Errors: Closed.
Never waits; copies title into the shared record (at most 255 bytes).

### `Window.Show`

```
export Window.Show(&self, visible: bool): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Shows the window, with the focus if WindowOptions.focus says so, or hides
it. Errors: Closed. Never waits.

### `Window.Size`

```
export Window.Size(&self): (width: int, height: int)
```

The client size the thread last saw, in physical pixels. O(1).

### `Window.Surface`

```
export Window.Surface(&self): Error!Surface
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Claims the native window. Errors: Closed. O(1): one atomic increment.

### `Window.Wait`

```
export Window.Wait(&self, io: Io): Error!void
```

- Errors: Error (Canceled, Closed, OutOfMemory, Os(code: i64), Unsupported)

Waits until an event is queued, taking none. Errors: Closed, Canceled.

### `WindowOptions`

```
export struct WindowOptions
```

How Open makes a window. Start from DefaultWindowOptions.

Fields:

- `title: str`
- `width: int`: Client area in physical pixels; 0 is 1280 by 720 times the scale of
  the monitor the window opens on.
- `height: int`
- `resizable: bool`
- `fullscreen: Fullscreen`
- `visible: bool`
- `focus: bool`: Whether the window takes the keyboard focus when it is shown, by Open
  or by Show. With false it appears and the focus stays where it is
  until the user picks the window. A Wayland compositor decides for
  itself, and so may a system that opens a window in fullscreen.
- `events: int`: Events the ring holds: a power of two, 64 to 65,536.

<!-- api:end -->
