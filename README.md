# Lightpress Printer Profiler

Lightpress Printer Profiler is a native macOS front end for Graeme Gill’s ArgyllCMS. We built the graphical interface and project workflow for RGB printer profiling. ArgyllCMS is the profiling engine. It generates the test charts, drives the measuring instruments, processes the readings, and builds the ICC profiles.

**[Download for Mac](https://github.com/avi8or/lightpress-printer-profiler-macos/releases/download/v0.1/Lightpress-Printer-Profiler-v0.1-macOS-universal.zip)**

Signed and notarized. Requires macOS 15 or later on Apple silicon or Intel.

**ArgyllCMS is a required dependency for printer profiling.** Install it separately before using the profiling tools. [Install ArgyllCMS on macOS](https://www.argyllcms.com/doc/Installing_OSX.html)

Thank you, Graeme, for creating and maintaining ArgyllCMS. If you find this app useful, please consider supporting the work it relies on. [Donate on the ArgyllCMS website](https://www.argyllcms.com/#:~:text=Your%20continued%20support%20is%20important.)

## Preview

[![An A3 test chart preview beside paper and instrument settings](docs/screenshots/target-layout.png)](docs/screenshots/target-layout.png)

**Target layout.** Fit a chart to the sheet and measuring instrument before printing. Select any screenshot for a larger view.

| Design patches | Soft proof |
| --- | --- |
| [![Design Patches showing a grid of printer test patches beside an RGB cube](docs/screenshots/design-patches.png)](docs/screenshots/design-patches.png) | [![The same reference ramps split between sRGB and a CMYK print profile](docs/screenshots/soft-proof.png)](docs/screenshots/soft-proof.png) |
| Set the patch budget and see how the recipes fill the RGB cube. | Drag the split to compare how two profiles render the same image. |

| Check against readings | Spot Read |
| --- | --- |
| [![A profile check table comparing measured and predicted swatches with a color difference for each patch](Resources/Help/inspect-patch.png)](Resources/Help/inspect-patch.png) | [![A simulated spot reading compared with an earlier reading for the same patch](docs/screenshots/spot-read.png)](docs/screenshots/spot-read.png) |
| Find which patches differ most from the profile’s predictions. | Compare a single patch with an earlier reading and see its ΔE00. |

## Features

- Design and print characterization targets, measure them with an ArgyllCMS-supported instrument, and build an ICC profile for a specific printer, paper, and print setting.
- Compare a profile’s predictions with an independent verification sheet, then target weak regions with a refinement chart.
- Inspect ICC profiles with gamut plots, neutral-axis measurements, and side-by-side soft proofs. Use Spot Read for individual patches and reference comparisons.
- Keep projects in a local library and export portable copies with their profiles, charts, and readings.

## Run the app

A prebuilt copy of Lightpress Printer Profiler runs on macOS 15 or later on Apple silicon and Intel Macs. Open the app in Finder.

Keep the extracted ArgyllCMS folder together so its tools can find their reference files. In the app, open **Help → Set Up ArgyllCMS…**, then click **Check Again** or choose the extracted folder or its `bin` directory. [ArgyllCMS macOS downloads](https://www.argyllcms.com/downloadmac.html)

## Build from source

Apple’s Xcode Command Line Tools are required only for building the app from source. Run these commands from the repository root.

```sh
xcode-select --install
./script/build_and_run.sh
```

Run the first command if the Command Line Tools are missing. The build script creates and opens `.build/Lightpress Printer Profiler.app`, a universal app for Apple silicon and Intel Macs. Pass `--build` to build without opening it.

## First profiling project

1. Open **Projects** and create a project. In **Printer setup**, record the printer, paper, and print settings you intend to profile.
2. Use **Design patches** and **Target layout** to generate a chart for your instrument. Print it at the intended size with color correction bypassed, and record the run in **Print & inspect**.
3. In **Measure & review**, scan the printed chart or import its readings. Use **Build profile** to create the ICC revision.
4. Use **Validate** with a separate printed and measured chart to check accuracy. Open **Profiles** to compare revisions or soft-proof an image.

To explore measurement without hardware, choose a **Simulated instrument** under **Settings → Measuring**. The app labels simulated readings and excludes them from profile builds and saved checks.

Open **Help → Lightpress Printer Profiler Concepts** for explanations of the tools and settings. The illustrated guide walks through checking a profile against a measured sheet. [Printed-sheet guide](Resources/Help/printed-sheet.html) · [Help references](Resources/Help/sources.html)

## Contributing

Set up a local build, find the code behind each workflow, and run the checks described in the [developer guide](docs/DEVELOPMENT.md). See [CONTRIBUTING.md](CONTRIBUTING.md) for what to include in an issue or pull request.

## License and credits

Lightpress Printer Profiler is licensed under the GNU Affero General Public License, version 3 only (AGPL-3.0-only). Lightpress Studios and contributors developed the app. Graeme Gill and the ArgyllCMS contributors develop the external color-management tools. Apple ColorSync performs the app’s ICC transforms. [App license](LICENSE) · [ArgyllCMS credits and licenses](https://www.argyllcms.com/doc/ArgyllDoc.html)
