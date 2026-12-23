# What’s New after a Mac update

The post-update window keeps FluidVoice’s horizontal row of vertical feature cards. Each card presents a highlight from the installed release in the interface language. The app reads the bilingual Markdown file for its release tag from its signed resources, so the window also works offline. Release history renders the full GitHub descriptions, including installation instructions, both translations and their language links.

## Preparing the text

Start each new highlight bullet with a short bold title followed by its detail. The cards are for new features. Fixed bugs are one line without details, and a version that only fixes bugs keeps the cards of the main recent features: see [New features in detail, bugs in one line](development/release-notes.md#new-features-in-detail-bugs-in-one-line). The window names one version, so the text never names earlier, skipped or unpublished versions. Each card gets its own illustration and, where the feature has a place in the app, a button that opens it; cards never link to GitHub. The rules are in [One version on the screen](development/release-notes.md#one-version-on-the-screen) and [Highlight cards](development/release-notes.md#highlight-cards). Write the highlights once when preparing the [public release notes](development/release-notes.md). Keep the English and Russian bullets together with the rest of the description in `Sources/Fluid/Resources/PichiReleaseNotes-TAG.md`. The filename includes the complete tag, for example `v0.5.0`. The same file supplies the GitHub draft. Later edits on GitHub reach the online history when it refreshes. The copy in the signed app is fixed at build time.

## When the window appears

- The active main window waits for onboarding, blocking activity and other sheets to finish. Only one window can present the highlights at a time.
- Closing the window acknowledges the installed version and build. The app remembers the last 32 acknowledgements locally. Help > What’s New can reopen the notes after dismissal.
- An interruption such as starting a recording dismisses the sheet without acknowledging it. The app can try again when eligible.
- If the installed version has no matching usable notes, the automatic window stays closed. Help > What’s New opens release history.
