# GitHub release notes

This guide owns the public release-description convention for Pichi Voice. The product owner confirmed English and Russian descriptions with clearly separated language sections on November 13, 2026. Keep the same format between releases; changing the app's interface language does not change the audience of its public release notes.

## One release, two languages

- Publish one release and one asset set for each version. Put both translations in that release's Markdown body. Do not create separate language tags, releases or installers.
- Use the title `Pichi Voice VERSION`, with the public version only. Follow the existing [version and distribution policy](macos-distribution.md#public-versions-and-compatibility).
- Start the body with links labelled `English` and `Русский`. Follow with visible `## English` and `## Русский` sections, in that order. Use version-scoped custom anchors so navigation also works on the page showing several releases.
- Keep both language sections and their highlights expanded. Place any long supplementary details below the highlights.
- Use matching `What's new` / `Что нового` and `Install` / `Установка` subsections. Cover the same changes, requirements, limitations and installation facts in both languages. Translate meaning naturally; do not add unsupported claims to one translation.
- Lead with new features in short bullets and put all fixed bugs in one line (see [New features in detail, bugs in one line](#new-features-in-detail-bugs-in-one-line)). Include relevant limitations and migration steps. Keep internal build numbers, CI logs, implementation history and references to other versions out of the main narrative (see [One version on the screen](#one-version-on-the-screen)). Link to PRs or put necessary technical details after both language sections.
- Keep product/provider names, file names, tags, URLs and source identifiers exact. Use the same download files in both translations. Country flags are unnecessary for identifying a language.

GitHub's documented release model has one `body` string, not separate author-provided bodies selected by the visitor's locale. These navigation links select sections of the same description; they are not an automatic language switch. Browser translation is separate from the project's translations.

## One version on the screen

The post-update window and the top of the GitHub release name one version. Everything below that name describes what this version gives the user compared with what they had before; only a version without new features also [keeps the main recent ones](#new-features-in-detail-bugs-in-one-line). The product owner set this rule on December 18, 2026, after the 0.5.3 window said its changes had been "prepared for the unpublished version 0.5.2":

> Если на экране в самом верху написана одна версия основная, то там потом не должны какие-то отсылки к предыдущим версиям каким-то быть. Особенно вот такие, что какие-то технические, да, что там что-то там не опубликовано в какой-то там версии там и так далее. То есть это путает пользователя.

(If the top of the screen names one main version, nothing below it may refer to earlier versions, least of all technical remarks such as something not having been published in some version. It confuses users.)

- Do not mention other version numbers in the introduction or the highlights: no earlier, skipped, unpublished or draft versions, and no "since", "carried over from" or "prepared for".
- When work from an unpublished candidate ships later, describe it as part of the version that ships. The user never saw the unpublished version.
- Keep release mechanics out of the user text: build numbers, tags, drafts, CI, notarization, merge or PR history, internal names of branches, tests and services. The `Install` section may state platform requirements, signing and the download file, as the template does.
- A change that needs the user to act, such as renaming the meeting agent skill, says what to do in the app, not which version introduced the old behaviour.
- Read the finished window in both languages as a user who skipped several versions. If a sentence only makes sense to someone who follows the repository, rewrite or remove it.

## New features in detail, bugs in one line

The text of a version is about what is new. The product owner set this rule on December 23, 2026, after a window of a version described two fixed errors on its cards:

> Обычно пишут, что исправлены некоторые баги и не пишут, в чем они заключались так подробно [...] А что должно оставаться, это важные изменения, какие-то с последних версий. И если в текущей версии нет каких-то суперважных изменений, то просто пишутся, что исправлены какие-то баги. [...] Нужно писать про новые какие-то функции, про новые фичи.

(Updates usually say that some bugs were fixed and do not explain in such detail what they were. What should stay are the important changes of the latest versions. If the current version has no really important changes, it simply says that some bugs were fixed. Write about new functions and new features.)

- Cards and detailed bullets are for new features and for changes a user has to know about: a setting that moved or changed, what is sent, what is kept.
- All fixed bugs of a version are one line: "Some bugs were fixed." / "Исправлены некоторые ошибки." It is the last bullet of `What's new`, below at least three features. With fewer new features it stands in the introduction. Do not say what they were, what caused them or whom they affected, and do not dress up a fix as a feature. The pull requests at the end of the description lead to the details.
- A version without important new features says so in its introduction, "Some bugs were fixed. Here are the main new features of recent versions." / "Исправлены некоторые ошибки. Вот главные новинки последних версий.", and keeps the three main features of the recent versions below it, with their cards and without version numbers.
- The first three bullets are cards, so the line about bugs never stands among them. A version with one or two new features can fill the other cards with main features of recent versions.

## Highlight cards

The first three bullets of `What's new` / `Что нового` become the cards of the [post-update window](../whats-new.md). Put the three new features users will notice most first, in that order. Each card follows the editorial contract of upstream FluidVoice (see its release highlights at commit `9912eca0`, where each card has its own illustration and an action such as "Explore Ripple" that opens the matching place in the app):

- **Its own illustration.** A small static picture of the feature itself, such as a meeting transcript, the call-detection prompt or the feedback form. Never reuse one picture for several cards, and never show the Help menu as a stand-in.
- **An action that opens the feature.** The button names the place, for example "Open Pichi Meet settings", and closes the window there. A card whose change has no place in the app has no button.
- **No GitHub button on a card.** The full release text is already in Help > Change logs. The window has one link to release history at most, below the cards.
- The bold title of the bullet is the card title. Keep it to one line where possible and the description to about three lines.

The illustration and action of each card are chosen in `ReleaseHighlightsContent.presentation(for:)`. Add the entries for the new tag before freezing the source; a version that keeps the cards of recent features shares their entries, as `v0.7.1` does. A card without an entry shows its text only, with no picture and no button, and `PichiReleaseHighlightsTests` fails when the newest bundled notes have a card without its own illustration.

## Template

Replace `VERSION` in prose with the public version, such as `0.2.3`. Replace `VERSION-ANCHOR` with its hyphenated form, such as `0-2-3`. For historical tags sharing a public version, include the build or tag suffix in the anchor to keep it unique. Remove all placeholders before publication.

```markdown
[English](#release-VERSION-ANCHOR-en) · [Русский](#release-VERSION-ANCHOR-ru)

<a name="release-VERSION-ANCHOR-en"></a>

## English

### What's new

- **Name of the first feature.** Describe a verified new feature.
- **Name of the second feature.** Describe it.
- **Name of the third feature.** Describe it.
- Some bugs were fixed.

### Install

State the supported platform and installation or update steps.

---

<a name="release-VERSION-ANCHOR-ru"></a>

## Русский

### Что нового

- **Название первой функции.** Опишите ту же подтверждённую новую функцию.
- **Название второй функции.** Опишите её.
- **Название третьей функции.** Опишите её.
- Исправлены некоторые ошибки.

### Установка

Укажите ту же поддерживаемую платформу и порядок установки или обновления.

---

**Changes / Изменения:** links to the relevant pull requests.
```

## Publication and corrections

Before freezing the source, commit the reviewed public Markdown as `Sources/Fluid/Resources/PichiReleaseNotes-TAG.md`, using the full tag in the filename, for example `PichiReleaseNotes-v0.5.0.md`. Use the language anchors and headings in the template and write each highlight as a bullet with a short bold title and a description. A short introduction above the bullets supplies the sheet subtitle. Use stable tag URLs for source links that refer to the release itself.

The signed app reads the matching file offline for its [post-update window](../whats-new.md). The release helper compares the copy in the app with the pinned source before packaging, creates the GitHub draft with that body, and checks the body again before publication. If an editor changes the draft, review the difference. Restore the reviewed body to the draft or prepare a new candidate with the revised text.

Before publication, check both translations, anchors, rendered headings and links. Separate implemented, tested, published, installed and user-confirmed states. Only claim data preservation or native acceptance to the extent actually verified.

A later GitHub description or translation correction appears in release history on refresh. The offline window retains the text included when the app was signed. When authorized to correct an existing release, back up its current metadata and body, update only `body`, read it back, and verify that release ID, tag/source, title, publication date, stable/prerelease state, Latest selection and asset IDs/sizes/digests remain unchanged. Published binary assets and tags stay immutable. Do not rewrite unrelated historical notes.

## References and examples

- [GitHub release API](https://docs.github.com/en/rest/releases/releases): one description body and separate release identity/asset fields.
- [GitHub Markdown section links and custom anchors](https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax#custom-anchors).
- [GitHub collapsed sections](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/organizing-information-with-collapsed-sections).
- [FACEIT Absolute 2.6.0](https://github.com/growlee/FACEIT-Absolute/releases/tag/v2.6.0): Russian and English sections with navigation links in one release.
- [OverTranslate 2.11.0](https://github.com/Hon-Lu/OverTranslate/releases/tag/2.11.0): named collapsible sections for several languages.

These are examples of presentation choices, not a universal requirement or an endorsement of those products. The standard Markdown headings and short outcome-oriented copy also preserve the style of [upstream FluidVoice](https://github.com/altic-dev/FluidVoice/releases/tag/v1.6.13), with the smallest necessary addition for the two Pichi Voice languages.
