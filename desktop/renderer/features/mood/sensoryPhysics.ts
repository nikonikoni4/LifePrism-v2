import { clamp } from './sensoryPalette';
import type { MetaphorId, PhysicsState, Ripple } from './sensoryTypes';

/**
 * Pure horizontal mapping from pointer X coordinate to continuous 0.0–10.0 mood score.
 * Leaves graceful horizontal breathing margins (10% each side) so both 0.0 and 10.0
 * are easily reachable without scraping viewport edges.
 */
export function pointerToScore(
  clientX: number,
  _clientY: number,
  rect: { left: number; top: number; width: number; height: number },
  _metaphor: MetaphorId,
): number {
  const safeW = Math.max(1, rect.width);
  const nx = clamp((clientX - rect.left) / safeW, 0, 1);
  const marginX = 0.1;
  const usable = 1 - 2 * marginX;
  const mappedX = clamp((nx - marginX) / usable, 0, 1);
  return Number((mappedX * 10).toFixed(2));
}

/**
 * Advances the spring-damper mood value one frame.
 * Imparts subtle organic fabric drag (curtain) or smooth liquid glide (waterline),
 * giving horizontal dragging a calm tactile pause.
 */
export function stepMoodPhysics(
  state: PhysicsState,
  dtSeconds: number,
  metaphor: MetaphorId,
): PhysicsState {
  const dt = clamp(dtSeconds, 0.001, 0.05);
  const clampedTarget = clamp(state.target, 0, 10);
  const normalizedMood = clamp(state.current / 10, 0, 1);

  const baseStiffness = metaphor === 'curtain' ? 60 : 54;
  const moodWeight = 0.85 + normalizedMood * 0.22;
  const stiffness = baseStiffness * moodWeight;
  const damping = 2 * Math.sqrt(stiffness) * 0.94;

  const displacement = clampedTarget - state.current;
  const accel = displacement * stiffness - state.velocity * damping;
  let nextVel = state.velocity + accel * dt;
  let nextCurrent = state.current + nextVel * dt;

  if (Math.abs(clampedTarget - nextCurrent) < 0.002 && Math.abs(nextVel) < 0.005) {
    nextCurrent = clampedTarget;
    nextVel = 0;
  }

  return {
    current: clamp(nextCurrent, 0, 10),
    target: clampedTarget,
    velocity: nextVel,
  };
}

let rippleCounter = 1;

export function createRipple(
  x: number,
  y: number,
  intensity = 1,
  isSealPulse = false,
): Ripple {
  const clampedIntensity = clamp(intensity, 0.25, 2.5);
  return {
    id: rippleCounter++,
    x,
    y,
    radius: isSealPulse ? 18 : 10,
    maxRadius: isSealPulse ? 340 : 88 + clampedIntensity * 96,
    alpha: isSealPulse ? 0.42 : clamp(0.16 + clampedIntensity * 0.14, 0.16, 0.42),
    lineWidth: isSealPulse ? 1.3 : clamp(0.8 + clampedIntensity * 0.35, 0.8, 1.5),
    speed: isSealPulse ? 140 : 48 + clampedIntensity * 32,
  };
}

export function stepRipples(ripples: readonly Ripple[], dtSeconds: number): Ripple[] {
  const dt = clamp(dtSeconds, 0.001, 0.05);
  const next: Ripple[] = [];

  for (const r of ripples) {
    const progress = r.radius / Math.max(1, r.maxRadius);
    const currentSpeed = r.speed * (1 - progress * 0.6);
    const radius = r.radius + currentSpeed * dt;
    const remaining = 1 - radius / Math.max(1, r.maxRadius);
    if (remaining > 0.01) {
      next.push({
        ...r,
        radius,
        alpha: r.alpha * Math.pow(remaining, 0.12),
      });
    }
  }

  return next;
}
