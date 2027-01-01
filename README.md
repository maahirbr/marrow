# Marrow

Marrow turns a folder of your samples into phrases that play in key. It is a plugin (VST3 and CLAP) and an app for Mac.

![Marrow's window: the samples and their steps on the left, the notes on the right, the knobs below](docs/window.png)

**Download and instructions: [marrow.kagaz.page](https://marrow.kagaz.page)**. It needs Apple silicon and macOS 15 or newer.

I made Marrow for fun and to experiment, not to make money or to sell it as my intellectual property. It is free, and what you make with it is yours. It comes as it is, with no promises.

## What it does

- Chops drums, loops, chords and one-shots, and tunes them to the key and scale of your song.
- Makes new rhythms on a groove, with swing, in 4/4 and in 3/4, 5/4, 7/8, 9/8 and 11/8.
- Lets you change any step, note, volume, chance or effect by hand, and keep four phrases side by side.
- Blends two of your samples into a new sound, and makes a soft pad from the notes.
- Gives you the phrase as WAV, stems or MIDI to drag into your project, and saves rhythms as patterns to use on other samples.

It works offline, sends nothing anywhere and never changes your samples.

## Build it

You need a Mac with Apple silicon, Xcode, CMake, Ninja, and [Blood](https://github.com/anomalyco/blood) 0.0.25 in `~/.blood/toolchains/v0.0.25`. For the VST3 you also need [clap-wrapper](https://github.com/free-audio/clap-wrapper) v0.17.0 and the [VST3 SDK](https://github.com/steinbergmedia/vst3sdk) v3.8.0_build_66 in `~/.cache/clap-vst3`, as `clap-wrapper` and `vst3sdk`.

```sh
MARROW_SIGN=- ./build.sh clap    # or app, vst3, all
```

`MARROW_SIGN` is the certificate to sign with, and `-` means without one. The result is in `build/`, and nothing is installed.

The engine is written in Blood (`engine/`), the Mac side in Objective-C (`shell/`) and the window is one canvas (`ui/index.html`). [CLAUDE.md](CLAUDE.md) has the map, the decisions and the checks.

Marrow is under the [MIT licence](LICENSE). It uses [CLAP](https://github.com/free-audio/clap), clap-wrapper and the VST3 SDK, all MIT. VST is a registered trademark of Steinberg Media Technologies GmbH.
