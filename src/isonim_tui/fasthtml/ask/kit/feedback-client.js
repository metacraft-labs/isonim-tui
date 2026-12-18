/* feedback-client.js — the FastHTML Ask feedback client.
 *
 * Implements the feedback kit's postMessage protocol between a question
 * page and the page that frames it (envelope tag `ah.feedback.v1`;
 * messages ready / init / submit / resize / cancel / log) and the
 * kit's declarative fields:
 *   - every form control with a name is collected;
 *   - a <button data-ah-submit> submits the values, typed by control:
 *     numbers for number/range, booleans for a lone checkbox, arrays for
 *     multi-selects and names used more than once; a named submit button
 *     contributes its value;
 *   - data-ah-required (and required) blocks submit until filled: the
 *     message is shown above the actions, the first missing field scrolled
 *     into view and focused, and `ah.fasthtml.invalid {missing}` posted;
 *   - "Other" in a choice: a radio <input type=radio name=Q value="__other__">
 *     and its text <input name=Q_other data-ah-other-for=Q>. Focusing or
 *     typing into the text picks Other (unselecting the group's other
 *     options); picking Other focuses the text; the text is sent only while
 *     Other is picked (another pick leaves it in the field, unsent);
 *   - <figure data-ah-chart='{…}'> is drawn as inline SVG;
 *   - a click on <a class="ah-file-ref" href="files/…"> posts
 *     ah.fasthtml.openFile to the parent (its referenced-files sidebar)
 *     instead of navigating; ah.fasthtml.collect is answered with
 *     ah.fasthtml.values {values, changed} (changed: what differs from the
 *     page's initial values), so a reloaded page can keep the edits.
 * The same typing rules are implemented in Nim (isonim_tui/fasthtml/forms),
 * which the server uses to re-check every submission.
 */
(function () {
  "use strict";
  var PROTOCOL = "ah.feedback.v1";
  var feedbackId = (document.documentElement.getAttribute("data-ah-question") || "");
  var initHandlers = [];
  var context = null;

  function post(type, payload) {
    if (window.parent === window) return;
    window.parent.postMessage({ protocol: PROTOCOL, type: type, feedbackId: feedbackId,
                                payload: payload || {} }, "*");
  }

  function controls() {
    return Array.prototype.slice.call(
      document.querySelectorAll("input[name], select[name], textarea[name]"))
      .filter(function (el) {
        var t = (el.getAttribute("type") || "text").toLowerCase();
        return ["hidden", "file", "image", "reset", "button", "submit", "password"].indexOf(t) < 0;
      });
  }

  function nameCounts(list) {
    var counts = {};
    list.forEach(function (el) { counts[el.name] = (counts[el.name] || 0) + 1; });
    return counts;
  }

  function parseNumber(s) {
    s = String(s).trim();
    if (s === "") return null;
    var n = Number(s);
    return isFinite(n) ? n : null;
  }

  function collect(submitter) {
    var list = controls();
    var counts = nameCounts(list);
    var values = {};
    list.forEach(function (el) {
      var name = el.name;
      var t = (el.getAttribute("type") || "text").toLowerCase();
      var repeated = counts[name] > 1;
      var v;
      if (el.tagName === "INPUT" && t === "radio") {
        if (!(name in values)) values[name] = null;
        if (el.checked) values[name] = el.value;
        return;
      }
      if (el.tagName === "SELECT") {
        if (el.multiple) {
          v = Array.prototype.slice.call(el.options).filter(function (o) { return o.selected; })
            .map(function (o) { return o.value; });
        } else {
          v = el.selectedIndex >= 0 ? el.options[el.selectedIndex].value : null;
        }
      } else if (el.tagName === "INPUT" && (t === "number" || t === "range")) {
        v = parseNumber(el.value);
      } else if (el.tagName === "INPUT" && t === "checkbox") {
        v = repeated ? (el.checked ? el.value : undefined) : el.checked;
      } else {
        v = el.value;
      }
      if (repeated) {
        if (!(name in values)) values[name] = [];
        if (v === undefined) return;
        if (Array.isArray(v)) values[name] = values[name].concat(v);
        else values[name].push(v);
      } else {
        values[name] = v;
      }
    });
    // An Other text field counts only while its group's choice is Other.
    list.forEach(function (el) {
      var g = el.getAttribute("data-ah-other-for");
      if (!g || !otherRadio(g) || typeof values[el.name] !== "string") return;
      if (!picksOther(values[g])) values[el.name] = "";
    });
    if (submitter && submitter.name) values[submitter.name] = submitter.value;
    return values;
  }

  /* --- "Other" as one of a choice's radios (spec §4.4) ------------------- */
  var OTHER = "__other__";
  function picksOther(v) { return v === OTHER || (Array.isArray(v) && v.indexOf(OTHER) >= 0); }
  function otherRadio(group) {
    var rs = document.querySelectorAll('input[type="radio"], input[type="checkbox"]');
    for (var i = 0; i < rs.length; i++) if (rs[i].name === group && rs[i].value === OTHER) return rs[i];
    return null;
  }
  function otherText(group) {
    var ts = document.querySelectorAll("[data-ah-other-for]");
    for (var i = 0; i < ts.length; i++) if (ts[i].getAttribute("data-ah-other-for") === group) return ts[i];
    return null;
  }
  function pickOther(textEl) {
    var r = otherRadio(textEl.getAttribute("data-ah-other-for"));
    if (!r || r.checked || r.disabled) return;
    r.checked = true;                       // a radio: the group's other options go unselected
    r.dispatchEvent(new Event("change", { bubbles: true }));
  }
  document.addEventListener("focusin", function (ev) {
    var t = ev.target;
    if (t && t.hasAttribute && t.hasAttribute("data-ah-other-for")) pickOther(t);
  });
  document.addEventListener("input", function (ev) {
    var t = ev.target;
    if (t && t.hasAttribute && t.hasAttribute("data-ah-other-for")) pickOther(t);
  });
  document.addEventListener("change", function (ev) {
    var r = ev.target;
    if (!r || (r.type !== "radio" && r.type !== "checkbox") || r.value !== OTHER || !r.checked || !ev.isTrusted) return;
    var t = otherText(r.name);
    if (t && !t.disabled && document.activeElement !== t) t.focus();
  });

  function isEmpty(v) {
    return v === null || v === undefined || v === false ||
      (typeof v === "string" && v.trim() === "") || (Array.isArray(v) && v.length === 0);
  }

  function labelOf(el) {
    if (el.id) {
      var l = document.querySelector('label[for="' + el.id + '"]');
      if (l) return l.textContent.trim();
    }
    var p = el.closest("label");
    if (p) return p.textContent.trim();
    return el.getAttribute("placeholder") || el.name;
  }

  function missingRequired(values) {
    var missing = [], seen = {};
    controls().forEach(function (el) {
      if (!(el.hasAttribute("required") || el.hasAttribute("data-ah-required"))) return;
      if (seen[el.name]) return;
      if (isEmpty(values[el.name])) { seen[el.name] = true; missing.push({ el: el, label: labelOf(el) }); }
    });
    return missing;
  }

  function showError(text) {
    var box = document.getElementById("ah-client-error");
    if (!box) {
      box = document.createElement("p");
      box.id = "ah-client-error";
      box.className = "ah-error";
      var actions = document.querySelector(".ah-actions") || document.body;
      actions.parentNode.insertBefore(box, actions);
    }
    box.textContent = text;
  }

  function restore(values) {
    if (!values) return;
    var list = controls();
    var counts = nameCounts(list);
    var used = {};
    list.forEach(function (el) {
      if (!(el.name in values)) return;
      var v = values[el.name];
      var t = (el.getAttribute("type") || "text").toLowerCase();
      if (el.tagName === "INPUT" && t === "radio") { el.checked = (v === el.value); return; }
      if (el.tagName === "INPUT" && t === "checkbox") {
        el.checked = counts[el.name] > 1 ? (Array.isArray(v) && v.indexOf(el.value) >= 0) : v === true;
        return;
      }
      if (el.tagName === "SELECT") {
        var want = Array.isArray(v) ? v.map(String) : [String(v)];
        Array.prototype.forEach.call(el.options, function (o) { o.selected = want.indexOf(o.value) >= 0; });
        return;
      }
      if (counts[el.name] > 1 && Array.isArray(v)) {
        var k = used[el.name] || 0;
        el.value = k < v.length ? String(v[k]) : "";
        used[el.name] = k + 1;
      } else {
        el.value = v === null || v === undefined ? "" : String(v);
      }
    });
  }

  function submit(response, annotations) {
    var payload = { response: response };
    if (annotations) payload.annotations = annotations;
    post("ah.feedback.submit", payload);
  }

  document.addEventListener("click", function (ev) {
    var b = ev.target && ev.target.closest ? ev.target.closest("[data-ah-submit]") : null;
    if (!b) return;
    ev.preventDefault();
    var values = collect(b);
    var missing = missingRequired(values);
    if (missing.length) {
      var labels = missing.map(function (m) { return m.label; });
      showError("Required: " + labels.join(", "));
      // Show where: the first missing field, in view and focused (the
      // message sits above the actions, which may be far below it).
      if (missing[0].el.scrollIntoView) missing[0].el.scrollIntoView({ block: "center" });
      missing[0].el.focus({ preventScroll: true });
      post("ah.fasthtml.invalid", { missing: labels });
      return;
    }
    showError("");
    submit(values);
  });
  document.addEventListener("submit", function (ev) { ev.preventDefault(); });

  /* --- referenced files ------------------------------------------------- */
  // `<a class="ah-file-ref" href="files/<name>#L<a>-L<b>">` opens the file in
  // the parent's sidebar instead of navigating this page away (which would
  // lose what was typed into the form).
  document.addEventListener("click", function (ev) {
    var a = ev.target && ev.target.closest ? ev.target.closest("a.ah-file-ref") : null;
    if (!a || window.parent === window) return;
    ev.preventDefault();
    post("ah.fasthtml.openFile", { href: a.getAttribute("href") || "" });
  });

  /* --- what the operator changed (kept across an in-place reload) ------- */
  var initialValues = null;
  function changed() {
    var now = collect(null), out = {};
    for (var k in now) {
      if (!initialValues || !(k in initialValues) ||
          JSON.stringify(initialValues[k]) !== JSON.stringify(now[k])) out[k] = now[k];
    }
    return out;
  }

  /* --- charts ----------------------------------------------------------- */
  var PALETTE = ["#88c0d0", "#ebcb8b", "#a3be8c", "#b48ead", "#d08770", "#5e81ac"];
  function svgEl(tag, attrs, text) {
    var el = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (var k in attrs) el.setAttribute(k, attrs[k]);
    if (text !== undefined) el.textContent = text;
    return el;
  }
  function chart(el, spec) {
    var W = 560, H = 260, L = 48, R = 12, T = 14, B = 40;
    var series = spec.series || [];
    var xs = spec.x || (series[0] ? series[0].values.map(function (_, i) { return i + 1; }) : []);
    var all = [];
    series.forEach(function (s) { all = all.concat(s.values.filter(function (v) { return typeof v === "number"; })); });
    var lo = Math.min(0, Math.min.apply(null, all.length ? all : [0]));
    var hi = Math.max.apply(null, all.length ? all : [1]);
    if (hi === lo) hi = lo + 1;
    var svg = svgEl("svg", { viewBox: "0 0 " + W + " " + H, role: "img" });
    function y(v) { return T + (H - T - B) * (1 - (v - lo) / (hi - lo)); }
    var n = Math.max(1, xs.length);
    var step = (W - L - R) / n;
    svg.appendChild(svgEl("line", { x1: L, y1: y(lo), x2: W - R, y2: y(lo), stroke: "currentColor", "stroke-opacity": 0.3 }));
    [lo, (lo + hi) / 2, hi].forEach(function (v) {
      svg.appendChild(svgEl("text", { x: L - 6, y: y(v) + 4, "text-anchor": "end" }, String(Math.round(v * 100) / 100)));
    });
    xs.forEach(function (x, i) {
      svg.appendChild(svgEl("text", { x: L + step * (i + 0.5), y: H - B + 16, "text-anchor": "middle" }, String(x)));
    });
    series.forEach(function (s, si) {
      var color = PALETTE[si % PALETTE.length];
      if (spec.type === "bar") {
        var bw = step * 0.8 / Math.max(1, series.length);
        s.values.forEach(function (v, i) {
          if (typeof v !== "number") return;
          var x = L + step * i + step * 0.1 + bw * si;
          svg.appendChild(svgEl("rect", { x: x, y: Math.min(y(v), y(0)), width: bw, height: Math.abs(y(0) - y(v)), fill: color }));
        });
      } else {
        var pts = s.values.map(function (v, i) { return (L + step * (i + 0.5)) + "," + y(v); });
        if (spec.type !== "scatter")
          svg.appendChild(svgEl("polyline", { points: pts.join(" "), fill: "none", stroke: color, "stroke-width": 2 }));
        s.values.forEach(function (v, i) {
          svg.appendChild(svgEl("circle", { cx: L + step * (i + 0.5), cy: y(v), r: 3, fill: color }));
        });
      }
    });
    if (spec.xLabel) svg.appendChild(svgEl("text", { x: (L + W - R) / 2, y: H - 4, "text-anchor": "middle" }, spec.xLabel));
    el.classList.add("ah-chart");
    el.insertBefore(svg, el.firstChild);
    if (series.length > 1) {
      var legend = document.createElement("figcaption");
      legend.textContent = series.map(function (s) { return s.name; }).join(" · ");
      el.appendChild(legend);
    }
  }
  function drawCharts() {
    Array.prototype.forEach.call(document.querySelectorAll("figure[data-ah-chart]"), function (f) {
      try { chart(f, JSON.parse(f.getAttribute("data-ah-chart"))); }
      catch (e) { f.appendChild(document.createTextNode("(chart: " + e.message + ")")); }
    });
  }

  /* --- protocol --------------------------------------------------------- */
  window.addEventListener("message", function (ev) {
    var m = ev.data;
    if (!m || m.protocol !== PROTOCOL) return;
    if (m.type === "ah.feedback.init") {
      context = m.payload || {};
      if (context.feedbackId) feedbackId = context.feedbackId;
      if (context.theme) document.documentElement.setAttribute("data-theme", context.theme);
      var tokens = context.tokens || {};
      for (var k in tokens) document.documentElement.style.setProperty(k, tokens[k]);
      initHandlers.forEach(function (h) { h(context); });
    } else if (m.type === "ah.fasthtml.collect") {
      post("ah.fasthtml.values", { values: collect(null), changed: changed() });
    } else if (m.type === "ah.fasthtml.restore") {
      restore((m.payload || {}).values);
    } else if (m.type === "ah.fasthtml.readonly") {
      var ro = !!(m.payload || {}).readOnly;
      controls().concat(Array.prototype.slice.call(document.querySelectorAll("[data-ah-submit]")))
        .forEach(function (el) { el.disabled = ro; });
    }
  });

  function resize() { post("ah.feedback.resize", { height: document.documentElement.scrollHeight }); }

  window.AhFeedback = {
    onInit: function (h) { initHandlers.push(h); if (context) h(context); },
    submit: submit,
    cancel: function () { post("ah.feedback.cancel", {}); },
    resize: function (size) { post("ah.feedback.resize", size || { height: document.documentElement.scrollHeight }); },
    log: function (level, message) { post("ah.feedback.log", { level: level, message: message }); },
    chart: chart,
    collect: collect,
    changed: changed,
    restore: restore
  };

  function ready() {
    initialValues = collect(null);
    drawCharts();
    post("ah.feedback.ready", {});
    if (window.ResizeObserver) new ResizeObserver(resize).observe(document.body);
    resize();
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", ready);
  else ready();
})();
