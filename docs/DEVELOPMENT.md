# Developer guide

## Local build

Install Apple’s Command Line Tools or Xcode and use macOS 15 or later. The app is built directly with `xcrun swiftc`. The [build script](../script/build_and_run.sh) compiles all Swift files in `Sources`, combines the Apple silicon and Intel executables, stages the bundle, and signs it ad hoc for local use. It packages the Help pages, reference target, icon, and instrument simulators. The source build needs no package manager or network access.

```sh
./script/build_and_run.sh --build  # Compile and package.
./script/build_and_run.sh          # Compile, package, and open the app.
```

Install ArgyllCMS separately to exercise chart generation and profiling. If the app can’t find it, open **Settings → ArgyllCMS** and choose its installation folder. The built app uses macOS frameworks directly and invokes ArgyllCMS programs as subprocesses.

## Where to start in the code

| Area | Starting point |
| --- | --- |
| App entry point, sidebar, and project tools | [main.swift](../Sources/main.swift) contains the `Explorer` application delegate and connects the workflow pages. |
| Project overview and saved work | [ProjectOverview.swift](../Sources/ProjectOverview.swift) presents project state. [WorkStorage.swift](../Sources/WorkStorage.swift) reads work records and package files. [ProjectFolderExport.swift](../Sources/ProjectFolderExport.swift) exports and restores project folders. |
| Target design and print records | [WorkTargetDesign.swift](../Sources/WorkTargetDesign.swift) describes target design. [ChartAssets.swift](../Sources/ChartAssets.swift) handles chart files, and [PrintJobSnapshot.swift](../Sources/PrintJobSnapshot.swift) records the settings and files associated with a print run. |
| Chart measurement and spot readings | [ScanSession.swift](../Sources/ScanSession.swift) and [SpotReadSession.swift](../Sources/SpotReadSession.swift) manage instrument sessions. [ChartreadReader.swift](../Sources/ChartreadReader.swift) and [SpotreadReader.swift](../Sources/SpotreadReader.swift) interpret the tools’ output. [ChartAcquisition.swift](../Sources/ChartAcquisition.swift) records scan attempts and resume state. |
| Profile building and validation | [ArgyllInstallation.swift](../Sources/ArgyllInstallation.swift) resolves the tool installation, [WorkJobs.swift](../Sources/WorkJobs.swift) runs profile-building jobs, and [WorkPatchEvidence.swift](../Sources/WorkPatchEvidence.swift) classifies measurements by their relation to the fit. |
| Profile inspection and proofing | [ProfileLibrary.swift](../Sources/ProfileLibrary.swift) supplies the Profiles browser. [WorkColor.swift](../Sources/WorkColor.swift) implements ICC transforms and [WorkProofDiagnostics.swift](../Sources/WorkProofDiagnostics.swift) handles proof comparisons and diagnostics. |
| Help and verification | [HelpConcepts.swift](../Sources/HelpConcepts.swift) connects app Help to [bundled pages](../Resources/Help/sources.html). Files named `*Verification.swift` contain checks run through the app. |

A typical job starts with a TI1 patch plan, produces a TI2 chart layout and printable pages, and saves the measured data as TI3. The print record connects those files to a physical print run. The project retains each built ICC revision and the evidence used to fit or check it.

The Projects library lives under `~/Library/Application Support/Lightpress Printer Profiler/Projects`. Project folders include a `project.json` record. Standalone `.lightpresswork` packages contain a work record and the files that travel with it. Keep file references and optional fields readable when changing either format, and check both local reopen and portable restore.

## Verify a change

```sh
./script/build_and_run.sh --verify
```

Run verification from a logged-in macOS desktop session because it opens the app through Launch Services. The standard run exercises project search, window sizing and relaunch, target layout, and profiling workflows. Install ArgyllCMS before running the full suite. The script prints the temporary output directory, which contains each check’s output and any generated images or data. Verification uses its own project storage and preferences.

| Command option | What it exercises |
| --- | --- |
| `--verify-home` | Project search, navigation, and resuming work. |
| `--verify-windows` | Workspace and auxiliary window sizing. |
| `--verify-proof` | Profile proofing and image interaction. Set `LIGHTPRESS_VERIFY_ICC` to a readable RGB printer output ICC. |
| `--verify-guide` | The measured-sheet walkthrough and its screenshots. Set `LIGHTPRESS_VERIFY_ICC` to a readable RGB printer output ICC. |

Use **Settings → Measuring → Simulated instrument** to exercise scan and spot-read interface changes without hardware. The simulator scripts use [mock-instruments.tsv](../script/mock-instruments.tsv) and can stage calibration prompts and reading failures. Check real instrument behavior separately when changing a parser, calibration prompt, or scan-resume flow.

Regenerate the compiled icon with `xcrun swift script/make_icon.swift` after editing [AppIcon.svg](../Resources/AppIcon.svg). Update the [bundled guide](../Resources/Help/printed-sheet.html) if the steps for checking a printed sheet change.
