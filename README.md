<p align="center">
  <img src="docs/icon.png" width="118" height="118" alt="">
</p>

<h1 align="center">Downhill</h1>

<p align="center">
  <strong>Backcountry snowboarding for Mac.</strong><br>
  Pick your line down Halden East Face. Land a trick and watch it back from four angles.
</p>

<p align="center">
  <a href="#build-and-play">Play</a> ·
  <a href="#controls">Controls</a> ·
  <a href="#replays">Replays</a> ·
  <a href="CONTRIBUTING.md">Contribute</a> ·
  <a href="LICENSE">MIT</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/ride.jpg">
    <img src="docs/gameplay.gif" width="800" alt="A rider in orange launches off The Edge, lands a backflip 720 melon and rides out through powder.">
  </picture>
  <br>
  <sub>The Edge · Backflip 720 melon · 26,810 points</sub>
</p>

## Build and play

You need an **Apple silicon Mac running macOS 14 or later** and Xcode or the Command Line Tools. If you need the tools, run `xcode-select --install` first.

```sh
git clone https://github.com/ethanplusai/downhill.git
cd downhill
./scripts/build.sh
open build/Downhill.app
```

Press **Return** on the keyboard, **A** on Xbox or **Cross** on PlayStation to drop in.

<details>
<summary>Rebuilding, graphics settings and local saves</summary>

The build script uses ad hoc signing for your Mac. It includes the [MIT license](LICENSE) at `Downhill.app/Contents/Resources/LICENSE.txt`. It leaves an existing build untouched. To build another copy, run `./scripts/build.sh build/second-run` and open `build/second-run/Downhill.app`.

Downhill starts in **Maximum Detail** and targets 60 fps. Press **Command + I** to see the display rate and internal resolution. **Command + 1** selects Adaptive HD and **Command + 2** restores Maximum Detail. On battery or in Low Power Mode, both settings lower the detail until full power returns. **Command + J** hides the riding HUD. If the frame rate drops, check for other apps using the GPU.

The game runs offline. Your best score, time and preferences, including graphics, HUD and controller vibration, stay on your Mac. Your current highlight stays in memory until you restart or quit. Save it first if you want to keep it.

</details>

## Ride Halden East Face

The course drops **586 metres over 1.42 km**. A clean run through all 21 gates takes a little over a minute. At **gate 8**, go left through gold for the bigger jump or right through blue for speed. Both routes count. Splitting the two pairs of flags breaks your streak.

| ![The rider digs an edge into powder between the trees.](docs/carve.jpg) | ![The rider is upside down over Windlip with the valley below.](docs/flip.jpg) |
| --- | --- |
| **Hold an edge.** Turn early on blue ice. In powder, flatten the board to carry speed or lean in to throw snow. | **Try Windlip.** Approach straight, pop off the lip and tap **Z** as the board leaves the snow. If you add a spin, release it early to land square. |

Every two consecutive gates add 0.5× to your multiplier, up to **5×**. It applies to tricks too. Beat 92 seconds for a time bonus. Finish without a fall or recovery for another 2,000 points.

## Controls

| Move | Keyboard | Xbox | PlayStation |
| --- | --- | --- | --- |
| Carve or spin | A / D or ← / → | Left stick | Left stick |
| Tuck for speed | W or ↑ | RT | R2 |
| Brake | S or ↓ | LT | L2 |
| Crouch, then release to jump | Space | A | Cross |
| Hold again in the air to grab | Space | A | Cross |
| Backflip / frontflip | Z / X | LB / RB | L1 / R1 |
| Pause or resume | Esc | Menu | Options |
| Ride again from results | Return | A | Cross |

Tap a flip button for one rotation. Hold it on a big drop to go around again. **R** restarts the run, **M** toggles sound and **Control + Command + F** toggles full screen.

<details>
<summary>Connecting a controller</summary>

Pair in **System Settings > Bluetooth** or connect by USB if your controller supports it. Downhill recognizes Xbox, DualShock 4, DualSense and other extended gamepads supported by macOS. Prompts follow the device you use. Disconnecting the active controller pauses the ride.

The D-pad can steer, tuck or brake. In the pause menu, move up or down and press **A** or **Cross** to select an item. Press **B** or **Circle** to resume. Toggle landing and collision feedback under **Downhill > Controller Vibration**.

</details>

## Replays

![The replay camera leads the rider into a landing as snow fans out behind the board.](docs/replay.jpg)

Cross the finish and the camera cuts to your best clean landing. The jump in the GIF lasts 2.87 seconds. In the replay, the camera tracks the board through the air, slows down at touchdown and pulls back as you ride away. Stay on the ground and a clean carve can make the cut.

| Action | Keyboard | Xbox | PlayStation |
| --- | --- | --- | --- |
| Watch the current highlight | V | X | Square |
| Skip playback | Esc | B | Circle |
| Save widescreen · 16:9 | E | Y | Triangle |
| Save vertical · 9:16 | P | LB + Y | L1 + Triangle |

Watch mid-run to pause at your current position. Give a landing 1.8 seconds of clean riding to qualify. Turn automatic playback on or off under **Replay > Play Highlight After Finish**.

**Save from pause or results.** Each MP4 renders again at 1080p and 30 fps with stereo sound, no HUD and framing for the chosen orientation. Press **Esc**, **B** or **Circle** to cancel. Find your clips in **Downloads / Downhill Replays** or use **Replay > Show Saved Replays**.

## Under the hood

Downhill runs natively in Objective-C++ and Metal. The [board simulation](src/Sim.h) runs at 120 Hz. It reads the same [snow surface](src/Shared.metal) as the renderer, so the blue patch you see changes how far the board slides. [Audio](src/SnowAudio.h) responds to edge pressure, speed and impact.

The [replay director](src/Replay.h) keeps the last 12 seconds of rider poses, board tracks and spray, plus the best clip. That's how a run you rode from behind can play back from the side.

The full project, including the code, tools, docs and screenshots, is available under the [MIT License](LICENSE).

[Contribute](CONTRIBUTING.md) · [Run the tests](CONTRIBUTING.md#test-your-change) · Built by [Ethan](https://x.com/ethanplusai)
