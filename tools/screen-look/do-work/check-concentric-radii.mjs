#!/usr/bin/env node
// tools/screen-look/do-work/check-concentric-radii.mjs
//
// Automated Concentric Corner Radius Gate (Rule 20 — Jibran Dec 20, 2026 11:35 AM CST).
// Enforces:
//   1. Equal corner inset prerequisite (px == py == p) on Swift icon-tile rows and nested containers.
//   2. Exact concentric math: R_inner = max(0, R_outer - p) / R_outer = R_inner + p, continuous curvature.
//   3. macOS 26 Tahoe Settings window-vs-sidebar concentricity:
//      - NSWindow must set `.fullSizeContentView` + `toolbarStyle = .unified` BEFORE attaching `contentViewController`
//        (prevents the -10pt vertical shift that broke 26pt -> 18pt floating sidebar concentricity).
//      - Headless/static Settings window + floating sidebar previews must satisfy 26 - 8 = 18 concentric math
//        (never hardcoded 14pt outer + 10pt inset + 12pt inner).
//   4. Web/TSX dropdowns & menus with `data-dropdown-content` / `data-dropdown-submenu` / `data-slot="menu-popup"`
//      must declare `data-corner-holder` so nested items follow `--sl-radius-inner` / `--corner-in`.
//
// Usage:
//   node check-concentric-radii.mjs <file-or-dir> [...]
//   Exit 0 on pass, exit 1 with `<file>:<line>: <rule-id>: <detail>` on any violation.

import { readFileSync, readdirSync, statSync } from 'node:fs';
import { extname, join, resolve } from 'node:path';

const ALLOWED_EXTS = new Set(['.swift', '.css', '.tsx', '.jsx']);
const SKIP_DIRS = new Set(['.git', '.build', 'node_modules', 'target', 'dist', 'build']);

export function collectFiles(inputs) {
  const out = [];
  for (const raw of inputs) {
    const abs = resolve(raw);
    const st = statSync(abs);
    if (st.isFile()) {
      if (ALLOWED_EXTS.has(extname(abs))) out.push(abs);
    } else if (st.isDirectory()) {
      for (const entry of readdirSync(abs)) {
        if (SKIP_DIRS.has(entry)) continue;
        out.push(...collectFiles([join(abs, entry)]));
      }
    }
  }
  return out;
}

function lineNumberAt(text, index) {
  return text.slice(0, index).split('\n').length;
}

export function checkSource(filePath, text) {
  const findings = [];
  const ext = extname(filePath);

  if (ext === '.swift') {
    // Rule 1: Icon-tile row with asymmetric `.padding(.horizontal, X)` and `.padding(.vertical, Y)` (X != Y)
    // followed by a rounded row background (Screenshot 2 regression).
    const iconRowRe = /SettingsSidebarIconTile\s*\([\s\S]{0,600}?\.padding\(\s*\.horizontal\s*,\s*(\d+(?:\.\d+)?)\s*\)\s*\.padding\(\s*\.vertical\s*,\s*(\d+(?:\.\d+)?)\s*\)/g;
    for (const m of text.matchAll(iconRowRe)) {
      const px = Number(m[1]);
      const py = Number(m[2]);
      if (Math.abs(px - py) > 0.5) {
        findings.push({
          file: filePath,
          line: lineNumberAt(text, m.index),
          rule: 'concentric-asymmetric-icon-row-inset',
          message: `Icon-tile row uses asymmetric corner padding (.horizontal=${px}, .vertical=${py}); set equal .leading and .vertical inset (px == py) and compute outer radius via Theme.Radius.concentricOuter(inner:inset:).`,
        });
      }
    }

    // Rule 2: NSWindow(contentViewController:) followed by `.styleMask = ...fullSizeContentView` + `.toolbarStyle = .unified`
    // (Screenshot 1 live macOS 26 Tahoe regression: shifts NavigationSplitView by -10pt, breaking 26->18 concentricity).
    const lateStyleMaskRe = /NSWindow\(\s*contentViewController\s*:[\s\S]{0,600}?\.styleMask\s*=[^\n]*fullSizeContentView[\s\S]{0,600}?\.toolbarStyle\s*=\s*\.unified/g;
    for (const m of text.matchAll(lateStyleMaskRe)) {
      findings.push({
        file: filePath,
        line: lineNumberAt(text, m.index),
        rule: 'concentric-tahoe-late-window-stylemask',
        message: 'NSWindow(contentViewController:) mutates .styleMask (.fullSizeContentView) and .toolbarStyle (.unified) AFTER attaching contentViewController; initialize NSWindow(contentRect:styleMask:backing:defer:) and toolbarStyle BEFORE attaching contentViewController.',
      });
    }

    // Rule 3: Explicit raw `cornerRadius: N` inside `.clipShape(RoundedRectangle(cornerRadius: 14, ...))` paired with `SettingsSidebarColumn`
    // (Screenshot 1 headless regression: 14 - 10 != 12).
    const badHeadlessRe = /SettingsSidebarColumn\s*\([\s\S]{0,1200}?\.clipShape\(\s*RoundedRectangle\(\s*cornerRadius\s*:\s*14\b/g;
    for (const m of text.matchAll(badHeadlessRe)) {
      findings.push({
        file: filePath,
        line: lineNumberAt(text, m.index),
        rule: 'concentric-tahoe-window-sidebar-mismatch',
        message: 'Settings window preview uses hardcoded 14pt window radius around SettingsSidebarColumn; use Theme.Radius.tahoeWindow (26pt), Theme.Radius.tahoeSidebarInset (8pt), and Theme.Radius.tahoeSidebar (18pt).',
      });
    }

    // Rule 4: Raw arithmetic `Theme.Radius.<token> - <N>` instead of `Theme.Radius.concentricInner(outer:inset:)`.
    const rawSubRe = /Theme\.Radius\.[a-zA-Z0-9_]+\s*-\s*\d+(?:\.\d+)?/g;
    for (const m of text.matchAll(rawSubRe)) {
      findings.push({
        file: filePath,
        line: lineNumberAt(text, m.index),
        rule: 'concentric-use-helper',
        message: `Raw radius subtraction "${m[0]}" found; use Theme.Radius.concentricInner(outer:inset:).`,
      });
    }
  }

  if (ext === '.tsx' || ext === '.jsx') {
    // Rule 5: Dropdown/Menu popovers must declare `data-corner-holder` so nested options follow `--sl-radius-inner`.
    // Match JSX attribute declarations only (preceded by whitespace, not inside `[...]` selector strings).
    const popoverRe = /(?:^|[\s\n])(data-dropdown-content|data-dropdown-submenu|data-slot="menu-popup")(?=\s|=|>)/g;
    for (const m of text.matchAll(popoverRe)) {
      const windowStart = Math.max(0, m.index - 220);
      const windowEnd = Math.min(text.length, m.index + 260);
      const snippet = text.slice(windowStart, windowEnd);
      if (!snippet.includes('data-corner-holder')) {
        findings.push({
          file: filePath,
          line: lineNumberAt(text, m.index),
          rule: 'concentric-missing-corner-holder',
          message: `Popover/menu container "${m[1]}" is missing data-corner-holder for concentric item radii.`,
        });
      }
    }
  }

  if (ext === '.css') {
    // Rule 6: `nested-corners.css` must define `--sl-radius-inner` using `max(0px, calc(...))`.
    if (filePath.endsWith('nested-corners.css') && !text.includes('--sl-radius-inner:')) {
      findings.push({
        file: filePath,
        line: 1,
        rule: 'concentric-missing-css-token',
        message: 'nested-corners.css must expose canonical --sl-radius-inner: max(0px, calc(var(--sl-radius-outer) - var(--sl-inset))).',
      });
    }
  }

  return findings;
}

export function runCheck(inputs) {
  const files = collectFiles(inputs);
  const allFindings = [];
  for (const f of files) {
    const text = readFileSync(f, 'utf8');
    allFindings.push(...checkSource(f, text));
  }
  return { filesChecked: files.length, findings: allFindings };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const args = process.argv.slice(2);
  if (args.length === 0) {
    console.error('Usage: node check-concentric-radii.mjs <file-or-dir> [...]');
    process.exit(2);
  }
  const { filesChecked, findings } = runCheck(args);
  if (findings.length > 0) {
    for (const f of findings) {
      console.error(`${f.file}:${f.line}: ${f.rule}: ${f.message}`);
    }
    console.error(`FAIL: ${findings.length} concentricity violation(s) across ${filesChecked} file(s).`);
    process.exit(1);
  }
  console.log(`PASS: 0 concentricity violations across ${filesChecked} file(s).`);
}
