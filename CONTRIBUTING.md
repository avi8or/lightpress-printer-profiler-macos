# Contributing to Lightpress Printer Profiler

Start with the [build instructions](README.md#build-from-source) and the [developer guide](docs/DEVELOPMENT.md).

## Report a problem

Open an issue with the app version or commit, macOS version, and steps to reproduce. Describe what you expected and what happened. For a measurement issue, include the ArgyllCMS version, instrument model, measurement mode, and the relevant excerpt from the app’s **Console**. Say whether the reading came from the simulator or a physical instrument.

Use sample files you have permission to share. Remove account details, local paths, and identifying project or client information from logs, images, profiles, and measurement files.

## Submit a change

1. Build the app and reproduce the problem, or describe the workflow you’re adding.
2. Make the change and run the verification checks that cover it. For an interface change, also exercise the affected workflow in the built app.
3. Explain the user-visible change, the files or formats it affects, and the checks you ran in the pull request. Include screenshots for visual changes and note any checks that need hardware or an external fixture.

For changes to a saved format, check that an existing project or portable package still opens and that a newly saved copy can be reopened. For a measurement or profile-building change, keep targets, readings, and print-run records linked, and use synthetic fixtures for repeatable checks.

Contributions are distributed under the repository’s [AGPL-3.0-only license](LICENSE).
