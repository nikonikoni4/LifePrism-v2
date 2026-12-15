import type { CoreValue, ValueFilament } from './types';
import {
  DEPTH_ZOOM_LEVELS,
  type DepthLayer,
  type Vec2,
  type ViewportSize,
  isCompactViewport,
  projectWorldToScreen,
} from './spatialEngine';

export interface CanvasRenderState {
  camera: { x: number; y: number; zoom: number };
  viewport: ViewportSize;
  timeSeconds: number;
  pointer: Vec2 | null;
  depth: DepthLayer;
  values: CoreValue[];
  filaments: ValueFilament[];
  activeValue: CoreValue | null;
  activeScenarioId: string | null;
  hoveredValueId: string | null;
  hoveredScenarioId: string | null;
  l1ScreenPositions: Record<string, Vec2>;
  l2ScreenPositions: Record<string, Vec2>;
}

interface DustGrain {
  x: number;
  y: number;
  depth: number;
  radius: number;
  alpha: number;
}

const DUST_GRAINS: DustGrain[] = Array.from({ length: 54 }, (_, i) => {
  const s1 = Math.sin(i * 12.9898) * 43758.5453;
  const s2 = Math.sin(i * 78.233 + 1.7) * 43758.5453;
  const s3 = Math.sin(i * 37.719 + 4.3) * 43758.5453;
  const r1 = s1 - Math.floor(s1);
  const r2 = s2 - Math.floor(s2);
  const r3 = s3 - Math.floor(s3);
  const layer = i % 3;
  return {
    x: (r1 - 0.5) * 1800,
    y: (r2 - 0.5) * 1200,
    depth: layer === 0 ? 0.32 : layer === 1 ? 0.62 : 1.05,
    radius: layer === 0 ? 0.9 : layer === 1 ? 1.25 : 1.6,
    alpha: 0.06 + r3 * 0.11,
  };
});

export function renderSpatialField(
  ctx: CanvasRenderingContext2D,
  state: CanvasRenderState,
): void {
  const {
    camera,
    viewport,
    timeSeconds,
    pointer,
    depth,
    values,
    filaments,
    activeValue,
    activeScenarioId,
    hoveredValueId,
    hoveredScenarioId,
    l1ScreenPositions,
    l2ScreenPositions,
  } = state;

  const { width, height } = viewport;
  ctx.clearRect(0, 0, width, height);

  const originScreen = projectWorldToScreen({ x: 0, y: 0 }, camera, viewport, 0.85);
  const macroFade = Math.max(0, Math.min(1, 1.55 - (camera.zoom - DEPTH_ZOOM_LEVELS.l1) * 1.15));

  if (macroFade > 0.01) {
    ctx.save();
    const baseRadii = isCompactViewport(viewport) ? [120, 225, 340] : [185, 345, 520];
    baseRadii.forEach((r, idx) => {
      const scaledR = r * camera.zoom * 0.95;
      ctx.beginPath();
      ctx.arc(originScreen.x, originScreen.y, scaledR, 0, Math.PI * 2);
      ctx.strokeStyle = `rgba(28, 25, 23, ${(0.072 - idx * 0.014) * macroFade})`;
      ctx.lineWidth = 1;
      if (idx === 1) {
        ctx.setLineDash([2, 8]);
      } else {
        ctx.setLineDash([]);
      }
      ctx.stroke();
    });

    ctx.setLineDash([]);
    const tickR = (baseRadii[1] ?? 345) * camera.zoom * 0.95;
    ctx.strokeStyle = `rgba(28, 25, 23, ${0.11 * macroFade})`;
    ctx.lineWidth = 1;
    for (let deg = 0; deg < 360; deg += 45) {
      const rad = (deg * Math.PI) / 180;
      const len = deg % 90 === 0 ? 8 : 4;
      ctx.beginPath();
      ctx.moveTo(
        originScreen.x + Math.cos(rad) * (tickR - len),
        originScreen.y + Math.sin(rad) * (tickR - len),
      );
      ctx.lineTo(
        originScreen.x + Math.cos(rad) * (tickR + len),
        originScreen.y + Math.sin(rad) * (tickR + len),
      );
      ctx.stroke();
    }

    ctx.strokeStyle = `rgba(28, 25, 23, ${0.042 * macroFade})`;
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(originScreen.x - 420 * camera.zoom, originScreen.y);
    ctx.lineTo(originScreen.x + 420 * camera.zoom, originScreen.y);
    ctx.moveTo(originScreen.x, originScreen.y - 260 * camera.zoom);
    ctx.lineTo(originScreen.x, originScreen.y + 260 * camera.zoom);
    ctx.stroke();
    ctx.restore();
  }

  ctx.save();
  for (let i = 0; i < DUST_GRAINS.length; i++) {
    const g = DUST_GRAINS[i];
    if (!g) continue;
    const driftX = Math.sin(timeSeconds * 0.18 + i) * 6;
    const driftY = Math.cos(timeSeconds * 0.14 + i * 1.3) * 5;
    const p = projectWorldToScreen(
      { x: g.x + driftX, y: g.y + driftY },
      camera,
      viewport,
      g.depth,
    );
    if (p.x < -12 || p.x > width + 12 || p.y < -12 || p.y > height + 12) continue;

    ctx.beginPath();
    ctx.arc(p.x, p.y, g.radius, 0, Math.PI * 2);
    ctx.fillStyle = activeValue
      ? `rgba(${activeValue.haloRgb}, ${g.alpha * 1.05})`
      : `rgba(68, 64, 60, ${g.alpha * 1.15})`;
    ctx.fill();
  }
  ctx.restore();

  if (macroFade > 0.02) {
    ctx.save();
    for (const f of filaments) {
      const a = l1ScreenPositions[f.from];
      const b = l1ScreenPositions[f.to];
      if (!a || !b) continue;

      const isHighlighted = hoveredValueId === f.from || hoveredValueId === f.to;
      const isDimmed = hoveredValueId !== null && !isHighlighted;
      const highlightOwner = hoveredValueId
        ? values.find((v) => v.id === hoveredValueId)
        : null;

      const midX = (a.x + b.x) * 0.5;
      const midY = (a.y + b.y) * 0.5;
      const dx = b.x - a.x;
      const dy = b.y - a.y;
      const curve = 0.09 * f.tension;
      const ctrlX = midX - dy * curve;
      const ctrlY = midY + dx * curve;

      ctx.beginPath();
      ctx.moveTo(a.x, a.y);
      ctx.quadraticCurveTo(ctrlX, ctrlY, b.x, b.y);

      if (isHighlighted && highlightOwner) {
        ctx.strokeStyle = `rgba(${highlightOwner.haloRgb}, ${0.42 * macroFade})`;
        ctx.lineWidth = 1.25;
      } else {
        const baseAlpha = isDimmed ? 0.045 : 0.125;
        ctx.strokeStyle = `rgba(41, 37, 36, ${baseAlpha * macroFade})`;
        ctx.lineWidth = 0.95;
      }
      ctx.stroke();
    }
    ctx.restore();
  }

  const l2Progress = Math.max(
    0,
    Math.min(1, (camera.zoom - (DEPTH_ZOOM_LEVELS.l1 + 0.25)) / (DEPTH_ZOOM_LEVELS.l2 - 1.25)),
  );

  if (activeValue && l2Progress > 0.01) {
    const anchor = l1ScreenPositions[activeValue.id];
    if (anchor) {
      ctx.save();

      const discR = isCompactViewport(viewport) ? 86 : 148;
      ctx.beginPath();
      ctx.arc(anchor.x, anchor.y, discR * (0.82 + 0.18 * l2Progress), 0, Math.PI * 2);
      ctx.fillStyle = `rgba(${activeValue.haloRgb}, ${0.032 * l2Progress})`;
      ctx.fill();

      const breath = Math.sin(timeSeconds * 0.85) * 3.5;
      const ringRadii = isCompactViewport(viewport)
        ? [56 + breath * 0.4, 96 - breath * 0.3]
        : [106 + breath * 0.5, 178 - breath * 0.35, 290 + breath * 0.25];

      ringRadii.forEach((radius, idx) => {
        ctx.beginPath();
        ctx.arc(anchor.x, anchor.y, radius * (0.78 + 0.22 * l2Progress), 0, Math.PI * 2);
        const alpha = (idx === 0 ? 0.2 : idx === 1 ? 0.11 : 0.055) * l2Progress;
        ctx.strokeStyle = `rgba(${activeValue.haloRgb}, ${alpha})`;
        ctx.lineWidth = idx === 0 ? 1.05 : 0.85;
        if (idx === 2) ctx.setLineDash([2, 10]);
        else ctx.setLineDash([]);
        ctx.stroke();
      });

      ctx.setLineDash([]);
      if (isCompactViewport(viewport) && depth === 'l2') {
        const points = [
          anchor,
          ...activeValue.scenarios.map((sc) => l2ScreenPositions[sc.id]).filter(Boolean),
        ];
        for (let i = 0; i < points.length - 1; i++) {
          const from = points[i];
          const to = points[i + 1];
          if (!from || !to) continue;
          const topPad = i === 0 ? 78 : 42;
          const bottomPad = 42;
          const y1 = from.y + topPad;
          const y2 = to.y - bottomPad;
          if (y2 <= y1 + 4) continue;

          ctx.beginPath();
          ctx.moveTo(from.x, y1);
          ctx.lineTo(to.x, y2);
          ctx.strokeStyle = `rgba(${activeValue.haloRgb}, ${0.24 * l2Progress})`;
          ctx.lineWidth = 0.9;
          ctx.stroke();

          ctx.beginPath();
          ctx.arc(to.x, y2, 1.8, 0, Math.PI * 2);
          ctx.fillStyle = `rgba(${activeValue.haloRgb}, ${0.52 * l2Progress})`;
          ctx.fill();
        }
      } else {
        activeValue.scenarios.forEach((sc, idx) => {
          const scPos = l2ScreenPositions[sc.id];
          if (!scPos) return;

          const isFocused = activeScenarioId === sc.id;
          const isHovered = hoveredScenarioId === sc.id;
          const isOtherFocused = depth === 'focus' && !isFocused;

          if (isCompactViewport(viewport) && isOtherFocused) return;

          const dx = scPos.x - anchor.x;
          const dy = scPos.y - anchor.y;
          const dist = Math.hypot(dx, dy);
          if (dist < 10) return;

          const startInset =
            depth === 'focus'
              ? isCompactViewport(viewport)
                ? 44
                : 62
              : isCompactViewport(viewport)
                ? 56
                : 102;
          const endInset = isFocused
            ? isCompactViewport(viewport)
              ? 126
              : 148
            : isCompactViewport(viewport)
              ? 52
              : 112;
          const ux = dx / dist;
          const uy = dy / dist;

          const sx = anchor.x + ux * Math.min(startInset, dist * 0.32);
          const sy = anchor.y + uy * Math.min(startInset, dist * 0.32);
          const ex = scPos.x - ux * Math.min(endInset, dist * 0.42);
          const ey = scPos.y - uy * Math.min(endInset, dist * 0.42);

          const midX = (sx + ex) * 0.5;
          const midY = (sy + ey) * 0.5;
          const bendDir = idx % 2 === 0 ? 1 : -1;
          const bendMag = isCompactViewport(viewport) ? 22 : 34;
          const ctrlX = midX - uy * bendMag * bendDir;
          const ctrlY = midY + ux * bendMag * bendDir;

          ctx.beginPath();
          ctx.moveTo(sx, sy);
          ctx.quadraticCurveTo(ctrlX, ctrlY, ex, ey);

          const lineAlpha = isFocused
            ? 0.52
            : isHovered
              ? 0.48
              : isOtherFocused
                ? 0.08
                : 0.25;
          ctx.strokeStyle = `rgba(${activeValue.haloRgb}, ${lineAlpha * l2Progress})`;
          ctx.lineWidth = isFocused || isHovered ? 1.4 : 0.95;
          ctx.stroke();

          ctx.beginPath();
          ctx.arc(ex, ey, isFocused || isHovered ? 2.8 : 2.0, 0, Math.PI * 2);
          ctx.fillStyle = `rgba(${activeValue.haloRgb}, ${Math.min(0.8, lineAlpha * 2.1) * l2Progress})`;
          ctx.fill();
        });
      }

      ctx.restore();
    }
  }

  if (pointer) {
    ctx.save();
    const tint = activeValue ? activeValue.haloRgb : '41, 37, 36';
    ctx.beginPath();
    ctx.arc(pointer.x, pointer.y, 18, 0, Math.PI * 2);
    ctx.strokeStyle = `rgba(${tint}, 0.08)`;
    ctx.lineWidth = 0.8;
    ctx.stroke();
    ctx.restore();
  }
}
