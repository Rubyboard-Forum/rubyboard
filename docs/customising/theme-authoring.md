# Make a theme with your own artwork

Keep the original pictures and a small `manifest.json` outside the web root. For a paint job on a single board, the [theme editor](theme-studio.md) can build the package for you. Start with this manifest if you want a file you can keep or share.

```json
{
  "api": 2,
  "kind": "theme",
  "slug": "harbour-club",
  "name": "Harbour Club",
  "version": "1.0.0",
  "options": {
    "layout": "classic",
    "font": "Georgia",
    "banner": "plain",
    "mark": "ruby",
    "lettering": "#fff9e6",
    "accent": "#133947",
    "highlight": "#205468",
    "surface": "#fffdf4",
    "stripe": "#f4efdf",
    "link": "#005749",
    "page": "#c8d6d2"
  }
}
```

Save it as UTF-8 without a byte order mark and upload it in **Administration → Themes & plugins → Upload a package**. It should open in Preview with cream panels, a blue-green masthead and the built-in ruby.

Give each package a unique slug, starting with a letter and using 2–40 lowercase ASCII letters, digits or hyphens.

## Move things around

In a version 2 theme, add a `templates` object inside `options`. This example puts the avatar above the name, leaves out the join date and adds a few recent topics above the forum list.

```json
{
  "templates": {
    "author": "[avatar]\n[name]\n[badges]\n[profile]\n[plugins]",
    "index": "[announcement]\n[before]\n[heading] Around the harbour\n[recent]\n[forums]\n[sidebar]\n[after]\n[statistics]"
  }
}
```

Open **Edit templates → Source** to try one of these. In the editor, press Enter between blocks. In a JSON file, write `\n`.

| Template | Keep once each | Optional |
| --- | --- | --- |
| `index` | `[announcement]` `[before]` `[forums]` `[sidebar]` `[after]` | `[heading] Plain text` `[recent]` `[edition]` `[sections]` `[statistics]` `[online]` |
| `author` | `[name]` `[plugins]` | `[avatar]` `[badges]` `[stats]` `[profile]` |
| `message` | `[reply]` `[subject]` `[body]` `[photos]` `[files]` `[plugins]` `[actions]` | `[signature]` |

Use any block once and add `[line]` for a divider. Keep `[sidebar]` below `[forums]` even when the sidebar is off. Headings take up to 70 plain characters. Each template has a limit of 768 bytes.

RubyBoard renders the blocks and checks who can see them. To supply your own view files, use a [server add-on](developer-addons.md).

## Add the banner and icons

Use JPEG for photographs and PNG for transparent artwork. Name them for their slots, such as `banner.jpg`, `logo.png`, `read.png` and `unread.png`.

Keep a single file per slot at the top level alongside the manifest. Use a fresh, unencrypted ZIP, up to 5 MiB both compressed and extracted.

```sh
zip -X harbour-club.zip manifest.json banner.jpg logo.png read.png unread.png
unzip -l harbour-club.zip
```

The board resizes and re-encodes pictures, so keep the originals.

## Artwork

| File name without its extension | Fits inside |
| --- | --- |
| `banner` | 1920 × 900 |
| `logo` | 480 × 240 |
| `background` | 768 × 768 |
| `read`, `unread`, `category` | 96 × 96 |
| `topic`, `newtopic`, `locked`, `pinned`, `poll` | 96 × 96 |

Use lowercase `.png`, `.jpg` or `.jpeg`. Each original can be up to 8,192 pixels on a side and 20 megapixels in total. The banner edges can disappear on a phone. Keep anything important near the middle.

## Colours

Use six-digit hex colours. Aim for at least 4.5 to 1 contrast where people are reading text or clicking links. Check white text against `accent` and `highlight`, then links and body text against both row colours. Set `"backing": "panel"` in `design` if the board name gets lost in a photograph.

## Check the file you plan to hand out

Upload on a private copy. If you already installed the JSON on that board, use a different slug for a side-by-side test. Check the board on a narrow phone, in a long topic and with keyboard focus visible.

Download the installed theme and try that file on a second test board. Keep the saved package and image permissions handy.

## Layout choices

The `design` settings work independently. For a two-line index with letters for icons and the author on the right, try `"design": {"index": "directory", "icons": "letters", "authors": "right"}`.

| Switch | Available values |
| --- | --- |
| `index` | `table`, `letters`, `tiles`, `gallery`, `gazette`, `terminal`, `directory`, `activity`, `edition` |
| `topics` | `table`, `stream`, `compact`, `extracts` |
| `authors` | `left`, `right`, `top` |
| `entry` | `auto`, `classic`, `ledger`, `byline` |
| `sidebar` | `inline`, `left`, `right` |
| `width` | `standard`, `narrow`, `wide` |
| `density` | `normal`, `tight`, `spacious` |
| `navigation` | `standard`, `tabs`, `top`, `flat`, `club`, `toolbar`, `masthead` |
| `masthead` | `original`, `strip`, `tall` |
| `wordmark` | `original`, `print`, `italic`, `mono`, `pixel`, `sans` |
| `backing` | `none`, `panel` |
| `headings` | `original`, `line`, `stamp`, `squared` |
| `icons` | `folders`, `disks`, `supply`, `vinyl`, `nature`, `news`, `radio`, `seaside`, `arcade`, `camera`, `postal`, `blossom`, `letters`, `lamps` |
| `categories` | `original`, `matching`, `plain` |
| `paper` | `plain`, `dots`, `grid`, `cloth`, `diagonal` |

See [Common Room](../../packages/common-room.json), [Night Shift](../../packages/night-shift.json) and [Small Press](../../packages/press.json) for complete examples.
