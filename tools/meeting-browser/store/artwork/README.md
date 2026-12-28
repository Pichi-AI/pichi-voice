# Pichi Voice artwork

Use [small-neutral.png](small-neutral.png) and [marquee-neutral.png](marquee-neutral.png) for the store listing. The [Chrome Web Store image guide](https://developer.chrome.com/docs/webstore/images) recommends artwork without text for a multilingual listing. Promo images are shared across locales. The `-ru` and `-en` versions are alternatives for single-language placements.

| Placement | Pixels | File |
| --- | --- | --- |
| Small tile | 440 × 280 | [Neutral](small-neutral.png) · [English](small-en.png) · [Русский](small-ru.png) |
| Marquee | 1400 × 560 | [Neutral](marquee-neutral.png) · [English](marquee-en.png) · [Русский](marquee-ru.png) |

The tiles are full-bleed RGB PNGs. They are promotional artwork. The listing also needs a separate screenshot of the actual extension in use. Keep the `store` directory outside the extension ZIP. Include the [four PNG icons](../../icons) referenced by the manifest.

## Render the source files

Each PNG has a self-contained SVG design of the same name. The localized designs use Inter Bold and Medium. No font binary is shipped. From the repository root, with librsvg 2.63.5 and the fonts available locally, run the following command for the desired design.

```sh
artwork=tools/meeting-browser/store/artwork
rsvg-convert "$artwork/small-neutral.svg" -o "$artwork/small-neutral.png"
```

## Extension icons

The four icons use the [approved macOS vector](../../../../Sources/Fluid/Branding/pichi-icon.svg) with a transparent margin suited to each placement. The [store icon](../../icons/128.png) occupies the central 96 × 96 pixels of a 128 × 128 transparent PNG. The smaller icons use one, two and three transparent pixels per edge to remain legible on the toolbar and in menus.

```sh
source_icon=Sources/Fluid/Branding/pichi-icon.svg
icons=tools/meeting-browser/icons
rsvg-convert --width=14.933333333 --height=14.933333333 --page-width=16 --page-height=16 --top=0.533333333 --left=0.533333333 -o "$icons/16.png" "$source_icon"
rsvg-convert --width=29.866666666 --height=29.866666666 --page-width=32 --page-height=32 --top=1.0666666666 --left=1.0666666666 -o "$icons/32.png" "$source_icon"
rsvg-convert --width=44.8 --height=44.8 --page-width=48 --page-height=48 --top=1.6 --left=1.6 -o "$icons/48.png" "$source_icon"
rsvg-convert --width=102.4 --height=102.4 --page-width=128 --page-height=128 --top=12.8 --left=12.8 -o "$icons/128.png" "$source_icon"
```

Before release, inspect both toolbar sizes on light and dark backgrounds and check the promotional images at half size. See the [manifest icon documentation](https://developer.chrome.com/docs/extensions/reference/manifest/icons) and [store listing guidance](https://developer.chrome.com/docs/webstore/best-listing).
