#!/usr/bin/env node
/**
 * SafariMangaTranslator — OneDrive "Kho Từ Điển" Live Glossary Bridge Server
 * Listens on 0.0.0.0:11435 (right alongside Ollama :11434) so iPad Safari can live-sync
 * all .txt glossary files from D:\ONEDRIVEE\OneDrive\Kho Từ Điển in <15ms over Wi-Fi.
 */

const http = require('http');
const fs = require('fs');
const path = require('path');

const PORT = Number(process.env.SMT_GLOSSARY_PORT || 11435);
const EXACT_FOLDER_NAME = 'Kho Từ Điển';

function resolveKhoTuDienDirectory() {
  const candidates = [];
  if (process.env.SMT_KHO_TU_DIEN_DIR) {
    candidates.push(process.env.SMT_KHO_TU_DIEN_DIR);
  }
  // 1. Primary exact OneDrive path on user's PC
  candidates.push(path.join('D:\\ONEDRIVEE\\OneDrive', EXACT_FOLDER_NAME));
  // 2. Standard Windows OneDrive environment variables as fallback if drive path ever moves
  for (const envKey of ['OneDrive', 'OneDriveConsumer', 'OneDriveCommercial']) {
    if (process.env[envKey]) {
      candidates.push(path.join(process.env[envKey], EXACT_FOLDER_NAME));
    }
  }

  for (const dir of candidates) {
    try {
      if (path.basename(dir) === EXACT_FOLDER_NAME && fs.existsSync(dir) && fs.statSync(dir).isDirectory()) {
        return { found: true, dirPath: dir, tried: candidates };
      }
    } catch (_) {}
  }
  return { found: false, dirPath: candidates[0], tried: candidates };
}

function collectTxtFilesRecursive(rootDir, fileErrors) {
  const results = [];

  function walk(currentDir) {
    let entries;
    try {
      entries = fs.readdirSync(currentDir, { withFileTypes: true });
    } catch (err) {
      fileErrors.push(`Không đọc được thư mục "${path.relative(rootDir, currentDir) || '.'}": ${err.message}`);
      return;
    }

    for (const entry of entries) {
      const fullPath = path.join(currentDir, entry.name);
      if (entry.isDirectory()) {
        walk(fullPath);
      } else if (entry.isFile() && entry.name.toLowerCase().endsWith('.txt')) {
        results.push({
          fullPath,
          fileName: entry.name,
          relPath: path.relative(rootDir, fullPath),
        });
      }
    }
  }

  walk(rootDir);

  // Sort strictly by filename order (numeric-aware: 01_... before 02_... before 10_...);
  // break ties by relative path so multi-subfolder order is 100% deterministic.
  results.sort((a, b) => {
    const byName = a.fileName.localeCompare(b.fileName, undefined, {
      numeric: true,
      sensitivity: 'base',
    });
    if (byName !== 0) return byName;
    return a.relPath.localeCompare(b.relPath, undefined, {
      numeric: true,
      sensitivity: 'base',
    });
  });

  return results;
}

function decodeTextBuffer(buf) {
  // Handle UTF-16LE BOM, UTF-16BE BOM, UTF-8 BOM, and standard UTF-8
  if (buf.length >= 2 && buf[0] === 0xff && buf[1] === 0xfe) {
    return buf.slice(2).toString('utf16le');
  }
  if (buf.length >= 2 && buf[0] === 0xfe && buf[1] === 0xff) {
    const swapped = Buffer.allocUnsafe(buf.length - 2);
    for (let i = 2; i + 1 < buf.length; i += 2) {
      swapped[i - 2] = buf[i + 1];
      swapped[i - 1] = buf[i];
    }
    return swapped.toString('utf16le');
  }
  let str = buf.toString('utf8');
  if (str.charCodeAt(0) === 0xfeff) {
    str = str.slice(1);
  }
  return str;
}

function loadAndMergeKhoTuDien() {
  const resolved = resolveKhoTuDienDirectory();
  if (!resolved.found) {
    return {
      ok: false,
      error: `Không tìm thấy thư mục OneDrive "${EXACT_FOLDER_NAME}" (đã kiểm tra: ${resolved.dirPath}).`,
      folderPath: resolved.dirPath,
      fileCount: 0,
      entryCount: 0,
      dictionary: {},
      files: [],
      fileErrors: [],
    };
  }

  const fileErrors = [];
  const txtFiles = collectTxtFilesRecursive(resolved.dirPath, fileErrors);

  if (txtFiles.length === 0 && fileErrors.length === 0) {
    return {
      ok: false,
      error: `Thư mục "${resolved.dirPath}" hiện chưa có file .txt nào.`,
      folderPath: resolved.dirPath,
      fileCount: 0,
      entryCount: 0,
      dictionary: {},
      files: [],
      fileErrors: [],
    };
  }

  // Use Map to preserve insertion/overwrite order; later files overwrite earlier files on duplicate keys!
  const mergedMap = new Map();
  const loadedFiles = [];
  let overwrittenCount = 0;

  for (const fileInfo of txtFiles) {
    let rawText = '';
    try {
      const rawBuf = fs.readFileSync(fileInfo.fullPath);
      rawText = decodeTextBuffer(rawBuf);
    } catch (err) {
      fileErrors.push(`Lỗi đọc file "${fileInfo.fileName}": ${err.message}`);
      continue;
    }

    const lines = rawText.split(/\r?\n/);
    let validInFile = 0;

    for (let lineIdx = 0; lineIdx < lines.length; lineIdx++) {
      const line = lines[lineIdx].trim();
      // Skip empty lines and lines starting with '#'
      if (!line || line.startsWith('#')) continue;

      const eqPos = line.indexOf('=');
      if (eqPos === -1) continue;

      const srcKey = line.slice(0, eqPos).trim();
      const dstVal = line.slice(eqPos + 1).trim();
      if (!srcKey) continue;

      if (mergedMap.has(srcKey)) {
        overwrittenCount++;
        mergedMap.delete(srcKey);
      }
      mergedMap.set(srcKey, dstVal);
      validInFile++;
    }

    loadedFiles.push({
      name: fileInfo.fileName,
      relPath: fileInfo.relPath,
      entries: validInFile,
    });
  }

  const dictionaryObj = {};
  for (const [k, v] of mergedMap.entries()) {
    dictionaryObj[k] = v;
  }

  if (loadedFiles.length === 0 && fileErrors.length > 0) {
    return {
      ok: false,
      error: fileErrors.join(' | '),
      folderPath: resolved.dirPath,
      fileCount: 0,
      entryCount: 0,
      dictionary: {},
      files: [],
      fileErrors,
    };
  }

  return {
    ok: true,
    folderPath: resolved.dirPath,
    fileCount: loadedFiles.length,
    entryCount: mergedMap.size,
    overwrittenCount,
    files: loadedFiles,
    fileErrors,
    warning: fileErrors.length > 0 ? fileErrors.join(' | ') : '',
    updatedAt: new Date().toISOString(),
    dictionary: dictionaryObj,
  };
}

// CLI self-test mode (`node onedrive_glossary_server.js --check`)
if (process.argv.includes('--check')) {
  const snap = loadAndMergeKhoTuDien();
  console.log(
    JSON.stringify(
      {
        ok: snap.ok,
        folderPath: snap.folderPath,
        fileCount: snap.fileCount,
        entryCount: snap.entryCount,
        overwrittenCount: snap.overwrittenCount,
        files: snap.files,
        fileErrors: snap.fileErrors,
        error: snap.error || '',
        sampleEntries: Object.entries(snap.dictionary).slice(0, 8),
      },
      null,
      2
    )
  );
  process.exit(snap.ok ? 0 : 1);
}

const server = http.createServer((req, res) => {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type');
  res.setHeader('Cache-Control', 'no-store, no-cache, must-revalidate');

  if (req.method === 'OPTIONS') {
    res.writeHead(204);
    res.end();
    return;
  }

  const urlPath = (req.url || '/').split('?')[0];
  if (urlPath === '/health' || urlPath === '/ping') {
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify({ ok: true, service: 'kho-tu-dien-onedrive', port: PORT }));
    return;
  }

  if (urlPath === '/' || urlPath === '/glossary') {
    try {
      const payload = loadAndMergeKhoTuDien();
      res.writeHead(payload.ok ? 200 : 404, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify(payload));
    } catch (err) {
      res.writeHead(500, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(
        JSON.stringify({
          ok: false,
          error: `Lỗi không xác định khi đọc Kho Từ Điển: ${err && err.message ? err.message : String(err)}`,
          dictionary: {},
        })
      );
    }
    return;
  }

  res.writeHead(404, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify({ ok: false, error: 'Not found' }));
});

server.on('error', (err) => {
  if (err && err.code === 'EADDRINUSE') {
    // Already running in background!
    process.exit(0);
  }
  console.error('OneDrive Glossary Server error:', err);
  process.exit(1);
});

server.listen(PORT, '0.0.0.0', () => {
  console.log(`[Kho Từ Điển OneDrive] Listening on http://0.0.0.0:${PORT}/glossary`);
});
