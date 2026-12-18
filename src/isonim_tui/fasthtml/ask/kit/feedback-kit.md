# The feedback kit — authoring a portable FastHTML question

A question is a directory with an `index.html` (plus optional `assets/` and
`data/`). Write plain semantic HTML, link the kit, and stay inside the
portable subset so the page renders natively in a terminal as well as in a
browser.

```html
<!doctype html>
<html><head><meta charset="utf-8"><title>Retry budget</title>
<link rel="stylesheet" href="feedback-kit.css">
<script src="feedback-client.js"></script></head>
<body>
<h1>Retry budget</h1>
<p>The importer retries failed uploads. Pick the budget.</p>
<div class="ah-compare">
  <div class="ah-card"><h3>3 retries</h3><p>Fast failure; more pages.</p></div>
  <div class="ah-card"><h3>10 retries</h3><p>Fewer pages; slower failure.</p></div>
</div>
<form class="ah-stack">
  <label for="n">Retries</label>
  <input id="n" type="number" name="retries" value="3" data-ah-required>
  <label><input type="checkbox" name="alert" checked> Alert after the last retry</label>
  <div class="ah-actions"><button data-ah-submit>Send</button></div>
</form>
</body></html>
```

**Submitting.** A `<button data-ah-submit>` submits every named control:
numbers for `number`/`range`, `true`/`false` for a lone checkbox, an array
for a multi-select or a name used more than once, the chosen value of a
radio group (`null` when none), strings otherwise. A named submit button adds
its own `value` (use two of them for Approve / Reject). `data-ah-required`
blocks submit until the field is filled. `data-ah-choice` on the controls of
the answer's choice (or on a `fieldset` around them) refuses an answer whose
marked controls and comment are all empty. "Other" is one of the choice's
options: a radio (a checkbox in a multi-choice group) with `value="__other__"`
and a text field marked `data-ah-other-for="<the group's name>"`; typing into
the text picks Other, its text is sent only while Other is picked, and Other
with a blank text is an empty choice.

**Layout classes.** `ah-stack` (column), `ah-row` (row), `ah-grid` (card
grid), `ah-card`, `ah-compare` (2–3 options side by side), `ah-callout`,
`ah-actions` (the submit row).

**Charts.** `<figure data-ah-chart='{"type":"bar","x":["a","b"],"series":[{"name":"p50","values":[12,30]}],"xLabel":"run"}'><figcaption>Latency</figcaption></figure>`
(`type`: `bar`, `line` or `scatter`).

**The portable subset.** Elements: `div section header footer p h1–h6 span
strong em code pre blockquote ul ol li dl dt dd hr br details summary figure
figcaption table thead tbody tr th td img a form label fieldset legend input
select option textarea button`. Input types: `text number range checkbox
radio email url date`. Attributes: `name value type min max step checked
selected multiple placeholder required data-ah-required data-ah-choice data-ah-other-for data-ah-submit
data-ah-chart id for class alt src href colspan rowspan open style`. CSS
(in `<style>` or `style=`): display (`block inline flex grid none`), flex and
grid layout, `gap`, margins, paddings, borders, sizes, `color`,
`background-color`, `border-radius`, font size/weight/style, `text-align`,
`line-height`, `var(--ah-*)`. Selectors: element, `.class`, `#id`,
descendant and child. No scripts of your own, no `@import`, no `url()`, no
remote images. Check a page with `fasthtml-ask validate <dir>`.

A page outside the subset still works in the browser; the terminal then
shows its title and its URL.
