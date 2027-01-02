# ZyncBase brand

The ZyncBase logo is a zinc crystal: three facets of one solid block with a
live core where they meet. Use the files in this folder as they are.

## Files

| File | Use it for |
|---|---|
| `lockup-on-dark.svg`, `lockup-on-light.svg` | The primary logo: README headers, site navigation, slides. |
| `lockup-card.svg`, `lockup-client-card.svg`, `lockup-backend-card.svg`, `lockup-testing-card.svg` | The logo, and the crystal with "@zyncbase/client", "@zyncbase/backend", or "@zyncbase/testing", on a gunmetal (`#15181C`) card. They head the npm READMEs: npm has a light and a dark theme, and a README image can't tell which one is active. |
| `mark-on-dark.svg`, `mark-on-light.svg` | The crystal alone, where the name is already visible. 24 px and up. |
| `mark-mono-white.svg`, `mark-mono-ink.svg` | One-colour use: print, photos, coloured backgrounds. |
| `favicon.svg` | Browser tabs. Follows the system light/dark setting. |
| `favicon.ico`, `favicon-32.png` | Fallback favicons (16, 32, 48 px). |
| `icon.svg` | Avatars and app icons: the crystal on a rounded gunmetal (`#15181C`) tile. |
| `icon-128.png` | The icon as a PNG, where a raster image is needed. Show it at 64 px. |
| `social-preview.svg`, `social-preview.png` | 1280 × 640 link preview. Upload the PNG under the repository's Settings → Social preview. |
| `stack-collapse-on-dark.svg`, `stack-collapse-on-light.svg`, `architecture-on-dark.svg`, `architecture-on-light.svg` | README stack-collapse and architecture diagrams in light and dark variants. Transparent outer background so they sit on any page. |
| `stack-collapse-on-dark.png`, `stack-collapse-on-light.png`, `architecture-on-dark.png`, `architecture-on-light.png` | 2× raster exports (`1840×640` and `1840×840`) on solid backgrounds for platforms that don't accept SVG (Notion, Medium, social posts). |

After editing a diagram SVG or `social-preview.svg`, regenerate the PNGs from the
repository root with `bun run render:brand-pngs`. It needs only a Chrome, Chromium,
or Edge binary (override the path with `CHROME_BIN`), requires no package install,
and renders with each SVG's system font fallbacks so PNGs match what SVG viewers show.

Favicon markup for a website:

```html
<link rel="icon" href="/favicon.ico" sizes="any">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
```

## Colours

| Name | Hex | On dark | On light |
|---|---|---|---|
| Frost | `#E6EDF7` | top facet, "zync" | — |
| Zinc | `#9DB0CC` | left facet, "base" | top facet |
| Steel | `#52668A` | right facet | left facet, "base" |
| Night | `#1B2436` | — | right facet, "zync" |
| Ink | `#0E1422` | fallback tab-icon tile | text, monochrome mark |
| Spark | `#FF5C39` | live core | live core |

Web surfaces (`#15181C` gunmetal chassis, `#1E2228` raised plate, `#ECEFF4` anodized
light) are UI, card (`lockup-*-card.svg`), and icon (`icon.svg`) backgrounds, not
logo colors. Ink (`#0E1422`) stays for `mark-mono-ink.svg` and fallback tab icons
(`favicon.ico`, `favicon-32.png`). Logo facets and wordmark colors never change.

## Wordmark

The wordmark is lowercase "zyncbase": "zync" in Inter Bold, "base" in Inter
Regular, tracking −1.5%, kerned and converted to outlines, so it needs no
installed font. Inter is licensed under the SIL Open Font License 1.1. In
running text, write the name as **ZyncBase**.

## Usage

- **Clear space:** keep a margin of half the crystal's height on every side.
- **Minimum size:** the lockup at 16 px tall (about 96 px wide), the crystal at
  24 px. Below 24 px, use `favicon.svg` or `icon.svg`: they drop the facet gaps
  and enlarge the core so it survives small sizes.
- **Backgrounds:** use the on-dark files on dark backgrounds and the on-light
  files on light ones. On photos or other colours, use a one-colour file. Where
  the page can switch between light and dark and the image can't follow it,
  such as npm READMEs, use a card file: it carries its own gunmetal background.
- **Spark belongs to the core.** Don't use it for backgrounds, text, or large
  areas.

Don't:

- recolour the logo or reorder the facet colours
- rotate, skew, or stretch it
- add shadows, gradients, outlines, or glows
- move, resize, or remove the core
- retype the wordmark or change the weights of "zync" and "base"
- combine the crystal with another logo into a new mark

## Trademark

The ZyncBase name and logo are trademarks of Mustafa Dokumacı. The software
licences grant no trademark rights beyond identifying ZyncBase as the software's
origin (and, under Apache, reproducing the contents of a NOTICE file). See the
Trademarks clause of the [FSL](../../LICENSE) and section 6 of the
[Apache License](../../sdk/typescript/client/LICENSE).

You may:

- refer to ZyncBase by name, for example "built with ZyncBase" or "a Go client
  for ZyncBase"
- use the unmodified logo in articles, talks, tutorials, and comparisons
- use the logo to link to the project

You may not:

- use the name or logo as, or in, the name of your own product, service,
  company, package, or domain
- suggest that ZyncBase endorses, sponsors, or is affiliated with you
- offer a hosted service under the ZyncBase name
- use a modified version of the logo

For anything else, open an issue and ask.
