import { readdirSync, readFileSync, statSync } from 'node:fs';
import { builtinModules } from 'node:module';
import { dirname, join, posix, relative, resolve } from 'node:path';
import ts from 'typescript';
import { describe, expect, it } from 'vitest';

const DESKTOP_ROOT = resolve(__dirname, '..', '..');
const NODE_BUILTINS = new Set<string>([
  ...builtinModules,
  ...builtinModules.map((m) => (m.startsWith('node:') ? m : `node:${m}`)),
]);

interface FileAnalysis {
  relPath: string;
  imports: string[];
  hasDynamicNonLiteralImport: boolean;
  accessesGlobalBridge: boolean;
  hasFrozenTodayMemo: boolean;
  callsGetTimezoneOffset: boolean;
  hasForbiddenScrollbarOverride: boolean;
}

interface CssFileAnalysis {
  relPath: string;
  sourceText: string;
}

const SCROLLBAR_OWNER_CSS = 'renderer/styles/tokens.css';
const FORBIDDEN_CSS_SCROLLBAR_RE =
  /\bscrollbar-(?:width|color|gutter)\b|::-webkit-scrollbar|\blp-mood-scrollbar\b/i;
const FORBIDDEN_TS_SCROLLBAR_CLASS_RE =
  /\[[^\]]*(?:scrollbar-(?:width|color|gutter)|::-webkit-scrollbar)[^\]]*\]|\blp-mood-scrollbar\b/i;
const FORBIDDEN_SCROLLBAR_STYLE_PROPS = new Set([
  'scrollbarWidth',
  'scrollbarColor',
  'scrollbarGutter',
  'scrollbar-width',
  'scrollbar-color',
  'scrollbar-gutter',
]);

function collectFilesWithExtensions(dir: string, exts: readonly string[]): string[] {
  const results: string[] = [];
  for (const entry of readdirSync(dir)) {
    if (entry === 'node_modules' || entry === 'out' || entry === 'dist' || entry === 'generated') {
      continue;
    }
    const full = join(dir, entry);
    const st = statSync(full);
    if (st.isDirectory()) {
      results.push(...collectFilesWithExtensions(full, exts));
    } else if (exts.some((ext) => full.endsWith(ext))) {
      results.push(full);
    }
  }
  return results;
}

function collectSourceFiles(dir: string): string[] {
  return collectFilesWithExtensions(dir, ['.ts', '.tsx']);
}

function collectCssFiles(dir: string): string[] {
  return collectFilesWithExtensions(dir, ['.css']);
}

function stripCssComments(sourceText: string): string {
  return sourceText.replace(/\/\*[\s\S]*?\*\//g, '');
}

export function checkCssScrollbarViolations(files: readonly CssFileAnalysis[]): string[] {
  const violations: string[] = [];
  let ownerSeen = false;

  for (const file of files) {
    const relPath = file.relPath.replace(/\\/g, '/');
    const stripped = stripCssComments(file.sourceText);

    if (relPath === SCROLLBAR_OWNER_CSS) {
      ownerSeen = true;
      if (!/@layer\s+base\s*\{[\s\S]*scrollbar-width\s*:\s*none\s*;/i.test(stripped)) {
        violations.push(
          `${relPath}: missing global @layer base scrollbar-width: none baseline`,
        );
      }
      if (
        !/\.lp-scrollbar-x\s*\{[^}]*scrollbar-width\s*:\s*auto\s*;/i.test(stripped) ||
        !/\.lp-scrollbar-x::-webkit-scrollbar\s*\{[^}]*width\s*:\s*0\s*;/i.test(stripped)
      ) {
        violations.push(
          `${relPath}: .lp-scrollbar-x must reset scrollbar-width: auto and keep vertical ::-webkit-scrollbar width: 0`,
        );
      }
      continue;
    }

    if (FORBIDDEN_CSS_SCROLLBAR_RE.test(stripped)) {
      violations.push(
        `${relPath}: ad-hoc scrollbar CSS is forbidden outside ${SCROLLBAR_OWNER_CSS}; rely on the global hidden baseline or use .lp-scrollbar-x for horizontal overflow`,
      );
    }
  }

  if (!ownerSeen) {
    violations.push(`Missing global scrollbar contract owner ${SCROLLBAR_OWNER_CSS}`);
  }

  return violations;
}

function isWindowOrGlobalIdentifier(node: ts.Expression): boolean {
  return ts.isIdentifier(node) && (node.text === 'window' || node.text === 'globalThis');
}

function isStaticStringName(expr: ts.Expression, target: string): boolean {
  if (ts.isStringLiteral(expr) || ts.isNoSubstitutionTemplateLiteral(expr)) {
    return expr.text === target;
  }
  return false;
}

export function analyzeSourceText(relPath: string, sourceText: string): FileAnalysis {
  const sf = ts.createSourceFile(
    relPath,
    sourceText,
    ts.ScriptTarget.Latest,
    true,
    relPath.endsWith('.tsx') ? ts.ScriptKind.TSX : ts.ScriptKind.TS,
  );
  const imports: string[] = [];
  let hasDynamicNonLiteralImport = false;
  let accessesGlobalBridge = false;
  let hasFrozenTodayMemo = false;
  let callsGetTimezoneOffset = false;
  let hasForbiddenScrollbarOverride = false;

  const visit = (node: ts.Node) => {
    if (
      (ts.isStringLiteral(node) ||
        ts.isNoSubstitutionTemplateLiteral(node) ||
        ts.isTemplateHead(node) ||
        ts.isTemplateMiddle(node) ||
        ts.isTemplateTail(node)) &&
      FORBIDDEN_TS_SCROLLBAR_CLASS_RE.test(node.text)
    ) {
      hasForbiddenScrollbarOverride = true;
    }
    if (
      ts.isPropertyAssignment(node) &&
      (ts.isIdentifier(node.name) || ts.isStringLiteral(node.name)) &&
      FORBIDDEN_SCROLLBAR_STYLE_PROPS.has(node.name.text)
    ) {
      hasForbiddenScrollbarOverride = true;
    }
    if (
      ts.isPropertyAccessExpression(node) &&
      FORBIDDEN_SCROLLBAR_STYLE_PROPS.has(node.name.text)
    ) {
      hasForbiddenScrollbarOverride = true;
    }
    if (
      ts.isCallExpression(node) &&
      ts.isPropertyAccessExpression(node.expression) &&
      node.expression.name.text === 'setProperty' &&
      node.arguments.length >= 1
    ) {
      const firstArg = node.arguments[0]!;
      if (
        (ts.isStringLiteral(firstArg) || ts.isNoSubstitutionTemplateLiteral(firstArg)) &&
        FORBIDDEN_SCROLLBAR_STYLE_PROPS.has(firstArg.text)
      ) {
        hasForbiddenScrollbarOverride = true;
      }
    }
    if (
      ts.isCallExpression(node) &&
      ts.isIdentifier(node.expression) &&
      node.expression.text === 'useMemo' &&
      node.arguments.length >= 2
    ) {
      const fnArg = node.arguments[0]!;
      const depsArg = node.arguments[1]!;
      if (
        ts.isArrayLiteralExpression(depsArg) &&
        depsArg.elements.length === 0 &&
        /getTodayLocalDateKey|formatLocalDateKey|dateKey\s*\(\s*new\s+Date/.test(
          fnArg.getText(sf),
        )
      ) {
        hasFrozenTodayMemo = true;
      }
    }
    if (
      ts.isCallExpression(node) &&
      ts.isPropertyAccessExpression(node.expression) &&
      node.expression.name.text === 'getTimezoneOffset'
    ) {
      callsGetTimezoneOffset = true;
    }

    if (ts.isImportDeclaration(node) && ts.isStringLiteral(node.moduleSpecifier)) {
      imports.push(node.moduleSpecifier.text);
    } else if (
      ts.isExportDeclaration(node) &&
      node.moduleSpecifier &&
      ts.isStringLiteral(node.moduleSpecifier)
    ) {
      imports.push(node.moduleSpecifier.text);
    } else if (
      ts.isImportTypeNode(node) &&
      ts.isLiteralTypeNode(node.argument) &&
      ts.isStringLiteral(node.argument.literal)
    ) {
      imports.push(node.argument.literal.text);
    } else if (
      ts.isCallExpression(node) &&
      node.expression.kind === ts.SyntaxKind.ImportKeyword
    ) {
      const firstArg = node.arguments[0];
      if (firstArg && (ts.isStringLiteral(firstArg) || ts.isNoSubstitutionTemplateLiteral(firstArg))) {
        imports.push(firstArg.text);
      } else {
        hasDynamicNonLiteralImport = true;
      }
    } else if (
      ts.isPropertyAccessExpression(node) &&
      node.name.text === 'lifeprism' &&
      isWindowOrGlobalIdentifier(node.expression)
    ) {
      accessesGlobalBridge = true;
    } else if (
      ts.isElementAccessExpression(node) &&
      isWindowOrGlobalIdentifier(node.expression) &&
      isStaticStringName(node.argumentExpression, 'lifeprism')
    ) {
      accessesGlobalBridge = true;
    } else if (
      ts.isVariableDeclaration(node) &&
      ts.isObjectBindingPattern(node.name) &&
      node.initializer &&
      isWindowOrGlobalIdentifier(node.initializer)
    ) {
      for (const el of node.name.elements) {
        const propName = el.propertyName
          ? ts.isIdentifier(el.propertyName) || ts.isStringLiteral(el.propertyName)
            ? el.propertyName.text
            : ''
          : ts.isIdentifier(el.name)
            ? el.name.text
            : '';
        if (propName === 'lifeprism') {
          accessesGlobalBridge = true;
        }
      }
    }
    ts.forEachChild(node, visit);
  };
  visit(sf);

  return {
    relPath: relPath.replace(/\\/g, '/'),
    imports,
    hasDynamicNonLiteralImport,
    accessesGlobalBridge,
    hasFrozenTodayMemo,
    callsGetTimezoneOffset,
    hasForbiddenScrollbarOverride,
  };
}

function normalizeResolvedDesktopPath(rawPosix: string): string {
  const norm = posix.normalize(rawPosix.replace(/\\/g, '/')).replace(/^\/+/, '');
  return norm.replace(/\.(?:[cm]?js|tsx?|d\.ts)$/i, '');
}

function resolveImportToDesktopRel(fromRel: string, spec: string): string | null {
  if (spec.startsWith('@bridge/')) {
    return normalizeResolvedDesktopPath(`bridge/${spec.slice('@bridge/'.length)}`);
  }
  if (spec.startsWith('@renderer/')) {
    return normalizeResolvedDesktopPath(`renderer/${spec.slice('@renderer/'.length)}`);
  }
  if (spec.startsWith('.')) {
    const resolved = resolve(DESKTOP_ROOT, dirname(fromRel), spec);
    const rel = relative(DESKTOP_ROOT, resolved).replace(/\\/g, '/');
    return normalizeResolvedDesktopPath(rel);
  }
  return null;
}

function classifyRendererModule(relPath: string): string | null {
  if (!relPath.startsWith('renderer/')) return null;
  const parts = relPath.split('/');
  const area = parts[1];
  if (area === 'features' && parts[2]) return `features/${parts[2]}`;
  if (area === 'spaces' && parts[2]) return `spaces/${parts[2]}`;
  if (area === 'app' || area === 'platform' || area === 'shared') return area;
  return null;
}

function isNodeBuiltinSpecifier(spec: string): boolean {
  if (spec.startsWith('node:')) return true;
  const rootPkg = spec.split('/')[0] ?? '';
  return NODE_BUILTINS.has(spec) || NODE_BUILTINS.has(rootPkg);
}

export function checkArchitectureViolations(files: readonly FileAnalysis[]): string[] {
  const violations: string[] = [];
  const moduleGraph = new Map<string, Set<string>>();

  for (const file of files) {
    const { relPath, imports, hasDynamicNonLiteralImport, accessesGlobalBridge } = file;
    const isBridge = relPath.startsWith('bridge/');
    const isMain = relPath.startsWith('main/');
    const isPreload = relPath.startsWith('preload/');
    const isRenderer = relPath.startsWith('renderer/');
    const fromMod = classifyRendererModule(relPath);

    if (accessesGlobalBridge && relPath !== 'renderer/platform/bridge.ts') {
      violations.push(
        `${relPath}: direct window.lifeprism access is forbidden outside renderer/platform/bridge.ts`,
      );
    }

    if ((isRenderer || isBridge) && hasDynamicNonLiteralImport) {
      violations.push(
        `${relPath}: non-literal dynamic import() is forbidden in renderer/bridge to preserve static boundary checks`,
      );
    }

    if (
      isRenderer &&
      relPath !== 'renderer/shared/time.ts' &&
      file.hasFrozenTodayMemo
    ) {
      violations.push(
        `${relPath}: freezing today's local date inside useMemo(..., []) breaks tray midnight rollover; use useToday() from @renderer/shared/time`,
      );
    }

    if (
      isRenderer &&
      relPath !== 'renderer/shared/time.ts' &&
      file.callsGetTimezoneOffset
    ) {
      violations.push(
        `${relPath}: manual getTimezoneOffset() arithmetic is forbidden outside renderer/shared/time.ts`,
      );
    }

    if (isRenderer && file.hasForbiddenScrollbarOverride) {
      violations.push(
        `${relPath}: ad-hoc scrollbar styling is forbidden outside ${SCROLLBAR_OWNER_CSS}; rely on the global hidden baseline or use .lp-scrollbar-x for horizontal overflow`,
      );
    }

    for (const spec of imports) {
      const targetRel = resolveImportToDesktopRel(relPath, spec);

      if (isBridge) {
        if (spec === 'electron' || spec === 'react' || isNodeBuiltinSpecifier(spec)) {
          violations.push(`${relPath}: bridge must not import ${spec}`);
        }
        if (targetRel && !targetRel.startsWith('bridge/')) {
          violations.push(`${relPath}: bridge must not import outer layer ${targetRel}`);
        }
      }

      if (isMain && targetRel && (targetRel.startsWith('preload/') || targetRel.startsWith('renderer/'))) {
        violations.push(`${relPath}: main must not import ${targetRel}`);
      }

      if (isPreload && targetRel && (targetRel.startsWith('main/') || targetRel.startsWith('renderer/'))) {
        violations.push(`${relPath}: preload must not import ${targetRel}`);
      }

      if (isRenderer) {
        if (spec === 'electron' || isNodeBuiltinSpecifier(spec)) {
          violations.push(`${relPath}: renderer must not import Node/Electron module ${spec}`);
        }
        if (targetRel && (targetRel.startsWith('main/') || targetRel.startsWith('preload/'))) {
          violations.push(`${relPath}: renderer must not import ${targetRel}`);
        }

        if (fromMod && targetRel && targetRel.startsWith('renderer/')) {
          const toMod = classifyRendererModule(targetRel);
          if (toMod && toMod !== fromMod) {
            if (!moduleGraph.has(fromMod)) moduleGraph.set(fromMod, new Set());
            moduleGraph.get(fromMod)!.add(toMod);

            // Enforce strict layered direction: app -> spaces -> features -> platform -> bridge; shared at bottom.
            if (fromMod === 'shared') {
              violations.push(`${relPath}: shared must not import ${toMod} (${spec})`);
            }
            if (fromMod === 'platform' && toMod !== 'shared') {
              violations.push(`${relPath}: platform must not import ${toMod} (${spec})`);
            }
            if (fromMod.startsWith('features/') && (toMod === 'app' || toMod.startsWith('spaces/'))) {
              violations.push(`${relPath}: feature ${fromMod} must not import upper layer ${toMod}`);
            }
            if (fromMod.startsWith('spaces/') && toMod === 'app') {
              violations.push(`${relPath}: space ${fromMod} must not import app (${spec})`);
            }
            if (fromMod.startsWith('spaces/') && toMod.startsWith('spaces/')) {
              violations.push(`${relPath}: space ${fromMod} must not cross-import space ${toMod}`);
            }

            const canvasHost = ['spaces/home', 'spaces/report', 'features/canvas'].includes(fromMod);
            if (canvasHost && toMod.startsWith('features/') && toMod !== 'features/canvas') {
              violations.push(
                `${relPath}: canvas hosts must receive providers through the widget registry (${spec})`,
              );
            }

            // Cross-feature / space-to-feature imports MUST use public barrel (`index.ts`)
            // and `module.ts` is importable ONLY by `renderer/app/catalog.ts` (P2-01)!
            if (toMod.startsWith('features/')) {
              const remainder = targetRel.slice(`renderer/${toMod}`.length).replace(/^\//, '');
              const isPublicBarrel = remainder === '' || remainder === 'index';
              const isCatalogModuleEntry =
                relPath === 'renderer/app/catalog.ts' && remainder === 'module';
              if (!isPublicBarrel && !isCatalogModuleEntry) {
                violations.push(
                  `${relPath}: cross-module deep private import into ${toMod} (${spec}); import public index instead`,
                );
              }
            }

            if (toMod.startsWith('spaces/')) {
              const remainder = targetRel.slice(`renderer/${toMod}`.length).replace(/^\//, '');
              const isCatalogModuleEntry =
                relPath === 'renderer/app/catalog.ts' && remainder === 'module';
              if (!isCatalogModuleEntry) {
                violations.push(
                  `${relPath}: only renderer/app/catalog.ts may import space module ${toMod} (${spec})`,
                );
              }
            }

            // Platform bridge & business adapters belong strictly to their owners.
            if (toMod === 'platform') {
              const targetFile = targetRel.replace(/^renderer\/platform\//, '');
              if (targetFile === 'bridge' || targetFile === 'bridge/index') {
                violations.push(`${relPath}: only renderer/platform/* may import platform/bridge`);
              }
              if (targetFile === 'diaryAdapter' && fromMod !== 'features/diary') {
                violations.push(`${relPath}: only features/diary may import platform/diaryAdapter`);
              }
              if (targetFile === 'mediaAdapter' && fromMod !== 'features/media') {
                violations.push(`${relPath}: only features/media may import platform/mediaAdapter`);
              }
              if (targetFile === 'moodAdapter' && fromMod !== 'features/mood') {
                violations.push(`${relPath}: only features/mood may import platform/moodAdapter`);
              }
            }
          }
        }
      }
    }
  }

  // Detect direct and indirect module-level cycles via DFS.
  const visiting = new Set<string>();
  const visited = new Set<string>();
  const stack: string[] = [];

  const dfs = (node: string) => {
    visiting.add(node);
    stack.push(node);
    for (const next of moduleGraph.get(node) ?? []) {
      if (visiting.has(next)) {
        const cycleStart = stack.indexOf(next);
        const cycle = [...stack.slice(cycleStart), next].join(' -> ');
        violations.push(`Circular module dependency detected: ${cycle}`);
      } else if (!visited.has(next)) {
        dfs(next);
      }
    }
    stack.pop();
    visiting.delete(node);
    visited.add(node);
  };

  for (const node of moduleGraph.keys()) {
    if (!visited.has(node)) {
      dfs(node);
    }
  }

  return violations;
}

describe('Desktop architecture dependency boundaries (P2-01 / AR-01)', () => {
  it('enforces all layering, public-entry, preload-isolation, and acyclic rules across desktop/', () => {
    const roots = ['bridge', 'main', 'preload', 'renderer'];
    const allFiles: FileAnalysis[] = [];
    for (const root of roots) {
      for (const fullPath of collectSourceFiles(join(DESKTOP_ROOT, root))) {
        const rel = relative(DESKTOP_ROOT, fullPath).replace(/\\/g, '/');
        allFiles.push(analyzeSourceText(rel, readFileSync(fullPath, 'utf-8')));
      }
    }
    expect(allFiles.length).toBeGreaterThan(15);
    const violations = checkArchitectureViolations(allFiles);
    expect(violations).toEqual([]);
  });

  it('AR-01: catches every known bypass vector (import() types, non-literal dynamic import, alias traversal, .js adapters, bare Node builtins, bracket/destructure bridge, non-catalog module.ts, reverse main/preload)', () => {
    const synthetic: FileAnalysis[] = [
      analyzeSourceText(
        'renderer/spaces/home/BadHome.tsx',
        [
          `type T = import('@renderer/features/diary/editorSession').DiaryEditorSession;`,
          `const a = window['lifeprism'];`,
          `const { lifeprism } = globalThis;`,
          `export type { T }; export { a, lifeprism };`,
        ].join('\n'),
      ),
      analyzeSourceText(
        'renderer/features/diary/BadDiary.ts',
        [
          `import fs from 'fs';`,
          `import { getDesktopBridge } from '@renderer/platform/bridge';`,
          `const dyn = (p: string) => import(p);`,
          `export { fs, getDesktopBridge, dyn };`,
        ].join('\n'),
      ),
      analyzeSourceText(
        'renderer/features/media/BadTraversal.ts',
        [
          `import { x } from '@renderer/features/media/../diary/editorSession';`,
          `import { diaryAdapter } from '@renderer/platform/diaryAdapter.js';`,
          `export { x, diaryAdapter };`,
        ].join('\n'),
      ),
      analyzeSourceText(
        'renderer/app/AppShell.tsx',
        `import { diaryModule } from '@renderer/features/diary/module';\nexport { diaryModule };`,
      ),
      analyzeSourceText(
        'preload/bad.ts',
        `import { LocalApiClient } from '../main/localApiClient';\nexport { LocalApiClient };`,
      ),
      analyzeSourceText(
        'main/bad.ts',
        `import { AppShell } from '../renderer/app/AppShell';\nexport { AppShell };`,
      ),
      analyzeSourceText(
        'renderer/features/diary/FrozenToday.tsx',
        [
          `import { useMemo } from 'react';`,
          `import { getTodayLocalDateKey } from '@renderer/shared/time';`,
          `export function Bad() { const today = useMemo(() => getTodayLocalDateKey(), []); const off = new Date().getTimezoneOffset(); return String(today) + off; }`,
        ].join('\n'),
      ),
    ];

    const violations = checkArchitectureViolations(synthetic);
    expect(violations.some((v) => v.includes('deep private import into features/diary'))).toBe(true);
    expect(violations.some((v) => v.includes('through the widget registry'))).toBe(true);
    expect(violations.some((v) => v.includes('window.lifeprism'))).toBe(true);
    expect(violations.some((v) => v.includes('Node/Electron module fs'))).toBe(true);
    expect(violations.some((v) => v.includes('only renderer/platform/* may import platform/bridge'))).toBe(true);
    expect(violations.some((v) => v.includes('non-literal dynamic import()'))).toBe(true);
    expect(violations.some((v) => v.includes('only features/diary may import platform/diaryAdapter'))).toBe(true);
    expect(violations.some((v) => v.includes('AppShell.tsx') && v.includes('deep private import'))).toBe(true);
    expect(violations.some((v) => v.includes('preload/bad.ts: preload must not import main/'))).toBe(true);
    expect(violations.some((v) => v.includes('main/bad.ts: main must not import renderer/'))).toBe(true);
    expect(violations.some((v) => v.includes('FrozenToday.tsx') && v.includes('useToday()'))).toBe(true);
    expect(violations.some((v) => v.includes('FrozenToday.tsx') && v.includes('getTimezoneOffset()'))).toBe(true);
  });

  it('enforces single-source scrollbar ownership in renderer/styles/tokens.css across all renderer CSS and TSX files', () => {
    const cssFiles: CssFileAnalysis[] = collectCssFiles(join(DESKTOP_ROOT, 'renderer')).map(
      (fullPath) => ({
        relPath: relative(DESKTOP_ROOT, fullPath).replace(/\\/g, '/'),
        sourceText: readFileSync(fullPath, 'utf-8'),
      }),
    );
    expect(cssFiles.length).toBeGreaterThan(5);
    expect(checkCssScrollbarViolations(cssFiles)).toEqual([]);
  });

  it('catches ad-hoc scrollbar CSS/TSX bypass vectors while allowing comments and .lp-scrollbar-x', () => {
    const validTokensCss = readFileSync(join(DESKTOP_ROOT, SCROLLBAR_OWNER_CSS), 'utf-8');
    const cssViolations = checkCssScrollbarViolations([
      { relPath: SCROLLBAR_OWNER_CSS, sourceText: validTokensCss },
      {
        relPath: 'renderer/features/demo/badThin.css',
        sourceText: '.box { overflow: auto; scrollbar-width: thin; }',
      },
      {
        relPath: 'renderer/features/demo/badWebkit.css',
        sourceText: '.box::-webkit-scrollbar { width: 6px; }',
      },
      {
        relPath: 'renderer/features/demo/badColor.css',
        sourceText: '.box { scrollbar-color: gray transparent; }',
      },
      {
        relPath: 'renderer/features/demo/okComment.css',
        sourceText: '/* scrollbar-width: none is owned by tokens.css */\n.box { overflow: auto; }',
      },
    ]);
    expect(cssViolations.some((v) => v.includes('badThin.css'))).toBe(true);
    expect(cssViolations.some((v) => v.includes('badWebkit.css'))).toBe(true);
    expect(cssViolations.some((v) => v.includes('badColor.css'))).toBe(true);
    expect(cssViolations.some((v) => v.includes('okComment.css'))).toBe(false);

    const tsViolations = checkArchitectureViolations([
      analyzeSourceText(
        'renderer/features/demo/BadScrollbar.tsx',
        `export const Bad1 = () => <div className="overflow-auto [scrollbar-width:thin]" />;`,
      ),
      analyzeSourceText(
        'renderer/features/demo/BadWebkitTw.tsx',
        `export const Bad2 = () => <div className="overflow-auto [&::-webkit-scrollbar]:w-2" />;`,
      ),
      analyzeSourceText(
        'renderer/features/demo/BadInlineStyle.tsx',
        `export const Bad3 = () => <div style={{ scrollbarWidth: 'thin' }} />;`,
      ),
      analyzeSourceText(
        'renderer/features/demo/BadDomStyle.ts',
        `export function bad4(el: HTMLElement) { el.style.setProperty('scrollbar-width', 'thin'); }`,
      ),
      analyzeSourceText(
        'renderer/features/demo/BadLegacyClass.tsx',
        `export const Bad5 = () => <div className="overflow-y-auto lp-mood-scrollbar" />;`,
      ),
      analyzeSourceText(
        'renderer/features/demo/GoodHorizontal.tsx',
        `export const Good = () => <div className="overflow-x-auto lp-scrollbar-x" />;`,
      ),
    ]);
    expect(tsViolations.some((v) => v.includes('BadScrollbar.tsx'))).toBe(true);
    expect(tsViolations.some((v) => v.includes('BadWebkitTw.tsx'))).toBe(true);
    expect(tsViolations.some((v) => v.includes('BadInlineStyle.tsx'))).toBe(true);
    expect(tsViolations.some((v) => v.includes('BadDomStyle.ts'))).toBe(true);
    expect(tsViolations.some((v) => v.includes('BadLegacyClass.tsx'))).toBe(true);
    expect(tsViolations.some((v) => v.includes('GoodHorizontal.tsx'))).toBe(false);
  });
});
