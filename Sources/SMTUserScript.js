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
    autoTranslateTitles: true,
    prefetchNextChapter: true,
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

  // HyperStream & 120Hz Blob ObjectURL state
  let streamSeqCounter = 0;
  let activeBatchStreamId = '';
  const activeStreamRegistry = new Map(); // streamId -> Map<pageId, { el, st, origUrl, isBatch, navGen }>
  const activeLiveStreamIds = new Set();
  const activeBlobUrls = new Set();
  const prefetchedChapterUrls = new Set();
  let nextChapPrefetchInFlight = false;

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
    // Strip trailing site brand after em-dash / en-dash (e.g. "제1화 · 자지러지게 닦아줍니다 — 뉴엑스툰")
    s = s.replace(/\s+[—–]\s*[^—–]{1,30}$/, '').trim();
    // Strip leading episode prefix (e.g. "제1화 · ", "10화 - ", "Ep.3 : ")
    s = s
      .replace(/^(?:제\s*)?\d+(?:\.\d+)?\s*(?:화|話|话|장|편|회)\s*[·•:\-|/]+\s*/i, '')
      .replace(/^(?:chap(?:ter)?|ch\.?|ep(?:isode)?)\s*\d+(?:\.\d+)?\s*[·•:\-|/]+\s*/i, '')
      .trim();
    // Strip trailing episode suffix
    s = s
      .replace(/[\s\-_:/·•]*(?:chap(?:ter)?|ch\.?|ep(?:isode)?|tập|화|제\s*\d+\s*화|第\s*\d+\s*[話话章回节])[\s\-_.]*\d*.*$/i, '')
      .replace(/[\s\-_]+\d+\s*(?:화|話|话|章|回)?\s*$/i, '')
      .trim();
    return s;
  }

  function detectPageLanguageHint(sampleText) {
    const htmlLang = ((document.documentElement && document.documentElement.lang) || '').toLowerCase();
    if (htmlLang.startsWith('ko')) return 'ko';
    if (htmlLang.startsWith('ja')) return 'ja';
    if (htmlLang.startsWith('zh')) return 'zh';

    const host = normalizeMirrorHost(location.hostname);
    if (/newxtoon|newtoki|manatoki|booktoki|toonkor|naver|kakao|toptoon|lezhin|bomtoon|ridibooks/.test(host)) {
      return 'ko';
    }
    if (/baozimh|colamanga|kuaikan|ac\.qq|manhuagui|dongman/.test(host)) {
      return 'zh';
    }
    if (/rawkuma|klmanga|lhscan|welovemanga|pixiv|comic-walker|shonenjump|tonarinoyj/.test(host)) {
      return 'ja';
    }

    const probe = String(sampleText || document.title || '');
    if (/[가-힣]/.test(probe)) return 'ko';
    if (/[ぁ-んァ-ン]/.test(probe)) return 'ja';
    if (/[一-龯]/.test(probe)) return 'zh';
    return 'auto';
  }

  function deriveReadingContextForLocation(locObj, docRef) {
    const host = normalizeMirrorHost(locObj.hostname);
    const pathname = locObj.pathname || '/';
    const params = new URLSearchParams(locObj.search || '');

    const chapQueryKeys = ['no', 'ep', 'episode', 'chapter', 'ch', 'cid', 'chapter_id', 'wr_id'];
    const keptChapParams = [];
    for (const k of chapQueryKeys) {
      if (params.has(k)) keptChapParams.push(`${k}=${params.get(k)}`);
    }
    const chapterId = `${host}::${pathname}${keptChapParams.length ? '?' + keptChapParams.join('&') : ''}`;

    let rawDocTitle = '';
    if (docRef) {
      const domSeriesH1 = docRef.querySelector('h1#comic-title');
      const ogTitle = docRef.querySelector('meta[property="og:title"]');
      if (domSeriesH1 && domSeriesH1.textContent && domSeriesH1.textContent.trim()) {
        rawDocTitle = (domSeriesH1.dataset && domSeriesH1.dataset.smtOrigText) || domSeriesH1.textContent.trim();
      } else if (ogTitle && ogTitle.content) {
        rawDocTitle = ogTitle.content;
      } else if (docRef.title) {
        rawDocTitle = docRef.title;
      }
    }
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
    } else if (segs.length >= 2 && /^(manga|comic|webtoon|truyen|truyen-tranh|series|read|title)s?$/i.test(segs[0])) {
      // Handle /comics/<seriesId>/chapters/<chapId> and /comics/<seriesId> consistently (e.g. newxtoon5.com)
      if (segs.length >= 3 && /^(chapters?|episodes?|ep|ch|view|viewer|read)$/i.test(segs[2])) {
        seriesSlug = /^\d+$/.test(segs[1]) ? `comic_${segs[1]}` : (stripEpisodeSuffix(segs[1]) || segs[1]);
      } else if (segs.length === 2 && /^\d+$/.test(segs[1])) {
        seriesSlug = `comic_${segs[1]}`;
      } else if (segs.length >= 3 && /^\d{5,}$/.test(segs[1]) && segs[2]) {
        seriesSlug = stripEpisodeSuffix(segs[2]) || cleanSeriesTitle || `comic_${segs[1]}`;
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
    const chapHash = fnv1aHex(chapterId).slice(0, 4);

    return {
      comicId,
      comicTitle: cleanSeriesTitle || seriesSlug,
      chapterId,
      chapHash,
      pageLangHint: detectPageLanguageHint(cleanSeriesTitle),
      sessionKey: `${comicId}||${chapterId}`,
    };
  }

  function deriveReadingContext() {
    return deriveReadingContextForLocation(location, document);
  }

  function recordAndResolvePrevChapterId(comicId, chapterId) {
    if (!comicId || !chapterId) return '';
    try {
      const curKey = 'smt_cur_chap_' + comicId;
      const prevKey = 'smt_prev_chap_' + comicId;
      const lastCur = sessionStorage.getItem(curKey) || '';
      if (lastCur && lastCur !== chapterId) {
        sessionStorage.setItem(prevKey, lastCur);
        sessionStorage.setItem(curKey, chapterId);
        return lastCur;
      }
      if (!lastCur) {
        sessionStorage.setItem(curKey, chapterId);
      }
      const savedPrev = sessionStorage.getItem(prevKey) || '';
      return savedPrev !== chapterId ? savedPrev : '';
    } catch (_) {
      return '';
    }
  }

  function getActiveReadingContext() {
    if (!currentReadingCtx || location.href !== lastObservedHref) {
      currentReadingCtx = deriveReadingContext();
      currentReadingCtx.prevChapterId = recordAndResolvePrevChapterId(
        currentReadingCtx.comicId,
        currentReadingCtx.chapterId
      );
      lastObservedHref = location.href;
    }
    return currentReadingCtx;
  }

  function handleChapterOrComicNavigationIfNeeded() {
    if (location.href === lastObservedHref && currentReadingCtx) return;
    const prevKey = currentReadingCtx ? currentReadingCtx.sessionKey : '';
    const nextCtx = deriveReadingContext();
    nextCtx.prevChapterId = recordAndResolvePrevChapterId(nextCtx.comicId, nextCtx.chapterId);
    lastObservedHref = location.href;
    currentReadingCtx = nextCtx;

    if (prevKey && prevKey !== nextCtx.sessionKey) {
      navigationGeneration++;
      firstVisiblePaintedInSession = false;
      batchCancelRequested = true;
      batchRunning = false;
      cancelAllActiveNativeStreams();
      revokeAllActiveBlobUrls();
      queue.length = 0;
      trackedElements.clear();
      showingOriginal = false;
      updateBatchPill();
      refreshSettingsFromNative().then(() => {
        updateUIState();
        if (settings.autoTranslateTitles !== false) {
          scheduleAutoTitleTranslation(180);
        }
        if (liveScrollActive || settings.autoTranslateOnScroll) {
          setTimeout(() => {
            if (scanComicPanels(true).length >= 2) {
              startLiveScrollObserver();
            }
          }, 260);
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
        (st.translatedBlobUrl && (rawAttrSrc === st.translatedBlobUrl || img.currentSrc === st.translatedBlobUrl)) ||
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

  const EXPLICIT_READER_PANEL_SELECTOR = [
    'img[data-reader-image]',
    'img.reader-page',
    '#toon_content_imgs img',
    '#bo_v_con img',
    '.view-padding img',
    '.reading-content img',
    '.chapter-content img',
    '.viewer-imgs img',
    '.wt_viewer img',
  ].join(', ');

  let lastKnownChapterPanelCount = 0;

  function isBrowseOnlyPageOnKnownHost() {
    const host = normalizeMirrorHost(location.hostname);
    const path = location.pathname || '/';
    // On newxtoon*.com, chapter reader URLs always contain /chapters/<id>; browse/home/series pages never contain reader panels!
    if (host.includes('newxtoon')) {
      return !/\/chapters\/\d+/i.test(path) && !document.querySelector('img[data-reader-image], img.reader-page');
    }
    return false;
  }

  function isExcludedCoverOrAdElement(el, url) {
    if (!el) return true;
    const clsAndId = ((el.className || '') + ' ' + (el.id || '')).toLowerCase();
    if (/\b(cover-image|mobile-comic-cover|comic-cover|cover-thumb|avatar|logo|icon|banner|ads?|ad-img|emoji|button|badge)\b/.test(clsAndId)) {
      return true;
    }
    if (el.hasAttribute && (el.hasAttribute('data-cover-ad') || el.hasAttribute('data-ad-click'))) {
      return true;
    }
    const alt = (el.getAttribute && el.getAttribute('alt')) || '';
    if (alt && /(?:광고|\b표지$)/.test(alt)) {
      return true;
    }
    if (url && /\/(?:ads|banners?|comics\/covers|platforms\/logos|avatars?)\//i.test(url)) {
      return true;
    }
    if (el.closest && el.closest('[data-cover-ad], [data-ad-click], a.comic-link, .cover-shell, header, nav, footer')) {
      return true;
    }
    return false;
  }

  function isLikelyComicPanel(el, allowUnloadedLazy, isExplicitReaderNode) {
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
    if (isExcludedCoverOrAdElement(el, url)) return false;

    if (isExplicitReaderNode) {
      return true;
    }

    const nw = el.naturalWidth || 0;
    const nh = el.naturalHeight || 0;
    if (nw >= 230 && nh >= 230) return true;
    if (nw > 0 && nh > 0 && (nw < 180 || nh < 140)) return false;

    if (allowUnloadedLazy) {
      if (el.getAttribute('loading') === 'lazy' && (rect.width >= 180 || el.width >= 200)) {
        return true;
      }
      for (const attr of LAZY_ATTRS) {
        if (el.getAttribute(attr)) {
          if (rect.width >= 180 || el.width >= 200 || rect.width === 0) return true;
        }
      }
    }
    return rect.width >= 220 && rect.height >= 220;
  }

  function scanComicPanels(forceUnlazy) {
    if (isBrowseOnlyPageOnKnownHost()) {
      lastKnownChapterPanelCount = 0;
      return [];
    }
    const ctx = getActiveReadingContext();
    const found = [];
    const explicitNodes = document.querySelectorAll(EXPLICIT_READER_PANEL_SELECTOR);
    const useExplicit = explicitNodes.length >= 2;
    const nodes = useExplicit ? explicitNodes : document.querySelectorAll('img, canvas');

    for (const el of nodes) {
      if (forceUnlazy && el.tagName === 'IMG') {
        if (el.getAttribute('loading') === 'lazy') {
          el.setAttribute('loading', 'eager');
        }
        el.decoding = 'async';
        resolveImageUrl(el, true);
      }
      if (isLikelyComicPanel(el, forceUnlazy, useExplicit)) {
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
        st.pageId = `${ctx.chapHash}_${pageIndex}`;
        found.push(el);
      }
    }
    lastKnownChapterPanelCount = found.length;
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
          pageId: `${ctx.chapHash}_0`,
        };
        panelState.set(el, st);
      }
    }
    return st;
  }

  function dataUrlToBlobUrl(dataUrl) {
    if (!dataUrl || !dataUrl.startsWith('data:image/')) return '';
    try {
      const comma = dataUrl.indexOf(',');
      if (comma < 0) return '';
      const mimeMatch = dataUrl.slice(5, comma).match(/^([^;]+)/);
      const mime = (mimeMatch && mimeMatch[1]) || 'image/jpeg';
      const binStr = atob(dataUrl.slice(comma + 1));
      const len = binStr.length;
      const bytes = new Uint8Array(len);
      for (let i = 0; i < len; i++) {
        bytes[i] = binStr.charCodeAt(i);
      }
      const blobUrl = URL.createObjectURL(new Blob([bytes], { type: mime }));
      activeBlobUrls.add(blobUrl);
      return blobUrl;
    } catch (_) {
      return '';
    }
  }

  function revokeAllActiveBlobUrls() {
    for (const u of activeBlobUrls) {
      try {
        URL.revokeObjectURL(u);
      } catch (_) {}
    }
    activeBlobUrls.clear();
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
    if (st.translatedBlobUrl && st.translatedDataUrl !== dataUrl) {
      try {
        URL.revokeObjectURL(st.translatedBlobUrl);
        activeBlobUrls.delete(st.translatedBlobUrl);
      } catch (_) {}
      st.translatedBlobUrl = '';
    }
    st.origUrl = origUrl || st.origUrl || '';
    st.translatedDataUrl = dataUrl;
    if (!st.translatedBlobUrl && el.tagName === 'IMG') {
      st.translatedBlobUrl = dataUrlToBlobUrl(dataUrl);
    }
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
      const fastSrc = st.translatedBlobUrl || dataUrl;
      if (st.translatedBlobUrl && !st.installedBlobFallback) {
        st.installedBlobFallback = true;
        el.addEventListener(
          'error',
          () => {
            if (!showingOriginal && st.translatedDataUrl && el.getAttribute('src') === st.translatedBlobUrl) {
              el.setAttribute('src', st.translatedDataUrl);
            }
          },
          { once: true }
        );
      }
      el.setAttribute('src', fastSrc);
    }
  }

  function resetAllPanelsToOriginalForRetranslate() {
    toggleShowOriginal(true);
    revokeAllActiveBlobUrls();
    for (const el of trackedElements) {
      const st = panelState.get(el);
      if (st) {
        st.status = 'idle';
        st.translatedDataUrl = '';
        st.translatedBlobUrl = '';
        st.installedBlobFallback = false;
      }
    }
    trackedElements.clear();
    showingOriginal = false;
    firstVisiblePaintedInSession = false;
    updateUIState();
  }

  function toggleShowOriginal(showOrig) {
    showingOriginal = showOrig;
    toggleTranslatedTitlesOriginal(showOrig);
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
        el.setAttribute('src', st.translatedBlobUrl || st.translatedDataUrl);
      }
    }
    updateUIState();
  }

  // ======================== HYPERTURBO x100 WHOLE-CHAPTER & LIVE-SCROLL STREAMING ENGINE ========================

  function cancelNativeStreamById(sid) {
    if (!sid) return;
    const reg = activeStreamRegistry.get(sid);
    if (reg) {
      for (const entry of reg.values()) {
        setElementSpinner(entry.el, false);
        if (entry.st && (entry.st.status === 'queued' || entry.st.status === 'working')) {
          entry.st.status = 'idle';
        }
      }
      activeStreamRegistry.delete(sid);
    }
    activeLiveStreamIds.delete(sid);
    if (activeBatchStreamId === sid) activeBatchStreamId = '';
    callNative({ action: 'cancelChapterStream', streamId: sid }).catch(() => {});
  }

  function cancelAllActiveNativeStreams() {
    const allIds = Array.from(activeStreamRegistry.keys());
    for (const sid of allIds) {
      const reg = activeStreamRegistry.get(sid);
      if (reg) {
        for (const entry of reg.values()) {
          setElementSpinner(entry.el, false);
          if (entry.st && (entry.st.status === 'queued' || entry.st.status === 'working')) {
            entry.st.status = 'idle';
          }
        }
      }
    }
    activeStreamRegistry.clear();
    activeLiveStreamIds.clear();
    activeBatchStreamId = '';
    callNative({ action: 'cancelChapterStream' }).catch(() => {});
  }

  function countPendingStreamItems() {
    let total = 0;
    for (const reg of activeStreamRegistry.values()) {
      total += reg.size;
    }
    return total + activeWorkers + queue.length;
  }

  // Direct Native -> WebKit Push Callback: paints each translated panel the EXACT millisecond it finishes rendering!
  window.__SMT_ON_STREAM_ITEM__ = function (evt) {
    if (!evt || !evt.streamId || !evt.item) return;
    const reg = activeStreamRegistry.get(evt.streamId);
    if (!reg) return;
    const pageRes = evt.item;
    const entry = reg.get(pageRes.pageId);
    if (!entry) return;
    reg.delete(pageRes.pageId);

    const { el, st, origUrl, isBatch, navGen } = entry;
    setElementSpinner(el, false);

    if (navGen === navigationGeneration && el && el.isConnected) {
      let urlChanged = false;
      if (el.tagName === 'IMG' && origUrl) {
        const curResolved = resolveImageUrl(el, false);
        if (curResolved && curResolved !== origUrl) urlChanged = true;
      }
      if (urlChanged) {
        st.status = 'idle';
      } else if (pageRes.ok) {
        if (pageRes.dataUrl) {
          applyTranslatedImageToElement(el, pageRes.dataUrl, origUrl);
        } else if (pageRes.noText) {
          st.status = 'notext';
        }
      } else {
        st.status = 'error';
        if (pageRes.error) {
          const now = Date.now();
          if (now - lastErrorToastAt > 6500) {
            lastErrorToastAt = now;
            showToast('⚠️ ' + pageRes.error, 3800);
          }
        }
      }
    } else if (st) {
      st.status = 'idle';
    }

    if (isBatch && batchRunning && navGen === navigationGeneration) {
      batchDone++;
      updateBatchPill();
    }
    updateUIState();
    // Chain the next predictive 10-slice live-scroll wave smoothly once the active wave drains down,
    // ensuring every wave inherits the freshly locked pronouns & dialogue from the slices right above it!
    if (liveScrollActive && !batchRunning && navGen === navigationGeneration && countPendingStreamItems() <= 3) {
      onWindowScrollForLiveHorizon();
    }
  };

  async function extractPanelSourcePayload(el, st) {
    let imageUrl = '';
    let imageBase64 = '';
    if (el.tagName === 'CANVAS') {
      const origData = st.origCanvasData || el.toDataURL('image/jpeg', 0.88);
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

  async function launchHyperStreamForPanelSpecs(panelSpecs, opts = {}) {
    if (!panelSpecs || panelSpecs.length === 0) return;
    handleChapterOrComicNavigationIfNeeded();
    const ctx = getActiveReadingContext();
    const navGen = navigationGeneration;
    const isBatch = !!opts.isBatch;
    const forceRefresh = !!opts.forceRefresh;
    const streamId = `hs_${navGen}_${++streamSeqCounter}`;

    const regMap = new Map();
    const payloadItems = [];

    for (const spec of panelSpecs) {
      const el = spec.el;
      if (!el || !el.isConnected) continue;
      const st = ensurePanelIndexed(el);
      if (!forceRefresh && (st.status === 'working' || st.status === 'queued' || st.status === 'done' || st.status === 'notext')) {
        continue;
      }
      st.status = 'working';
      if (spec.express) setElementSpinner(el, true);

      try {
        const src = await extractPanelSourcePayload(el, st);
        if (!src || (!src.imageUrl && !src.imageBase64)) {
          st.status = 'idle';
          setElementSpinner(el, false);
          if (isBatch && batchRunning && navGen === navigationGeneration) {
            batchDone++;
            updateBatchPill();
          }
          continue;
        }
        regMap.set(st.pageId, {
          el,
          st,
          origUrl: src.imageUrl,
          isBatch,
          navGen,
        });
        payloadItems.push({
          pageIndex: st.pageIndex,
          pageId: st.pageId,
          imageUrl: src.imageUrl,
          imageBase64: src.imageBase64,
          express: !!spec.express,
        });
      } catch (_) {
        st.status = 'error';
        setElementSpinner(el, false);
        if (isBatch && batchRunning && navGen === navigationGeneration) {
          batchDone++;
          updateBatchPill();
        }
      }
    }

    if (payloadItems.length === 0) {
      if (isBatch && batchRunning && batchDone >= batchTotal) {
        finishBatchPretranslate();
      }
      updateUIState();
      return;
    }

    activeStreamRegistry.set(streamId, regMap);
    if (isBatch) {
      activeBatchStreamId = streamId;
    } else {
      activeLiveStreamIds.add(streamId);
    }
    updateUIState();

    try {
      const summary = await callNative({
        action: 'translateChapterStream',
        streamId,
        comicId: ctx.comicId,
        comicTitle: ctx.comicTitle,
        chapterId: ctx.chapterId,
        prevChapterId: opts.prevChapterId || ctx.prevChapterId || '',
        sequentialContext: !!opts.sequentialContext,
        pageLangHint: ctx.pageLangHint,
        pageUrl: location.href,
        userAgent: navigator.userAgent,
        forceRefresh,
        items: payloadItems,
      });

      if (summary && !summary.ok && summary.error) {
        const now = Date.now();
        if (now - lastErrorToastAt > 6500) {
          lastErrorToastAt = now;
          showToast('⚠️ ' + summary.error, 3800);
        }
      }
    } catch (_) {
      // Clean up any leftover entries if bridge threw unexpectedly
      for (const entry of regMap.values()) {
        setElementSpinner(entry.el, false);
        if (entry.st && entry.st.status === 'working') entry.st.status = 'error';
      }
    } finally {
      // Reset any remaining un-notified entries (e.g. cancelled mid-flight)
      const leftover = activeStreamRegistry.get(streamId);
      if (leftover) {
        for (const entry of leftover.values()) {
          setElementSpinner(entry.el, false);
          if (entry.st && entry.st.status === 'working') entry.st.status = 'idle';
          if (isBatch && batchRunning && navGen === navigationGeneration) {
            batchDone++;
          }
        }
        activeStreamRegistry.delete(streamId);
      }
      activeLiveStreamIds.delete(streamId);
      if (activeBatchStreamId === streamId) {
        activeBatchStreamId = '';
        if (batchRunning && navGen === navigationGeneration) {
          finishBatchPretranslate();
        }
      }
      updateUIState();
      if (liveScrollActive && !batchRunning && navGen === navigationGeneration) {
        checkLiveScrollPrefetchTrigger();
      }
    }
  }

  function enqueuePanel(el, opts = {}) {
    if (!el || !el.isConnected) return false;
    const st = ensurePanelIndexed(el);
    if (!opts.forceRefresh && (st.status === 'queued' || st.status === 'working' || st.status === 'done' || st.status === 'notext')) {
      return false;
    }
    launchHyperStreamForPanelSpecs([{ el, express: !!opts.priority }], {
      forceRefresh: !!opts.forceRefresh,
      isBatch: !!opts.isBatch,
    });
    return true;
  }

  function pumpQueue() {
    // Legacy compatibility hook — all work now dispatches directly via non-blocking HyperStream
  }

  // ======================== ZERO-WAIT NEXT-CHAPTER BACKGROUND PREFETCHER ========================

  function discoverNextChapterUrl() {
    const selectors = [
      'a.reader-side-next[href]',
      'a.reader-end-button[href*="/chapters/"]',
      'a[aria-label*="다음화"][href]',
      'a[rel="next"][href]',
      'a.next_page[href]',
      'a#next_chapter[href]',
      'a.btn-next[href]',
      'a.navi_next[href]',
      'a[title*="다음화"][href]',
    ];
    for (const sel of selectors) {
      const a = document.querySelector(sel);
      if (a && a.href && !a.href.startsWith('javascript:')) {
        try {
          const u = new URL(a.href, location.href);
          if (u.origin === location.origin && u.href !== location.href) return u.href;
        } catch (_) {}
      }
    }
    // Text fallback for links labeled "다음화" / "다음 화" / "Next" / "Chap sau"
    const links = document.querySelectorAll('a[href]');
    for (const a of links) {
      const txt = (a.dataset.smtOrigText || a.textContent || '').replace(/\s+/g, ' ').trim();
      if (/^(?:다음\s*화(?:\s*보기)?|next\s*(?:ep|chap(?:ter)?)?|chap\s*sau)$/i.test(txt)) {
        try {
          const u = new URL(a.href, location.href);
          if (u.origin === location.origin && u.href !== location.href) return u.href;
        } catch (_) {}
      }
    }
    return '';
  }

  async function maybePrefetchNextChapter() {
    if (settings.prefetchNextChapter === false) return;
    if (nextChapPrefetchInFlight || batchRunning || countPendingStreamItems() > 0) return;

    const nextHref = discoverNextChapterUrl();
    if (!nextHref || prefetchedChapterUrls.has(nextHref)) return;

    prefetchedChapterUrls.add(nextHref);
    nextChapPrefetchInFlight = true;
    try {
      const currentCtx = getActiveReadingContext();
      const curPanels = scanComicPanels(false);
      // Ensure current chapter's closing scene & pronouns are committed in SMTContextStore BEFORE prefetching Next Chapter!
      if (curPanels.length >= 2) {
        const tailStart = Math.max(0, curPanels.length - 5);
        const tailIdleSpecs = [];
        for (let i = tailStart; i < curPanels.length; i++) {
          const st = panelState.get(curPanels[i]);
          if (st && st.status === 'idle') {
            tailIdleSpecs.push({ el: curPanels[i], express: false });
          }
        }
        if (tailIdleSpecs.length > 0) {
          await launchHyperStreamForPanelSpecs(tailIdleSpecs, {
            isBatch: false,
            forceRefresh: false,
            sequentialContext: true,
          });
          if (batchRunning) return;
        }
      }

      const resp = await fetch(nextHref, { credentials: 'same-origin' });
      if (!resp.ok) return;
      const html = await resp.text();
      if (!html || html.length < 400) return;

      const doc = new DOMParser().parseFromString(html, 'text/html');
      const nextUrlObj = new URL(nextHref);
      const nextCtx = deriveReadingContextForLocation(nextUrlObj, doc);

      const explicitNodes = doc.querySelectorAll(EXPLICIT_READER_PANEL_SELECTOR);
      const rawImgs = explicitNodes.length >= 2 ? Array.from(explicitNodes) : Array.from(doc.querySelectorAll('img'));

      // Extract first 18 reader panels of Next Chapter and translate sequentially with explicit bridge to `prevChapterId` (current chapter)!
      const prefetchItems = [];
      let pageIdx = 0;
      for (const img of rawImgs) {
        let candidate = '';
        for (const attr of LAZY_ATTRS) {
          const v = img.getAttribute(attr);
          if (v && v.trim() && !v.startsWith('data:')) {
            candidate = v.trim();
            break;
          }
        }
        if (!candidate) candidate = img.getAttribute('src') || '';
        if (!candidate || candidate.startsWith('data:') || /\.svg(\?|$)/i.test(candidate)) continue;

        let absUrl = '';
        try {
          absUrl = new URL(candidate, nextHref).href;
        } catch (_) {
          continue;
        }
        if (isExcludedCoverOrAdElement(img, absUrl)) continue;

        if (prefetchItems.length < 18) {
          prefetchItems.push({
            pageIndex: pageIdx,
            pageId: `${nextCtx.chapHash}_${pageIdx}`,
            imageUrl: absUrl,
            imageBase64: '',
            express: false,
          });
        } else {
          break;
        }
        pageIdx++;
      }

      if (prefetchItems.length === 0) return;

      await callNative({
        action: 'translateChapterStream',
        streamId: `prefetch_${fnv1aHex(nextHref)}`,
        silentPrefetch: true,
        sequentialContext: true,
        comicId: nextCtx.comicId || currentCtx.comicId,
        comicTitle: nextCtx.comicTitle || currentCtx.comicTitle,
        chapterId: nextCtx.chapterId,
        prevChapterId: currentCtx.chapterId,
        pageLangHint: nextCtx.pageLangHint || currentCtx.pageLangHint,
        pageUrl: nextHref,
        userAgent: navigator.userAgent,
        forceRefresh: false,
        items: prefetchItems,
      });
    } catch (_) {
      // Silent background prefetch never interrupts reading
    } finally {
      nextChapPrefetchInFlight = false;
    }
  }

  function checkLiveScrollPrefetchTrigger() {
    if (settings.prefetchNextChapter === false || batchRunning || countPendingStreamItems() > 0) return;
    const panels = scanComicPanels(false);
    if (panels.length < 2) return;
    let finishedCount = 0;
    for (const p of panels) {
      const st = panelState.get(p);
      if (st && (st.status === 'done' || st.status === 'notext')) finishedCount++;
    }
    const docEl = document.documentElement;
    const scrollProgress = (window.scrollY + (window.innerHeight || 1024)) / Math.max(1, docEl.scrollHeight || 1);
    if (finishedCount >= Math.ceil(panels.length * 0.70) || (scrollProgress >= 0.72 && finishedCount >= Math.min(4, panels.length))) {
      maybePrefetchNextChapter();
    }
  }

  // ======================== PREDICTIVE 28-PAGE DEEP HORIZON LIVE SCROLL ========================

  let io = null;
  let mo = null;
  let liveScrollThrottleTimer = null;

  function pumpLiveScrollHorizon() {
    if (!liveScrollActive || batchRunning) return;
    const panels = scanComicPanels(true);
    if (panels.length === 0) return;

    const vh = window.innerHeight || 1024;
    // Express band: right on screen + 1.5 screens below -> translates in ~0.8s!
    const expressTop = -350;
    const expressBot = vh + 1650;
    // Deep Predictive Horizon: 24,000px ahead (~24-30 webtoon slices pre-translated before your thumb ever gets there!)
    const horizonTop = -1200;
    const horizonBot = vh + 24000;

    const expressSpecs = [];
    const horizonSpecs = [];

    for (const p of panels) {
      const st = panelState.get(p);
      if (!st) continue;
      const r = p.getBoundingClientRect();

      if (st.status === 'idle') {
        if (r.bottom >= expressTop && r.top <= expressBot) {
          expressSpecs.push({ el: p, express: true });
        } else if (r.bottom >= horizonTop && r.top <= horizonBot) {
          horizonSpecs.push({ el: p, express: false });
        }
      }
    }

    // Always dispatch on-screen Express slices immediately; pace off-screen 24,000px (~30-page) predictive horizon
    // in ordered 10-slice contextual waves so each wave inherits the exact locked pronouns & dialogue from the wave above!
    const pendingInFlight = countPendingStreamItems();
    const waveHorizon = pendingInFlight <= 4 ? horizonSpecs.slice(0, 10) : [];
    const combined = expressSpecs.concat(waveHorizon);
    if (combined.length > 0) {
      launchHyperStreamForPanelSpecs(combined, { isBatch: false, forceRefresh: false });
    } else if (pendingInFlight === 0) {
      checkLiveScrollPrefetchTrigger();
    }
  }

  function onWindowScrollForLiveHorizon() {
    if (!liveScrollActive || batchRunning || liveScrollThrottleTimer) return;
    liveScrollThrottleTimer = setTimeout(() => {
      liveScrollThrottleTimer = null;
      pumpLiveScrollHorizon();
    }, 160);
  }

  function startLiveScrollObserver() {
    handleChapterOrComicNavigationIfNeeded();
    const panels = scanComicPanels(true);
    if (panels.length === 0) {
      if (isBrowseOnlyPageOnKnownHost()) {
        translatePageComicTitles({ manual: true });
      }
      return;
    }
    liveScrollActive = true;

    window.addEventListener('scroll', onWindowScrollForLiveHorizon, { passive: true });

    if (!io) {
      io = new IntersectionObserver(
        (entries) => {
          if (!liveScrollActive || batchRunning) return;
          for (const entry of entries) {
            if (entry.isIntersecting) {
              onWindowScrollForLiveHorizon();
              break;
            }
          }
        },
        { root: null, rootMargin: '1500px 0px 18000px 0px', threshold: 0.01 }
      );
    }

    for (const p of panels) io.observe(p);
    pumpLiveScrollHorizon();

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
        if (addedAny) onWindowScrollForLiveHorizon();
      });
      mo.observe(document.documentElement, { childList: true, subtree: true });
    }
    updateUIState();
  }

  function stopLiveScrollObserver() {
    liveScrollActive = false;
    window.removeEventListener('scroll', onWindowScrollForLiveHorizon);
    if (liveScrollThrottleTimer) {
      clearTimeout(liveScrollThrottleTimer);
      liveScrollThrottleTimer = null;
    }
    if (io) {
      io.disconnect();
      io = null;
    }
    if (mo) {
      mo.disconnect();
      mo = null;
    }
    for (const sid of Array.from(activeLiveStreamIds)) {
      cancelNativeStreamById(sid);
    }
    updateUIState();
  }

  function startBatchPretranslate() {
    handleChapterOrComicNavigationIfNeeded();
    if (batchRunning) {
      batchCancelRequested = true;
      batchRunning = false;
      if (activeBatchStreamId) {
        cancelNativeStreamById(activeBatchStreamId);
      }
      showToast('⏹️ Đã dừng dịch sẵn cả chap.', 2200);
      updateBatchPill();
      updateUIState();
      return;
    }

    const panels = scanComicPanels(true);
    if (panels.length === 0) {
      showToast('📖 Trang chọn truyện — Đang dịch tiêu đề & mô tả truyện sang Tiếng Việt...', 2800);
      menuOpen = false;
      updateUIState();
      translatePageComicTitles({ manual: true });
      return;
    }

    // Cancel any partial live-scroll streams so Whole-Chapter HyperStream packs all remaining slices cleanly
    for (const sid of Array.from(activeLiveStreamIds)) {
      cancelNativeStreamById(sid);
    }

    const vh = window.innerHeight || 1024;
    let firstVisIdx = 0;
    for (let i = 0; i < panels.length; i++) {
      const r = panels[i].getBoundingClientRect();
      if (r.bottom >= 0) {
        firstVisIdx = i;
        break;
      }
    }

    // Order starting from the user's current viewport slice downward, then wrap around to any skipped top slices!
    const orderedPanels = panels.slice(firstVisIdx).concat(panels.slice(0, firstVisIdx));
    const specsToStream = [];
    for (const p of orderedPanels) {
      const st = panelState.get(p);
      if (st && (st.status === 'done' || st.status === 'notext')) {
        continue;
      }
      const r = p.getBoundingClientRect();
      const isExpress = specsToStream.length < 3 && r.bottom >= -200 && r.top <= vh + 1500;
      specsToStream.push({ el: p, express: isExpress });
    }

    if (specsToStream.length === 0) {
      batchRunning = false;
      showToast('✅ Tất cả ' + panels.length + ' ảnh của chap này đã được dịch sẵn!', 2600);
      updateBatchPill();
      updateUIState();
      maybePrefetchNextChapter();
      return;
    }

    batchCancelRequested = false;
    batchRunning = true;
    batchTotal = specsToStream.length;
    batchDone = 0;
    menuOpen = false;
    updateBatchPill();
    updateUIState();

    launchHyperStreamForPanelSpecs(specsToStream, { isBatch: true, forceRefresh: false });
  }

  function finishBatchPretranslate() {
    if (!batchRunning) return;
    const doneCount = batchDone;
    batchRunning = false;
    updateBatchPill(true, doneCount);
    updateUIState();
    maybePrefetchNextChapter();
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

  // ======================== COMIC TITLE, GENRE, SYNOPSIS & CHAPTER LIST TRANSLATOR ========================

  const TITLE_CACHE_STORAGE_KEY = 'smt_vi_title_cache_v1';
  const titleTranslationCache = new Map();
  const translatedTitleElements = new Set();
  const translatedTextNodes = new Set();
  const origTextByNode = new WeakMap();
  const viTextByNode = new WeakMap();
  let titlesTranslating = false;
  let autoTitleTimer = null;
  let titleMutationObserver = null;

  (function loadPersistedTitleCache() {
    try {
      const raw = localStorage.getItem(TITLE_CACHE_STORAGE_KEY);
      if (!raw) return;
      const parsed = JSON.parse(raw);
      if (parsed && typeof parsed === 'object') {
        for (const [k, v] of Object.entries(parsed)) {
          if (k && typeof v === 'string' && v.trim()) {
            titleTranslationCache.set(k, v);
          }
        }
      }
    } catch (_) {}
  })();

  function persistTitleCache() {
    try {
      const entries = Array.from(titleTranslationCache.entries());
      const trimmed = entries.length > 1400 ? entries.slice(entries.length - 1200) : entries;
      const obj = {};
      for (const [k, v] of trimmed) obj[k] = v;
      localStorage.setItem(TITLE_CACHE_STORAGE_KEY, JSON.stringify(obj));
    } catch (_) {}
  }

  const STATIC_UI_TERM_MAP = {
    '전체': 'Tất cả',
    '일반': 'Truyện thường',
    '일반만화': 'Truyện thường',
    '성인': '18+ Người lớn',
    '성인만화': 'Truyện 18+',
    '웹툰': 'Webtoon',
    '만화': 'Manga/Truyện',
    '완결': 'Hoàn thành',
    '완결만화': 'Đã hoàn thành',
    '연재중': 'Đang ra',
    '연재': 'Đang ra',
    '인기': 'Phổ biến',
    '최신': 'Mới cập nhật',
    '최신순': 'Mới nhất',
    '인기순': 'Phổ biến nhất',
    '조회순': 'Lượt xem',
    '추천': 'Đề cử',
    '랭킹': 'BXH',
    '포인트 랭킹': 'BXH Điểm',
    '북마크': 'Đánh dấu',
    '검색': 'Tìm kiếm',
    '무협': 'Võ hiệp',
    '사극': 'Cổ trang',
    '무협/사극': 'Võ hiệp/Cổ trang',
    '개그': 'Hài',
    '코미디': 'Hài hước',
    '개그/코미디': 'Hài hước',
    '일상': 'Đời thường',
    '학원': 'Học đường',
    '캠퍼스': 'Đại học',
    '학원/캠퍼스': 'Học đường',
    '하렘': 'Harem',
    '로맨스': 'Lãng mạn',
    '순정': 'Ngôn tình',
    '드라마': 'Drama',
    '판타지': 'Fantasy',
    '액션': 'Hành động',
    '스릴러': 'Giật gân',
    '공포': 'Kinh dị',
    '호러': 'Kinh dị',
    '미스터리': 'Bí ẩn',
    '추리': 'Trinh thám',
    '스포츠': 'Thể thao',
    '백합': 'Bách hợp (GL)',
    '보이즈러브': 'Đam mỹ (BL)',
    '이세계': 'Dị giới',
    '차원이동': 'Xuyên không',
    '이세계/차원이동': 'Dị giới/Xuyên không',
    '회귀': 'Trùng sinh',
    '복수': 'Báo thù',
    '복수극': 'Báo thù',
    '로맨스판타지': 'Ngôn tình Fantasy',
    '로맨틱코미디': 'Hài lãng mạn',
    '완결로맨스': 'Ngôn tình Full',
    '성장물': 'Trưởng thành',
    '성장': 'Trưởng thành',
    '소설원작': 'Chuyển thể Novel',
    '왕족/귀족': 'Hoàng gia/Quý tộc',
    '왕족': 'Hoàng gia',
    '귀족': 'Quý tộc',
    '다정남': 'Nam dịu dàng',
    '능글남': 'Nam ranh mãnh',
    '능력남': 'Nam tài năng',
    '능력녀': 'Nữ tài năng',
    '순정남': 'Nam chung tình',
    '후회남': 'Nam truy thê',
    '집착남': 'Nam chiếm hữu',
    '계략남': 'Nam mưu mô',
    '냉정남': 'Nam lạnh lùng',
    '연하남': 'Phi công trẻ',
    '절륜남': 'Nam sung mãn',
    '상처녀': 'Nữ tổn thương',
    '외유내강': 'Ngoại nhu nội cương',
    '걸크러시': 'Nữ cường',
    '악역여주인공': 'Ác nữ',
    '먼치킨': 'Bá đạo (OP)',
    '달달물': 'Ngọt sủng',
    '감성': 'Cảm xúc',
    '힐링': 'Chữa lành',
    '자극적인': 'Kịch tính',
    '고자극드라마': 'Drama căng',
    '피카레스크': 'Phản anh hùng',
    '빌런': 'Phản diện',
    '서스펜스': 'Hồi hộp',
    '아포칼립스': 'Tận thế',
    'SF': 'Viễn tưởng (SF)',
    '무림': 'Võ lâm',
    '마교': 'Ma giáo',
    '정통': 'Chính thống',
    '노력': 'Nỗ lực',
    '조력자': 'Trợ thủ',
    '여대생': 'Nữ sinh ĐH',
    '여교수': 'Nữ giáo sư',
    '밀프': 'MILF',
    '유부녀': 'Vợ người ta',
    '오피스': 'Công sở',
    '순애': 'Thuần ái',
    '조교': 'Huấn luyện',
    '최면': 'Thôi miên',
    '촉수': 'Xúc tu',
    '이종족': 'Dị tộc',
    '첫 화 보기': 'Đọc từ Chap 1',
    '첫화보기': 'Đọc từ Chap 1',
    '첫 화부터': 'Từ Chap 1',
    '이어보기': 'Đọc tiếp',
    '더 보기': 'Xem thêm',
    '접기': 'Thu gọn',
    '정식판 보기': 'Bản gốc',
    '회차 목록': 'Danh sách chap',
    '회차': 'DS Chap',
    '목록': 'Mục lục',
    '이전화': 'Chap trước',
    '다음화': 'Chap sau',
    '이전': 'Quay lại',
    '좋아요': 'Thích',
    '찜하기': 'Lưu truyện',
    '찜': 'Lưu',
    '공유': 'Chia sẻ',
    '댓글': 'Bình luận',
    '공지사항': 'Thông báo',
    '상세 필터': 'Bộ lọc chi tiết',
    '초기화': 'Đặt lại',
    '요일': 'Lịch ra',
    '장르': 'Thể loại',
    '연재 상태': 'Tình trạng',
    '플랫폼': 'Nền tảng',
    '작품 목록': 'Danh sách truyện',
    '비슷한 작품': 'Truyện tương tự',
    '관련 사이트': 'Liên kết ngoài',
    '월': 'T2',
    '화': 'T3',
    '수': 'T4',
    '목': 'T5',
    '금': 'T6',
    '토': 'T7',
    '일': 'CN',
    '월요일': 'Thứ 2',
    '화요일': 'Thứ 3',
    '수요일': 'Thứ 4',
    '목요일': 'Thứ 5',
    '금요일': 'Thứ 6',
    '토요일': 'Thứ 7',
    '일요일': 'Chủ nhật',
    '방금 전': 'Vừa xong',
    '어제': 'Hôm qua',
    '오늘': 'Hôm nay',
    '신작': 'Mới',
    '업데이트': 'Cập nhật',
  };

  const CJK_OR_HANGUL_RE = /[가-힣ぁ-んァ-ン一-龯]/;

  function tryInstantPatternTranslate(raw) {
    if (!raw) return null;
    const t = raw.replace(/\s+/g, ' ').trim();
    if (!t) return null;
    if (STATIC_UI_TERM_MAP[t]) return STATIC_UI_TERM_MAP[t];

    // Hashtag genre chip e.g. "#로맨스" or "#학원/캠퍼스"
    if (t.startsWith('#') && t.length > 1) {
      const inner = t.slice(1).trim();
      const mapped = tryInstantPatternTranslate(inner);
      if (mapped) return '#' + mapped;
    }

    // Slash-combined genres e.g. "로맨스/드라마"
    if (t.includes('/') && t.length <= 24 && !/\d/.test(t)) {
      const parts = t.split('/').map((p) => p.trim());
      if (parts.length >= 2 && parts.every((p) => STATIC_UI_TERM_MAP[p])) {
        return parts.map((p) => STATIC_UI_TERM_MAP[p]).join('/');
      }
    }

    // Episode numbers: "제10화", "164화", "제 12.5 화", "第15話"
    let m = t.match(/^(?:제|第)?\s*(\d+(?:\.\d+)?)\s*(?:화|話|话|회|장)$/i);
    if (m) return `Chap ${m[1]}`;

    m = t.match(/^(?:제|第)?\s*(\d+(?:\.\d+)?)\s*(?:화|話|话)\s*\(\s*완결?\s*\)$/i);
    if (m) return `Chap ${m[1]} (END)`;

    if (/^(?:최종화|완결화)$/.test(t)) return 'Chap Cuối';
    if (/^프롤로그$/.test(t)) return 'Mở đầu (Prologue)';
    if (/^에필로그$/.test(t)) return 'Kết (Epilogue)';
    if (/^(?:특별편|외전|번외)$/.test(t)) return 'Ngoại truyện';

    // Selected filter count e.g. "1개 선택", "3개 선택", "더보기 +3"
    m = t.match(/^(\d+)\s*개\s*선택$/);
    if (m) return `Đã chọn ${m[1]}`;
    m = t.match(/^더\s*보기\s*\+\s*(\d+)$/);
    if (m) return `Xem thêm +${m[1]}`;

    // Total episodes / views / relative timestamps on newxtoon5.com
    m = t.match(/^총\s*(\d+)\s*(?:화|회|편)$/);
    if (m) return `Tổng ${m[1]} chap`;

    m = t.match(/^(\d+)\s*초\s*전$/);
    if (m) return `${m[1]} giây trước`;
    m = t.match(/^(\d+)\s*분\s*전$/);
    if (m) return `${m[1]} phút trước`;
    m = t.match(/^(\d+)\s*시간\s*전$/);
    if (m) return `${m[1]} giờ trước`;
    m = t.match(/^(\d+)\s*일\s*전$/);
    if (m) return `${m[1]} ngày trước`;
    m = t.match(/^(\d+)\s*주\s*전$/);
    if (m) return `${m[1]} tuần trước`;
    m = t.match(/^(\d+)\s*개월\s*전$/);
    if (m) return `${m[1]} tháng trước`;

    return null;
  }

  function applyTranslatedTextToLeafElement(el, viText, isCardTitle) {
    if (!el || !viText) return;
    if (!el.dataset.smtOrigText) {
      el.dataset.smtOrigText = el.textContent;
    }
    el.dataset.smtViText = viText;
    translatedTitleElements.add(el);

    if (!showingOriginal) {
      el.textContent = viText;
      if (isCardTitle) {
        el.setAttribute('title', `${viText} (${el.dataset.smtOrigText.trim()})`);
        // Allow up to 2 crisp lines on single-line .truncate h3 cards (e.g. newxtoon5.com) so Vietnamese titles aren't clipped
        if (el.classList && el.classList.contains('truncate')) {
          el.style.whiteSpace = 'normal';
          el.style.display = '-webkit-box';
          el.style.webkitBoxOrient = 'vertical';
          el.style.webkitLineClamp = '2';
          el.style.lineHeight = '1.28';
          el.style.maxHeight = '2.6em';
          el.style.overflow = 'hidden';
        }
      }
    }
  }

  function toggleTranslatedTitlesOriginal(showOrig) {
    for (const el of translatedTitleElements) {
      if (!el || !el.isConnected) continue;
      const target = showOrig ? el.dataset.smtOrigText : el.dataset.smtViText;
      if (typeof target === 'string' && target.length > 0) {
        el.textContent = target;
      }
    }
    for (const tn of translatedTextNodes) {
      if (!tn || !tn.parentNode || !tn.parentNode.isConnected) continue;
      const target = showOrig ? origTextByNode.get(tn) : viTextByNode.get(tn);
      if (typeof target === 'string' && target.length > 0) {
        tn.nodeValue = target;
      }
    }
  }

  const UI_BADGE_SELECTORS = [
    '.cover-shell span',
    'a.filter-chip',
    '[data-genre-filter]',
    '[data-comics-filter-panel] summary',
    '[data-comics-filter-panel] p',
    '[data-comics-filter-panel] span',
    '[data-comics-filter-panel] button',
    '[data-comics-filter-panel] a',
    'a[href*="genre="]',
    'a[href*="category="]',
    'a.comic-link p',
    'a.chapter-item span',
    'a.chapter-item p',
    'nav a',
    'header a',
    'main h2',
    'main strong',
    'main span',
    'main button',
    'main a',
  ].join(', ');

  const COMIC_TITLE_AND_DESC_SELECTORS = [
    'h1#comic-title',
    '[data-comic-description]',
    '.comic-description-copy',
    'a.comic-link:not([data-cover-ad]) h3',
    'a.comic-link:not([data-cover-ad]) h4',
    'a.comic-link:not([data-cover-ad]) p',
    'a[href*="/comics/"]:not([data-cover-ad]) h3',
    'a[href*="/comics/"]:not([data-cover-ad]) h4',
    'a.chapter-item span',
    'a.chapter-item div',
    '.list-subject a',
    '.list-subject',
    '.wr-subject a',
    '.toon_name',
    '.comics-card__title',
    '.manga-title',
    '.series-title',
    '.post-title h1',
    '.post-title h3',
    '.bsx a .tt',
  ].join(', ');

  function applyInstantStaticUITranslations() {
    let count = 0;
    const nodes = document.querySelectorAll(UI_BADGE_SELECTORS);
    for (const el of nodes) {
      if (!el || !el.isConnected) continue;
      if (hostEl && (el === hostEl || hostEl.contains(el))) continue;
      if (el.closest && el.closest('[data-cover-ad], [data-ad-click]')) continue;

      if (el.children.length === 0) {
        const raw = (el.dataset.smtOrigText || el.textContent || '').trim();
        if (!raw || raw.length > 42 || !CJK_OR_HANGUL_RE.test(raw)) continue;
        const instant = tryInstantPatternTranslate(raw);
        if (instant && instant !== raw) {
          applyTranslatedTextToLeafElement(el, instant, false);
          count++;
        }
      } else {
        // Handle buttons/headings that contain an <svg> icon or count <span> alongside a direct text node (e.g. "<svg/> 첫 화 보기")
        for (const child of el.childNodes) {
          if (child.nodeType !== 3) continue;
          const origVal = origTextByNode.get(child) || child.nodeValue || '';
          const trimmed = origVal.replace(/\s+/g, ' ').trim();
          if (!trimmed || trimmed.length > 36 || !CJK_OR_HANGUL_RE.test(trimmed)) continue;
          const instant = tryInstantPatternTranslate(trimmed);
          if (instant && instant !== trimmed) {
            if (!origTextByNode.has(child)) origTextByNode.set(child, origVal);
            const leadWS = (origVal.match(/^\s*/) || [''])[0];
            const trailWS = (origVal.match(/\s*$/) || [''])[0];
            const finalStr = `${leadWS}${instant}${trailWS}`;
            viTextByNode.set(child, finalStr);
            translatedTextNodes.add(child);
            if (!showingOriginal) child.nodeValue = finalStr;
            count++;
          }
        }
      }
    }
    return count;
  }

  function collectTranslatableTitleElements(forceRefresh) {
    applyInstantStaticUITranslations();

    const candidates = [];
    const seenEls = new Set();
    const nodes = document.querySelectorAll(COMIC_TITLE_AND_DESC_SELECTORS);

    for (const el of nodes) {
      if (!el || !el.isConnected || seenEls.has(el)) continue;
      if (hostEl && (el === hostEl || hostEl.contains(el))) continue;
      if (el.closest && el.closest('[data-cover-ad], [data-ad-click]')) continue;
      // Only modify leaf text elements so we never wipe child icons/thumbnails/layout tags
      if (el.children.length > 0) {
        // Exception: pure <br>-formatted synopsis block
        const nonBrChildren = Array.from(el.children).filter((c) => c.tagName !== 'BR');
        if (nonBrChildren.length > 0) continue;
      }

      if (!forceRefresh && el.dataset.smtViText) continue;

      const orig = (el.dataset.smtOrigText || el.textContent || '').replace(/\s+/g, ' ').trim();
      if (orig.length < 2 || orig.length > 750) continue;
      if (!CJK_OR_HANGUL_RE.test(orig)) continue;

      const instant = tryInstantPatternTranslate(orig);
      if (instant) {
        applyTranslatedTextToLeafElement(el, instant, false);
        seenEls.add(el);
        continue;
      }

      const isCardTitle =
        el.tagName === 'H1' ||
        el.tagName === 'H3' ||
        el.tagName === 'H4' ||
        (el.classList && (el.classList.contains('toon_name') || el.classList.contains('tt')));

      if (!forceRefresh && titleTranslationCache.has(orig)) {
        applyTranslatedTextToLeafElement(el, titleTranslationCache.get(orig), isCardTitle);
        seenEls.add(el);
        continue;
      }

      seenEls.add(el);
      candidates.push({ el, orig, isCardTitle });
    }

    // Prioritize elements currently visible in viewport first so top cards translate in ~0.8s!
    const vh = window.innerHeight || 1024;
    candidates.sort((a, b) => {
      const ra = a.el.getBoundingClientRect();
      const rb = b.el.getBoundingClientRect();
      const aVis = ra.bottom >= -100 && ra.top <= vh + 400 ? 0 : 1;
      const bVis = rb.bottom >= -100 && rb.top <= vh + 400 ? 0 : 1;
      if (aVis !== bVis) return aVis - bVis;
      return ra.top - rb.top;
    });

    return candidates;
  }

  async function translatePageComicTitles(opts = {}) {
    const manual = !!opts.manual;
    const forceRefresh = !!opts.forceRefresh;

    if (titlesTranslating) {
      if (manual) showToast('⏳ Đang dịch tiêu đề & mô tả truyện...', 1800);
      return;
    }

    const candidates = collectTranslatableTitleElements(forceRefresh);
    updateUIState();

    if (candidates.length === 0) {
      if (manual) {
        if (translatedTitleElements.size > 0) {
          if (showingOriginal) {
            toggleShowOriginal(false);
            showToast(`🇻🇳 Đã hiện lại ${translatedTitleElements.size} tiêu đề & nhãn Tiếng Việt!`);
          } else {
            showToast(`✅ Đã dịch đầy đủ ${translatedTitleElements.size} tiêu đề & thông tin truyện trên trang!`);
          }
        } else {
          showToast('Không tìm thấy tiêu đề tiếng Hàn/Nhật/Trung mới cần dịch trên trang này.');
        }
      }
      return;
    }

    // Deduplicate identical raw strings across recommended/ranking sections so each title is translated only once
    const uniqueStrings = [];
    const targetsByString = new Map();
    for (const c of candidates) {
      if (!targetsByString.has(c.orig)) {
        targetsByString.set(c.orig, []);
        uniqueStrings.push(c.orig);
      }
      targetsByString.get(c.orig).push(c);
    }

    titlesTranslating = true;
    updateUIState();
    if (manual) {
      showToast(`📖 Đang dịch ${uniqueStrings.length} tên truyện & mô tả sang Tiếng Việt...`, 2600);
    }

    let translatedAny = 0;
    // Express first 10 visible titles (~0.5s instant paint!) + parallel waves of 24 for all remaining cards on page!
    const chunks = [];
    if (uniqueStrings.length <= 14) {
      chunks.push(uniqueStrings);
    } else {
      chunks.push(uniqueStrings.slice(0, 10));
      for (let i = 10; i < uniqueStrings.length; i += 24) {
        chunks.push(uniqueStrings.slice(i, i + 24));
      }
    }

    const runTitleChunk = async (slice) => {
      const res = await callNative({
        action: 'translateTexts',
        texts: slice,
      });
      if (res && res.ok && Array.isArray(res.translations)) {
        for (let k = 0; k < slice.length; k++) {
          const srcStr = slice[k];
          const viStr = typeof res.translations[k] === 'string' ? res.translations[k].trim() : '';
          if (viStr && viStr !== srcStr) {
            titleTranslationCache.set(srcStr, viStr);
            const targets = targetsByString.get(srcStr) || [];
            for (const t of targets) {
              applyTranslatedTextToLeafElement(t.el, viStr, t.isCardTitle);
              translatedAny++;
            }
          }
        }
        persistTitleCache();
        updateUIState();
      }
    };

    try {
      // Fire Express viewport titles AND background chunks concurrently (up to 4 parallel workers)
      const CONCURRENCY = settings.preferLocalPC && isAIModeActive() ? 2 : 4;
      let cursor = 0;
      const workers = [];
      for (let w = 0; w < Math.min(CONCURRENCY, chunks.length); w++) {
        workers.push(
          (async () => {
            while (cursor < chunks.length) {
              const idx = cursor++;
              await runTitleChunk(chunks[idx]);
            }
          })()
        );
      }
      await Promise.all(workers);
      if (manual) {
        showToast(
          translatedAny > 0
            ? `✅ Đã dịch ${translatedAny} tiêu đề & mô tả truyện sang Tiếng Việt!`
            : '⚠️ Không dịch được tiêu đề (hãy kiểm tra kết nối mạng/API).'
        );
      }
    } catch (_) {
      if (manual) showToast('⚠️ Lỗi khi dịch tiêu đề truyện.');
    } finally {
      titlesTranslating = false;
      updateUIState();
    }
  }

  function scheduleAutoTitleTranslation(delayMs = 350) {
    if (settings.autoTranslateTitles === false) return;
    if (autoTitleTimer) clearTimeout(autoTitleTimer);
    autoTitleTimer = setTimeout(() => {
      autoTitleTimer = null;
      translatePageComicTitles({ manual: false });
    }, delayMs);
  }

  function ensureTitleMutationObserver() {
    if (titleMutationObserver) return;
    titleMutationObserver = new MutationObserver((mutations) => {
      if (settings.autoTranslateTitles === false) return;
      for (const m of mutations) {
        if (m.addedNodes && m.addedNodes.length > 0) {
          for (const n of m.addedNodes) {
            if (n.nodeType === 1 && n !== hostEl && (!hostEl || !hostEl.contains(n))) {
              scheduleAutoTitleTranslation(450);
              return;
            }
          }
        }
      }
    });
    titleMutationObserver.observe(document.documentElement, { childList: true, subtree: true });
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
      <span id="lblBatchTitle">📥 Dịch sẵn cả chap (Hyper x100)</span>
      <span class="m-sub" id="lblBatchSub">Siêu tốc</span>
    </button>
    <button class="m-btn" id="btnTranslateTitles">
      <span id="lblTitlesBtn">📖 Dịch tên truyện & mô tả</span>
      <span class="m-sub" id="lblTitlesSub">Chọn truyện</span>
    </button>
    <button class="m-btn" id="btnUpdateGlossary">
      <span id="lblGlossaryBtn">📚 Cập nhật từ điển</span>
      <span class="m-sub" id="lblGlossarySub">OneDrive</span>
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
              <input type="text" id="inpLocalPCUrl" placeholder="http://192.168.101.5:11434/v1" autocomplete="off" />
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
          <option value="0">⚡ HyperTurbo x100: Chip Apple OCR 6 nhân + AI Lô Lớn Song Song</option>
          <option value="1">👁️ AI Vision 100% (Grok / Gemini Vision - Chuyên chữ dọc Manga)</option>
          <option value="2">🆓 Miễn phí Siêu Tốc (Chip Apple OCR + Đua 3 Server Google)</option>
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

      <div class="switch-row">
        <span style="font-size:13.2px;font-weight:600;color:#A7F3D0;">📖 Tự dịch tên truyện, thể loại & mô tả khi chọn truyện</span>
        <input type="checkbox" id="chkAutoTitles" checked style="width:20px;height:20px;" />
      </div>

      <div class="switch-row">
        <span style="font-size:13.2px;font-weight:600;color:#93C5FD;">🚀 Dịch ngầm đón đầu sẵn Chap tiếp theo (0 giây chờ)</span>
        <input type="checkbox" id="chkPrefetchNext" checked style="width:20px;height:20px;" />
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
  let glossaryUpdating = false;
  let oneDriveGlossaryState = {
    entryCount: 0,
    fileCount: 0,
    fingerprint: 'empty',
  };

  async function updateOneDriveGlossary(opts = {}) {
    const manual = !!opts.manual;
    if (glossaryUpdating) {
      if (manual) showToast('⏳ Đang đọc Kho Từ Điển từ OneDrive...', 1800);
      return;
    }
    glossaryUpdating = true;
    updateUIState();
    try {
      const res = await callNative({ action: 'updateGlossary' });
      if (res && res.ok) {
        const prevFp = oneDriveGlossaryState.fingerprint;
        oneDriveGlossaryState = {
          entryCount: typeof res.entryCount === 'number' ? res.entryCount : 0,
          fileCount: typeof res.fileCount === 'number' ? res.fileCount : 0,
          fingerprint: res.fingerprint || 'empty',
        };
        if (prevFp !== oneDriveGlossaryState.fingerprint) {
          prefetchedChapterUrls.clear();
        }
        if (res.warning) {
          showToast(
            `⚠️ Đã nạp ${oneDriveGlossaryState.entryCount} từ (${oneDriveGlossaryState.fileCount} file), lưu ý: ${res.warning}`,
            4200
          );
        } else if (manual) {
          showToast(
            `✅ Đã cập nhật từ điển: ${oneDriveGlossaryState.entryCount} từ từ ${oneDriveGlossaryState.fileCount} file .txt (áp dụng ngay)!`,
            3400
          );
        }
      } else {
        if (res && typeof res.entryCount === 'number') {
          oneDriveGlossaryState.entryCount = res.entryCount;
        }
        if (res && typeof res.fileCount === 'number') {
          oneDriveGlossaryState.fileCount = res.fileCount;
        }
        const errMsg = (res && res.error) || 'Không đọc được thư mục Kho Từ Điển trên OneDrive.';
        if (manual) {
          showToast('❌ ' + errMsg, 4200);
        } else if (res && !res.unreachable && res.error) {
          showToast('⚠️ Từ điển OneDrive: ' + errMsg, 4000);
        }
      }
    } catch (_) {
      if (manual) {
        showToast('❌ Lỗi kết nối khi cập nhật từ điển OneDrive.', 3400);
      }
    } finally {
      glossaryUpdating = false;
      updateUIState();
    }
  }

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
    txt.textContent = `⚡ HyperTurbo: ${batchDone}/${batchTotal} ảnh (Chạm để dừng)`;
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
    if (r.top > 430) {
      menuEl.style.bottom = (vh - r.top + 10) + 'px';
      menuEl.style.top = 'auto';
    } else {
      menuEl.style.top = (r.bottom + 10) + 'px';
      menuEl.style.bottom = 'auto';
    }
  }

  function updateUIState() {
    const pendingCount = countPendingStreamItems();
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
    $('lblBatchTitle').textContent = batchRunning ? '⏹️ Dừng dịch sẵn chap' : '📥 Dịch sẵn cả chap (Hyper x100)';
    $('lblBatchSub').textContent = batchRunning ? `${batchDone}/${batchTotal}` : 'Siêu tốc';

    const titleCount = translatedTitleElements.size;
    $('btnTranslateTitles').classList.toggle('active-green', titleCount > 0 && !showingOriginal);
    $('lblTitlesBtn').textContent = titlesTranslating ? '⏳ Đang dịch tên truyện...' : '📖 Dịch tên truyện & mô tả';
    $('lblTitlesSub').textContent = titleCount > 0 ? `${titleCount} mục` : 'Chọn truyện';

    $('btnUpdateGlossary').classList.toggle('active-green', oneDriveGlossaryState.entryCount > 0 && !glossaryUpdating);
    $('lblGlossaryBtn').textContent = glossaryUpdating ? '⏳ Đang cập nhật từ điển...' : '📚 Cập nhật từ điển';
    $('lblGlossarySub').textContent =
      oneDriveGlossaryState.entryCount > 0 ? `${oneDriveGlossaryState.entryCount} từ` : 'OneDrive';

    const translatedCount = trackedElements.size;
    $('lblOrigCount').textContent = translatedCount > 0
      ? `${translatedCount} ảnh`
      : (titleCount > 0 ? `${titleCount} tên` : '0 ảnh');
    $('lblOrigTitle').textContent = showingOriginal ? '🇻🇳 Hiện lại bản Tiếng Việt' : '👁️ Xem ảnh / tên gốc';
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

  $('btnTranslateTitles').addEventListener('click', () => {
    showingOriginal = false;
    menuOpen = false;
    updateUIState();
    translatePageComicTitles({ manual: true, forceRefresh: false });
  });

  $('btnUpdateGlossary').addEventListener('click', () => {
    menuOpen = false;
    updateUIState();
    updateOneDriveGlossary({ manual: true });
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
    batchRunning = false;
    cancelAllActiveNativeStreams();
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
    const panels = scanComicPanels(true);
    const specs = [];
    for (const p of panels) {
      const r = p.getBoundingClientRect();
      if (r.bottom >= -400 && r.top <= vh + 4500) {
        specs.push({ el: p, express: r.bottom >= -200 && r.top <= vh + 1400 });
      }
    }
    if (specs.length > 0) {
      launchHyperStreamForPanelSpecs(specs, { forceRefresh: true, isBatch: false });
    }
    if (liveScrollActive) startLiveScrollObserver();
    showToast(`🔄 Đang dịch lại ${specs.length || 'các'} trang bằng luồng HyperTurbo!`);
    updateUIState();
  });

  $('btnToggleOrig').addEventListener('click', () => {
    if (trackedElements.size === 0 && translatedTitleElements.size === 0) {
      showToast('Chưa có ảnh hoặc tiêu đề nào được dịch trên trang này.');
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
    titleTranslationCache.clear();
    prefetchedChapterUrls.clear();
    try {
      localStorage.removeItem(TITLE_CACHE_STORAGE_KEY);
    } catch (_) {}
    $('lblCacheInfo').textContent = 'Cache ảnh đã dịch: 0 ảnh';
    showToast('🗑️ Đã xóa bộ nhớ đệm ảnh & tiêu đề đã dịch');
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
    if (settings.autoTranslateTitles !== false) {
      scheduleAutoTitleTranslation(150);
    }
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
    $('inpLocalPCUrl').value = settings.localPCBaseURL || 'http://192.168.101.5:11434/v1';
    $('inpLocalPCModel').value = settings.localPCModel || 'auto';
    $('inpLocalPCMac').value = settings.localPCMacAddress || '';

    $('selLang').value = settings.sourceLanguage || 'auto';
    const fs = settings.fontScale || 1.0;
    $('rngFontScale').value = String(fs);
    $('lblFontScale').textContent = Math.round(fs * 100) + '%';
    $('chkUppercase').checked = settings.uppercaseComicText !== false;
    $('chkSkipSFX').checked = !!settings.skipOutsideBubbleSFX;
    $('chkAutoScroll').checked = !!settings.autoTranslateOnScroll;
    $('chkAutoTitles').checked = settings.autoTranslateTitles !== false;
    $('chkPrefetchNext').checked = settings.prefetchNextChapter !== false;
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
      localPCBaseURL: $('inpLocalPCUrl').value.trim() || 'http://192.168.101.5:11434/v1',
      localPCModel: $('inpLocalPCModel').value.trim() || 'auto',
      localPCMacAddress: $('inpLocalPCMac').value.trim(),
      sourceLanguage: $('selLang').value,
      fontScale: parseFloat($('rngFontScale').value) || 1.0,
      uppercaseComicText: $('chkUppercase').checked,
      skipOutsideBubbleSFX: $('chkSkipSFX').checked,
      autoTranslateOnScroll: $('chkAutoScroll').checked,
      autoTranslateTitles: $('chkAutoTitles').checked,
      prefetchNextChapter: $('chkPrefetchNext').checked,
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
      if (res && res.oneDriveGlossary && typeof res.oneDriveGlossary === 'object') {
        oneDriveGlossaryState = {
          entryCount: res.oneDriveGlossary.entryCount || 0,
          fileCount: res.oneDriveGlossary.fileCount || 0,
          fingerprint: res.oneDriveGlossary.fingerprint || 'empty',
        };
      }
    } catch (_) {}
  }

  document.addEventListener('pointerdown', (e) => {
    if (menuOpen && e.target !== hostEl) {
      menuOpen = false;
      updateUIState();
    }
  });

  refreshSettingsFromNative().then(async () => {
    updateUIState();
    // Auto-run OneDrive "Kho Từ Điển" sync once whenever the tool initializes!
    await updateOneDriveGlossary({ manual: false });
    ensureTitleMutationObserver();
    if (settings.autoTranslateTitles !== false) {
      scheduleAutoTitleTranslation(160);
    }
    if (settings.autoTranslateOnScroll) {
      setTimeout(() => {
        if (scanComicPanels(true).length >= 2) {
          startLiveScrollObserver();
        }
      }, 260);
    }
  });
})();
