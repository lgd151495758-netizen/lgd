// Quillmark in-page ink runtime.
// Renders strokes as SVG attached to page elements and keeps them in place while the page
// reflows (expand/collapse, rotation, images loading). Reports stroke positions to the app.
(function () {
  'use strict';
  if (window.__qm) { return; }

  var nativeRAF = typeof window.requestAnimationFrame === 'function' ? window.requestAnimationFrame : null;
  var NS = 'http://www.w3.org/2000/svg';
  var Z_HIGHLIGHT = '2147483000';
  var Z_TAPE = '2147483001';
  var Z_INK = '2147483002';

  // No z-index on the layer: it must not create a stacking context, otherwise the
  // highlighter's multiply blend could not reach the page underneath.
  var layer = document.createElement('div');
  layer.id = '__qm_layer';
  layer.setAttribute('aria-hidden', 'true');
  layer.style.cssText = 'position:absolute;left:0;top:0;width:0;height:0;margin:0;padding:0;border:0;' +
    'overflow:visible;pointer-events:none;';

  var strokes = new Map(); // id -> { svg, anchor, el, lastDisplay, lastTransform, lastResolveVersion }
  var scheduled = false;
  var throttleTimer = 0;
  var domMutationVersion = 0;
  var resolveCount = 0;
  var lastReport = '';
  var resizeObserver = null;
  var observed = new WeakSet();

  function post(message) {
    try { window.webkit.messageHandlers.qm.postMessage(message); } catch (e) { /* not in the app */ }
  }

  function ensureLayer() {
    if (!layer.isConnected) { document.documentElement.appendChild(layer); }
  }

  function normText(el) {
    return (el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 80);
  }

  function cssPath(el) {
    if (!el || el === document.body || el === document.documentElement) { return 'body'; }
    var parts = [];
    while (el && el.nodeType === 1 && el !== document.body && el !== document.documentElement) {
      if (el.id) {
        var idSelector = '#' + CSS.escape(el.id);
        if (document.querySelectorAll(idSelector).length === 1) { parts.unshift(idSelector); return parts.join(' > '); }
      }
      var index = 1;
      var sibling = el;
      while ((sibling = sibling.previousElementSibling)) {
        if (sibling.tagName === el.tagName) { index++; }
      }
      parts.unshift(el.tagName.toLowerCase() + ':nth-of-type(' + index + ')');
      el = el.parentElement;
    }
    parts.unshift('body');
    return parts.join(' > ');
  }

  function resolve(anchor) {
    resolveCount++;
    if (!anchor || anchor.selector === 'body') { return document.body; }
    var el = null;
    try { el = document.querySelector(anchor.selector); } catch (e) { el = null; }
    if (el && (!anchor.fingerprint || normText(el) === anchor.fingerprint)) { return el; }
    if (anchor.fingerprint) {
      var candidates = document.getElementsByTagName(anchor.tag || '*');
      for (var i = 0; i < candidates.length; i++) {
        var cand = candidates[i];
        var tag = cand.tagName;
        if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT') { continue; }
        if (!layer.contains(cand) && normText(cand) === anchor.fingerprint) { return cand; }
      }
    }
    return el;
  }

  function docRect(el) {
    var r = el.getBoundingClientRect();
    return { x: r.left + window.scrollX, y: r.top + window.scrollY, w: r.width, h: r.height };
  }

  function isShown(el, rect) {
    if (el === document.body) { return true; }
    if (!el.isConnected || (rect.w === 0 && rect.h === 0)) { return false; }
    return getComputedStyle(el).visibility !== 'hidden';
  }

  function observe(el) {
    if (el && resizeObserver && !observed.has(el)) {
      observed.add(el);
      resizeObserver.observe(el);
    }
  }

  function anchorKey(anchor) {
    if (!anchor) { return 'body'; }
    return (anchor.selector || '') + '\0' + (anchor.tag || '') + '\0' + (anchor.fingerprint || '');
  }

  function layout() {
    scheduled = false;
    if (!document.body) { return; }
    if (strokes.size === 0) {
      if (lastReport !== '' && lastReport !== '{}') {
        lastReport = '{}';
        post({ type: 'layout', strokes: {} });
      }
      return;
    }
    ensureLayer();
    var origin = docRect(layer);
    var cache = new Map();
    var resolveCache = new Map();
    var report = {};
    strokes.forEach(function (s, id) {
      if (!s.el || !s.el.isConnected) {
        if (s.lastResolveVersion !== domMutationVersion) {
          var key = anchorKey(s.anchor);
          if (resolveCache.has(key)) {
            s.el = resolveCache.get(key);
          } else {
            s.el = resolve(s.anchor);
            resolveCache.set(key, s.el);
          }
          s.lastResolveVersion = domMutationVersion;
          observe(s.el);
        } else {
          s.el = null;
        }
      }
      var info = cache.get(s.el);
      if (!info) {
        if (!s.el) {
          info = { x: 0, y: 0, shown: false };
        } else {
          var r = docRect(s.el);
          info = { x: r.x, y: r.y, shown: isShown(s.el, r) };
        }
        cache.set(s.el, info);
      }
      var nextDisplay = info.shown ? '' : 'none';
      if (s.lastDisplay !== nextDisplay) {
        s.svg.style.display = nextDisplay;
        s.lastDisplay = nextDisplay;
      }
      var nextTransform = 'translate(' + (info.x - origin.x) + 'px,' + (info.y - origin.y) + 'px)';
      if (s.lastTransform !== nextTransform) {
        s.svg.style.transform = nextTransform;
        s.lastTransform = nextTransform;
      }
      report[id] = [info.x, info.y, info.shown ? 1 : 0];
    });
    var json = JSON.stringify(report);
    if (json !== lastReport) {
      lastReport = json;
      post({ type: 'layout', strokes: report });
    }
  }

  function schedule() {
    if (strokes.size === 0) { return; }
    if (!scheduled) {
      scheduled = true;
      if (nativeRAF) { nativeRAF.call(window, layout); }
      else { setTimeout(layout, 16); }
    }
  }

  function scheduleThrottled() {
    if (strokes.size === 0 || scheduled || throttleTimer) { return; }
    throttleTimer = setTimeout(function () {
      throttleTimer = 0;
      schedule();
    }, 120);
  }

  function makeSVG(stroke) {
    var svg = document.createElementNS(NS, 'svg');
    svg.setAttribute('width', '1');
    svg.setAttribute('height', '1');
    var style = 'position:absolute;left:0;top:0;overflow:visible;pointer-events:none;';
    if (stroke.hl) {
      style += 'z-index:' + Z_HIGHLIGHT + ';mix-blend-mode:multiply;opacity:0.6;';
    } else if (stroke.tape) {
      style += 'z-index:' + Z_TAPE + ';';
    } else {
      style += 'z-index:' + Z_INK + ';';
    }
    svg.style.cssText = style;
    if (stroke.fillD && stroke.fillColor) {
      var fillEl = document.createElementNS(NS, 'path');
      fillEl.setAttribute('d', stroke.fillD);
      fillEl.setAttribute('fill', stroke.fillColor);
      fillEl.setAttribute('fill-opacity', '0.18');
      svg.appendChild(fillEl);
    }
    var path = document.createElementNS(NS, 'path');
    path.setAttribute('d', stroke.d);
    path.setAttribute('fill', stroke.color);
    if (stroke.tape) {
      path.style.pointerEvents = 'auto';
      path.style.cursor = 'pointer';
      if (stroke.revealed) {
        path.setAttribute('fill-opacity', '0.14');
        path.setAttribute('stroke', 'rgba(0,0,0,0.28)');
        path.setAttribute('stroke-width', '1.2');
        path.setAttribute('stroke-dasharray', '4 4');
      } else {
        path.setAttribute('fill-opacity', '0.98');
        path.setAttribute('stroke', 'rgba(0,0,0,0.22)');
        path.setAttribute('stroke-width', '1');
        path.setAttribute('stroke-dasharray', '5 3');
      }
      path.addEventListener('click', function (e) {
        e.preventDefault();
        e.stopPropagation();
        post({ type: 'toggleTape', id: stroke.id });
      });
    }
    svg.appendChild(path);
    return svg;
  }

  function pickAnchor(x, y) {
    var vx = x - window.scrollX;
    var vy = y - window.scrollY;
    var el = null;
    if (document.elementsFromPoint) {
      var stack = document.elementsFromPoint(vx, vy) || [];
      for (var i = 0; i < stack.length; i++) {
        if (stack[i] !== layer && !layer.contains(stack[i])) {
          el = stack[i];
          break;
        }
      }
    }
    if (!el) {
      el = document.elementFromPoint(vx, vy) || document.body;
    }
    while (el && el !== document.body && el !== document.documentElement) {
      if (el !== layer && !layer.contains(el)) {
        var display = getComputedStyle(el).display;
        var r = el.getBoundingClientRect();
        if (display !== 'inline' && display !== 'contents' && r.width >= 12 && r.height >= 12) { break; }
      }
      el = el.parentElement;
    }
    if (!el || el === document.documentElement) { el = document.body; }
    var rect = docRect(el);
    return {
      selector: cssPath(el),
      fingerprint: el === document.body ? '' : normText(el),
      tag: el.tagName,
      x: rect.x,
      y: rect.y
    };
  }

  window.__qm = {
    apply: function (ops) {
      ensureLayer();
      (ops.remove || []).forEach(function (id) {
        var s = strokes.get(id);
        if (s) { s.svg.remove(); strokes.delete(id); }
      });
      (ops.add || []).forEach(function (stroke) {
        var old = strokes.get(stroke.id);
        if (old) { old.svg.remove(); }
        var svg = makeSVG(stroke);
        layer.appendChild(svg);
        strokes.set(stroke.id, { svg: svg, anchor: stroke.anchor, el: null, lastDisplay: null, lastTransform: null, lastResolveVersion: -1 });
      });
      if (ops.order) {
        // Minimal-diff DOM reordering: only insert moved/new SVGs instead of re-appending every stroke.
        var expected = layer.firstChild;
        for (var i = 0; i < ops.order.length; i++) {
          var s = strokes.get(ops.order[i]);
          if (!s) { continue; }
          if (s.svg !== expected) {
            layer.insertBefore(s.svg, expected);
          } else {
            expected = expected.nextSibling;
          }
        }
      }
      layout();
      return strokes.size;
    },
    pickAnchor: pickAnchor,
    positions: function () {
      lastReport = '';
      layout();
      return JSON.parse(lastReport || '{}');
    },
    count: function () { return strokes.size; },
    resolveCount: function () { return resolveCount; },
    setImageTapGuard: function (enabled) {
      imageTapGuardEnabled = !!enabled;
      lastGuardTap = { el: null, time: 0, x: 0, y: 0 };
    },
    setLiveCanvasStreaming: function (enabled) {
      liveCanvasStreaming = !!enabled;
      if (!liveCanvasStreaming) {
        dirtyCanvases.clear();
        canvasFrameInFlight = false;
        if (canvasFlushTimer) { clearTimeout(canvasFlushTimer); canvasFlushTimer = 0; }
      }
    },
    ackCanvasFrame: function () {
      canvasFrameInFlight = false;
      if (liveCanvasStreaming && dirtyCanvases.size > 0) {
        scheduleCanvasStreamFlush();
      }
    }
  };

  // Guard zoomable images & large static diagrams against accidental single-tap lightbox pops
  // during iPad lectures, while leaving all buttons, links, accordions, quiz controls, cover
  // tapes, interactive widgets, and open modal close actions 100% single-tap responsive.
  var imageTapGuardEnabled = true;
  var DOUBLE_TAP_MS = 420;
  var DOUBLE_TAP_DIST_SQ = 56 * 56;
  var lastGuardTap = { el: null, time: 0, x: 0, y: 0 };
  var lastGuardHintAt = 0;

  var INTERACTIVE_ANCESTOR_SELECTOR =
    'button, a[href], input, select, textarea, summary, label, option, canvas, video, audio, ' +
    '[role="button"], [role="link"], [role="tab"], [role="switch"], [role="checkbox"], ' +
    '[role="radio"], [role="menuitem"], [role="option"], [role="slider"], [role="combobox"], ' +
    '[data-qm-single-tap="true"]';
  var ZOOM_CLASS_RE = /\b(zoom|lightbox|modal|preview|fig|figure|diagram|img|image|photo|pic|origin|vector|compare|media)/i;
  var CONTROL_CLASS_RE = /\b(btn|button|tab|toggle|collapse|accordion|header|toolbar|nav|menu|opt|option|choice|chip|step|close|dismiss|action)\b/i;

  function elementOf(node) {
    if (!node) { return null; }
    return node.nodeType === 1 ? node : node.parentElement;
  }

  function isInsideOpenOverlay(el) {
    var vw = window.innerWidth || document.documentElement.clientWidth || 0;
    var vh = window.innerHeight || document.documentElement.clientHeight || 0;
    var cur = el;
    while (cur && cur !== document.body && cur !== document.documentElement) {
      var role = cur.getAttribute ? cur.getAttribute('role') : null;
      if (role === 'dialog' || role === 'alertdialog' ||
          (cur.getAttribute && cur.getAttribute('aria-modal') === 'true') ||
          (cur.tagName === 'DIALOG' && cur.hasAttribute('open'))) {
        return true;
      }
      var style = getComputedStyle(cur);
      if (style.position === 'fixed' && vw > 0 && vh > 0) {
        var r = cur.getBoundingClientRect();
        if (r.width >= vw * 0.55 && r.height >= vh * 0.55) {
          return true;
        }
      }
      cur = cur.parentElement;
    }
    return false;
  }

  function hasZoomCues(el) {
    var cur = el;
    for (var depth = 0; cur && depth < 3 && cur !== document.body && cur !== document.documentElement; depth++) {
      var tag = cur.tagName;
      if (tag === 'SECTION' || tag === 'ARTICLE' || tag === 'MAIN') { break; }
      if (cur.hasAttribute && (cur.hasAttribute('onclick') || cur.hasAttribute('data-zoom') || cur.hasAttribute('data-lightbox'))) {
        return true;
      }
      var cursor = getComputedStyle(cur).cursor;
      if (cursor === 'zoom-in' || cursor === 'pointer') {
        return true;
      }
      var cls = typeof cur.className === 'string' ? cur.className : (cur.getAttribute ? (cur.getAttribute('class') || '') : '');
      var id = cur.id || '';
      if (tag === 'FIGURE' || ZOOM_CLASS_RE.test(cls) || ZOOM_CLASS_RE.test(id)) {
        return true;
      }
      cur = cur.parentElement;
    }
    return false;
  }

  function isInteractiveSVGSubcontrol(target, svg) {
    var cur = target;
    while (cur && cur !== svg) {
      if (cur.hasAttribute && (cur.hasAttribute('onclick') || cur.getAttribute('role') === 'button' || cur.hasAttribute('data-interactive'))) {
        return true;
      }
      var cursor = getComputedStyle(cur).cursor;
      if (cursor === 'grab' || cursor === 'grabbing' || cursor === 'move' ||
          cursor === 'ew-resize' || cursor === 'ns-resize' || cursor === 'nwse-resize' || cursor === 'nesw-resize') {
        return true;
      }
      cur = cur.parentElement;
    }
    return false;
  }

  function findGuardedMediaTarget(rawTarget) {
    var el = elementOf(rawTarget);
    if (!el || el === layer || layer.contains(el)) { return null; }
    if (el.closest && el.closest(INTERACTIVE_ANCESTOR_SELECTOR)) { return null; }
    if (isInsideOpenOverlay(el)) { return null; }

    // 1. Direct <img> or <picture> (skip tiny icons < 48px).
    var img = el.tagName === 'IMG' ? el : (el.closest ? el.closest('picture') : null);
    if (img) {
      var ir = img.getBoundingClientRect();
      if (ir.width >= 48 || ir.height >= 48) { return img; }
      return null;
    }

    // 2. Large diagram <svg> (skip KaTeX/MathJax math glyphs, tiny icons, and interactive SVG sub-controls).
    var svg = el.closest ? el.closest('svg') : null;
    if (svg && !layer.contains(svg)) {
      if (svg.closest && svg.closest('.katex, .MathJax, mjx-container')) { return null; }
      var sr = svg.getBoundingClientRect();
      if (sr.width >= 72 && sr.height >= 56 && !isInteractiveSVGSubcontrol(el, svg)) {
        var svgCursor = getComputedStyle(svg).cursor;
        if (svgCursor === 'crosshair' || svgCursor === 'grab' || svgCursor === 'grabbing' || svgCursor === 'move') {
          return null;
        }
        if (hasZoomCues(svg)) {
          return svg;
        }
      }
      return null;
    }

    // 3. Direct figure/image wrapper padding (e.g. <div class="fig-box" onclick="..."> around an <img>/<svg>).
    if (el.tagName !== 'BODY' && el.tagName !== 'HTML') {
      var cls = typeof el.className === 'string' ? el.className : '';
      var id = el.id || '';
      if (!CONTROL_CLASS_RE.test(cls) && !CONTROL_CLASS_RE.test(id) &&
          !el.querySelector(INTERACTIVE_ANCESTOR_SELECTOR)) {
        var media = el.querySelector('img, svg');
        if (media && !layer.contains(media)) {
          var mr = media.getBoundingClientRect();
          var textLen = (el.textContent || '').trim().length;
          var style = getComputedStyle(el);
          if ((mr.width >= 48 || mr.height >= 48) && textLen <= 80 &&
              (el.tagName === 'FIGURE' || style.cursor === 'zoom-in' ||
               (style.cursor === 'pointer' && (ZOOM_CLASS_RE.test(cls) || ZOOM_CLASS_RE.test(id))))) {
            return el;
          }
        }
      }
    }
    return null;
  }

  function sameGuardGroup(a, b) {
    if (!a || !b) { return false; }
    return a === b || (a.contains && a.contains(b)) || (b.contains && b.contains(a));
  }

  function handleImageTapGuard(e) {
    if (!imageTapGuardEnabled || e.defaultPrevented) { return; }
    var guarded = findGuardedMediaTarget(e.target);
    if (!guarded) { return; }

    var now = Date.now();
    var x = typeof e.clientX === 'number' ? e.clientX : 0;
    var y = typeof e.clientY === 'number' ? e.clientY : 0;
    var dx = x - lastGuardTap.x;
    var dy = y - lastGuardTap.y;
    var isDoubleTap = sameGuardGroup(lastGuardTap.el, guarded) &&
      ((now - lastGuardTap.time) <= DOUBLE_TAP_MS) &&
      ((dx * dx + dy * dy) <= DOUBLE_TAP_DIST_SQ);

    if (isDoubleTap) {
      lastGuardTap = { el: null, time: 0, x: 0, y: 0 };
      return;
    }

    lastGuardTap = { el: guarded, time: now, x: x, y: y };
    e.preventDefault();
    e.stopImmediatePropagation();
    if (hasZoomCues(guarded) && (now - lastGuardHintAt) > 1200) {
      lastGuardHintAt = now;
      post({ type: 'imageTapGuarded' });
    }
  }
  window.addEventListener('click', handleImageTapGuard, { capture: true });

  function hasElementNodes(list) {
    if (!list || !list.length) { return false; }
    for (var j = 0; j < list.length; j++) {
      if (list[j] && list[j].nodeType === 1) { return true; }
    }
    return false;
  }

  var lastDirtyPost = 0;
  var lastContinuousPost = 0;
  var pendingDirtyRect = null;
  var INTERACTIVE_DRAG_SELECTOR = 'canvas, input, select, textarea, [role="slider"], [role="spinbutton"], video';

  function unionDirtyRect(el) {
    if (!el || el === document.body || el === document.documentElement || el === layer || layer.contains(el)) {
      return;
    }
    var target = el;
    if (el.closest) {
      var svg = el.closest('svg');
      if (svg && !layer.contains(svg)) { target = svg; }
    }
    if (!target.getBoundingClientRect) { return; }
    var r = docRect(target);
    if (r.w < 4 || r.h < 4) { return; }
    if (!pendingDirtyRect) {
      pendingDirtyRect = { minX: r.x, minY: r.y, maxX: r.x + r.w, maxY: r.y + r.h };
    } else {
      if (r.x < pendingDirtyRect.minX) { pendingDirtyRect.minX = r.x; }
      if (r.y < pendingDirtyRect.minY) { pendingDirtyRect.minY = r.y; }
      if (r.x + r.w > pendingDirtyRect.maxX) { pendingDirtyRect.maxX = r.x + r.w; }
      if (r.y + r.h > pendingDirtyRect.maxY) { pendingDirtyRect.maxY = r.y + r.h; }
    }
  }

  function consumePendingDirtyRect() {
    if (!pendingDirtyRect) { return null; }
    var rect = {
      x: pendingDirtyRect.minX,
      y: pendingDirtyRect.minY,
      w: pendingDirtyRect.maxX - pendingDirtyRect.minX,
      h: pendingDirtyRect.maxY - pendingDirtyRect.minY
    };
    pendingDirtyRect = null;
    return (rect.w >= 4 && rect.h >= 4) ? rect : null;
  }

  function notifyPageDirty(continuous, el) {
    if (el) { unionDirtyRect(el); }
    var now = Date.now();
    if (continuous) {
      if (now - lastContinuousPost > 160) {
        lastContinuousPost = now;
        lastDirtyPost = now;
        var msg = { type: 'pageDirty', continuous: true };
        var dr = consumePendingDirtyRect();
        if (dr) { msg.rect = dr; }
        post(msg);
      }
    } else if (now - lastDirtyPost > 100) {
      lastDirtyPost = now;
      var msg2 = { type: 'pageDirty', continuous: false };
      var dr2 = consumePendingDirtyRect();
      if (dr2) { msg2.rect = dr2; }
      post(msg2);
    }
  }

  // Zero-snapshot live <canvas> streaming for 2D/WebGL 3D models:
  // When external-display projection is active, capture drawn <canvas> bitmaps right at the
  // end of the synchronous draw microtask and stream lightweight JPEGs to Swift (~25-30 fps,
  // zero backboardd/WKWebView.takeSnapshot overhead even on huge zoomed HTML pages).
  var liveCanvasStreaming = false;
  var dirtyCanvases = new Set();
  var canvasFlushMicrotaskQueued = false;
  var canvasFlushTimer = 0;
  var canvasFrameInFlight = false;
  var lastCanvasFrameAt = 0;
  var suppressCanvasStreamUntil = 0;
  var canvasIdSeq = 0;
  var streamScratchCanvas = null;
  var streamScratchCtx = null;
  var MIN_CANVAS_FRAME_MS = 33;
  var MAX_CANVAS_STREAM_WIDTH = 720;
  var CANVAS_INFLIGHT_WATCHDOG_MS = 220;

  function resolveOpaqueBg(el) {
    var cur = el;
    for (var i = 0; cur && i < 4 && cur !== document.documentElement; i++) {
      var bg = getComputedStyle(cur).backgroundColor;
      if (bg && bg !== 'transparent' && bg !== 'rgba(0, 0, 0, 0)') {
        return bg;
      }
      cur = cur.parentElement;
    }
    return '#ffffff';
  }

  function encodeCanvasFrame(canvas) {
    if (!canvas || !canvas.isConnected || canvas.__qmTainted) { return null; }
    var cw = canvas.width | 0;
    var ch = canvas.height | 0;
    if (cw < 24 || ch < 24) { return null; }
    var vr = canvas.getBoundingClientRect();
    if (vr.width < 24 || vr.height < 24) { return null; }
    var vh = window.innerHeight || document.documentElement.clientHeight || 1200;
    var vw = window.innerWidth || document.documentElement.clientWidth || 1600;
    if (vr.bottom < -400 || vr.top > vh + 400 || vr.right < -400 || vr.left > vw + 400) {
      return null;
    }
    var outW = cw;
    var outH = ch;
    if (outW > MAX_CANVAS_STREAM_WIDTH) {
      var scale = MAX_CANVAS_STREAM_WIDTH / outW;
      outW = MAX_CANVAS_STREAM_WIDTH;
      outH = Math.max(16, Math.round(ch * scale));
    }
    var dataUrl = null;
    try {
      if (!streamScratchCanvas) {
        streamScratchCanvas = document.createElement('canvas');
        streamScratchCanvas.__qmInternal = true;
        streamScratchCtx = streamScratchCanvas.getContext('2d');
      }
      if (streamScratchCtx) {
        if (streamScratchCanvas.width !== outW || streamScratchCanvas.height !== outH) {
          streamScratchCanvas.width = outW;
          streamScratchCanvas.height = outH;
        }
        streamScratchCtx.fillStyle = resolveOpaqueBg(canvas);
        streamScratchCtx.fillRect(0, 0, outW, outH);
        streamScratchCtx.drawImage(canvas, 0, 0, outW, outH);
        dataUrl = streamScratchCanvas.toDataURL('image/jpeg', 0.80);
      } else {
        dataUrl = canvas.toDataURL('image/jpeg', 0.80);
      }
    } catch (e) {
      canvas.__qmTainted = true;
      return null;
    }
    if (!dataUrl || dataUrl.indexOf('base64,') === -1) { return null; }
    var b64 = dataUrl.slice(dataUrl.indexOf('base64,') + 7);
    if (!canvas.__qmCanvasId) {
      canvasIdSeq++;
      canvas.__qmCanvasId = 'c' + canvasIdSeq;
    }
    var radius = parseFloat(getComputedStyle(canvas).borderRadius) || 0;
    return {
      id: canvas.__qmCanvasId,
      x: vr.left + window.scrollX,
      y: vr.top + window.scrollY,
      w: vr.width,
      h: vr.height,
      r: radius,
      data: b64
    };
  }

  function flushDirtyCanvases() {
    canvasFlushMicrotaskQueued = false;
    if (!liveCanvasStreaming || dirtyCanvases.size === 0) {
      dirtyCanvases.clear();
      return;
    }
    var now = Date.now();
    // Skip synchronous main-thread JPEG encoding while the page is actively scrolling
    // (e.g. IntersectionObserver lazy 3D canvas init); Swift discards scroll-time frames anyway,
    // and skipping encoding keeps WebKit scrolling & tile rasterization smooth.
    if (now < suppressCanvasStreamUntil) {
      dirtyCanvases.clear();
      return;
    }
    if (canvasFrameInFlight && (now - lastCanvasFrameAt) < CANVAS_INFLIGHT_WATCHDOG_MS) {
      if (!canvasFlushTimer) {
        canvasFlushTimer = setTimeout(function () {
          canvasFlushTimer = 0;
          flushDirtyCanvases();
        }, MIN_CANVAS_FRAME_MS);
      }
      return;
    }
    var elapsed = now - lastCanvasFrameAt;
    if (elapsed < MIN_CANVAS_FRAME_MS) {
      if (!canvasFlushTimer) {
        canvasFlushTimer = setTimeout(function () {
          canvasFlushTimer = 0;
          flushDirtyCanvases();
        }, Math.max(8, MIN_CANVAS_FRAME_MS - elapsed));
      }
      return;
    }
    var list = [];
    dirtyCanvases.forEach(function (cv) { list.push(cv); });
    dirtyCanvases.clear();

    var frames = [];
    for (var i = 0; i < list.length && frames.length < 2; i++) {
      var encoded = encodeCanvasFrame(list[i]);
      if (encoded) { frames.push(encoded); }
    }
    if (frames.length > 0) {
      lastCanvasFrameAt = now;
      canvasFrameInFlight = true;
      post({ type: 'canvasFrames', frames: frames });
    }
  }

  function scheduleCanvasStreamFlush() {
    if (!liveCanvasStreaming || canvasFlushMicrotaskQueued) { return; }
    canvasFlushMicrotaskQueued = true;
    if (typeof Promise === 'function') {
      Promise.resolve().then(flushDirtyCanvases);
    } else {
      setTimeout(flushDirtyCanvases, 0);
    }
  }

  function hookCanvasProto(proto, method) {
    if (!proto || typeof proto[method] !== 'function') { return; }
    var orig = proto[method];
    proto[method] = function () {
      if (liveCanvasStreaming && this && this.canvas && !this.canvas.__qmInternal && !this.canvas.__qmTainted && !dirtyCanvases.has(this.canvas)) {
        dirtyCanvases.add(this.canvas);
        scheduleCanvasStreamFlush();
      }
      return orig.apply(this, arguments);
    };
  }
  if (window.CanvasRenderingContext2D && window.CanvasRenderingContext2D.prototype) {
    hookCanvasProto(window.CanvasRenderingContext2D.prototype, 'clearRect');
    hookCanvasProto(window.CanvasRenderingContext2D.prototype, 'fillRect');
    hookCanvasProto(window.CanvasRenderingContext2D.prototype, 'stroke');
  }
  if (window.WebGLRenderingContext && window.WebGLRenderingContext.prototype) {
    hookCanvasProto(window.WebGLRenderingContext.prototype, 'clear');
    hookCanvasProto(window.WebGLRenderingContext.prototype, 'drawArrays');
    hookCanvasProto(window.WebGLRenderingContext.prototype, 'drawElements');
  }
  if (window.WebGL2RenderingContext && window.WebGL2RenderingContext.prototype) {
    hookCanvasProto(window.WebGL2RenderingContext.prototype, 'clear');
    hookCanvasProto(window.WebGL2RenderingContext.prototype, 'drawArrays');
    hookCanvasProto(window.WebGL2RenderingContext.prototype, 'drawElements');
  }

  // Re-place ink whenever the page may have moved. Mutations of our own layer are ignored.
  // Pure text/readout churn (e.g. 60fps 3D angle readouts) is throttled and never invalidates
  // detached anchor resolution caches.
  new MutationObserver(function (records) {
    var hasPageMutation = false;
    var hasElementTreeChange = false;
    var hasLayoutMutation = false;
    for (var i = 0; i < records.length; i++) {
      var r = records[i];
      var target = r.target;
      if (target === layer || layer.contains(target)) { continue; }
      hasPageMutation = true;
      unionDirtyRect(elementOf(target));
      if (r.type === 'childList') {
        var addedEl = hasElementNodes(r.addedNodes);
        var removedEl = hasElementNodes(r.removedNodes);
        if (addedEl) { hasElementTreeChange = true; }
        if (addedEl || removedEl) { hasLayoutMutation = true; }
      } else if (r.type === 'attributes') {
        hasLayoutMutation = true;
        if (r.attributeName === 'id' || r.attributeName === 'class') {
          hasElementTreeChange = true;
        }
      }
    }
    if (hasElementTreeChange) { domMutationVersion++; }
    if (!hasPageMutation) { return; }
    notifyPageDirty(false);
    if (hasLayoutMutation) {
      schedule();
    } else {
      scheduleThrottled();
    }
  }).observe(document.documentElement, { subtree: true, childList: true, attributes: true, characterData: true });
  if (window.ResizeObserver) {
    resizeObserver = new ResizeObserver(schedule);
    resizeObserver.observe(document.documentElement);
  }
  window.addEventListener('resize', schedule);
  document.addEventListener('scroll', function () {
    suppressCanvasStreamUntil = Date.now() + 140;
    scheduleThrottled();
  }, { capture: true, passive: true });
  document.addEventListener('load', function () {
    schedule();
    notifyPageDirty(false);
  }, true);
  document.addEventListener('transitionstart', function () { notifyPageDirty(true); }, { capture: true, passive: true });
  document.addEventListener('transitionend', function () {
    schedule();
    notifyPageDirty(false);
  }, true);
  document.addEventListener('animationstart', function () { notifyPageDirty(true); }, { capture: true, passive: true });
  document.addEventListener('animationiteration', function () { notifyPageDirty(true); }, { capture: true, passive: true });
  document.addEventListener('animationend', function () {
    schedule();
    notifyPageDirty(false);
  }, true);
  document.addEventListener('toggle', function () {
    schedule();
    notifyPageDirty(false);
  }, true);

  // Event-driven projection dirty tracking: wake external-display snapshots ONLY when the page
  // actually mutates, animates (requestAnimationFrame / CSS animation / video), or receives
  // interactive widget input—so static zoomed HTML stays at 0 fps instead of polling takeSnapshot.
  if (nativeRAF) {
    window.requestAnimationFrame = function (cb) {
      notifyPageDirty(true);
      return nativeRAF.call(window, cb);
    };
  }
  window.addEventListener('click', function () { notifyPageDirty(false); }, { passive: true, capture: true });
  window.addEventListener('input', function () { notifyPageDirty(false); }, { passive: true, capture: true });
  window.addEventListener('change', function () { notifyPageDirty(false); }, { passive: true, capture: true });
  document.addEventListener('timeupdate', function () { notifyPageDirty(true); }, { passive: true, capture: true });
  window.addEventListener('pointermove', function (e) {
    if (!(e.buttons || e.pressure > 0)) { return; }
    var el = elementOf(e.target);
    if (el && el.closest && el.closest(INTERACTIVE_DRAG_SELECTOR)) {
      notifyPageDirty(true);
    }
  }, { passive: true, capture: true });

  // Prevent WebKit text selection from reacting to Apple Pencil without installing a non-passive
  // `touchstart` listener on `window` (which would disable WebKit's compositor async scroll/pinch).
  window.addEventListener('pointerdown', function (e) {
    if (e.pointerType === 'pen') {
      e.preventDefault();
      return;
    }
    // Immediately re-enable 3D canvas live streaming if the teacher grabs a canvas right after scrolling.
    var el = elementOf(e.target);
    if (el && el.tagName === 'CANVAS') {
      suppressCanvasStreamUntil = 0;
    }
  }, { passive: false, capture: true });

  function resolvePageBackground() {
    try {
      var bodyBg = document.body ? getComputedStyle(document.body).backgroundColor : '';
      if (bodyBg && bodyBg !== 'transparent' && bodyBg !== 'rgba(0, 0, 0, 0)') { return bodyBg; }
      var rootBg = document.documentElement ? getComputedStyle(document.documentElement).backgroundColor : '';
      if (rootBg && rootBg !== 'transparent' && rootBg !== 'rgba(0, 0, 0, 0)') { return rootBg; }
    } catch (e) { /* ignore */ }
    return '#ffffff';
  }

  ensureLayer();
  post({ type: 'ready', bg: resolvePageBackground() });
})();
