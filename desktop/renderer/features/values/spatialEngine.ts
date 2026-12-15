import type { CoreValue, ValueScenario } from './types';

export type DepthLayer = 'l1' | 'l2' | 'focus';

export interface Vec2 {
  x: number;
  y: number;
}

export interface SpringScalar {
  value: number;
  velocity: number;
}

export interface CameraState {
  x: SpringScalar;
  y: SpringScalar;
  zoom: SpringScalar;
}

export interface CameraTarget {
  x: number;
  y: number;
  zoom: number;
}

export interface ViewportSize {
  width: number;
  height: number;
}

export const DEPTH_ZOOM_LEVELS: Record<DepthLayer, number> = {
  l1: 1.0,
  l2: 2.05,
  focus: 3.15,
};

export function isCompactViewport(viewport: ViewportSize): boolean {
  return viewport.width < 768;
}

export function stepSpring(
  current: SpringScalar,
  target: number,
  dtSeconds: number,
  stiffness = 115,
  damping = 21,
): SpringScalar {
  const clampedDt = Math.min(Math.max(dtSeconds, 0.001), 0.05);
  const subSteps = 2;
  const h = clampedDt / subSteps;

  let value = current.value;
  let velocity = current.velocity;

  for (let i = 0; i < subSteps; i++) {
    const displacement = value - target;
    const force = -stiffness * displacement - damping * velocity;
    velocity += force * h;
    value += velocity * h;
  }

  if (Math.abs(value - target) < 0.0005 && Math.abs(velocity) < 0.0005) {
    return { value: target, velocity: 0 };
  }

  return { value, velocity };
}

export function stepCamera(
  camera: CameraState,
  target: CameraTarget,
  dtSeconds: number,
): CameraState {
  return {
    x: stepSpring(camera.x, target.x, dtSeconds, 108, 20.5),
    y: stepSpring(camera.y, target.y, dtSeconds, 108, 20.5),
    zoom: stepSpring(camera.zoom, target.zoom, dtSeconds, 96, 19.5),
  };
}

export function getL1WorldPosition(value: CoreValue, viewport: ViewportSize): Vec2 {
  if (isCompactViewport(viewport)) {
    const spreadX = Math.max(150, Math.min(200, viewport.width * 0.48));
    const spreadY = Math.max(220, Math.min(285, viewport.height * 0.33));
    return {
      x: value.mobileNorm.x * spreadX,
      y: value.mobileNorm.y * spreadY,
    };
  }

  const spreadX = Math.max(320, Math.min(470, viewport.width * 0.31));
  const spreadY = Math.max(200, Math.min(275, viewport.height * 0.295));
  return {
    x: value.worldNorm.x * spreadX,
    y: value.worldNorm.y * spreadY,
  };
}

export function getL2ScenarioWorldPosition(
  value: CoreValue,
  scenario: ValueScenario,
  index: number,
  viewport: ViewportSize,
): Vec2 {
  const anchor = getL1WorldPosition(value, viewport);
  const l2Zoom = DEPTH_ZOOM_LEVELS.l2;

  if (isCompactViewport(viewport)) {
    const screenOffsetY = [138, 256, 374, 492][index] ?? 138 + index * 118;
    const screenOffsetX = index % 2 === 0 ? -6 : 6;
    return {
      x: anchor.x + screenOffsetX / l2Zoom,
      y: anchor.y + screenOffsetY / l2Zoom,
    };
  }

  const rx = Math.max(295, Math.min(375, viewport.width * 0.252));
  const ry = Math.max(178, Math.min(220, viewport.height * 0.232));

  const quadrantOffsets: Record<0 | 1 | 2 | 3, Vec2> = {
    0: { x: -rx * 1.02, y: -ry * 0.96 },
    1: { x: rx * 1.0, y: -ry * 0.88 },
    2: { x: -rx * 0.96, y: ry * 0.94 },
    3: { x: rx * 1.02, y: ry * 0.98 },
  };

  const ring = Math.floor(index / 4);
  const scale = 1 + ring * 0.28;
  const screenOffset = quadrantOffsets[scenario.quadrant];
  return {
    x: anchor.x + (screenOffset.x * scale) / l2Zoom,
    y: anchor.y + (screenOffset.y * scale) / l2Zoom,
  };
}

export function getCameraTargetForSelection(
  values: CoreValue[],
  activeValueId: string | null,
  activeScenarioId: string | null,
  panOffset: Vec2,
  viewport: ViewportSize,
): CameraTarget {
  if (!activeValueId) {
    return {
      x: panOffset.x,
      y: panOffset.y,
      zoom: DEPTH_ZOOM_LEVELS.l1,
    };
  }

  const activeValue = values.find((v) => v.id === activeValueId);
  if (!activeValue) {
    return { x: 0, y: 0, zoom: DEPTH_ZOOM_LEVELS.l1 };
  }

  const anchor = getL1WorldPosition(activeValue, viewport);

  if (!activeScenarioId) {
    if (isCompactViewport(viewport)) {
      const shiftY = Math.min(265, viewport.height * 0.31) / DEPTH_ZOOM_LEVELS.l2;
      return {
        x: anchor.x + panOffset.x * 0.25,
        y: anchor.y + shiftY + panOffset.y * 0.25,
        zoom: DEPTH_ZOOM_LEVELS.l2,
      };
    }
    return {
      x: anchor.x + panOffset.x * 0.25,
      y: anchor.y + panOffset.y * 0.25,
      zoom: DEPTH_ZOOM_LEVELS.l2,
    };
  }

  const scenarioIndex = activeValue.scenarios.findIndex((s) => s.id === activeScenarioId);
  const scenario = activeValue.scenarios[scenarioIndex];
  if (!scenario) {
    return {
      x: anchor.x,
      y: anchor.y,
      zoom: DEPTH_ZOOM_LEVELS.l2,
    };
  }

  const scenarioPos = getL2ScenarioWorldPosition(activeValue, scenario, scenarioIndex, viewport);
  return {
    x: scenarioPos.x,
    y: scenarioPos.y,
    zoom: DEPTH_ZOOM_LEVELS.focus,
  };
}

export function projectWorldToScreen(
  worldPos: Vec2,
  camera: { x: number; y: number; zoom: number },
  viewport: ViewportSize,
  depthParallax = 1.0,
): Vec2 {
  const cx = viewport.width * 0.5;
  const cy = viewport.height * 0.5;
  return {
    x: cx + (worldPos.x - camera.x) * camera.zoom * depthParallax,
    y: cy + (worldPos.y - camera.y) * camera.zoom * depthParallax,
  };
}

export function getAmbientDrift(index: number, timeSeconds: number, amplitude = 5.5): Vec2 {
  const phase = index * 1.37;
  return {
    x: Math.sin(timeSeconds * 0.42 + phase) * amplitude,
    y: Math.cos(timeSeconds * 0.34 + phase * 1.2) * (amplitude * 0.85),
  };
}

export function getPeripheralHorizonPositions(
  values: CoreValue[],
  activeValueId: string,
  viewport: ViewportSize,
): Record<string, Vec2> {
  const others = values.filter((v) => v.id !== activeValueId);
  const result: Record<string, Vec2> = {};

  if (isCompactViewport(viewport)) {
    const count = others.length;
    const startX = 48;
    const endX = viewport.width - 48;
    const step = count > 1 ? (endX - startX) / (count - 1) : 0;
    others.forEach((v, i) => {
      result[v.id] = {
        x: startX + step * i,
        y: viewport.height - 86,
      };
    });
    return result;
  }

  const w = viewport.width;
  const h = viewport.height;
  const slots: Vec2[] = [
    { x: w * 0.5, y: 66 },
    { x: Math.max(76, w * 0.06), y: h * 0.5 },
    { x: Math.min(w - 76, w * 0.94), y: h * 0.5 },
    { x: w * 0.38, y: h - 72 },
    { x: w * 0.62, y: h - 72 },
  ];

  others.forEach((v, idx) => {
    const slot = slots[idx % slots.length];
    if (slot) {
      result[v.id] = slot;
    }
  });

  return result;
}

export function deriveDepthLayer(
  activeValueId: string | null,
  activeScenarioId: string | null,
): DepthLayer {
  if (!activeValueId) return 'l1';
  if (!activeScenarioId) return 'l2';
  return 'focus';
}

export function resolveWheelDepthTransition(params: {
  deltaY: number;
  activeValueId: string | null;
  activeScenarioId: string | null;
  hoveredValueId: string | null;
  hoveredScenarioId: string | null;
  nearestValueId: string | null;
  defaultFirstScenarioId: string | null;
}): { activeValueId: string | null; activeScenarioId: string | null } {
  const {
    deltaY,
    activeValueId,
    activeScenarioId,
    hoveredValueId,
    hoveredScenarioId,
    nearestValueId,
    defaultFirstScenarioId,
  } = params;

  if (deltaY < 0) {
    if (!activeValueId) {
      const targetId = hoveredValueId ?? nearestValueId;
      return { activeValueId: targetId, activeScenarioId: null };
    }
    if (!activeScenarioId) {
      const targetScenario = hoveredScenarioId ?? defaultFirstScenarioId;
      return { activeValueId, activeScenarioId: targetScenario };
    }
    return { activeValueId, activeScenarioId };
  }

  if (deltaY > 0) {
    if (activeScenarioId) {
      return { activeValueId, activeScenarioId: null };
    }
    if (activeValueId) {
      return { activeValueId: null, activeScenarioId: null };
    }
  }

  return { activeValueId, activeScenarioId };
}

export function findNearestValueId(
  values: CoreValue[],
  pointerScreen: Vec2,
  camera: { x: number; y: number; zoom: number },
  viewport: ViewportSize,
): string | null {
  let bestId: string | null = null;
  let bestDistSq = Infinity;

  for (const v of values) {
    const world = getL1WorldPosition(v, viewport);
    const screen = projectWorldToScreen(world, camera, viewport, 1);
    const dx = screen.x - pointerScreen.x;
    const dy = screen.y - pointerScreen.y;
    const distSq = dx * dx + dy * dy;
    if (distSq < bestDistSq) {
      bestDistSq = distSq;
      bestId = v.id;
    }
  }

  return bestId;
}
