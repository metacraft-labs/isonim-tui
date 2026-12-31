# FastHTML: small HTML pages in a terminal

`src/isonim_tui/fasthtml/` parses and checks a page of plain HTML with a form,
lays it out for a terminal, and reads typed values from its controls. The same
page works in a browser with the feedback kit (`feedback-kit.css`,
`feedback-client.js`), which an app that shows pages serves itself.

`portable.validateHtml` says what a page may not contain, `forms.extractForm`
finds the controls, `layout.layoutPage` gives the page as text and controls and
`layout.layoutPageHybrid` as pictures and controls (`graphics.nim` draws them).

## Writing a page

Link the kit, write plain HTML, and give every control a `name`:

```html
<!doctype html>
<html><head><meta charset="utf-8"><title>Retry budget</title>
<link rel="stylesheet" href="feedback-kit.css">
<script src="feedback-client.js"></script></head>
<body>
<h1>Retry budget</h1>
<div class="ah-compare">
  <div class="ah-card"><h3>3 retries</h3><p>Fails fast; more alerts.</p></div>
  <div class="ah-card"><h3>10 retries</h3><p>Fewer alerts; slower failure.</p></div>
</div>
<form class="ah-stack">
  <label for="n">Retries</label>
  <input id="n" type="number" name="retries" value="3" data-ah-required>
  <label><input type="checkbox" name="alert" checked> Alert after the last retry</label>
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
```

Values are typed by their control: numbers for `number` and `range`, `true` or
`false` for a checkbox used once, an array for a multi-select or a name used
more than once, the chosen value of a radio group, strings otherwise. A named
`data-ah-submit` button adds its own value. `data-ah-required` blocks the send
until the field is filled; an app checks it again on its server
(`forms.missingRequired`).

`data-ah-choice` marks the controls that make up the page's answer, on the
controls or on an element containing them (a `fieldset`, a `div`). An answer
whose marked controls are all empty, with no comment (a field named `comment`,
or the app's own), says nothing, and an app refuses it. Unmarked fields do not
count.

**Other.** Give a choice an "Other" option as one of its radios (a checkbox
in a multi-choice group) with the value `__other__`, and its text a field
marked with the group's name:

```html
<label><input type="radio" name="answer" value="Flat"> Flat</label>
<label><input type="radio" name="answer" value="__other__"> Other</label>
<input type="text" name="answer_other" data-ah-other-for="answer">
```

An app keeps the pair together, in the browser and in the terminal: clicking
or typing into the text picks Other (and unselects the other radio);
picking Other puts the caret in its text; picking another option unselects
Other, and its text, kept in the field, is sent as `""`. Other picked with a blank text is an empty choice.

The portable subset is the elements, attributes and CSS that render without a
browser:

- **Elements:** `div section header footer p h1–h6 span strong em code pre
  blockquote ul ol li dl dt dd hr br details summary figure figcaption table
  thead tbody tr th td img a form label fieldset legend input select option
  textarea button audio video source`, and inline `svg` (below).
- **Input types:** `text number range checkbox radio email url date`.
- **Attributes:** `name value type min max step checked selected multiple
  placeholder required data-ah-required data-ah-choice data-ah-other-for data-ah-submit data-ah-chart id for
  class alt src href colspan rowspan open style`; on `audio`, `video` and
  `source` also `controls poster preload muted loop playsinline autoplay width
  height type title`.
- **CSS:** `display` (`block inline flex grid none`), flex and grid layout,
  `gap`, margins, paddings, borders, sizes, `color`, `background-color`,
  `border-radius`, font size, weight and style, `text-align`, `line-height`,
  and `var(--ah-*)`. Selectors: element, `.class`, `#id`, descendant, child.
- **Layout classes:** `ah-stack`, `ah-row`, `ah-grid`, `ah-card`,
  `ah-compare`, `ah-callout`, `ah-actions`.
- **Charts:** `<figure data-ah-chart='…'>` with a JSON spec
  `{"type", "x", "series": [{"name", "values"}], "xLabel", "yLabel"}`;
  `type` is `bar`, `line` or `scatter`.

Images, audio, video and posters come from the page's directory or a
`data:` URL, never from another site. A page outside the subset still works in
the browser; the terminal then shows its title, the parts that are outside the
subset, and the page's URL.

### Audio, video, SVG and scripts

```html
<audio controls preload="metadata" title="Alert sound"><source src="alert.wav" type="audio/wav"></audio>
<video controls poster="poster.png" width="640" height="360"><source src="demo.mp4" type="video/mp4"></video>
<svg width="240" height="120" viewBox="0 0 240 120"><title>Error budget</title>
  <rect x="20" y="40" width="40" height="70" fill="#e33"/><circle cx="200" cy="70" r="28" fill="#36f"/>
  <text x="10" y="22">budget</text></svg>
<img src="chart.svg" alt="Error budget">
```

- **Audio and video** play in the browser. An app's server should send
  their types and answer byte ranges (`206 Partial Content`): seeking needs
  them, and iOS Safari plays nothing without.
- **SVG** may be inline or a `.svg` file: `svg g rect line polyline polygon
  circle ellipse path text tspan defs clipPath title desc linearGradient
  radialGradient stop image`, with their presentation attributes. Never:
  `<script>`, `<foreignObject>`, `<animate>` and its kin, `<set>`, `<filter>`,
  `<use>`, `<style>`, `on…` handlers, or a reference out of the drawing (an
  `href` or `url(…)` to anything but `#id`, or a `data:` image). A `.svg` file
  of the page's directory is checked by the same rules, and must stay
  under 1 MiB.
- **Scripts** may be inline or a file of the page's directory; never a
  URL of another site. Such a page is *scripted*: an app should run it framed,
  without access to its own origin, and send what it proposes only after the
  user confirms that outside the page. The terminal shows the page without its
  script.

#### Add-ons

SVG drawing, audio and video are add-ons (`isonim_tui/fasthtml/addons/`): a
program that shows pages opts in to each, and one that does not register an
add-on does not compile it. Without an add-on the element is still validated
and shows a card in its place: `[Audio: <title> — audio add-on not enabled]`,
`[Video: <title> — open in WebUI]`, `[SVG: <title> — svg add-on not enabled]`.

```nim
import isonim_tui/fasthtml/capabilities
import isonim_tui/fasthtml/addons/[svg_resvg, audio]   # no video in this client
var caps: FastHtmlCapabilities
registerSvgResvgAddon(caps)
registerAudioAddon(caps)
# pass `caps` to layoutPage / layoutPageHybrid
```

Playback runs a player of the host: `$FASTHTML_AUDIO_PLAYER` (a command line;
the file is added at its end), else `afplay` on macOS, else the first of
`ffplay`, `pw-play`, `paplay`, `aplay`; for video `$FASTHTML_VIDEO_PLAYER`, else
`mpv`, `ffplay`, `vlc` or the system's opener. The names with `FASTHTML_ASK_`
in front, from before the questions app moved out, are still read.

The SVG add-on draws with [resvg](https://github.com/linebender/resvg)'s C
library, `libresvg`, loaded the first time an SVG is drawn: from
`$RESVG_LIB_PATH` when it is set (the dev shell sets it), else
`libresvg.so` / `libresvg.dylib` where the system loader finds it. Where it
is missing, each SVG shows `[SVG: <title> — libresvg not found …]`. A
240 × 120 chart takes about 2 ms; the first SVG of a run also loads the
system's fonts (about half a second), once.

In the terminal, text, tables, cards, side-by-side layouts and charts are drawn
with characters; images are shown as a captioned placeholder naming the file;
form controls are blocks of their own, stacked one under the other, for the app
to show as widgets.

## Pictures

`graphics.nim` draws a page's content with the rich HTML renderer (a CSS layout
engine and pure-Nim TrueType text, from Metacraft Labs' CodeTracer), between the
native controls. `chooseGraphics` picks how a terminal shows the pictures:

- `kitty`: Unicode placeholders, which work in tmux; `kitty-direct`: placements.
- `sixel`; `iterm2`.
- `unicode` (octants), `sextant`, `halfblock`: coloured block characters, no
  escape sequences.
- `media`: text for everything that reads, half blocks for images and charts.
- `off`: text only.

`auto` is `media` under mosh, else a protocol the terminal is known to speak,
else `media` with 24-bit colour, else text. Under tmux it reads the attached
clients instead of the environment, which is the server's, and is `media` when
none of them shows pictures.

A page's pictures, and the work of drawing them, have a limit. An app gives all
fragments of a page the same `newPageBudget()` and draws it with
`caps.forOnePage`, else each fragment has a limit of its own. Over it,
`rasterizeFragment` raises `PageLimitError`, and the app shows the page as text.

Fonts are looked up in `$FASTHTML_FONT_DIR`, the user's and the system's font
directories (DejaVu, Liberation, Noto or FreeFont on Linux; Arial, Courier New
and Menlo on macOS), then with fontconfig's `fc-match`. Without a TrueType
font, or when the renderer raises on a page, an app shows the page with
`layoutPage`.
