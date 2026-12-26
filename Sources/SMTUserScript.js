(function () {
  'use strict';

  if (window !== window.top) return;
  if (window.__SMT_INITIALIZED__) return;
  window.__SMT_INITIALIZED__ = true;

  const bridge =
    window.webkit &&
    window.webkit.messageHandlers &&
    window.webkit.messageHandlers.smtBridge;
  if (!bridge) return;

  function callNative(payload) {
    return bridge.postMessage(payload);
  }

  const panelState = new WeakMap();
  const trackedElements = new Set();

  let settings = {
    engineMode: 2,
    aiProvider: 'teamsoclo',
    teamSocloBaseURL: 'https://gpt.teamsoclo.site/v1',
    teamSocloApiKey: '',
    teamSocloModel: 'grok-4.7',
    grokApiKey: '',
    grokModel: 'grok-4.20-non-reasoning',
    geminiApiKey: '',
    geminiModel: 'gemini-2.5-flash',
    customApiBaseURL: '',
    customApiKey: '',
    customModel: 'gpt-4o-mini',
    sourceLanguage: 'auto',
    uppercaseComicText: true,
    fontScale: 1.0,
    autoTranslateOnScroll: false,
    skipOutsideBubbleSFX: false,
  };

  let menuOpen = false;
  let settingsOpen = false;
  let showingOriginal = false;
  let singlePickMode = false;
  let liveScrollActive = false;
  let batchRunning = false;
  let batchCancelRequested = false;

  const queue = [];
  let activeWorkers = 0;
  let batchTotal = 0;
  let batchDone = 0;
  let lastErrorToastAt = 0;

  const LAZY_ATTRS = [
    'data-src',
    'data-original',
    'data-lazy-src',
    'data-lazy',
    'data-url',
    'data-echo',
    'data-cfsrc',
  ];

  function cleanKeyInput(raw) {
    if (!raw) return '';
    let s = String(raw).replace(/[\u200B-\u200D\uFEFF"']/g, '').trim();
    if (s.toLowerCase().startsWith('bearer ')) {
      s = s.slice(7).trim();
    }
    return s;
  }

  function hasActiveKey(s) {
    const prov = s.aiProvider || 'teamsoclo';
    if (prov === 'teamsoclo') return !!(s.teamSocloApiKey && s.teamSocloApiKey.length > 0);
    if (prov === 'grok') return !!(s.grokApiKey && s.grokApiKey.length > 0);
    if (prov === 'custom') return !!((s.customApiKey || s.teamSocloApiKey || s.grokApiKey || s.geminiApiKey || '').length > 0);
    return !!(s.geminiApiKey && s.geminiApiKey.length > 0);
  }

  function resolveImageUrl(img, forceUnlazy) {
    const st = panelState.get(img);
    if (st && st.origUrl) return st.origUrl;

    let lazyCandidate = '';
    for (const attr of LAZY_ATTRS) {
      const val = img.getAttribute(attr);
      if (val && val.trim() && !val.startsWith('data:image/gif') && !val.startsWith('data:image/svg')) {
        lazyCandidate = val.trim();
        break;
      }
    }

    let current = img.currentSrc || img.getAttribute('src') || '';
    const isPlaceholder =
      !current ||
      current.startsWith('data:image/gif') ||
      current.startsWith('data:image/svg') ||
      (current.startsWith('data:image/') && current.length < 400) ||
      /placeholder|blank|spacer|loading/i.test(current);

    if (lazyCandidate && (isPlaceholder || forceUnlazy)) {
      try {
        const abs = new URL(lazyCandidate, location.href).href;
        if (forceUnlazy && isPlaceholder) {
          img.setAttribute('loading', 'eager');
          img.setAttribute('src', abs);
        }
        return abs;
      } catch (_) {}
    }

    if (current && !isPlaceholder) {
      try {
        return new URL(current, location.href).href;
      } catch (_) {
        return current;
      }
    }
    if (lazyCandidate) {
      try {
        return new URL(lazyCandidate, location.href).href;
      } catch (_) {
        return lazyCandidate;
      }
    }
    return '';
  }

  function isLikelyComicPanel(el, allowUnloadedLazy) {
    if (!el || !el.isConnected) return false;
    const tag = el.tagName;
    if (tag !== 'IMG' && tag !== 'CANVAS') return false;

    const style = window.getComputedStyle(el);
    if (style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity) === 0) {
      return false;
    }

    const rect = el.getBoundingClientRect();
    if (tag === 'CANVAS') {
      return el.width >= 260 && el.height >= 260 && rect.width >= 180;
    }

    const url = resolveImageUrl(el, false);
    if (!url || /\.svg(\?|$)/i.test(url)) return false;
    if (/avatar|logo|icon|banner|ads|emoji|button|badge/i.test(el.className + ' ' + el.id)) {
      if ((el.naturalWidth || rect.width) < 380) return false;
    }

    const nw = el.naturalWidth || 0;
    const nh = el.naturalHeight || 0;
    if (nw >= 230 && nh >= 230) return true;
    if (nw > 0 && nh > 0 && (nw < 180 || nh < 140)) return false;

    if (allowUnloadedLazy) {
      for (const attr of LAZY_ATTRS) {
        if (el.getAttribute(attr)) {
          if (rect.width >= 180 || el.width >= 200 || rect.width === 0) return true;
        }
      }
    }
    return rect.width >= 220 && rect.height >= 220;
  }

  function scanComicPanels(forceUnlazy) {
    const found = [];
    const nodes = document.querySelectorAll('img, canvas');
    for (const el of nodes) {
      if (forceUnlazy && el.tagName === 'IMG') {
        resolveImageUrl(el, true);
      }
      if (isLikelyComicPanel(el, forceUnlazy)) {
        found.push(el);
      }
    }
    return found;
  }

  async function blobUrlToBase64(blobUrl) {
    const resp = await fetch(blobUrl);
    const blob = await resp.blob();
    return await new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onloadend = () => resolve(reader.result);
      reader.onerror = reject;
      reader.readAsDataURL(blob);
    });
  }

  function setElementSpinner(el, active) {
    el.style.transition = 'filter 0.18s ease';
    el.style.filter = active ? 'brightness(0.92)' : 'none';
  }

  function applyTranslatedImageToElement(el, dataUrl, origUrl) {
    let st = panelState.get(el);
    if (!st) {
      st = {};
      panelState.set(el, st);
    }
    st.origUrl = origUrl || st.origUrl || '';
    st.translatedDataUrl = dataUrl;
    st.status = 'done';
    trackedElements.add(el);

    if (el.tagName === 'CANVAS') {
      try {
        if (!st.origCanvasData) {
          st.origCanvasData = el.toDataURL('image/jpeg', 0.92);
        }
      } catch (_) {}
      const im = new Image();
      im.onload = () => {
        const ctx = el.getContext('2d');
        if (ctx && !showingOriginal) {
          ctx.drawImage(im, 0, 0, el.width, el.height);
        }
      };
      im.src = dataUrl;
      return;
    }

    if (st.origSrcAttr === undefined) {
      st.origSrcAttr = el.getAttribute('src') || '';
      st.origSrcset = el.getAttribute('srcset') || '';
      st.lazyBackup = {};
      for (const attr of LAZY_ATTRS) {
        const v = el.getAttribute(attr);
        if (v !== null) {
          st.lazyBackup[attr] = v;
          el.removeAttribute(attr);
        }
      }
      el.classList.remove('lazyload', 'lazy', 'lazyloading');

      if (el.parentElement && el.parentElement.tagName === 'PICTURE') {
        st.pictureSources = [];
        const sources = el.parentElement.querySelectorAll('source');
        for (const s of sources) {
          st.pictureSources.push({ el: s, srcset: s.getAttribute('srcset') || '' });
          s.removeAttribute('srcset');
        }
      }
    }

    if (!showingOriginal) {
      el.removeAttribute('srcset');
      el.setAttribute('src', dataUrl);
    }
  }

  function resetAllPanelsToOriginalForRetranslate() {
    toggleShowOriginal(true);
    for (const el of trackedElements) {
      const st = panelState.get(el);
      if (st) {
        st.status = 'idle';
        st.translatedDataUrl = '';
      }
    }
    trackedElements.clear();
    showingOriginal = false;
    updateUIState();
  }

  function toggleShowOriginal(showOrig) {
    showingOriginal = showOrig;
    for (const el of trackedElements) {
      if (!el.isConnected) continue;
      const st = panelState.get(el);
      if (!st || !st.translatedDataUrl) continue;

      if (el.tagName === 'CANVAS') {
        const targetSrc = showOrig ? st.origCanvasData : st.translatedDataUrl;
        if (targetSrc) {
          const im = new Image();
          im.onload = () => {
            const ctx = el.getContext('2d');
            if (ctx) ctx.drawImage(im, 0, 0, el.width, el.height);
          };
          im.src = targetSrc;
        }
        continue;
      }

      if (showOrig) {
        if (st.origSrcset) el.setAttribute('srcset', st.origSrcset);
        if (st.pictureSources) {
          for (const ps of st.pictureSources) {
            if (ps.srcset) ps.el.setAttribute('srcset', ps.srcset);
          }
        }
        el.setAttribute('src', st.origUrl || st.origSrcAttr);
      } else {
        el.removeAttribute('srcset');
        if (st.pictureSources) {
          for (const ps of st.pictureSources) ps.el.removeAttribute('srcset');
        }
        el.setAttribute('src', st.translatedDataUrl);
      }
    }
    updateUIState();
  }

  function enqueuePanel(el, opts = {}) {
    if (!el || !el.isConnected) return false;
    let st = panelState.get(el);
    if (!st) {
      st = { status: 'idle' };
      panelState.set(el, st);
    }
    if (!opts.forceRefresh && (st.status === 'queued' || st.status === 'working' || st.status === 'done' || st.status === 'notext')) {
      return false;
    }
    st.status = 'queued';
    const item = { el, forceRefresh: !!opts.forceRefresh, isBatch: !!opts.isBatch };
    if (opts.priority) {
      queue.unshift(item);
    } else {
      queue.push(item);
    }
    pumpQueue();
    updateUIState();
    return true;
  }

  async function processSingleItem(item) {
    const { el, forceRefresh, isBatch } = item;
    const st = panelState.get(el) || {};
    if (!el.isConnected || (isBatch && batchCancelRequested)) {
      st.status = 'idle';
      return;
    }

    st.status = 'working';
    setElementSpinner(el, true);

    try {
      let imageUrl = '';
      let imageBase64 = '';

      if (el.tagName === 'CANVAS') {
        const origData = st.origCanvasData || el.toDataURL('image/jpeg', 0.90);
        st.origCanvasData = origData;
        imageBase64 = origData;
      } else {
        imageUrl = resolveImageUrl(el, true);
        if (!imageUrl) {
          st.status = 'idle';
          setElementSpinner(el, false);
          return;
        }
        if (imageUrl.startsWith('blob:')) {
          imageBase64 = await blobUrlToBase64(imageUrl);
        } else if (imageUrl.startsWith('data:image/')) {
          imageBase64 = imageUrl;
          imageUrl = '';
        }
      }

      const res = await callNative({
        action: 'translateImage',
        imageUrl,
        imageBase64,
        pageUrl: location.href,
        userAgent: navigator.userAgent,
        forceRefresh,
      });

      setElementSpinner(el, false);

      if (res && res.ok) {
        if (res.dataUrl) {
          applyTranslatedImageToElement(el, res.dataUrl, imageUrl);
        } else if (res.noText) {
          st.status = 'notext';
        }
      } else {
        st.status = 'error';
        const now = Date.now();
        if (res && res.error && now - lastErrorToastAt > 7500) {
          lastErrorToastAt = now;
          showToast('⚠️ ' + res.error, 3800);
        }
      }
    } catch (_) {
      setElementSpinner(el, false);
      st.status = 'error';
    } finally {
      if (isBatch && batchRunning) {
        batchDone++;
        updateBatchPill();
        // Gentle 160ms pacing on large chapters (e.g. 100 panels) to respect TeamSocLo & Google RPM limits
        if (batchTotal > 20) {
          await new Promise((r) => setTimeout(r, 160));
        }
      }
      updateUIState();
    }
  }

  function pumpQueue() {
    const maxConc = batchRunning && batchTotal > 20 ? 2 : 3;
    while (activeWorkers < maxConc && queue.length > 0) {
      const next = queue.shift();
      activeWorkers++;
      processSingleItem(next).finally(() => {
        activeWorkers--;
        if (batchRunning && queue.length === 0 && activeWorkers === 0) {
          finishBatchPretranslate();
        }
        pumpQueue();
        updateUIState();
      });
    }
  }

  let io = null;
  let mo = null;

  function startLiveScrollObserver() {
    liveScrollActive = true;
    if (!io) {
      io = new IntersectionObserver(
        (entries) => {
          if (!liveScrollActive || batchRunning) return;
          for (const entry of entries) {
            if (entry.isIntersecting && isLikelyComicPanel(entry.target, true)) {
              enqueuePanel(entry.target, { priority: false });
            }
          }
        },
        { root: null, rootMargin: '800px 0px 2200px 0px', threshold: 0.01 }
      );
    }

    const panels = scanComicPanels(false);
    for (const p of panels) io.observe(p);

    if (!batchRunning) {
      const vh = window.innerHeight || 1024;
      for (const p of panels) {
        const r = p.getBoundingClientRect();
        if (r.bottom >= -200 && r.top <= vh + 900) {
          enqueuePanel(p, { priority: true });
        }
      }
    }

    if (!mo) {
      mo = new MutationObserver((mutations) => {
        if (!liveScrollActive || !io) return;
        for (const m of mutations) {
          for (const node of m.addedNodes) {
            if (node.nodeType !== 1) continue;
            if (node.tagName === 'IMG' || node.tagName === 'CANVAS') {
              io.observe(node);
            } else if (node.querySelectorAll) {
              const sub = node.querySelectorAll('img, canvas');
              for (const s of sub) io.observe(s);
            }
          }
        }
      });
      mo.observe(document.documentElement, { childList: true, subtree: true });
    }
    updateUIState();
  }

  function stopLiveScrollObserver() {
    liveScrollActive = false;
    if (io) {
      io.disconnect();
      io = null;
    }
    if (mo) {
      mo.disconnect();
      mo = null;
    }
    for (let i = queue.length - 1; i >= 0; i--) {
      if (!queue[i].isBatch) {
        const st = panelState.get(queue[i].el);
        if (st && st.status === 'queued') st.status = 'idle';
        queue.splice(i, 1);
      }
    }
    updateUIState();
  }

  function startBatchPretranslate() {
    if (batchRunning) {
      batchCancelRequested = true;
      batchRunning = false;
      for (let i = queue.length - 1; i >= 0; i--) {
        if (queue[i].isBatch) {
          const st = panelState.get(queue[i].el);
          if (st && st.status === 'queued') st.status = 'idle';
          queue.splice(i, 1);
        }
      }
      showToast('⏹️ Đã dừng dịch sẵn cả chap.', 2200);
      updateBatchPill();
      updateUIState();
      return;
    }

    const panels = scanComicPanels(true);
    if (panels.length === 0) {
      showToast('Không tìm thấy trang truyện nào trên trang này.', 2800);
      return;
    }

    batchCancelRequested = false;
    batchRunning = true;
    batchTotal = 0;
    batchDone = 0;

    for (const p of panels) {
      const st = panelState.get(p);
      if (st && (st.status === 'done' || st.status === 'notext')) {
        continue;
      }
      if (enqueuePanel(p, { isBatch: true })) {
        batchTotal++;
      }
    }

    if (batchTotal === 0) {
      batchRunning = false;
      showToast('✅ Tất cả ' + panels.length + ' ảnh của chap này đã được dịch sẵn!', 2800);
      updateBatchPill();
      updateUIState();
      return;
    }

    menuOpen = false;
    updateBatchPill();
    updateUIState();
  }

  function finishBatchPretranslate() {
    if (!batchRunning) return;
    const doneCount = batchDone;
    batchRunning = false;
    updateBatchPill(true, doneCount);
    updateUIState();
  }

  function onDocumentClickCapture(e) {
    if (!singlePickMode) return;
    if (hostEl && (e.target === hostEl || hostEl.contains(e.target))) return;
    const target = e.target;
    if (target && (target.tagName === 'IMG' || target.tagName === 'CANVAS')) {
      e.preventDefault();
      e.stopPropagation();
      singlePickMode = false;
      document.removeEventListener('click', onDocumentClickCapture, true);
      showToast('🔄 Đang dịch lại ảnh đã chọn...', 2000);
      enqueuePanel(target, { forceRefresh: true, priority: true });
      updateUIState();
    }
  }

  // ======================== SHADOW DOM UI ========================
  const hostEl = document.createElement('div');
  hostEl.id = 'smt-roothide-root';
  hostEl.style.cssText = 'all:initial; position:fixed; z-index:2147483646; top:0; left:0; width:0; height:0; pointer-events:none;';
  const shadow = hostEl.attachShadow({ mode: 'closed' });

  const styleEl = document.createElement('style');
  styleEl.textContent = `
    * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; }
    .fab {
      position: fixed;
      right: 20px;
      bottom: calc(74px + env(safe-area-inset-bottom, 0px));
      width: 56px;
      height: 56px;
      border-radius: 28px;
      background: linear-gradient(145deg, #F06434, #DC4B1E);
      box-shadow: 0 6px 20px rgba(220, 75, 30, 0.44), 0 2px 6px rgba(0,0,0,0.28);
      display: flex;
      align-items: center;
      justify-content: center;
      color: #fff;
      cursor: pointer;
      pointer-events: auto;
      user-select: none;
      -webkit-user-select: none;
      touch-action: none;
      transition: transform 0.15s ease, background 0.2s ease;
    }
    .fab:active { transform: scale(0.93); }
    .fab.live {
      background: linear-gradient(145deg, #16A34A, #15803D);
      box-shadow: 0 6px 20px rgba(22, 163, 74, 0.45), 0 2px 6px rgba(0,0,0,0.28);
    }
    .fab-badge {
      position: absolute;
      top: -4px;
      right: -4px;
      min-width: 22px;
      height: 22px;
      padding: 0 6px;
      border-radius: 11px;
      background: #111827;
      color: #FBBF24;
      font-size: 11px;
      font-weight: 700;
      display: none;
      align-items: center;
      justify-content: center;
      border: 1.5px solid rgba(255,255,255,0.85);
    }
    .fab-badge.show { display: flex; }

    .menu {
      position: fixed;
      width: 278px;
      background: rgba(22, 23, 28, 0.95);
      backdrop-filter: blur(18px);
      -webkit-backdrop-filter: blur(18px);
      border: 1px solid rgba(255,255,255,0.14);
      border-radius: 18px;
      padding: 10px;
      color: #F9FAFB;
      box-shadow: 0 14px 38px rgba(0,0,0,0.48);
      pointer-events: auto;
      display: none;
      flex-direction: column;
      gap: 6px;
    }
    .menu.open { display: flex; }
    .menu-hdr {
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 4px 8px 6px;
      border-bottom: 1px solid rgba(255,255,255,0.1);
      font-size: 12px;
      color: #9CA3AF;
      font-weight: 600;
    }
    .menu-engine-tag {
      padding: 2px 8px;
      border-radius: 8px;
      background: rgba(240, 100, 52, 0.22);
      color: #FB923C;
      font-size: 11px;
      font-weight: 700;
    }
    .m-btn {
      display: flex;
      align-items: center;
      justify-content: space-between;
      width: 100%;
      border: none;
      background: rgba(255,255,255,0.06);
      color: #F3F4F6;
      padding: 11px 12px;
      border-radius: 12px;
      font-size: 13.8px;
      font-weight: 600;
      cursor: pointer;
      text-align: left;
      transition: background 0.15s;
    }
    .m-btn:active { background: rgba(255,255,255,0.15); }
    .m-btn.active-green {
      background: rgba(22, 163, 74, 0.24);
      border: 1px solid rgba(74, 222, 128, 0.45);
      color: #86EFAC;
    }
    .m-btn.active-orange {
      background: rgba(234, 88, 44, 0.26);
      border: 1px solid rgba(251, 146, 60, 0.45);
      color: #FDBA74;
    }
    .m-sub { font-size: 11px; color: #9CA3AF; font-weight: 500; }

    .pill {
      position: fixed;
      left: 50%;
      bottom: calc(22px + env(safe-area-inset-bottom, 0px));
      transform: translateX(-50%);
      min-width: 180px;
      max-width: 90vw;
      padding: 11px 22px;
      border-radius: 26px;
      background: rgba(55, 58, 64, 0.92);
      backdrop-filter: blur(12px);
      -webkit-backdrop-filter: blur(12px);
      color: #fff;
      font-size: 15px;
      font-weight: 600;
      box-shadow: 0 8px 24px rgba(0,0,0,0.35);
      pointer-events: auto;
      cursor: pointer;
      display: none;
      align-items: center;
      justify-content: center;
      gap: 10px;
      overflow: hidden;
    }
    .pill.show { display: inline-flex; }
    .pill-bar {
      position: absolute;
      left: 0; top: 0; bottom: 0;
      background: rgba(234, 88, 44, 0.36);
      width: 0%;
      transition: width 0.22s ease;
      z-index: 0;
    }
    .pill-txt { position: relative; z-index: 1; white-space: nowrap; }

    .toast {
      position: fixed;
      top: calc(18px + env(safe-area-inset-top, 0px));
      left: 50%;
      transform: translateX(-50%);
      background: rgba(20, 22, 27, 0.95);
      color: #F9FAFB;
      padding: 10px 18px;
      border-radius: 14px;
      font-size: 13.5px;
      font-weight: 600;
      box-shadow: 0 8px 24px rgba(0,0,0,0.35);
      border: 1px solid rgba(255,255,255,0.12);
      pointer-events: none;
      opacity: 0;
      transition: opacity 0.2s ease;
      max-width: 88vw;
      text-align: center;
    }
    .toast.show { opacity: 1; }

    .modal-backdrop {
      position: fixed;
      inset: 0;
      background: rgba(0,0,0,0.6);
      backdrop-filter: blur(4px);
      -webkit-backdrop-filter: blur(4px);
      display: none;
      align-items: center;
      justify-content: center;
      pointer-events: auto;
      padding: 16px;
    }
    .modal-backdrop.open { display: flex; }
    .modal {
      width: 100%;
      max-width: 465px;
      max-height: 88vh;
      overflow-y: auto;
      background: #18191E;
      color: #F3F4F6;
      border-radius: 22px;
      border: 1px solid rgba(255,255,255,0.14);
      padding: 18px;
      box-shadow: 0 20px 50px rgba(0,0,0,0.6);
    }
    .modal h3 { margin: 0 0 14px; font-size: 17px; display: flex; justify-content: space-between; align-items: center; }
    .close-x { background: rgba(255,255,255,0.1); border: none; color: #fff; width: 30px; height: 30px; border-radius: 15px; font-size: 16px; cursor: pointer; }
    .field { margin-bottom: 12px; }
    .field label { display: block; font-size: 12.5px; color: #D1D5DB; font-weight: 600; margin-bottom: 5px; }
    .field select, .field input[type="text"], .field input[type="password"] {
      width: 100%;
      padding: 10px 12px;
      border-radius: 11px;
      border: 1px solid rgba(255,255,255,0.16);
      background: #23252D;
      color: #fff;
      font-size: 14px;
      outline: none;
    }
    .provider-box {
      padding: 12px;
      border-radius: 14px;
      background: rgba(255,255,255,0.04);
      border: 1px solid rgba(255,255,255,0.1);
      margin-bottom: 12px;
    }
    .row { display: flex; gap: 8px; align-items: center; }
    .btn-sm {
      padding: 9px 12px;
      border-radius: 10px;
      border: none;
      background: #374151;
      color: #fff;
      font-size: 12.5px;
      font-weight: 600;
      cursor: pointer;
      white-space: nowrap;
    }
    .btn-sm:active { opacity: 0.85; }
    .btn-primary {
      width: 100%;
      padding: 12px;
      border-radius: 13px;
      border: none;
      background: linear-gradient(145deg, #F06434, #DC4B1E);
      color: #fff;
      font-size: 15px;
      font-weight: 700;
      cursor: pointer;
      margin-top: 6px;
    }
    .hint { font-size: 11.5px; color: #9CA3AF; margin-top: 5px; line-height: 1.4; }
    .switch-row { display: flex; justify-content: space-between; align-items: center; padding: 7px 0; gap: 10px; }
  `;

  const fabEl = document.createElement('div');
  fabEl.className = 'fab';
  fabEl.innerHTML = `
    <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
      <path d="M5 8l6 6"/>
      <path d="M4 14l6-6 2-3"/>
      <path d="M2 5h12"/>
      <path d="M7 2h1"/>
      <path d="M22 22l-5-10-5 10"/>
      <path d="M14 18h6"/>
    </svg>
    <div class="fab-badge" id="fabBadge">0</div>
  `;

  const menuEl = document.createElement('div');
  menuEl.className = 'menu';
  menuEl.innerHTML = `
    <div class="menu-hdr">
      <span>DỊCH TRUYỆN v__SMT_VERSION__</span>
      <span class="menu-engine-tag" id="engineTag">FREE</span>
    </div>
    <button class="m-btn" id="btnLive">
      <span>⚡ Vừa lướt vừa dịch</span>
      <span class="m-sub" id="lblLive">TẮT</span>
    </button>
    <button class="m-btn" id="btnBatch">
      <span id="lblBatchTitle">📥 Dịch sẵn cả chap</span>
      <span class="m-sub" id="lblBatchSub">1 chạm</span>
    </button>
    <button class="m-btn" id="btnRetranslateAll">
      <span>🔄 Dịch lại trang bằng AI mới</span>
      <span class="m-sub">Làm mới</span>
    </button>
    <button class="m-btn" id="btnToggleOrig">
      <span id="lblOrigTitle">👁️ Xem ảnh gốc</span>
      <span class="m-sub" id="lblOrigCount">0 ảnh</span>
    </button>
    <button class="m-btn" id="btnPickOne">
      <span>🎯 Chạm chọn 1 ảnh để dịch</span>
      <span class="m-sub" id="lblPick">Chọn</span>
    </button>
    <button class="m-btn" id="btnSettings">
      <span>⚙️ Cài đặt Grok / Sileo Update</span>
      <span class="m-sub">Mở</span>
    </button>
  `;

  const pillEl = document.createElement('div');
  pillEl.className = 'pill';
  pillEl.innerHTML = `<div class="pill-bar" id="pillBar"></div><span class="pill-txt" id="pillTxt">Đọc tiếp</span>`;

  const toastEl = document.createElement('div');
  toastEl.className = 'toast';

  const modalBackdrop = document.createElement('div');
  modalBackdrop.className = 'modal-backdrop';
  modalBackdrop.innerHTML = `
    <div class="modal" id="settingsModal">
      <h3>
        <span>⚙️ Cài đặt v__SMT_VERSION__</span>
        <button class="close-x" id="btnCloseModal">✕</button>
      </h3>

      <div class="provider-box" style="border-color:rgba(45,212,191,0.35);background:rgba(13,148,136,0.10);">
        <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px;">
          <span style="font-size:13px;font-weight:700;color:#5EEAD4;">📦 Cập nhật Online qua Sileo</span>
          <span style="font-size:11.5px;color:#9CA3AF;" id="lblUpdateState">Đang cài: v__SMT_VERSION__</span>
        </div>
        <div class="row">
          <button class="btn-sm" id="btnOpenSileoPkg" style="flex:1;background:#0D9488;color:#fff;">🚀 Mở gói trong Sileo</button>
          <button class="btn-sm" id="btnAddSileoRepo" style="background:#374151;">➕ Thêm nguồn</button>
        </div>
      </div>

      <div class="field">
        <label>Chế độ Nhận diện (OCR) & Dịch</label>
        <select id="selEngine">
          <option value="0">⚡ Hybrid: Chip Apple OCR + AI (Grok / Gemini - Khuyên dùng)</option>
          <option value="1">👁️ AI Vision 100% (Grok Vision / Gemini Vision - Đọc cả chữ dọc)</option>
          <option value="2">🆓 Miễn phí 100% (Chip Apple OCR + Google Dịch 3 server)</option>
        </select>
      </div>

      <div class="field">
        <label>Nhà cung cấp AI (AI Provider)</label>
        <select id="selProvider">
          <option value="teamsoclo">🔥 Grok API - TeamSocLo (gpt.teamsoclo.site/v1 — Key sk-...)</option>
          <option value="grok">🚀 Grok Chính Hãng xAI (api.x.ai/v1 — Key xai-...)</option>
          <option value="gemini">✨ Google Gemini AI (Key AIza...)</option>
          <option value="custom">🔌 Custom OpenAI-Compatible API khác</option>
        </select>
      </div>

      <div class="provider-box">
        <div class="field" id="wrapBaseUrl">
          <label id="lblBaseUrlTitle">Base URL (Đã điền sẵn cho TeamSocLo)</label>
          <input type="text" id="inpBaseUrl" placeholder="https://gpt.teamsoclo.site/v1" autocomplete="off" />
        </div>

        <div class="field">
          <label id="lblApiKeyTitle">TeamSocLo Grok API Key (sk-...)</label>
          <div class="row">
            <input type="password" id="inpApiKey" placeholder="sk-..." autocomplete="off" />
            <button class="btn-sm" id="btnToggleKey">Hiện</button>
            <button class="btn-sm" id="btnTestKey">Test</button>
          </div>
          <div class="hint" id="keyTestStatus">Dán key sk-... (đã đổi từ mã CDK tại redeem.teamsoclo.site) rồi bấm Test.</div>
        </div>

        <div class="field" style="margin-bottom:2px;">
          <label id="lblModelTitle">Model AI (Gói Grok TeamSocLo: grok-4.5, grok-4.6, grok-4.7)</label>
          <div class="row" style="margin-bottom:6px;">
            <select id="selModelPreset"></select>
            <button class="btn-sm" id="btnFetchModels">🔄 Tải Model</button>
          </div>
          <input type="text" id="inpModel" placeholder="grok-4.7" />
        </div>
      </div>

      <div class="field">
        <label>Ngôn ngữ truyện gốc</label>
        <select id="selLang">
          <option value="auto">🌐 Tự động (Hàn / Nhật / Trung / Anh)</option>
          <option value="ko">🇰🇷 Tiếng Hàn (Manhwa / Webtoon)</option>
          <option value="ja">🇯🇵 Tiếng Nhật (Manga)</option>
          <option value="zh">🇨🇳 Tiếng Trung (Manhua)</option>
          <option value="en">🇺🇸 Tiếng Anh (Comic)</option>
        </select>
      </div>

      <div class="field">
        <label>Cỡ chữ Tiếng Việt: <span id="lblFontScale">100%</span></label>
        <input type="range" id="rngFontScale" min="0.80" max="1.35" step="0.05" value="1.0" style="width:100%" />
      </div>

      <div class="switch-row">
        <span style="font-size:13.3px;font-weight:600;">CHỮ IN HOA TRUYỆN TRANH</span>
        <input type="checkbox" id="chkUppercase" checked style="width:20px;height:20px;" />
      </div>

      <div class="switch-row">
        <span style="font-size:13.3px;font-weight:600;">Bỏ qua chữ SFX nhỏ nằm ngoài bóng thoại</span>
        <input type="checkbox" id="chkSkipSFX" style="width:20px;height:20px;" />
      </div>

      <div class="switch-row">
        <span style="font-size:13.3px;font-weight:600;">Tự bật "Vừa lướt vừa dịch" khi qua chap mới</span>
        <input type="checkbox" id="chkAutoScroll" style="width:20px;height:20px;" />
      </div>

      <div class="field" style="margin-top:8px;">
        <div class="row" style="justify-content:space-between;">
          <span class="hint" id="lblCacheInfo">Cache ảnh đã dịch: 0 ảnh</span>
          <button class="btn-sm" id="btnClearCache">🗑️ Xóa Cache</button>
        </div>
      </div>

      <button class="btn-primary" id="btnSaveSettings">Lưu cài đặt</button>
    </div>
  `;

  shadow.appendChild(styleEl);
  shadow.appendChild(pillEl);
  shadow.appendChild(menuEl);
  shadow.appendChild(fabEl);
  shadow.appendChild(toastEl);
  shadow.appendChild(modalBackdrop);

  if (document.body || document.documentElement) {
    (document.body || document.documentElement).appendChild(hostEl);
  }

  const $ = (id) => shadow.getElementById(id);

  const PRESET_MODELS = {
    teamsoclo: [
      { id: 'grok-4.7', label: 'grok-4.7 (Khuyên dùng - Flagship + Vision)' },
      { id: 'grok-4.6', label: 'grok-4.6 (Nhanh & ổn định + Vision)' },
      { id: 'grok-4.5', label: 'grok-4.5 (Tiết kiệm quota)' },
    ],
    grok: [
      { id: 'grok-4.20-non-reasoning', label: 'grok-4.20-non-reasoning (xAI siêu tốc)' },
      { id: 'grok-4.3', label: 'grok-4.3 (Nhanh, 1M context)' },
      { id: 'grok-4.7', label: 'grok-4.7 (Flagship + Vision)' },
      { id: 'grok-4.6', label: 'grok-4.6 (Flagship + Vision)' },
      { id: 'latest', label: 'latest' },
    ],
    gemini: [
      { id: 'gemini-2.5-flash', label: 'gemini-2.5-flash (Khuyên dùng)' },
      { id: 'gemini-2.5-flash-lite', label: 'gemini-2.5-flash-lite (Siêu nhanh)' },
      { id: 'gemini-2.0-flash', label: 'gemini-2.0-flash' },
    ],
    custom: [
      { id: 'grok-4.7', label: 'grok-4.7' },
      { id: 'gpt-4o-mini', label: 'gpt-4o-mini' },
      { id: 'deepseek-chat', label: 'deepseek-chat' },
    ],
  };

  let draftKeys = { teamsoclo: '', grok: '', gemini: '', custom: '' };
  let draftModels = {
    teamsoclo: 'grok-4.7',
    grok: 'grok-4.20-non-reasoning',
    gemini: 'gemini-2.5-flash',
    custom: 'gpt-4o-mini',
  };
  let draftBases = {
    teamsoclo: 'https://gpt.teamsoclo.site/v1',
    custom: '',
  };
  let activeModalProvider = 'teamsoclo';

  function renderPresetOptions(prov, currentModel, dynamicList) {
    const sel = $('selModelPreset');
    sel.innerHTML = '';
    const items = dynamicList
      ? dynamicList.map((m) => ({ id: m, label: m }))
      : (PRESET_MODELS[prov] || []);
    let matched = false;
    for (const item of items) {
      const opt = document.createElement('option');
      opt.value = item.id;
      opt.textContent = item.label;
      if (item.id === currentModel) {
        opt.selected = true;
        matched = true;
      }
      sel.appendChild(opt);
    }
    if (!matched && currentModel) {
      const customOpt = document.createElement('option');
      customOpt.value = currentModel;
      customOpt.textContent = currentModel + ' (Đang chọn)';
      customOpt.selected = true;
      sel.insertBefore(customOpt, sel.firstChild);
    }
  }

  function syncProviderSubform(newProv) {
    activeModalProvider = newProv;
    const showBase = newProv === 'teamsoclo' || newProv === 'custom';
    $('wrapBaseUrl').style.display = showBase ? 'block' : 'none';

    if (newProv === 'teamsoclo') {
      $('lblBaseUrlTitle').textContent = 'Base URL (Mặc định TeamSocLo)';
      $('inpBaseUrl').value = draftBases.teamsoclo || 'https://gpt.teamsoclo.site/v1';
      $('lblApiKeyTitle').textContent = 'Grok API Key — TeamSocLo (sk-...)';
      $('inpApiKey').placeholder = 'sk-... (đổi từ CDK tại redeem.teamsoclo.site)';
      $('lblModelTitle').textContent = 'Model Grok (grok-4.7 / grok-4.6 / grok-4.5)';
      $('keyTestStatus').textContent = 'Dán key sk-... của bạn rồi bấm Test (hoặc 🔄 Tải Model).';
    } else if (newProv === 'grok') {
      $('lblApiKeyTitle').textContent = 'Grok Chính Hãng xAI Key (xai-...)';
      $('inpApiKey').placeholder = 'xai-...';
      $('lblModelTitle').textContent = 'Model xAI';
      $('keyTestStatus').textContent = 'Dành cho key xai-... mua trực tiếp trên console.x.ai.';
    } else if (newProv === 'gemini') {
      $('lblApiKeyTitle').textContent = 'Google Gemini API Key (AIza...)';
      $('inpApiKey').placeholder = 'AIzaSy...';
      $('lblModelTitle').textContent = 'Model Gemini';
      $('keyTestStatus').textContent = 'Lấy key miễn phí tại aistudio.google.com rồi bấm Test.';
    } else {
      $('lblBaseUrlTitle').textContent = 'Custom Base URL (có /v1)';
      $('inpBaseUrl').value = draftBases.custom || '';
      $('lblApiKeyTitle').textContent = 'Custom Bearer API Key';
      $('inpApiKey').placeholder = 'sk-...';
      $('lblModelTitle').textContent = 'Model AI';
      $('keyTestStatus').textContent = 'Hỗ trợ mọi cổng OpenAI-compatible /v1/chat/completions.';
    }

    $('keyTestStatus').style.color = '#9CA3AF';
    $('inpApiKey').value = draftKeys[newProv] || '';
    const m = draftModels[newProv] || PRESET_MODELS[newProv][0].id;
    $('inpModel').value = m;
    renderPresetOptions(newProv, m, null);
  }

  let toastTimer = null;
  function showToast(msg, ms = 2400) {
    toastEl.textContent = msg;
    toastEl.classList.add('show');
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(() => toastEl.classList.remove('show'), ms);
  }

  let pillTimer = null;
  function updateBatchPill(finished = false, finishedCount = 0) {
    const bar = $('pillBar');
    const txt = $('pillTxt');
    if (pillTimer) {
      clearTimeout(pillTimer);
      pillTimer = null;
    }
    if (finished) {
      pillEl.classList.add('show');
      bar.style.width = '100%';
      txt.textContent = `✅ Đã dịch xong ${finishedCount} ảnh — Đọc tiếp`;
      pillTimer = setTimeout(() => pillEl.classList.remove('show'), 4500);
      return;
    }
    if (!batchRunning) {
      pillEl.classList.remove('show');
      return;
    }
    pillEl.classList.add('show');
    const pct = batchTotal > 0 ? Math.min(100, Math.round((batchDone / batchTotal) * 100)) : 0;
    bar.style.width = pct + '%';
    txt.textContent = `⏳ Đang dịch sẵn: ${batchDone}/${batchTotal} ảnh (Chạm để dừng)`;
  }

  pillEl.addEventListener('click', () => {
    if (batchRunning) startBatchPretranslate();
    else pillEl.classList.remove('show');
  });

  function positionMenuNearFab() {
    const r = fabEl.getBoundingClientRect();
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const menuW = 278;
    let left = r.right - menuW;
    if (left < 12) left = 12;
    if (left + menuW > vw - 12) left = vw - menuW - 12;

    menuEl.style.left = left + 'px';
    if (r.top > 360) {
      menuEl.style.bottom = (vh - r.top + 10) + 'px';
      menuEl.style.top = 'auto';
    } else {
      menuEl.style.top = (r.bottom + 10) + 'px';
      menuEl.style.bottom = 'auto';
    }
  }

  function updateUIState() {
    const pendingCount = activeWorkers + queue.length;
    const badge = $('fabBadge');
    if (pendingCount > 0) {
      badge.textContent = String(pendingCount);
      badge.classList.add('show');
    } else {
      badge.classList.remove('show');
    }

    fabEl.classList.toggle('live', liveScrollActive);

    const activeAI = settings.engineMode !== 2 && hasActiveKey(settings);
    let modeLabel = 'FREE';
    if (activeAI) {
      const p = settings.aiProvider === 'teamsoclo' ? 'GROK' : (settings.aiProvider || 'grok').toUpperCase();
      modeLabel = settings.engineMode === 1 ? `${p} VISION` : `${p} AI`;
    }
    $('engineTag').textContent = modeLabel;

    $('btnLive').classList.toggle('active-green', liveScrollActive);
    $('lblLive').textContent = liveScrollActive ? 'ĐANG BẬT' : 'TẮT';

    $('btnBatch').classList.toggle('active-orange', batchRunning);
    $('lblBatchTitle').textContent = batchRunning ? '⏹️ Dừng dịch sẵn chap' : '📥 Dịch sẵn cả chap';
    $('lblBatchSub').textContent = batchRunning ? `${batchDone}/${batchTotal}` : '1 chạm';

    const translatedCount = trackedElements.size;
    $('lblOrigCount').textContent = `${translatedCount} ảnh`;
    $('lblOrigTitle').textContent = showingOriginal ? '🇻🇳 Hiện lại bản Tiếng Việt' : '👁️ Xem ảnh gốc';
    $('btnToggleOrig').classList.toggle('active-orange', showingOriginal);

    $('btnPickOne').classList.toggle('active-orange', singlePickMode);
    $('lblPick').textContent = singlePickMode ? 'Chạm ảnh...' : 'Chọn';

    menuEl.classList.toggle('open', menuOpen);
    if (menuOpen) positionMenuNearFab();
  }

  let dragStartX = 0, dragStartY = 0, fabOrigRight = 20, fabOrigBottom = 74;
  let moved = false, longPressTimer = null;

  fabEl.addEventListener('pointerdown', (e) => {
    e.stopPropagation();
    fabEl.setPointerCapture(e.pointerId);
    const rect = fabEl.getBoundingClientRect();
    dragStartX = e.clientX;
    dragStartY = e.clientY;
    fabOrigRight = window.innerWidth - rect.right;
    fabOrigBottom = window.innerHeight - rect.bottom;
    moved = false;

    longPressTimer = setTimeout(() => {
      longPressTimer = null;
      if (!moved) {
        moved = true;
        if (liveScrollActive) {
          stopLiveScrollObserver();
          showToast('⏸️ Đã tắt Vừa lướt vừa dịch');
        } else {
          startLiveScrollObserver();
          showToast('⚡ Đã bật Vừa lướt vừa dịch!');
        }
      }
    }, 520);
  });

  fabEl.addEventListener('pointermove', (e) => {
    if (!fabEl.hasPointerCapture(e.pointerId)) return;
    const dx = e.clientX - dragStartX;
    const dy = e.clientY - dragStartY;
    if (Math.abs(dx) > 7 || Math.abs(dy) > 7) {
      moved = true;
      if (longPressTimer) {
        clearTimeout(longPressTimer);
        longPressTimer = null;
      }
    }
    if (moved) {
      const newRight = Math.max(10, Math.min(window.innerWidth - 66, fabOrigRight - dx));
      const newBottom = Math.max(16, Math.min(window.innerHeight - 72, fabOrigBottom - dy));
      fabEl.style.right = newRight + 'px';
      fabEl.style.bottom = newBottom + 'px';
      if (menuOpen) positionMenuNearFab();
    }
  });

  fabEl.addEventListener('pointerup', (e) => {
    if (longPressTimer) {
      clearTimeout(longPressTimer);
      longPressTimer = null;
    }
    if (fabEl.hasPointerCapture(e.pointerId)) {
      fabEl.releasePointerCapture(e.pointerId);
    }
    if (!moved) {
      menuOpen = !menuOpen;
      updateUIState();
    }
  });

  $('btnLive').addEventListener('click', () => {
    if (liveScrollActive) {
      stopLiveScrollObserver();
      showToast('⏸️ Đã tắt Vừa lướt vừa dịch');
    } else {
      showingOriginal = false;
      startLiveScrollObserver();
      showToast('⚡ Đang dịch tự động khi bạn lướt đọc!');
    }
    menuOpen = false;
    updateUIState();
  });

  $('btnBatch').addEventListener('click', () => {
    showingOriginal = false;
    startBatchPretranslate();
  });

  $('btnRetranslateAll').addEventListener('click', () => {
    menuOpen = false;
    resetAllPanelsToOriginalForRetranslate();
    const vh = window.innerHeight || 1024;
    const panels = scanComicPanels(false);
    let count = 0;
    for (const p of panels) {
      const r = p.getBoundingClientRect();
      if (r.bottom >= -400 && r.top <= vh + 1400) {
        if (enqueuePanel(p, { forceRefresh: true, priority: true })) count++;
      }
    }
    if (liveScrollActive) startLiveScrollObserver();
    showToast(`🔄 Đang dịch lại ${count || 'các'} khung hình quanh màn hình bằng cấu hình mới!`);
    updateUIState();
  });

  $('btnToggleOrig').addEventListener('click', () => {
    if (trackedElements.size === 0) {
      showToast('Chưa có ảnh nào được dịch trên trang này.');
      return;
    }
    toggleShowOriginal(!showingOriginal);
    menuOpen = false;
    updateUIState();
  });

  $('btnPickOne').addEventListener('click', () => {
    singlePickMode = !singlePickMode;
    menuOpen = false;
    if (singlePickMode) {
      document.addEventListener('click', onDocumentClickCapture, true);
      showToast('👆 Hãy chạm vào bức ảnh truyện bạn muốn dịch lại');
    } else {
      document.removeEventListener('click', onDocumentClickCapture, true);
    }
    updateUIState();
  });

  $('btnSettings').addEventListener('click', async () => {
    menuOpen = false;
    updateUIState();
    await refreshSettingsFromNative();
    populateSettingsForm();
    settingsOpen = true;
    modalBackdrop.classList.add('open');

    try {
      const up = await callNative({ action: 'checkUpdate' });
      const lbl = $('lblUpdateState');
      if (up && up.ok && lbl) {
        if (up.hasUpdate) {
          lbl.style.color = '#FBBF24';
          lbl.style.fontWeight = '700';
          lbl.textContent = `🔔 Có bản mới v${up.latest}!`;
        } else {
          lbl.style.color = '#4ADE80';
          lbl.textContent = `✓ Mới nhất (v${up.installed})`;
        }
      }
    } catch (_) {}
  });

  $('btnOpenSileoPkg').addEventListener('click', () => {
    callNative({ action: 'openSileo', url: 'sileo://package/com.sneaky29.safarimangatranslator' });
  });

  $('btnAddSileoRepo').addEventListener('click', () => {
    callNative({ action: 'openSileo', url: 'sileo://source/https://sneaky29.github.io/safari-manga-translator-roothide/' });
  });

  $('btnCloseModal').addEventListener('click', () => {
    settingsOpen = false;
    modalBackdrop.classList.remove('open');
  });

  modalBackdrop.addEventListener('click', (e) => {
    if (e.target === modalBackdrop) {
      settingsOpen = false;
      modalBackdrop.classList.remove('open');
    }
  });

  function saveCurrentSubformDraft() {
    draftKeys[activeModalProvider] = cleanKeyInput($('inpApiKey').value);
    draftModels[activeModalProvider] = $('inpModel').value.trim();
    if (activeModalProvider === 'teamsoclo') {
      draftBases.teamsoclo = $('inpBaseUrl').value.trim() || 'https://gpt.teamsoclo.site/v1';
    } else if (activeModalProvider === 'custom') {
      draftBases.custom = $('inpBaseUrl').value.trim();
    }
  }

  $('selProvider').addEventListener('change', (e) => {
    saveCurrentSubformDraft();
    syncProviderSubform(e.target.value);
  });

  $('selModelPreset').addEventListener('change', (e) => {
    $('inpModel').value = e.target.value;
    draftModels[activeModalProvider] = e.target.value;
  });

  $('inpBaseUrl').addEventListener('input', (e) => {
    if (activeModalProvider === 'teamsoclo') draftBases.teamsoclo = e.target.value.trim();
    else if (activeModalProvider === 'custom') draftBases.custom = e.target.value.trim();
  });

  $('inpApiKey').addEventListener('input', (e) => {
    const val = cleanKeyInput(e.target.value);
    draftKeys[activeModalProvider] = val;

    // Auto-route key prefix to the right provider!
    if (val.startsWith('sk-') && (activeModalProvider === 'grok' || activeModalProvider === 'gemini')) {
      draftKeys.teamsoclo = val;
      $('selProvider').value = 'teamsoclo';
      syncProviderSubform('teamsoclo');
    } else if (val.startsWith('xai-') && activeModalProvider !== 'grok' && activeModalProvider !== 'custom') {
      draftKeys.grok = val;
      $('selProvider').value = 'grok';
      syncProviderSubform('grok');
    } else if (val.startsWith('AIza') && activeModalProvider !== 'gemini') {
      draftKeys.gemini = val;
      $('selProvider').value = 'gemini';
      syncProviderSubform('gemini');
    }

    if (val.length > 8 && $('selEngine').value === '2') {
      $('selEngine').value = '0'; // Auto-upgrade from Free -> Hybrid AI
    }
  });

  $('inpModel').addEventListener('input', (e) => {
    draftModels[activeModalProvider] = e.target.value.trim();
  });

  $('btnToggleKey').addEventListener('click', () => {
    const inp = $('inpApiKey');
    if (inp.type === 'password') {
      inp.type = 'text';
      $('btnToggleKey').textContent = 'Ẩn';
    } else {
      inp.type = 'password';
      $('btnToggleKey').textContent = 'Hiện';
    }
  });

  $('rngFontScale').addEventListener('input', (e) => {
    $('lblFontScale').textContent = Math.round(parseFloat(e.target.value) * 100) + '%';
  });

  $('btnTestKey').addEventListener('click', async () => {
    const statusEl = $('keyTestStatus');
    statusEl.style.color = '#FBBF24';
    statusEl.textContent = '⏳ Đang kiểm tra kết nối API Key...';
    const draft = readSettingsForm();
    try {
      const res = await callNative({ action: 'verifyApiKey', settings: draft });
      if (res && res.valid) {
        statusEl.style.color = '#4ADE80';
        statusEl.textContent = '✅ ' + res.message;
      } else {
        statusEl.style.color = '#F87171';
        statusEl.textContent = '❌ ' + ((res && res.message) || 'Kiểm tra thất bại.');
      }
    } catch (_) {
      statusEl.style.color = '#F87171';
      statusEl.textContent = '❌ Lỗi cầu nối Tweak.';
    }
  });

  $('btnFetchModels').addEventListener('click', async () => {
    const statusEl = $('keyTestStatus');
    statusEl.style.color = '#FBBF24';
    statusEl.textContent = '⏳ Đang tải danh sách Model từ key của bạn...';
    const draft = readSettingsForm();
    try {
      const res = await callNative({ action: 'listModels', settings: draft });
      if (res && res.ok && Array.isArray(res.models) && res.models.length > 0) {
        const cur = $('inpModel').value.trim();
        const chosen = res.models.includes(cur) ? cur : res.models[0];
        $('inpModel').value = chosen;
        draftModels[activeModalProvider] = chosen;
        renderPresetOptions(activeModalProvider, chosen, res.models);
        statusEl.style.color = '#4ADE80';
        statusEl.textContent = `✅ Đã tải ${res.models.length} model (${res.models.slice(0, 4).join(', ')})!`;
      } else {
        statusEl.style.color = '#F87171';
        statusEl.textContent = '❌ ' + ((res && res.error) || 'Không tải được danh sách Model.');
      }
    } catch (_) {
      statusEl.style.color = '#F87171';
      statusEl.textContent = '❌ Lỗi khi gọi API danh sách Model.';
    }
  });

  $('btnClearCache').addEventListener('click', async () => {
    await callNative({ action: 'clearCache' });
    $('lblCacheInfo').textContent = 'Cache ảnh đã dịch: 0 ảnh';
    showToast('🗑️ Đã xóa bộ nhớ đệm ảnh đã dịch');
  });

  $('btnSaveSettings').addEventListener('click', async () => {
    const updated = readSettingsForm();
    const res = await callNative({ action: 'saveSettings', settings: updated });
    if (res && res.settings) {
      settings = res.settings;
    } else {
      settings = updated;
    }
    settingsOpen = false;
    modalBackdrop.classList.remove('open');
    updateUIState();
    showToast('✅ Đã lưu cài đặt! Bấm "🔄 Dịch lại trang" để áp dụng ngay.');
  });

  function populateSettingsForm() {
    draftKeys = {
      teamsoclo: settings.teamSocloApiKey || '',
      grok: settings.grokApiKey || '',
      gemini: settings.geminiApiKey || '',
      custom: settings.customApiKey || '',
    };
    draftModels = {
      teamsoclo: settings.teamSocloModel || 'grok-4.7',
      grok: settings.grokModel || 'grok-4.20-non-reasoning',
      gemini: settings.geminiModel || 'gemini-2.5-flash',
      custom: settings.customModel || 'gpt-4o-mini',
    };
    draftBases = {
      teamsoclo: settings.teamSocloBaseURL || 'https://gpt.teamsoclo.site/v1',
      custom: settings.customApiBaseURL || '',
    };
    const prov = settings.aiProvider || 'teamsoclo';
    $('selEngine').value = String(settings.engineMode ?? 2);
    $('selProvider').value = prov;
    syncProviderSubform(prov);

    $('selLang').value = settings.sourceLanguage || 'auto';
    const fs = settings.fontScale || 1.0;
    $('rngFontScale').value = String(fs);
    $('lblFontScale').textContent = Math.round(fs * 100) + '%';
    $('chkUppercase').checked = settings.uppercaseComicText !== false;
    $('chkSkipSFX').checked = !!settings.skipOutsideBubbleSFX;
    $('chkAutoScroll').checked = !!settings.autoTranslateOnScroll;
  }

  function readSettingsForm() {
    saveCurrentSubformDraft();

    let mode = parseInt($('selEngine').value, 10);
    const activeKey = draftKeys[activeModalProvider] || '';
    if (activeKey.length > 0 && !hasActiveKey(settings) && mode === 2) {
      mode = 0;
    }

    return {
      engineMode: mode,
      aiProvider: activeModalProvider,
      teamSocloBaseURL: draftBases.teamsoclo || 'https://gpt.teamsoclo.site/v1',
      teamSocloApiKey: draftKeys.teamsoclo || '',
      teamSocloModel: draftModels.teamsoclo || 'grok-4.7',
      grokApiKey: draftKeys.grok || '',
      grokModel: draftModels.grok || 'grok-4.20-non-reasoning',
      geminiApiKey: draftKeys.gemini || '',
      geminiModel: draftModels.gemini || 'gemini-2.5-flash',
      customApiBaseURL: draftBases.custom || '',
      customApiKey: draftKeys.custom || '',
      customModel: draftModels.custom || 'gpt-4o-mini',
      sourceLanguage: $('selLang').value,
      fontScale: parseFloat($('rngFontScale').value) || 1.0,
      uppercaseComicText: $('chkUppercase').checked,
      skipOutsideBubbleSFX: $('chkSkipSFX').checked,
      autoTranslateOnScroll: $('chkAutoScroll').checked,
    };
  }

  async function refreshSettingsFromNative() {
    try {
      const res = await callNative({ action: 'getSettings' });
      if (res && res.settings) {
        settings = res.settings;
      }
      if (res && typeof res.cacheCount === 'number') {
        $('lblCacheInfo').textContent = `Cache ảnh đã dịch: ${res.cacheCount} ảnh`;
      }
    } catch (_) {}
  }

  document.addEventListener('pointerdown', (e) => {
    if (menuOpen && e.target !== hostEl) {
      menuOpen = false;
      updateUIState();
    }
  });

  refreshSettingsFromNative().then(() => {
    updateUIState();
    if (settings.autoTranslateOnScroll) {
      setTimeout(() => {
        if (scanComicPanels(true).length >= 2) {
          startLiveScrollObserver();
        }
      }, 650);
    }
  });
})();
