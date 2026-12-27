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
    aiProvider: 'sybil',
    sybilApiKey: '',
    sybilModel: 'mrfakename/DeepSeek-V4.1-Flash-1017-abliterated',
    teamSocloBaseURL: 'https://gpt.teamsoclo.site/v1',
    teamSocloApiKey: '',
    teamSocloModel: 'grok-4.7',
    openRouterApiKey: '',
    openRouterModel: 'deepseek/deepseek-chat-v3-0324:free',
    grokApiKey: '',
    grokModel: 'grok-4.20-non-reasoning',
    geminiApiKey: '',
    geminiModel: 'gemini-2.5-flash',
    customApiBaseURL: '',
    customApiKey: '',
    customModel: 'gpt-4o-mini',
    preferLocalPC: false,
    localPCBaseURL: 'http://192.168.1.100:11434/v1',
    localPCModel: 'auto',
    localPCMacAddress: '',
    sourceLanguage: 'auto',
    uppercaseComicText: true,
    fontScale: 1.0,
    autoTranslateOnScroll: false,
    skipOutsideBubbleSFX: false,
    autoLearnStoryContext: true,
  };

  let storyContext = {
    comicId: 'default_comic',
    comicTitle: '',
    genre: 'auto',
    lockedDetectedGenre: '',
    tone: 'auto',
    lockedDetectedTone: '',
    userGlossary: '',
    userPronouns: '',
    learnedGlossary: [],
    learnedPronouns: [],
  };
  let windowPageCount = 0;

  let menuOpen = false;
  let settingsOpen = false;
  let showingOriginal = false;
  let singlePickMode = false;
  let liveScrollActive = false;
  let batchRunning = false;
  let batchCancelRequested = false;

  let navigationGeneration = 1;
  let lastObservedHref = location.href;
  let currentReadingCtx = null;

  const queue = [];
  let activeWorkers = 0;
  let batchTotal = 0;
  let batchDone = 0;
  let lastErrorToastAt = 0;
  let firstVisiblePaintedInSession = false;

  const LAZY_ATTRS = [
    'data-src',
    'data-original',
    'data-lazy-src',
    'data-lazy',
    'data-url',
    'data-echo',
    'data-cfsrc',
  ];

  // ======================== DETERMINISTIC (COMIC_ID, CHAPTER_ID) & PAGE_ID ========================

  function fnv1aHex(str) {
    let h = 0x811c9dc5;
    const s = String(str || '');
    for (let i = 0; i < s.length; i++) {
      h ^= s.charCodeAt(i);
      h = Math.imul(h, 0x01000193) >>> 0;
    }
    return ('0000000' + h.toString(16)).slice(-6);
  }

  function normalizeMirrorHost(rawHost) {
    let h = String(rawHost || 'local').toLowerCase().replace(/^(www\.|m\.)/, '');
    const dot = h.indexOf('.');
    if (dot > 3) {
      const first = h.slice(0, dot).replace(/^([a-z]{4,})\d{1,5}$/, '$1');
      h = first + h.slice(dot);
    }
    return h;
  }

  function stripEpisodeSuffix(rawTitle) {
    if (!rawTitle) return '';
    let s = String(rawTitle).trim();
    try {
      s = decodeURIComponent(s);
    } catch (_) {}
    s = s.split(/\s*[|｜]\s*/)[0].trim();
    s = s
      .replace(/[\s\-_:/]*(?:chap(?:ter)?|ch\.?|ep(?:isode)?|tập|화|제\s*\d+\s*화|第\s*\d+\s*[話话章回节])[\s\-_.]*\d+.*$/i, '')
      .replace(/[\s\-_]+\d+\s*(?:화|話|话|章|回)?\s*$/i, '')
      .trim();
    return s;
  }

  function deriveReadingContext() {
    const host = normalizeMirrorHost(location.hostname);
    const pathname = location.pathname || '/';
    const params = new URLSearchParams(location.search || '');

    const chapQueryKeys = ['no', 'ep', 'episode', 'chapter', 'ch', 'cid', 'chapter_id', 'wr_id'];
    const keptChapParams = [];
    for (const k of chapQueryKeys) {
      if (params.has(k)) keptChapParams.push(`${k}=${params.get(k)}`);
    }
    const chapterId = `${host}::${pathname}${keptChapParams.length ? '?' + keptChapParams.join('&') : ''}`;

    let rawDocTitle = '';
    const ogTitle = document.querySelector('meta[property="og:title"]');
    if (ogTitle && ogTitle.content) rawDocTitle = ogTitle.content;
    else if (document.title) rawDocTitle = document.title;
    const cleanSeriesTitle = stripEpisodeSuffix(rawDocTitle).slice(0, 90);

    const seriesParamKeys = ['title_no', 'comic_id', 'manga_id', 'series_id', 'book_id', 'title_id'];
    let explicitSeriesParam = '';
    for (const k of seriesParamKeys) {
      if (params.has(k) && params.get(k)) {
        explicitSeriesParam = `${k}_${params.get(k)}`;
        break;
      }
    }

    const segs = pathname.split('/').filter(Boolean);
    let seriesSlug = '';
    if (explicitSeriesParam) {
      seriesSlug = explicitSeriesParam;
    } else if (segs.length >= 3 && /^(manga|comic|webtoon|truyen|truyen-tranh|series|read|title)s?$/i.test(segs[0])) {
      if (/^\d{5,}$/.test(segs[1]) && segs[2]) {
        seriesSlug = stripEpisodeSuffix(segs[2]) || cleanSeriesTitle || segs[1];
      } else {
        seriesSlug = stripEpisodeSuffix(segs[1]) || segs[1];
      }
    } else if (segs.length >= 2) {
      const cand = /^\d{5,}$/.test(segs[1]) ? cleanSeriesTitle : stripEpisodeSuffix(segs[1]);
      seriesSlug = cand || `${segs[0]}/${segs[1]}`;
    } else if (segs.length === 1) {
      seriesSlug = stripEpisodeSuffix(segs[0]) || cleanSeriesTitle || segs[0];
    } else {
      seriesSlug = cleanSeriesTitle || 'root';
    }

    seriesSlug = seriesSlug.toLowerCase().replace(/\s+/g, '-').slice(0, 100) || 'series';
    const comicId = `${host}::${seriesSlug}`;
    const chapHash = 'ch' + fnv1aHex(chapterId);

    return {
      comicId,
      comicTitle: cleanSeriesTitle || seriesSlug,
      chapterId,
      chapHash,
      sessionKey: `${comicId}||${chapterId}`,
    };
  }

  function getActiveReadingContext() {
    if (!currentReadingCtx || location.href !== lastObservedHref) {
      currentReadingCtx = deriveReadingContext();
      lastObservedHref = location.href;
    }
    return currentReadingCtx;
  }

  function handleChapterOrComicNavigationIfNeeded() {
    if (location.href === lastObservedHref && currentReadingCtx) return;
    const prevKey = currentReadingCtx ? currentReadingCtx.sessionKey : '';
    const nextCtx = deriveReadingContext();
    lastObservedHref = location.href;
    currentReadingCtx = nextCtx;

    if (prevKey && prevKey !== nextCtx.sessionKey) {
      navigationGeneration++;
      firstVisiblePaintedInSession = false;
      batchCancelRequested = true;
      batchRunning = false;
      queue.length = 0;
      trackedElements.clear();
      showingOriginal = false;
      updateBatchPill();
      refreshSettingsFromNative().then(() => {
        updateUIState();
        if (liveScrollActive || settings.autoTranslateOnScroll) {
          setTimeout(() => {
            if (scanComicPanels(true).length >= 1) {
              startLiveScrollObserver();
            }
          }, 550);
        }
      });
    }
  }

  window.addEventListener('popstate', handleChapterOrComicNavigationIfNeeded);
  window.addEventListener('hashchange', handleChapterOrComicNavigationIfNeeded);
  setInterval(handleChapterOrComicNavigationIfNeeded, 900);

  // ======================== MULTI-KEY & IMAGE DISCOVERY HELPERS ========================

  function parseKeyList(raw) {
    if (!raw) return [];
    const cleaned = String(raw)
      .replace(/[\u200B-\u200D\uFEFF"']/g, '')
      .replace(/\bbearer\s+/gi, '');
    const tokens = cleaned.split(/[\r\n,; ]+/);
    const out = [];
    for (const t of tokens) {
      const k = t.trim();
      if (k.length >= 6 && !out.includes(k)) out.push(k);
    }
    return out;
  }

  function cleanKeyInput(raw) {
    return parseKeyList(raw).join('\n');
  }

  function hasActiveKey(s) {
    if (s.preferLocalPC && s.localPCBaseURL && s.localPCBaseURL.trim().length > 0) return true;
    const prov = s.aiProvider || 'sybil';
    if (prov === 'sybil') return parseKeyList(s.sybilApiKey).length > 0;
    if (prov === 'teamsoclo') return parseKeyList(s.teamSocloApiKey).length > 0;
    if (prov === 'openrouter') return parseKeyList(s.openRouterApiKey).length > 0;
    if (prov === 'grok') return parseKeyList(s.grokApiKey).length > 0;
    if (prov === 'custom') {
      if (parseKeyList(s.customApiKey).length > 0) return true;
      const cb = s.customApiBaseURL || '';
      return /192\.168\.|10\.|172\.|localhost|127\.0\.0\.1|\.local/i.test(cb);
    }
    return parseKeyList(s.geminiApiKey).length > 0;
  }

  function isAIModeActive() {
    return settings.engineMode !== 2 && hasActiveKey(settings);
  }

  function resolveImageUrl(img, forceUnlazy) {
    const st = panelState.get(img);
    if (st && st.origUrl) {
      const rawAttrSrc = img.getAttribute('src') || '';
      if (
        rawAttrSrc === st.translatedDataUrl ||
        rawAttrSrc === st.origSrcAttr ||
        rawAttrSrc === st.origUrl ||
        img.currentSrc === st.origUrl
      ) {
        return st.origUrl;
      }
      panelState.delete(img);
      trackedElements.delete(img);
    }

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
    const ctx = getActiveReadingContext();
    const found = [];
    const nodes = document.querySelectorAll('img, canvas');
    for (const el of nodes) {
      if (forceUnlazy && el.tagName === 'IMG') {
        resolveImageUrl(el, true);
      }
      if (isLikelyComicPanel(el, forceUnlazy)) {
        const pageIndex = found.length;
        let st = panelState.get(el);
        if (!st) {
          st = { status: 'idle' };
          panelState.set(el, st);
        } else if (st.sessionKey && st.sessionKey !== ctx.sessionKey) {
          st = { status: 'idle' };
          panelState.set(el, st);
        }
        st.sessionKey = ctx.sessionKey;
        st.pageIndex = pageIndex;
        st.pageId = `${ctx.chapHash}_p${pageIndex}`;
        found.push(el);
      }
    }
    return found;
  }

  function ensurePanelIndexed(el) {
    const ctx = getActiveReadingContext();
    let st = panelState.get(el);
    if (!st || st.sessionKey !== ctx.sessionKey || typeof st.pageIndex !== 'number') {
      scanComicPanels(false);
      st = panelState.get(el);
      if (!st) {
        st = {
          status: 'idle',
          sessionKey: ctx.sessionKey,
          pageIndex: 0,
          pageId: `${ctx.chapHash}_p0`,
        };
        panelState.set(el, st);
      }
    }
    return st;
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
    firstVisiblePaintedInSession = true;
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
    firstVisiblePaintedInSession = false;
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

  // ======================== TURBO MULTI-PAGE CHUNK QUEUE ========================

  function enqueuePanel(el, opts = {}) {
    if (!el || !el.isConnected) return false;
    handleChapterOrComicNavigationIfNeeded();
    const ctx = getActiveReadingContext();
    const st = ensurePanelIndexed(el);

    if (!opts.forceRefresh && (st.status === 'queued' || st.status === 'working' || st.status === 'done' || st.status === 'notext')) {
      return false;
    }
    st.status = 'queued';
    const item = {
      el,
      forceRefresh: !!opts.forceRefresh,
      isBatch: !!opts.isBatch,
      priority: !!opts.priority,
      navGen: navigationGeneration,
      comicId: ctx.comicId,
      comicTitle: ctx.comicTitle,
      chapterId: ctx.chapterId,
      pageIndex: st.pageIndex,
      pageId: st.pageId,
    };

    queue.push(item);
    queue.sort((a, b) => {
      if (a.priority !== b.priority) return a.priority ? -1 : 1;
      return a.pageIndex - b.pageIndex;
    });

    if (!opts.deferPump) {
      pumpQueue();
    }
    updateUIState();
    return true;
  }

  async function extractPanelSourcePayload(el, st) {
    let imageUrl = '';
    let imageBase64 = '';
    if (el.tagName === 'CANVAS') {
      const origData = st.origCanvasData || el.toDataURL('image/jpeg', 0.90);
      st.origCanvasData = origData;
      imageBase64 = origData;
    } else {
      imageUrl = resolveImageUrl(el, true);
      if (!imageUrl) return null;
      if (imageUrl.startsWith('blob:')) {
        imageBase64 = await blobUrlToBase64(imageUrl);
      } else if (imageUrl.startsWith('data:image/')) {
        imageBase64 = imageUrl;
        imageUrl = '';
      }
    }
    return { imageUrl, imageBase64 };
  }

  async function processChunkItems(chunk) {
    if (!chunk || chunk.length === 0) return;
    const lead = chunk[0];
    const { navGen, comicId, comicTitle, chapterId } = lead;

    const validEntries = [];
    for (const item of chunk) {
      const st = panelState.get(item.el) || {};
      if (!item.el.isConnected || item.navGen !== navigationGeneration || (item.isBatch && batchCancelRequested)) {
        st.status = 'idle';
        continue;
      }
      st.status = 'working';
      setElementSpinner(item.el, true);
      try {
        const src = await extractPanelSourcePayload(item.el, st);
        if (!src) {
          st.status = 'idle';
          setElementSpinner(item.el, false);
          if (item.isBatch && batchRunning && navGen === navigationGeneration) {
            batchDone++;
            updateBatchPill();
          }
          continue;
        }
        validEntries.push({
          item,
          st,
          imageUrl: src.imageUrl,
          imageBase64: src.imageBase64,
        });
      } catch (_) {
        st.status = 'error';
        setElementSpinner(item.el, false);
        if (item.isBatch && batchRunning && navGen === navigationGeneration) {
          batchDone++;
          updateBatchPill();
        }
      }
    }

    if (validEntries.length === 0) {
      updateUIState();
      return;
    }

    try {
      const batchPayloadItems = validEntries.map((ve) => ({
        pageIndex: ve.item.pageIndex,
        pageId: ve.item.pageId,
        imageUrl: ve.imageUrl,
        imageBase64: ve.imageBase64,
      }));

      const res = await callNative({
        action: 'translateImageBatch',
        comicId,
        comicTitle,
        chapterId,
        pageUrl: location.href,
        userAgent: navigator.userAgent,
        forceRefresh: validEntries.some((ve) => ve.item.forceRefresh),
        items: batchPayloadItems,
      });

      const resultsArr = res && Array.isArray(res.results) ? res.results : [];
      const resultByPageId = new Map();
      for (const r of resultsArr) {
        if (r && r.pageId) resultByPageId.set(r.pageId, r);
      }

      let firstErr = (res && !res.ok && res.error) ? res.error : '';

      for (const ve of validEntries) {
        const { item, st, imageUrl } = ve;
        setElementSpinner(item.el, false);

        if (navGen !== navigationGeneration || !item.el.isConnected) {
          st.status = 'idle';
          continue;
        }
        if (item.el.tagName === 'IMG' && imageUrl) {
          const curResolved = resolveImageUrl(item.el, false);
          if (curResolved && curResolved !== imageUrl) {
            st.status = 'idle';
            continue;
          }
        }

        const pageRes = resultByPageId.get(item.pageId);
        if (pageRes && pageRes.ok) {
          if (pageRes.dataUrl) {
            applyTranslatedImageToElement(item.el, pageRes.dataUrl, imageUrl);
          } else if (pageRes.noText) {
            st.status = 'notext';
          }
        } else {
          st.status = 'error';
          if (!firstErr && pageRes && pageRes.error) firstErr = pageRes.error;
        }
      }

      if (firstErr) {
        const now = Date.now();
        if (now - lastErrorToastAt > 6500) {
          lastErrorToastAt = now;
          showToast('⚠️ ' + firstErr, 4000);
        }
      }
    } catch (_) {
      for (const ve of validEntries) {
        setElementSpinner(ve.item.el, false);
        ve.st.status = 'error';
      }
    } finally {
      for (const ve of validEntries) {
        if (ve.item.isBatch && batchRunning && navGen === navigationGeneration) {
          batchDone++;
        }
      }
      if (batchRunning) updateBatchPill();
      updateUIState();
    }
  }

  function pumpQueue() {
    // High-throughput parallel chunk workers:
    // - Cloud AI Batch Pre-translate: 4 concurrent batch workers x 4 pages/chunk = 16 pages downloading/OCR/translating simultaneously!
    // - Local PC GPU Batch: 2 concurrent workers (overlaps iPad OCR with PC GPU inference without VRAM contention)
    // - Live Scroll: 2 concurrent workers (instant 1-page first paint, then 3-page lookahead chunks)
    let maxWorkers = 3;
    if (isAIModeActive()) {
      if (settings.preferLocalPC) {
        maxWorkers = 2;
      } else {
        maxWorkers = batchRunning ? 4 : 2;
      }
    }
    while (activeWorkers < maxWorkers && queue.length > 0) {
      let maxChunkSize = 1;
      if (settings.engineMode !== 1) {
        if (batchRunning) {
          maxChunkSize = 4;
        } else if (!firstVisiblePaintedInSession) {
          maxChunkSize = 1;
        } else {
          maxChunkSize = 3;
        }
      }

      const lead = queue.shift();
      const chunk = [lead];
      while (
        chunk.length < maxChunkSize &&
        queue.length > 0 &&
        queue[0].chapterId === lead.chapterId &&
        queue[0].comicId === lead.comicId &&
        queue[0].navGen === lead.navGen
      ) {
        chunk.push(queue.shift());
      }

      activeWorkers++;
      processChunkItems(chunk).finally(() => {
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
    handleChapterOrComicNavigationIfNeeded();
    liveScrollActive = true;
    if (!io) {
      io = new IntersectionObserver(
        (entries) => {
          if (!liveScrollActive || batchRunning) return;
          const visibleTargets = [];
          for (const entry of entries) {
            if (entry.isIntersecting && isLikelyComicPanel(entry.target, true)) {
              visibleTargets.push(entry.target);
            }
          }
          if (visibleTargets.length > 0) {
            scanComicPanels(false);
            for (const target of visibleTargets) {
              enqueuePanel(target, { priority: false, deferPump: true });
            }
            pumpQueue();
          }
        },
        { root: null, rootMargin: '800px 0px 2400px 0px', threshold: 0.01 }
      );
    }

    const panels = scanComicPanels(false);
    for (const p of panels) io.observe(p);

    if (!batchRunning) {
      const vh = window.innerHeight || 1024;
      for (const p of panels) {
        const r = p.getBoundingClientRect();
        if (r.bottom >= -200 && r.top <= vh + 1100) {
          enqueuePanel(p, { priority: true, deferPump: true });
        }
      }
      pumpQueue();
    }

    if (!mo) {
      mo = new MutationObserver((mutations) => {
        if (!liveScrollActive || !io) return;
        let addedAny = false;
        for (const m of mutations) {
          for (const node of m.addedNodes) {
            if (node.nodeType !== 1) continue;
            if (node.tagName === 'IMG' || node.tagName === 'CANVAS') {
              io.observe(node);
              addedAny = true;
            } else if (node.querySelectorAll) {
              const sub = node.querySelectorAll('img, canvas');
              if (sub.length > 0) addedAny = true;
              for (const s of sub) io.observe(s);
            }
          }
        }
        if (addedAny) scanComicPanels(false);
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
    handleChapterOrComicNavigationIfNeeded();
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
      if (enqueuePanel(p, { isBatch: true, deferPump: true })) {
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
    pumpQueue();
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
      scanComicPanels(false);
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
      width: 286px;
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
      padding: 10.5px 12px;
      border-radius: 12px;
      font-size: 13.6px;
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
      background: rgba(0,0,0,0.62);
      backdrop-filter: blur(4px);
      -webkit-backdrop-filter: blur(4px);
      display: none;
      align-items: center;
      justify-content: center;
      pointer-events: auto;
      padding: 14px;
    }
    .modal-backdrop.open { display: flex; }
    .modal {
      width: 100%;
      max-width: 485px;
      max-height: 90vh;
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
    .field { margin-bottom: 11px; }
    .field label { display: block; font-size: 12.2px; color: #D1D5DB; font-weight: 600; margin-bottom: 5px; }
    .field select, .field input[type="text"], .field input[type="password"], .field textarea {
      width: 100%;
      padding: 9px 11px;
      border-radius: 11px;
      border: 1px solid rgba(255,255,255,0.16);
      background: #23252D;
      color: #fff;
      font-size: 13.4px;
      outline: none;
      font-family: inherit;
    }
    .field textarea {
      resize: vertical;
      min-height: 54px;
      line-height: 1.4;
    }
    .key-masked {
      -webkit-text-security: disc;
    }
    .provider-box {
      padding: 12px;
      border-radius: 14px;
      background: rgba(255,255,255,0.04);
      border: 1px solid rgba(255,255,255,0.1);
      margin-bottom: 12px;
    }
    .pc-box {
      padding: 12px;
      border-radius: 14px;
      background: rgba(59, 130, 246, 0.09);
      border: 1px solid rgba(96, 165, 250, 0.35);
      margin-bottom: 12px;
    }
    .story-box {
      padding: 12px;
      border-radius: 14px;
      background: rgba(249, 115, 22, 0.08);
      border: 1px solid rgba(251, 146, 60, 0.34);
      margin-bottom: 12px;
    }
    .learned-box {
      font-size: 11.3px;
      color: #A7F3D0;
      background: rgba(16, 185, 129, 0.10);
      border: 1px solid rgba(52, 211, 153, 0.25);
      border-radius: 9px;
      padding: 7px 9px;
      margin-top: 5px;
      line-height: 1.4;
      max-height: 78px;
      overflow-y: auto;
      display: none;
    }
    .learned-box.show { display: block; }
    .row { display: flex; gap: 8px; align-items: center; }
    .btn-sm {
      padding: 8px 11px;
      border-radius: 10px;
      border: none;
      background: #374151;
      color: #fff;
      font-size: 12.2px;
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
    .hint { font-size: 11.3px; color: #9CA3AF; margin-top: 4px; line-height: 1.38; }
    .switch-row { display: flex; justify-content: space-between; align-items: center; padding: 6px 0; gap: 10px; }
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
      <span id="lblBatchTitle">📥 Dịch sẵn cả chap (Turbo x5)</span>
      <span class="m-sub" id="lblBatchSub">Siêu tốc</span>
    </button>
    <button class="m-btn" id="btnWakePCQuick" style="display:none;background:rgba(59,130,246,0.22);border:1px solid rgba(96,165,250,0.4);">
      <span>💻 Đánh thức PC từ Sleep</span>
      <span class="m-sub" style="color:#93C5FD;">Wake-on-LAN</span>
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
      <span>⚙️ Hồ sơ 18+ / AI / Local PC</span>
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
        <span>⚙️ Cài đặt Turbo v__SMT_VERSION__</span>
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

      <!-- PINNED STORY CONTEXT BOX -->
      <div class="story-box">
        <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px;gap:6px;">
          <span style="font-size:13.2px;font-weight:700;color:#FDBA74;">📚 Hồ sơ Bộ truyện (Ghim cố định văn phong)</span>
          <button class="btn-sm" id="btnResetStoryCtx" style="padding:5px 9px;font-size:11px;background:#7C2D12;">🔄 Reset hồ sơ</button>
        </div>
        <div class="hint" id="lblComicScope" style="margin-bottom:9px;color:#FED7AA;">Bộ truyện: Đang nhận diện...</div>

        <div class="field">
          <label>Thể loại cố định (Genre)</label>
          <select id="selStoryGenre">
            <option value="auto">🤖 Tự nhận diện & Khóa cố định từ trang đầu</option>
            <option value="mature_18">🔞 Truyện 18+ Không Giới Hạn (Dịch trọn cảm xúc, không né chữ)</option>
            <option value="action_system">⚔️ Hành động / Thăng cấp / Hầm ngục / Hệ thống</option>
            <option value="murim_cultivation">🏯 Kiếm hiệp / Murim / Tu tiên / Cổ trang</option>
            <option value="school_slice">🎒 Học đường / Đời thường / Hài hước</option>
            <option value="romance_drama">💕 Ngôn tình / Lãng mạn / Drama hiện đại</option>
            <option value="fantasy_isekai">👑 Fantasy / Dị giới / Quý tộc Hoàng gia</option>
            <option value="thriller_noir">🕵️ Kinh dị / Trinh thám / Tâm lý / Giang hồ</option>
          </select>
        </div>

        <div class="field">
          <label>Văn phong & Độ suồng sã (Tone)</label>
          <select id="selStoryTone">
            <option value="auto">🤖 Tự khớp theo thể loại & Khóa cố định</option>
            <option value="bold_intimate">💋 Táo bạo, gợi cảm chuẩn 18+ không kiểm duyệt</option>
            <option value="natural_comic">💬 Tự nhiên, gãy gọn chuẩn nhóm dịch truyện</option>
            <option value="casual_street">🔥 Đời thường, cá tính / suồng sã (Tao-Mày, Ông-Tôi)</option>
            <option value="archaic_wuxia">📜 Cổ phong / Kiếm hiệp (Ta-Ngươi, Huynh-Đệ, Tại hạ)</option>
            <option value="polite_emotional">🌸 Nhẹ nhàng, lịch sự, giàu cảm xúc</option>
          </select>
        </div>

        <div class="field">
          <label>Bảng xưng hô cố định (Pronouns — mỗi cặp 1 dòng)</label>
          <textarea id="txtStoryPronouns" placeholder="Ví dụ:&#10;Nam chính -> Nữ chính: Anh - Em&#10;Hai bạn thân: Tao - Mày"></textarea>
          <div class="learned-box" id="boxLearnedPronouns"></div>
        </div>

        <div class="field" style="margin-bottom:4px;">
          <label>Từ điển tên riêng & thuật ngữ (Glossary — mỗi từ 1 dòng)</label>
          <textarea id="txtStoryGlossary" placeholder="Ví dụ:&#10;성진우 = Sung Jin-Woo"></textarea>
          <div class="learned-box" id="boxLearnedGlossary"></div>
        </div>

        <div class="switch-row" style="padding-bottom:0;">
          <span style="font-size:12.3px;font-weight:600;color:#FDE68A;">Tự khóa tên riêng & xưng hô mới (tiết kiệm token)</span>
          <input type="checkbox" id="chkAutoLearnCtx" checked style="width:18px;height:18px;" />
        </div>
      </div>

      <!-- HYBRID OPTION 3 + OPTION 2: AUTO LOCAL PC WI-FI + WAKE-ON-LAN -->
      <div class="pc-box">
        <div class="switch-row" style="padding-top:0;">
          <span style="font-size:13px;font-weight:700;color:#93C5FD;">💻 Tự ưu tiên Local PC Wi-Fi (RTX 3060 Ti) khi PC bật</span>
          <input type="checkbox" id="chkPreferLocalPC" style="width:20px;height:20px;" />
        </div>
        <div class="hint" style="margin-top:0;margin-bottom:8px;color:#BFDBFE;">
          Khi bật: Nếu PC đang thức, iPad tự dùng AI 18+ miễn phí trên PC; khi PC tắt/Sleep, Tweak tự nhảy sang Cloud AI ở dưới chỉ sau 1 giây!
        </div>
        <div id="wrapLocalPCFields" style="display:none;">
          <div class="field">
            <label>Địa chỉ IP máy tính Windows (Ollama :11434/v1 hoặc LM Studio :1234/v1)</label>
            <div class="row">
              <input type="text" id="inpLocalPCUrl" placeholder="http://192.168.1.100:11434/v1" autocomplete="off" />
              <button class="btn-sm" id="btnTestLocalPC" style="background:#2563EB;">🔍 Test PC</button>
            </div>
          </div>
          <div class="field">
            <label>Model trên PC (để "auto" sẽ tự nhận model đang mở)</label>
            <input type="text" id="inpLocalPCModel" placeholder="auto" autocomplete="off" />
          </div>
          <div class="field" style="margin-bottom:2px;">
            <label>Địa chỉ MAC cổng mạng LAN của PC (để đánh thức PC từ Sleep)</label>
            <div class="row">
              <input type="text" id="inpLocalPCMac" placeholder="AA:BB:CC:DD:EE:FF" autocomplete="off" />
              <button class="btn-sm" id="btnWakePCModal" style="background:#1D4ED8;">⚡ Đánh thức PC</button>
            </div>
            <div class="hint" id="lblLocalPCStatus">Xem MAC trên PC bằng lệnh: ipconfig /all (Physical Address).</div>
          </div>
        </div>
      </div>

      <div class="field">
        <label>Chế độ Nhận diện (OCR) & Dịch</label>
        <select id="selEngine">
          <option value="0">⚡ Hybrid Turbo: Chip Apple OCR + AI (Gộp 5 ảnh/lần gọi - Nhanh x5)</option>
          <option value="1">👁️ AI Vision 100% (Grok / Gemini Vision - Chuyên chữ dọc Manga)</option>
          <option value="2">🆓 Miễn phí 100% (Chip Apple OCR + Google Dịch 3 server)</option>
        </select>
      </div>

      <div class="field">
        <label>Nhà cung cấp Cloud AI (Cách 2 — Chạy mọi lúc kể cả khi tắt PC)</label>
        <select id="selProvider">
          <option value="sybil">🟣 Sybil.com (FREE 100% — DeepSeek V4.1 Flash Abliterated 18+)</option>
          <option value="gemini">✨ Google Gemini AI (FREE 0đ — Xoay vòng nhiều key AIza...)</option>
          <option value="openrouter">🌐 OpenRouter (FREE 0đ & Model 18+ Không Kiểm Duyệt — sk-or-...)</option>
          <option value="teamsoclo">🔥 Grok API - TeamSocLo (gpt.teamsoclo.site/v1 — Key sk-...)</option>
          <option value="grok">🚀 Grok Chính Hãng xAI (api.x.ai/v1 — Key xai-...)</option>
          <option value="custom">🔌 Custom OpenAI-Compatible API khác</option>
        </select>
      </div>

      <div class="provider-box">
        <div class="field" id="wrapBaseUrl">
          <label id="lblBaseUrlTitle">Base URL</label>
          <input type="text" id="inpBaseUrl" placeholder="https://gpt.teamsoclo.site/v1" autocomplete="off" />
        </div>

        <div class="field">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:5px;">
            <label id="lblApiKeyTitle" style="margin-bottom:0;">API Key (Dán 1 hoặc nhiều key mỗi dòng để tự xoay vòng)</label>
            <div class="row" style="gap:5px;">
              <button class="btn-sm" id="btnToggleKey" style="padding:5px 9px;font-size:11.5px;">Hiện</button>
              <button class="btn-sm" id="btnTestKey" style="padding:5px 10px;font-size:11.5px;background:#EA580C;">Test</button>
            </div>
          </div>
          <textarea id="inpApiKey" class="key-masked" rows="2" placeholder="Dán 1 hoặc nhiều key (mỗi dòng 1 key)..." autocomplete="off"></textarea>
          <div class="hint" id="keyTestStatus">Có thể lưu sẵn cả key Gemini + key OpenRouter để Tweak tự vượt chặn 18+!</div>
        </div>

        <div class="field" style="margin-bottom:2px;">
          <label id="lblModelTitle">Model AI</label>
          <div class="row" style="margin-bottom:6px;">
            <select id="selModelPreset"></select>
            <button class="btn-sm" id="btnFetchModels">🔄 Tải Model</button>
          </div>
          <input type="text" id="inpModel" placeholder="gemini-2.5-flash" />
        </div>
      </div>

      <div class="field">
        <label>Ngôn ngữ truyện gốc</label>
        <select id="selLang">
          <option value="auto">🌐 Tự động (Hàn / Nhật RTL / Trung / Anh)</option>
          <option value="ko">🇰🇷 Tiếng Hàn (Manhwa / Webtoon)</option>
          <option value="ja">🇯🇵 Tiếng Nhật (Manga — Đọc Phải sang Trái)</option>
          <option value="zh">🇨🇳 Tiếng Trung (Manhua)</option>
          <option value="en">🇺🇸 Tiếng Anh (Comic)</option>
        </select>
      </div>

      <div class="field">
        <label>Cỡ chữ Tiếng Việt: <span id="lblFontScale">100%</span></label>
        <input type="range" id="rngFontScale" min="0.80" max="1.35" step="0.05" value="1.0" style="width:100%" />
      </div>

      <div class="switch-row">
        <span style="font-size:13.2px;font-weight:600;">CHỮ IN HOA TRUYỆN TRANH</span>
        <input type="checkbox" id="chkUppercase" checked style="width:20px;height:20px;" />
      </div>

      <div class="switch-row">
        <span style="font-size:13.2px;font-weight:600;">Bỏ qua chữ SFX nhỏ nằm ngoài bóng thoại</span>
        <input type="checkbox" id="chkSkipSFX" style="width:20px;height:20px;" />
      </div>

      <div class="switch-row">
        <span style="font-size:13.2px;font-weight:600;">Tự bật "Vừa lướt vừa dịch" khi qua chap mới</span>
        <input type="checkbox" id="chkAutoScroll" style="width:20px;height:20px;" />
      </div>

      <div class="field" style="margin-top:8px;">
        <div class="row" style="justify-content:space-between;">
          <span class="hint" id="lblCacheInfo">Cache ảnh đã dịch: 0 ảnh</span>
          <button class="btn-sm" id="btnClearCache">🗑️ Xóa Cache</button>
        </div>
      </div>

      <button class="btn-primary" id="btnSaveSettings">Lưu cài đặt & Hồ sơ truyện</button>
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
    sybil: [
      { id: 'mrfakename/DeepSeek-V4.1-Flash-1017-abliterated', label: '🔥 DeepSeek V4.1 Flash 1017 Abliterated (FREE 18+ Không Kiểm Duyệt)' },
      { id: 'mrfakename/GLM-5.3-Flash-abliterated', label: '🔞 GLM-5.3 Flash Abliterated (FREE 18+ Không Kiểm Duyệt)' },
      { id: 'DavidAU/Qwen3.6-27B-Fable-Fusion-711-Uncensored-Heretic-NM-DAU-MTP', label: '💋 Qwen 3.6 27B Fable Uncensored Heretic (Văn phong truyện 18+)' },
      { id: 'huihui-ai/Huihui-Ornith-1.5-35B-A3B-abliterated', label: '⚡ Ornith 1.5 35B Abliterated (FREE Không kiểm duyệt)' },
      { id: 'dphn/Dolphin-Mistral-24B-Venice-Edition', label: '🐬 Venice Dolphin Mistral 24B (FREE Uncensored)' },
      { id: 'deepseek-ai/DeepSeek-V4.1-Flash-1214', label: '🚀 DeepSeek V4.1 Flash 1214 (FREE Bản mới siêu nhanh)' },
      { id: 'nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-BF16', label: '👁️ Nemotron 3.5 Super VL 120B (FREE Hỗ trợ AI Vision)' },
    ],
    gemini: [
      { id: 'gemini-2.5-flash', label: 'gemini-2.5-flash (Khuyên dùng - Nhanh & chuẩn)' },
      { id: 'gemini-2.5-flash-lite', label: 'gemini-2.5-flash-lite (Siêu tốc, quota cao)' },
      { id: 'gemini-2.0-flash', label: 'gemini-2.0-flash' },
    ],
    openrouter: [
      { id: 'deepseek/deepseek-chat-v3-0324:free', label: 'DeepSeek V3 0324 (:free 0đ — Dịch 18+ cực mượt)' },
      { id: 'cognitivecomputations/dolphin-mistral-24b-venice-edition:free', label: 'Venice Dolphin 24B (:free 0đ — 100% Uncensored 18+)' },
      { id: 'nousresearch/hermes-3-llama-3.1-405b:free', label: 'Nous Hermes 3 405B (:free 0đ — Không kiểm duyệt)' },
      { id: 'deepseek/deepseek-chat', label: 'DeepSeek V3 (Trả theo chữ siêu rẻ, không nghẽn)' },
      { id: 'qwen/qwen-2.5-72b-instruct', label: 'Qwen 2.5 72B Instruct (Hàn/Nhật/Trung cực chuẩn)' },
    ],
    teamsoclo: [
      { id: 'grok-4.7', label: 'grok-4.7 (Flagship + Vision 18+)' },
      { id: 'grok-4.6', label: 'grok-4.6 (Nhanh & ổn định + Vision)' },
      { id: 'grok-4.5', label: 'grok-4.5 (Tiết kiệm quota)' },
    ],
    grok: [
      { id: 'grok-4.20-non-reasoning', label: 'grok-4.20-non-reasoning (xAI siêu tốc)' },
      { id: 'grok-4.3', label: 'grok-4.3 (Nhanh, 1M context)' },
      { id: 'grok-4.7', label: 'grok-4.7 (Flagship + Vision)' },
      { id: 'grok-4.6', label: 'grok-4.6 (Flagship + Vision)' },
    ],
    custom: [
      { id: 'grok-4.7', label: 'grok-4.7' },
      { id: 'gpt-4o-mini', label: 'gpt-4o-mini' },
      { id: 'deepseek-chat', label: 'deepseek-chat' },
    ],
  };

  let draftKeys = { sybil: '', teamsoclo: '', openrouter: '', grok: '', gemini: '', custom: '' };
  let draftModels = {
    sybil: 'mrfakename/DeepSeek-V4.1-Flash-1017-abliterated',
    teamsoclo: 'grok-4.7',
    openrouter: 'deepseek/deepseek-chat-v3-0324:free',
    grok: 'grok-4.20-non-reasoning',
    gemini: 'gemini-2.5-flash',
    custom: 'gpt-4o-mini',
  };
  let draftBases = {
    teamsoclo: 'https://gpt.teamsoclo.site/v1',
    custom: '',
  };
  let activeModalProvider = 'teamsoclo';
  let keysRevealed = false;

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

  function updateKeyCountHint(prov) {
    const count = parseKeyList(draftKeys[prov] || '').length;
    const suffix = count > 1 ? ` (Đang nạp ${count} keys xoay vòng)` : (count === 1 ? ' (1 key)' : '');
    if (prov === 'sybil') {
      $('lblApiKeyTitle').textContent = 'Sybil.com API Key (syb_...)' + suffix;
    } else if (prov === 'teamsoclo') {
      $('lblApiKeyTitle').textContent = 'TeamSocLo Grok Key (sk-...)' + suffix;
    } else if (prov === 'openrouter') {
      $('lblApiKeyTitle').textContent = 'OpenRouter Key (sk-or-v1-...)' + suffix;
    } else if (prov === 'grok') {
      $('lblApiKeyTitle').textContent = 'xAI Grok Key (xai-...)' + suffix;
    } else if (prov === 'gemini') {
      $('lblApiKeyTitle').textContent = 'Google Gemini Key (AIza...)' + suffix;
    } else {
      $('lblApiKeyTitle').textContent = 'Custom Bearer API Key' + suffix;
    }
  }

  function syncProviderSubform(newProv) {
    activeModalProvider = newProv;
    const showBase = newProv === 'teamsoclo' || newProv === 'custom';
    $('wrapBaseUrl').style.display = showBase ? 'block' : 'none';

    if (newProv === 'sybil') {
      $('inpApiKey').placeholder = 'syb_... (vào sybil.com -> Đăng nhập -> mục API keys -> Create key)';
      $('lblModelTitle').textContent = 'Model Sybil (FREE 100% đến 1/1 — Có sẵn DeepSeek V4.1 Abliterated 18+)';
      $('keyTestStatus').textContent = 'Đăng nhập sybil.com -> vào mục API keys tạo key syb_... dán vào đây rồi bấm Test!';
    } else if (newProv === 'teamsoclo') {
      $('lblBaseUrlTitle').textContent = 'Base URL (Mặc định TeamSocLo)';
      $('inpBaseUrl').value = draftBases.teamsoclo || 'https://gpt.teamsoclo.site/v1';
      $('inpApiKey').placeholder = 'sk-... (có thể dán nhiều key mỗi dòng 1 key)';
      $('lblModelTitle').textContent = 'Model Grok (grok-4.7 / grok-4.6 / grok-4.5)';
      $('keyTestStatus').textContent = 'Gộp 5 ảnh/request giúp tiết kiệm 75% quota Grok của bạn!';
    } else if (newProv === 'openrouter') {
      $('inpApiKey').placeholder = 'sk-or-v1-... (lấy miễn phí tại openrouter.ai/keys, dán nhiều key mỗi dòng để x2-x3 lượt Free)';
      $('lblModelTitle').textContent = 'Model OpenRouter (:free 0đ & 18+ Không Kiểm Duyệt)';
      $('keyTestStatus').textContent = 'Khuyên dùng DeepSeek V3 :free hoặc Venice Dolphin 24B :free cho truyện 18+ không giới hạn!';
    } else if (newProv === 'grok') {
      $('inpApiKey').placeholder = 'xai-...';
      $('lblModelTitle').textContent = 'Model xAI';
      $('keyTestStatus').textContent = 'Dành cho key xai-... trên console.x.ai.';
    } else if (newProv === 'gemini') {
      $('inpApiKey').placeholder = 'AIzaSy... (dán 2-3 key AIza từ các Gmail khác nhau mỗi dòng 1 key để xoay vòng Free!)';
      $('lblModelTitle').textContent = 'Model Gemini';
      $('keyTestStatus').textContent = 'Mẹo: Lưu thêm 1 key OpenRouter (:free) bên mục OpenRouter để Tweak tự vượt chặn nếu gặp trang 18+ quá nặng!';
    } else {
      $('lblBaseUrlTitle').textContent = 'Custom Base URL (có /v1)';
      $('inpBaseUrl').value = draftBases.custom || '';
      $('inpApiKey').placeholder = 'sk-...';
      $('lblModelTitle').textContent = 'Model AI';
      $('keyTestStatus').textContent = 'Hỗ trợ mọi cổng OpenAI-compatible /v1/chat/completions.';
    }

    $('keyTestStatus').style.color = '#9CA3AF';
    $('inpApiKey').value = draftKeys[newProv] || '';
    updateKeyCountHint(newProv);
    const fallbackModel = (PRESET_MODELS[newProv] && PRESET_MODELS[newProv][0].id) || 'grok-4.7';
    const m = draftModels[newProv] || fallbackModel;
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
    txt.textContent = `⚡ Turbo đang dịch: ${batchDone}/${batchTotal} ảnh (Chạm để dừng)`;
  }

  pillEl.addEventListener('click', () => {
    if (batchRunning) startBatchPretranslate();
    else pillEl.classList.remove('show');
  });

  function positionMenuNearFab() {
    const r = fabEl.getBoundingClientRect();
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const menuW = 286;
    let left = r.right - menuW;
    if (left < 12) left = 12;
    if (left + menuW > vw - 12) left = vw - menuW - 12;

    menuEl.style.left = left + 'px';
    if (r.top > 390) {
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

    const activeAI = isAIModeActive();
    let modeLabel = 'FREE';
    if (activeAI) {
      const provMap = { sybil: 'SYBIL 18+', teamsoclo: 'GROK', openrouter: 'OR-18+', gemini: 'GEMINI', grok: 'XAI', custom: 'AI' };
      let p = provMap[settings.aiProvider] || 'AI';
      if (settings.preferLocalPC) p = 'PC+' + p;
      modeLabel = settings.engineMode === 1 ? `${p} VIS` : p;
    }
    $('engineTag').textContent = modeLabel;

    const showQuickWake = !!(settings.preferLocalPC && settings.localPCMacAddress && settings.localPCMacAddress.trim().length >= 12);
    $('btnWakePCQuick').style.display = showQuickWake ? 'flex' : 'none';

    $('btnLive').classList.toggle('active-green', liveScrollActive);
    $('lblLive').textContent = liveScrollActive ? 'ĐANG BẬT' : 'TẮT';

    $('btnBatch').classList.toggle('active-orange', batchRunning);
    $('lblBatchTitle').textContent = batchRunning ? '⏹️ Dừng dịch sẵn chap' : '📥 Dịch sẵn cả chap (Turbo x5)';
    $('lblBatchSub').textContent = batchRunning ? `${batchDone}/${batchTotal}` : 'Siêu tốc';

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
      showToast('⚡ Đang dịch tự động theo mạch truyện khi bạn lướt đọc!');
    }
    menuOpen = false;
    updateUIState();
  });

  $('btnBatch').addEventListener('click', () => {
    showingOriginal = false;
    startBatchPretranslate();
  });

  $('btnWakePCQuick').addEventListener('click', async () => {
    menuOpen = false;
    updateUIState();
    try {
      const res = await callNative({
        action: 'wakeLocalPC',
        macAddress: settings.localPCMacAddress || '',
        baseURL: settings.localPCBaseURL || '',
      });
      showToast((res && res.ok ? '⚡ ' : '⚠️ ') + ((res && res.message) || 'Đã gửi lệnh đánh thức PC!'), 3600);
    } catch (_) {
      showToast('⚠️ Lỗi gửi gói tin Wake-on-LAN.');
    }
  });

  $('btnRetranslateAll').addEventListener('click', async () => {
    menuOpen = false;
    handleChapterOrComicNavigationIfNeeded();
    const ctx = getActiveReadingContext();
    queue.length = 0;
    try {
      await callNative({
        action: 'clearChapterWindow',
        comicId: ctx.comicId,
        chapterId: ctx.chapterId,
        pageUrl: location.href,
      });
    } catch (_) {}

    resetAllPanelsToOriginalForRetranslate();
    const vh = window.innerHeight || 1024;
    const panels = scanComicPanels(false);
    let count = 0;
    for (const p of panels) {
      const r = p.getBoundingClientRect();
      if (r.bottom >= -400 && r.top <= vh + 1400) {
        if (enqueuePanel(p, { forceRefresh: true, priority: true, deferPump: true })) count++;
      }
    }
    pumpQueue();
    if (liveScrollActive) startLiveScrollObserver();
    showToast(`🔄 Đang dịch lại ${count || 'các'} trang theo lô Turbo!`);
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

  $('chkPreferLocalPC').addEventListener('change', (e) => {
    $('wrapLocalPCFields').style.display = e.target.checked ? 'block' : 'none';
    if (e.target.checked && $('selEngine').value === '2') {
      $('selEngine').value = '0';
    }
  });

  $('btnTestLocalPC').addEventListener('click', async () => {
    const lbl = $('lblLocalPCStatus');
    lbl.style.color = '#FBBF24';
    lbl.textContent = '⏳ Đang dò kết nối Wi-Fi tới PC của bạn (~1.2s)...';
    const draft = readSettingsForm();
    draft.preferLocalPC = true;
    try {
      const res = await callNative({ action: 'testLocalPC', settings: draft });
      if (res && res.online) {
        lbl.style.color = '#4ADE80';
        lbl.textContent = '✅ ' + res.message;
      } else {
        lbl.style.color = '#FDBA74';
        lbl.textContent = '💤 ' + ((res && res.message) || 'PC đang tắt/Sleep.');
      }
    } catch (_) {
      lbl.style.color = '#F87171';
      lbl.textContent = '❌ Không kết nối được cầu nối Tweak.';
    }
  });

  $('btnWakePCModal').addEventListener('click', async () => {
    const lbl = $('lblLocalPCStatus');
    const mac = $('inpLocalPCMac').value.trim();
    const base = $('inpLocalPCUrl').value.trim();
    try {
      const res = await callNative({ action: 'wakeLocalPC', macAddress: mac, baseURL: base });
      if (res && res.ok) {
        lbl.style.color = '#4ADE80';
        lbl.textContent = '⚡ ' + res.message;
      } else {
        lbl.style.color = '#F87171';
        lbl.textContent = '❌ ' + ((res && res.message) || 'Lỗi gửi Wake-on-LAN.');
      }
    } catch (_) {
      lbl.style.color = '#F87171';
      lbl.textContent = '❌ Lỗi gửi Wake-on-LAN.';
    }
  });

  $('btnResetStoryCtx').addEventListener('click', async () => {
    const ctx = getActiveReadingContext();
    try {
      const res = await callNative({
        action: 'resetStoryContext',
        comicId: ctx.comicId,
        chapterId: ctx.chapterId,
        pageUrl: location.href,
        learnedOnly: false,
      });
      if (res && res.storyContext) {
        storyContext = res.storyContext;
        windowPageCount = 0;
        populateStoryContextSubform();
      }
      showToast('🔄 Đã reset Hồ sơ & Cửa sổ ngữ cảnh của bộ truyện này!');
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
    updateKeyCountHint(activeModalProvider);

    const firstKey = parseKeyList(val)[0] || '';
    if ((firstKey.startsWith('syb_') || firstKey.startsWith('hub_')) && activeModalProvider !== 'sybil' && activeModalProvider !== 'custom') {
      draftKeys.sybil = val;
      $('selProvider').value = 'sybil';
      syncProviderSubform('sybil');
    } else if (firstKey.startsWith('sk-or-') && activeModalProvider !== 'openrouter' && activeModalProvider !== 'custom') {
      draftKeys.openrouter = val;
      $('selProvider').value = 'openrouter';
      syncProviderSubform('openrouter');
    } else if (firstKey.startsWith('sk-') && !firstKey.startsWith('sk-or-') && (activeModalProvider === 'grok' || activeModalProvider === 'gemini')) {
      draftKeys.teamsoclo = val;
      $('selProvider').value = 'teamsoclo';
      syncProviderSubform('teamsoclo');
    } else if (firstKey.startsWith('xai-') && activeModalProvider !== 'grok' && activeModalProvider !== 'custom') {
      draftKeys.grok = val;
      $('selProvider').value = 'grok';
      syncProviderSubform('grok');
    } else if (firstKey.startsWith('AIza') && activeModalProvider !== 'gemini') {
      draftKeys.gemini = val;
      $('selProvider').value = 'gemini';
      syncProviderSubform('gemini');
    }

    if (firstKey.length > 8 && $('selEngine').value === '2') {
      $('selEngine').value = '0';
    }
  });

  $('inpModel').addEventListener('input', (e) => {
    draftModels[activeModalProvider] = e.target.value.trim();
  });

  $('btnToggleKey').addEventListener('click', () => {
    keysRevealed = !keysRevealed;
    $('inpApiKey').classList.toggle('key-masked', !keysRevealed);
    $('btnToggleKey').textContent = keysRevealed ? 'Ẩn' : 'Hiện';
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
        statusEl.textContent = `✅ Đã tải ${res.models.length} model (${res.models.slice(0, 3).join(', ')})!`;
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
    const ctx = getActiveReadingContext();
    const updated = readSettingsForm();
    const storyDraft = readStoryContextForm(ctx);
    const res = await callNative({
      action: 'saveSettings',
      comicId: ctx.comicId,
      comicTitle: ctx.comicTitle,
      chapterId: ctx.chapterId,
      pageUrl: location.href,
      settings: updated,
      storyContext: storyDraft,
    });
    if (res && res.settings) {
      settings = res.settings;
    } else {
      settings = updated;
    }
    if (res && res.storyContext) {
      storyContext = res.storyContext;
    }
    settingsOpen = false;
    modalBackdrop.classList.remove('open');
    updateUIState();
    showToast('✅ Đã lưu cài đặt Turbo & Hồ sơ truyện!');
  });

  function populateStoryContextSubform() {
    const ctx = getActiveReadingContext();
    const lockedNote =
      storyContext.genre === 'auto' && storyContext.lockedDetectedGenre
        ? ` • Đã khóa: ${storyContext.lockedDetectedGenre}`
        : '';
    $('lblComicScope').textContent =
      `Mã truyện: ${storyContext.comicId || ctx.comicId}${lockedNote} • Cửa sổ chap: ${windowPageCount} trang`;

    $('selStoryGenre').value = storyContext.genre || 'auto';
    $('selStoryTone').value = storyContext.tone || 'auto';
    $('txtStoryPronouns').value = storyContext.userPronouns || '';
    $('txtStoryGlossary').value = storyContext.userGlossary || '';

    const lp = Array.isArray(storyContext.learnedPronouns) ? storyContext.learnedPronouns : [];
    const boxLP = $('boxLearnedPronouns');
    if (lp.length > 0) {
      boxLP.textContent = '🔒 Xưng hô AI đã tự ghim: ' + lp.join(' | ');
      boxLP.classList.add('show');
    } else {
      boxLP.textContent = '';
      boxLP.classList.remove('show');
    }

    const lg = Array.isArray(storyContext.learnedGlossary) ? storyContext.learnedGlossary : [];
    const boxLG = $('boxLearnedGlossary');
    if (lg.length > 0) {
      boxLG.textContent = '🔒 Tên riêng AI đã tự ghim: ' + lg.join(' | ');
      boxLG.classList.add('show');
    } else {
      boxLG.textContent = '';
      boxLG.classList.remove('show');
    }
  }

  function populateSettingsForm() {
    draftKeys = {
      sybil: settings.sybilApiKey || '',
      teamsoclo: settings.teamSocloApiKey || '',
      openrouter: settings.openRouterApiKey || '',
      grok: settings.grokApiKey || '',
      gemini: settings.geminiApiKey || '',
      custom: settings.customApiKey || '',
    };
    draftModels = {
      sybil: settings.sybilModel || 'mrfakename/DeepSeek-V4.1-Flash-1017-abliterated',
      teamsoclo: settings.teamSocloModel || 'grok-4.7',
      openrouter: settings.openRouterModel || 'deepseek/deepseek-chat-v3-0324:free',
      grok: settings.grokModel || 'grok-4.20-non-reasoning',
      gemini: settings.geminiModel || 'gemini-2.5-flash',
      custom: settings.customModel || 'gpt-4o-mini',
    };
    draftBases = {
      teamsoclo: settings.teamSocloBaseURL || 'https://gpt.teamsoclo.site/v1',
      custom: settings.customApiBaseURL || '',
    };
    const prov = settings.aiProvider || 'sybil';
    $('selEngine').value = String(settings.engineMode ?? 2);
    $('selProvider').value = prov;
    syncProviderSubform(prov);
    populateStoryContextSubform();

    $('chkPreferLocalPC').checked = !!settings.preferLocalPC;
    $('wrapLocalPCFields').style.display = settings.preferLocalPC ? 'block' : 'none';
    $('inpLocalPCUrl').value = settings.localPCBaseURL || 'http://192.168.1.100:11434/v1';
    $('inpLocalPCModel').value = settings.localPCModel || 'auto';
    $('inpLocalPCMac').value = settings.localPCMacAddress || '';

    $('selLang').value = settings.sourceLanguage || 'auto';
    const fs = settings.fontScale || 1.0;
    $('rngFontScale').value = String(fs);
    $('lblFontScale').textContent = Math.round(fs * 100) + '%';
    $('chkUppercase').checked = settings.uppercaseComicText !== false;
    $('chkSkipSFX').checked = !!settings.skipOutsideBubbleSFX;
    $('chkAutoScroll').checked = !!settings.autoTranslateOnScroll;
    $('chkAutoLearnCtx').checked = settings.autoLearnStoryContext !== false;
  }

  function readStoryContextForm(ctx) {
    return {
      comicTitle: ctx.comicTitle || '',
      genre: $('selStoryGenre').value || 'auto',
      tone: $('selStoryTone').value || 'auto',
      userPronouns: $('txtStoryPronouns').value.trim(),
      userGlossary: $('txtStoryGlossary').value.trim(),
    };
  }

  function readSettingsForm() {
    saveCurrentSubformDraft();

    let mode = parseInt($('selEngine').value, 10);
    const activeKey = draftKeys[activeModalProvider] || '';
    const preferPC = $('chkPreferLocalPC').checked;
    if ((activeKey.length > 0 || preferPC) && !hasActiveKey(settings) && mode === 2) {
      mode = 0;
    }

    return {
      engineMode: mode,
      aiProvider: activeModalProvider,
      sybilApiKey: draftKeys.sybil || '',
      sybilModel: draftModels.sybil || 'mrfakename/DeepSeek-V4.1-Flash-1017-abliterated',
      teamSocloBaseURL: draftBases.teamsoclo || 'https://gpt.teamsoclo.site/v1',
      teamSocloApiKey: draftKeys.teamsoclo || '',
      teamSocloModel: draftModels.teamsoclo || 'grok-4.7',
      openRouterApiKey: draftKeys.openrouter || '',
      openRouterModel: draftModels.openrouter || 'deepseek/deepseek-chat-v3-0324:free',
      grokApiKey: draftKeys.grok || '',
      grokModel: draftModels.grok || 'grok-4.20-non-reasoning',
      geminiApiKey: draftKeys.gemini || '',
      geminiModel: draftModels.gemini || 'gemini-2.5-flash',
      customApiBaseURL: draftBases.custom || '',
      customApiKey: draftKeys.custom || '',
      customModel: draftModels.custom || 'gpt-4o-mini',
      preferLocalPC: preferPC,
      localPCBaseURL: $('inpLocalPCUrl').value.trim() || 'http://192.168.1.100:11434/v1',
      localPCModel: $('inpLocalPCModel').value.trim() || 'auto',
      localPCMacAddress: $('inpLocalPCMac').value.trim(),
      sourceLanguage: $('selLang').value,
      fontScale: parseFloat($('rngFontScale').value) || 1.0,
      uppercaseComicText: $('chkUppercase').checked,
      skipOutsideBubbleSFX: $('chkSkipSFX').checked,
      autoTranslateOnScroll: $('chkAutoScroll').checked,
      autoLearnStoryContext: $('chkAutoLearnCtx').checked,
    };
  }

  async function refreshSettingsFromNative() {
    try {
      const ctx = getActiveReadingContext();
      const res = await callNative({
        action: 'getSettings',
        comicId: ctx.comicId,
        comicTitle: ctx.comicTitle,
        chapterId: ctx.chapterId,
        pageUrl: location.href,
      });
      if (res && res.settings) {
        settings = res.settings;
      }
      if (res && res.storyContext) {
        storyContext = res.storyContext;
      }
      if (res && typeof res.windowPageCount === 'number') {
        windowPageCount = res.windowPageCount;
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
