/* MuteSight core for browsers (and Node, for tests).
 * A port of the Python reference: homography rectification, logo/badge template
 * detectors, and the decision engine (see docs/ARCHITECTURE.md for the spec).
 * Differences from Python: edges use Sobel |gx|+|gy| instead of Canny, and
 * pixels are sampled straight from the camera frame through the homography
 * instead of warping the whole image.
 */
(function (root) {
  'use strict';
  const SW = 960, SH = 540;

  // ---------------------------------------------------------------- homography
  // Returns H (row-major 9) mapping src[i] -> dst[i] for 4 point pairs.
  function solveHomography(src, dst) {
    const A = [], b = [];
    for (let i = 0; i < 4; i++) {
      const [x, y] = src[i], [u, v] = dst[i];
      A.push([x, y, 1, 0, 0, 0, -u * x, -u * y]); b.push(u);
      A.push([0, 0, 0, x, y, 1, -v * x, -v * y]); b.push(v);
    }
    const n = 8;
    for (let c = 0; c < n; c++) {
      let p = c;
      for (let r = c + 1; r < n; r++) if (Math.abs(A[r][c]) > Math.abs(A[p][c])) p = r;
      [A[c], A[p]] = [A[p], A[c]]; [b[c], b[p]] = [b[p], b[c]];
      const d = A[c][c];
      if (Math.abs(d) < 1e-12) throw new Error('degenerate corners');
      for (let r = 0; r < n; r++) {
        if (r === c) continue;
        const f = A[r][c] / d;
        if (!f) continue;
        for (let k = c; k < n; k++) A[r][k] -= f * A[c][k];
        b[r] -= f * b[c];
      }
    }
    const h = b.map((v, i) => v / A[i][i]);
    return [h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7], 1];
  }
  function applyH(H, x, y) {
    const w = H[6] * x + H[7] * y + H[8];
    return [(H[0] * x + H[1] * y + H[2]) / w, (H[3] * x + H[4] * y + H[5]) / w];
  }
  const SCREEN_QUAD = [[0, 0], [SW - 1, 0], [SW - 1, SH - 1], [0, SH - 1]];

  // ------------------------------------------------------------------ samplers
  // Camera frame (RGBA ImageData-like) viewed through corners -> flat 960x540 screen.
  class CameraSampler {
    constructor(corners) {
      this.H = solveHomography(SCREEN_QUAD, corners); // screen -> camera
      this.cache = new Map();
      this.data = null; this.w = 0; this.h = 0;
    }
    setFrame(img) { // {data: Uint8ClampedArray RGBA, width, height}
      if (img.width !== this.w || img.height !== this.h) this.cache.clear();
      this.data = img.data; this.w = img.width; this.h = img.height;
    }
    _indices(key, xs, ys) {
      let idx = this.cache.get(key);
      if (idx) return idx;
      idx = new Int32Array(xs.length);
      for (let i = 0; i < xs.length; i++) {
        const [u, v] = applyH(this.H, xs[i], ys[i]);
        const px = Math.round(u), py = Math.round(v);
        idx[i] = (px < 0 || py < 0 || px >= this.w || py >= this.h) ? -1 : (py * this.w + px) * 4;
      }
      this.cache.set(key, idx);
      return idx;
    }
    _gather(idx) {
      const d = this.data, out = new Uint8Array(idx.length);
      for (let i = 0; i < idx.length; i++) {
        const j = idx[i];
        out[i] = j < 0 ? 0 : (d[j] * 0.299 + d[j + 1] * 0.587 + d[j + 2] * 0.114 + 0.5) | 0;
      }
      return out;
    }
    grayRect(x, y, w, h) {
      const key = `r${x},${y},${w},${h}`;
      let idx = this.cache.get(key);
      if (!idx) {
        const xs = new Float64Array(w * h), ys = new Float64Array(w * h);
        for (let r = 0; r < h; r++) for (let c = 0; c < w; c++) { xs[r * w + c] = x + c; ys[r * w + c] = y + r; }
        idx = this._indices(key, xs, ys);
      }
      return this._gather(idx);
    }
    luma() {
      let idx = this.cache.get('luma');
      if (!idx) {
        const gw = 96, gh = 54, xs = new Float64Array(gw * gh), ys = new Float64Array(gw * gh);
        for (let r = 0; r < gh; r++) for (let c = 0; c < gw; c++) {
          xs[r * gw + c] = (c + 0.5) * SW / gw; ys[r * gw + c] = (r + 0.5) * SH / gh;
        }
        idx = this._indices('luma', xs, ys);
      }
      const g = this._gather(idx);
      let s = 0; for (let i = 0; i < g.length; i++) s += g[i];
      return s / g.length;
    }
  }

  // Already-flat 960x540 grayscale buffer (tests, or a pre-warped canvas).
  class BufferSampler {
    constructor(gray, w = SW, h = SH) { this.g = gray; this.w = w; this.h = h; }
    setFrame(gray) { this.g = gray; }
    grayRect(x, y, w, h) {
      const out = new Uint8Array(w * h);
      for (let r = 0; r < h; r++) out.set(this.g.subarray((y + r) * this.w + x, (y + r) * this.w + x + w), r * w);
      return out;
    }
    luma() {
      let s = 0, n = 0;
      for (let r = 0; r < 54; r++) for (let c = 0; c < 96; c++) {
        s += this.g[(((r + 0.5) * this.h / 54) | 0) * this.w + (((c + 0.5) * this.w / 96) | 0)]; n++;
      }
      return s / n;
    }
  }

  // ------------------------------------------------------------- image helpers
  const EDGE_T = 90;
  function edges(g, w, h) {
    const b = new Float32Array(w * h), e = new Uint8Array(w * h), out = new Uint8Array(w * h);
    for (let y = 1; y < h - 1; y++) for (let x = 1; x < w - 1; x++) {
      const i = y * w + x;
      b[i] = (g[i - w - 1] + 2 * g[i - w] + g[i - w + 1] + 2 * g[i - 1] + 4 * g[i] + 2 * g[i + 1] +
        g[i + w - 1] + 2 * g[i + w] + g[i + w + 1]) / 16;
    }
    for (let y = 2; y < h - 2; y++) for (let x = 2; x < w - 2; x++) {
      const i = y * w + x;
      const gx = b[i - w + 1] + 2 * b[i + 1] + b[i + w + 1] - b[i - w - 1] - 2 * b[i - 1] - b[i + w - 1];
      const gy = b[i + w - 1] + 2 * b[i + w] + b[i + w + 1] - b[i - w - 1] - 2 * b[i - w] - b[i - w + 1];
      e[i] = (Math.abs(gx) + Math.abs(gy)) > EDGE_T ? 1 : 0;
    }
    for (let y = 1; y < h - 1; y++) for (let x = 1; x < w - 1; x++) {
      const i = y * w + x;
      out[i] = (e[i] | e[i - 1] | e[i + 1] | e[i - w] | e[i + w] | e[i - w - 1] | e[i - w + 1] | e[i + w - 1] | e[i + w + 1]) ? 255 : 0;
    }
    return out;
  }
  function blur3(g, w, h) {
    const out = new Uint8Array(g);
    for (let y = 1; y < h - 1; y++) for (let x = 1; x < w - 1; x++) {
      const i = y * w + x;
      out[i] = (g[i - w - 1] + 2 * g[i - w] + g[i - w + 1] + 2 * g[i - 1] + 4 * g[i] + 2 * g[i + 1] +
        g[i + w - 1] + 2 * g[i + w] + g[i + w + 1] + 8) >> 4;
    }
    return out;
  }
  const prep = (g, w, h, mode) => mode === 'gray' ? blur3(g, w, h) : edges(g, w, h);

  // Max of normalized cross-correlation (OpenCV TM_CCOEFF_NORMED) of tpl over win.
  function nccMax(win, ww, wh, tpl, tw, th) {
    if (ww < tw || wh < th) return 0;
    const n = tw * th;
    let tm = 0; for (let i = 0; i < n; i++) tm += tpl[i]; tm /= n;
    const tz = new Float32Array(n); let tn = 0;
    for (let i = 0; i < n; i++) { tz[i] = tpl[i] - tm; tn += tz[i] * tz[i]; }
    if (tn <= 0) return 0;
    // integral images of win and win^2
    const W1 = ww + 1, S = new Float64Array(W1 * (wh + 1)), Q = new Float64Array(W1 * (wh + 1));
    for (let y = 0; y < wh; y++) {
      let rs = 0, rq = 0;
      for (let x = 0; x < ww; x++) {
        const v = win[y * ww + x]; rs += v; rq += v * v;
        S[(y + 1) * W1 + x + 1] = S[y * W1 + x + 1] + rs;
        Q[(y + 1) * W1 + x + 1] = Q[y * W1 + x + 1] + rq;
      }
    }
    let best = -1;
    for (let oy = 0; oy <= wh - th; oy++) for (let ox = 0; ox <= ww - tw; ox++) {
      const a = oy * W1 + ox, bb = oy * W1 + ox + tw, c = (oy + th) * W1 + ox, d = (oy + th) * W1 + ox + tw;
      const sum = S[d] - S[bb] - S[c] + S[a], sq = Q[d] - Q[bb] - Q[c] + Q[a];
      const wv = sq - sum * sum / n;
      if (wv <= 1e-6) continue;
      let num = 0;
      for (let y = 0; y < th; y++) {
        const wr = (oy + y) * ww + ox, tr = y * tw;
        for (let x = 0; x < tw; x++) num += win[wr + x] * tz[tr + x];
      }
      const s = num / Math.sqrt(wv * tn);
      if (s > best) best = s;
    }
    return Math.max(best, 0);
  }

  // ---------------------------------------------------------------- detectors
  // region: {name, rect:[x,y,w,h], pad, threshold?, tpl: Uint8Array gray (w*h)}
  class TemplateDetector {
    constructor(regions, threshold, mode = 'edges') {
      this.mode = mode;
      this.threshold = threshold;
      this.regions = regions.map(r => ({ ...r, pad: r.pad ?? 12, tplP: prep(r.tpl, r.rect[2], r.rect[3], mode) }));
    }
    scoreRegion(sampler, r) {
      const [x, y, w, h] = r.rect, p = r.pad;
      const x0 = Math.max(0, x - p), y0 = Math.max(0, y - p);
      const x1 = Math.min(SW, x + w + p), y1 = Math.min(SH, y + h + p);
      const ww = x1 - x0, wh = y1 - y0;
      const win = prep(sampler.grayRect(x0, y0, ww, wh), ww, wh, this.mode);
      let any = false; for (let i = 0; i < win.length; i++) if (win[i]) { any = true; break; }
      if (!any) return 0;
      return nccMax(win, ww, wh, r.tplP, w, h);
    }
    bestMatch(sampler) {
      let bestR = this.regions[0], best = -1;
      for (const r of this.regions) {
        const s = this.scoreRegion(sampler, r), thr = r.threshold ?? this.threshold;
        if (s >= thr) return { hit: r, s, bestR: r, best: s };
        if (s > best) { bestR = r; best = s; }
      }
      return { hit: null, s: 0, bestR, best: Math.max(best, 0) };
    }
  }

  class LogoDetector extends TemplateDetector {
    constructor(regions, threshold = 0.55, mode = 'edges') { super(regions, threshold, mode); this.name = 'logo'; this.hist = []; }
    fadingWithPicture(sampler, r) {
      const [x, y, w, h] = r.rect, g = sampler.grayRect(x, y, w, h);
      let s = 0; for (let i = 0; i < g.length; i++) s += g[i];
      this.hist.push([sampler.luma(), s / g.length]);
      if (this.hist.length > 6) this.hist.shift();
      const [s0, l0] = this.hist[0], [s1, l1] = this.hist[this.hist.length - 1];
      if (s0 <= 0 || l0 <= 0) return false;
      const sd = (s0 - s1) / s0, ld = (l0 - l1) / l0;
      return sd >= 0.1 && ld >= 0.6 * sd;
    }
    analyze(sampler) {
      const m = this.bestMatch(sampler);
      if (!m.hit) this.hist = [];
      const fading = !!m.hit && this.fadingWithPicture(sampler, m.hit);
      if (m.hit) {
        const thr = m.hit.threshold ?? this.threshold;
        const conf = 0.75 + 0.25 * Math.min(1, (m.s - thr) / Math.max(1e-6, 1 - thr));
        if (fading) return vote('logo', 'program', Math.min(conf, 0.8), `${m.hit.name} fading (${m.s.toFixed(2)})`);
        return vote('logo', 'program', conf, `${m.hit.name} present (${m.s.toFixed(2)})`, conf >= 0.9);
      }
      const conf = 0.6 + 0.3 * Math.min(1, (this.threshold - m.best) / Math.max(1e-6, this.threshold));
      return vote('logo', 'ad', conf, `no logo (best ${m.bestR.name} ${m.best.toFixed(2)})`);
    }
  }

  class BadgeDetector extends TemplateDetector {
    constructor(regions, threshold = 0.6, mode = 'edges') { super(regions, threshold, mode); this.name = 'badge'; }
    analyze(sampler) {
      const m = this.bestMatch(sampler);
      if (m.hit) return vote('badge', 'ad', 0.97, `${m.hit.name} on screen (${m.s.toFixed(2)})`, true);
      return vote('badge', 'program', 0.55, `no badge (best ${m.best.toFixed(2)})`);
    }
  }

  function vote(detector, verdict, confidence, detail = '', instant = false, extra = {}) {
    return { detector, verdict, confidence, detail, instant, remaining_s: null, final: null, observed_at: null, ...extra };
  }

  // ------------------------------------------------------------ decision engine
  const ENGINE_DEFAULTS = {
    mute_after_s: 1.5, unmute_after_s: 0.3, predicted_mute_after_s: 0.2, max_mute_s: 300,
    cooldown_after_forced_unmute_s: 60, decisive_confidence: 0.8, dark_threshold: 18,
    fade_drop: 0.35, fade_floor: 70, fade_window_s: 0.8, fade_min_frames: 4, fade_min_drop: 0.15,
    black_policy: 'predict', preempt_block_confidence: 0.85, countdown_lead_s: 0.1,
    min_break_s: 15, min_segment_s: 60, prior_segment_s: 360, due_fraction: 0.7,
  };
  const median = xs => { const s = [...xs].sort((a, b) => a - b), n = s.length; return n % 2 ? s[n >> 1] : (s[n / 2 - 1] + s[n / 2]) / 2; };

  class BreakModel {
    constructor(cfg) { this.cfg = cfg; this.breaks = []; this.segments = []; this.sessionStart = null; this.lastEnd = null; this._start = null; }
    expectedSegment() { return this.segments.length ? median(this.segments.slice(-8)) : this.cfg.prior_segment_s; }
    expectedBreak() { return this.breaks.length ? median(this.breaks.slice(-8).map(([a, b]) => b - a)) : null; }
    dueIn(now) {
      const ref = this.lastEnd !== null ? this.lastEnd : (this.sessionStart !== null ? this.sessionStart : now);
      return Math.max(this.cfg.min_segment_s, this.cfg.due_fraction * this.expectedSegment()) - (now - ref);
    }
    isDue(now) { return this.dueIn(now) <= 0; }
    onMute(now) { this._start = now; }
    onUnmute(now, forced = false) {
      if (this._start === null) return;
      if (forced) this.lastEnd = now;
      else if (now - this._start >= this.cfg.min_break_s) {
        if (this.lastEnd !== null) this.segments.push(this._start - this.lastEnd);
        this.breaks.push([this._start, now]);
        this.lastEnd = now;
      }
      this._start = null;
    }
  }

  function filterVotes(votes, dark) {
    return dark ? votes.filter(v => v.instant || (v.verdict === 'program' && v.confidence >= 0.75)) : votes.slice();
  }
  function combineVotes(votes) {
    let ad = 0, prog = 0;
    for (const v of votes) {
      if (v.verdict === 'ad') ad = Math.max(ad, v.confidence);
      else if (v.verdict === 'program') prog = Math.max(prog, v.confidence);
    }
    if (ad === 0 && prog === 0) return 'unknown';
    return ad > prog ? 'ad' : 'program';
  }
  function best(votes, verdict, instantOnly = false) {
    let b = null;
    for (const v of votes) if (v.verdict === verdict && (v.instant || !instantOnly) && (!b || v.confidence > b.confidence)) b = v;
    return b;
  }
  const isDecisive = (votes, thr) => votes.some(v => v.verdict !== 'unknown' && (v.instant || v.confidence >= thr));

  class DecisionEngine {
    constructor(cfg = {}) {
      this.cfg = { ...ENGINE_DEFAULTS, ...cfg };
      this.model = new BreakModel(this.cfg);
      this.state = 'program'; this.stateSince = null;
      this._pending = null; this._pendingSince = 0; this._noMuteUntil = -Infinity;
      this._luma = []; this._dec = 0; this._decStart = 0; this._prevLuma = null;
      this._preempted = false; this._adEnd = null; this._adEndFinal = false;
    }
    _fading(now, luma) {
      const c = this.cfg;
      if (this._prevLuma !== null && luma < this._prevLuma - 0.5) this._dec++;
      else { this._dec = 0; this._decStart = luma; }
      this._prevLuma = luma;
      const ramp = this._dec >= c.fade_min_frames && this._decStart > 0 && (this._decStart - luma) >= c.fade_min_drop * this._decStart;
      this._luma.push([now, luma]);
      while (this._luma.length && now - this._luma[0][0] > c.fade_window_s) this._luma.shift();
      const peak = Math.max(...this._luma.map(p => p[1]));
      const deep = luma <= c.fade_floor && peak > 0 && (peak - luma) >= c.fade_drop * peak;
      return ramp || deep;
    }
    _switch(to, now, reason, d, forced = false) {
      if (to === 'ad') this.model.onMute(now);
      else { this.model.onUnmute(now, forced); this._preempted = false; this._adEnd = null; }
      this.state = to; this.stateSince = now; this._pending = null;
      Object.assign(d, { state: to, changed: true, reason });
      return d;
    }
    update(votes, now, luma = null) {
      const c = this.cfg;
      if (this.stateSince === null) { this.stateSince = now; this.model.sessionStart = now; }
      let dark = false, fading = false;
      if (luma !== null) { dark = luma < c.dark_threshold; fading = this._fading(now, luma); }
      const transition = dark || fading;
      let usable = filterVotes(votes, dark);
      if (this.state === 'ad' && this._preempted && transition) usable = usable.filter(v => v.verdict !== 'program');
      const evidence = combineVotes(usable);
      const d = { state: this.state, evidence, changed: false, reason: '', votes, transition, dueIn: this.model.dueIn(now), luma };

      for (const v of usable) if (v.verdict === 'ad' && v.remaining_s != null) {
        this._adEnd = (v.observed_at != null ? v.observed_at : now) + v.remaining_s;
        this._adEndFinal = v.final !== false;
      }
      const instAd = best(usable, 'ad', true), instProg = best(usable, 'program', true);
      const inCooldown = now < this._noMuteUntil;

      if (this.state === 'ad') {
        if (now - this.stateSince >= c.max_mute_s) {
          this._noMuteUntil = now + c.cooldown_after_forced_unmute_s;
          return this._switch('program', now, 'max_mute_s reached; forced unmute', d, true);
        }
        if (!instAd) {
          if (this._adEnd !== null && this._adEndFinal && now >= this._adEnd - c.countdown_lead_s)
            return this._switch('program', now, 'ad countdown finished', d);
          if (instProg) return this._switch('program', now, `${instProg.detector}: ${instProg.detail}`, d);
        }
      } else {
        if (instAd) return this._switch('ad', now, `${instAd.detector}: ${instAd.detail}`, d);
        if (transition && !inCooldown && c.black_policy !== 'never') {
          const sp = best(usable, 'program');
          const blocked = sp && sp.confidence >= c.preempt_block_confidence;
          if (!blocked && (c.black_policy === 'always' || this.model.isDue(now))) {
            this._preempted = true;
            return this._switch('ad', now, `predicted: ${dark ? 'black frame' : 'fade to black'}, break due`, d);
          }
        }
      }
      if (evidence === 'unknown') return d;
      if (evidence === this.state) { this._pending = null; return d; }
      if (evidence === 'ad' && inCooldown) { d.reason = 'cooldown after forced unmute'; return d; }
      if (this._pending !== evidence) { this._pending = evidence; this._pendingSince = now; }
      const needed = evidence === 'ad' ? (this.model.isDue(now) ? c.predicted_mute_after_s : c.mute_after_s) : c.unmute_after_s;
      if (now - this._pendingSince >= needed - 1e-9) {
        const top = best(usable, evidence);
        return this._switch(evidence, now, `${top.detector}: ${top.detail}`, d);
      }
      return d;
    }
  }

  const api = {
    SW, SH, solveHomography, applyH, CameraSampler, BufferSampler, edges, nccMax,
    LogoDetector, BadgeDetector, DecisionEngine, BreakModel, ENGINE_DEFAULTS, combineVotes, filterVotes, isDecisive, vote,
  };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.MuteSight = api;
})(typeof self !== 'undefined' ? self : this);
