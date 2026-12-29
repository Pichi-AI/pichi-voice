# Pichi Voice artwork

Use [small-neutral.png](small-neutral.png) and [marquee-neutral.png](marquee-neutral.png) for the store listing. The [Chrome Web Store image guide](https://developer.chrome.com/docs/webstore/images) recommends artwork without text for a multilingual listing. Promo images are shared across locales. The `-ru` and `-en` versions are alternatives for single-language placements.

| Placement | Pixels | File |
| --- | --- | --- |
| Small tile | 440 × 280 | [Neutral](small-neutral.png) · [English](small-en.png) · [Русский](small-ru.png) |
| Marquee | 1400 × 560 | [Neutral](marquee-neutral.png) · [English](marquee-en.png) · [Русский](marquee-ru.png) |

The tiles are full-bleed RGB PNGs. They are promotional artwork. The listing also needs a separate screenshot of the actual extension in use. Keep the `store` directory outside the extension ZIP. Include the [six PNG icons](../../icons) referenced by the manifest.

## Render the source files

Each PNG has a self-contained SVG design of the same name. The localized designs use Inter Bold and Medium. No font binary is shipped. From the repository root, with librsvg 2.63.5 and the fonts available locally, run the following command for the desired design.

```sh
artwork=tools/meeting-browser/store/artwork
rsvg-convert "$artwork/small-neutral.svg" -o "$artwork/small-neutral.png"
```

## Extension icons

Use the [standalone brand mark](../../../../Sources/Fluid/Branding/pichi-mark.svg) on the Chrome toolbar so the visible mark fills its 16 device-independent pixels. Render a separate PNG for 1×, 1.25×, 1.5×, 2× and 3× display scales. Keep the [store icon](../../icons/128.png) on its original [macOS tile](../../../../Sources/Fluid/Branding/pichi-icon.svg) with the central 96 × 96 pixels surrounded by the store margin.

```sh
source_icon=Sources/Fluid/Branding/pichi-icon.svg
icons=tools/meeting-browser/icons
for size in 16 20 24 32 48
do
    rsvg-convert --width="$size" --height="$size" -o "$icons/$size.png" Sources/Fluid/Branding/pichi-mark.svg
done
rsvg-convert --width=102.4 --height=102.4 --page-width=128 --page-height=128 --top=12.8 --left=12.8 -o "$icons/128.png" "$source_icon"
```

Before release, inspect the toolbar sizes on light and dark backgrounds and check the promotional images at half size. See the [manifest icon documentation](https://developer.chrome.com/docs/extensions/reference/manifest/icons) and [store listing guidance](https://developer.chrome.com/docs/webstore/best-listing).
