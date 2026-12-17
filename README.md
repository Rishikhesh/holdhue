<img src="assets/icon.svg" width="64" height="64" alt="">

# holdhue

**Hold anything against your MacBook's screen and it tells you the color. The camera stays off.**

Next to the camera is a small light sensor that macOS uses for True Tone. It only measures light, so holdhue
turns the screen into a lamp for it: the screen shines white onto whatever you hold there, and what bounces back
into the sensor is that thing's color. Then the screen flashes black for a moment, so the sensor can measure the
room's own light and take it away. A red Santa hat reads #D42E3F.

## 01 / before you start

```text
[ brightness halfway up ]   the screen is the lamp; dimmer than half is too dark
[ something matte ]         fabric, paper, leaves and skin read best
[ press it flat ]           on the glass, just under the camera, where it glows
```

## 02 / install

```sh
brew install rishikhesh/tap/holdhue
holdhue
```

Homebrew builds it from source on your Mac (one Swift file, no dependencies), so there's nothing to notarize
and nothing downloaded but the source.

`[ the room's light ]`

```sh
holdhue light
```

Reads the room instead of an object: how bright it is in lux, and its color temperature in kelvin
(2700 K is a warm bulb, 6500 K is daylight), with a swatch of the light's own tint. It updates live until
ctrl-c. Piped, it prints one reading and exits: `holdhue light | pbcopy`.

In the app, press **L** for the same reading full screen: the page goes dark so the screen's own light
doesn't count, and a circle glows in the room light's own color.

`[ from source ]`

```sh
git clone https://github.com/Rishikhesh/holdhue
cd holdhue
./build.sh
./holdhue
```

Every color you measure is copied to the clipboard right away, and they're all listed in Terminal when you quit.

## 03 / needs

A MacBook with True Tone (MacBook Pro from 2018 on, MacBook Air from 2019 on), macOS 12 or later, and the
brightness at least halfway up. On a Mac whose light sensor can't see color, it says so on the screen. It needs
the MacBook's own screen, so if the lid is closed (docked to a monitor), it asks you to open it.

```text
tested on

MacBook Pro (Mac17,10)   M5 Max   macOS 27   upstream calibration
MacBook Pro (Mac15,6)    M3 Pro   macOS 27   builds and runs
```

Not tested yet: any other MacBook. The sensor and the screen differ between models, so colors may read a little
warm or cool. Press **w** and hold up plain white paper to measure your own white; it's saved for that Mac.
If you try it on another MacBook, open an issue with your model and how a color you know came out.

## 04 / how it works

The short version: the screen shines white light on what you're holding, and the light sensor next to the
camera measures what bounces back. A red thing sends back mostly red light, a blue thing mostly blue. A quick
black flash measures the room's own light so it can be subtracted, which leaves just the object's color.

```text
screen ──▶ object ──▶ sensor ──▶ minus black ──▶ hex
white      bounces    X Y Z      the room's     copied
light      its color             light cancels
```

**The sensor.** It's the ambient light sensor macOS uses for auto-brightness and True Tone. On True Tone
MacBooks it has several color channels, and macOS turns them into CIE X, Y and Z, the standard numbers for a
color as the eye sees it. There's no public API for it. holdhue reads it through IOKit's private HID event
system (`IOHIDServiceClientCopyEvent`, event type 12, fields 7 to 9), many times a second. Reading it
needs no permission.

**The lamp.** When something is close, the screen goes to its full brightness, past normal white on screens
that support it. That light hits the object, the object absorbs part of it, and some of what's left bounces back
into the sensor. A red Santa hat sends back mostly red.

**The black flash.** The sensor also picks up room light leaking in around the object. So the screen goes white for
0.55 seconds, black for 0.45, then white for 0.45. The black reading is the room alone, and it's subtracted
from the average of the two whites, which leaves only the screen's light bounced off the object. If the two
white readings disagree by more than 30%, the object moved, and it asks you to hold still.

**The color.** Each of X, Y and Z is divided by what the sensor reads off plain white paper the same way, so
white paper comes out white. The result is converted to sRGB and copied as a hex code. A reading brighter than
white is scaled down to white's brightness. When almost no light comes back (from something black or very dark,
or from nothing pressed close), it says "Nothing came back" and doesn't guess.

**Why half brightness.** How bright the screen can go during the scan depends on the brightness setting. At
100% and 51%, the same red Santa hat read #D42E3F and #E03345. At 22% and 15%, the light coming back was about
30 times weaker, too faint to read, so below half it asks you to turn the brightness up.

**Knowing something is there.** The top of the screen glows past white. In a dim room, something held against
it bounces that glow back, and the sensor's reading rises well above the room's. In a lit room, the room light it
blocks and the glow it bounces back can come out about even, so every 1.3 seconds the glow brightens for a moment.
Room light doesn't change with the glow, but light bounced off something on the glass does. Either way, holdhue
waits for the reading to hold steady, then measures. As something comes close, the glow reaches further down the
screen, so you can see it react past whatever you're holding. It learns the room's level only while nothing is
near, and it pauses while the Mac is moving, using the built-in accelerometer. Press space to measure right away.

**The code.** One Swift file, [holdhue.swift](holdhue.swift), with no dependencies.

## 05 / caveats

- **Is it the camera?** The camera is never opened. The green light stays off, macOS never asks for camera
  permission, and nothing in the code touches AVCapture, the framework Mac apps use to read the camera.
- **What it measures.** The color of a thing under the screen's light, which is close to daylight white. Shiny
  packaging reflects the screen like a mirror and reads paler. Something held loosely, with a gap at the edge,
  reads 15 to 45% darker than the same thing pressed flat.
- The sensor's interface is private and undocumented, so a macOS update could break this.

Every number in this README was measured upstream on the M5 Max above.

Made by [Rishikhesh](https://github.com/Rishikhesh) · [MIT license](LICENSE)

Based on [nocamera](https://github.com/os6/nocamera) by Cody Collier (MIT).
