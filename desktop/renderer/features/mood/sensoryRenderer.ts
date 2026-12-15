import { clamp, lerp, rgbToCss, sampleAtmosphere } from './sensoryPalette';
import type { AtmosphereColors, MetaphorId, Ripple } from './sensoryTypes';

export interface AmbientParticle {
  x: number; // normalized 0..1
  y: number; // normalized 0..1
  size: number;
  speed: number;
  phase: number;
  drift: number;
}

export interface RenderFrameParams {
  ctx: CanvasRenderingContext2D;
  width: number;
  height: number;
  score: number; // smoothed 0..10
  velocity: number;
  metaphor: MetaphorId;
  time: number; // seconds
  isDragging: boolean;
  horizontalImpulse: number;
  ripples: readonly Ripple[];
  particles: readonly AmbientParticle[];
  reducedMotion: boolean;
}

export function createAmbientParticles(count = 24): AmbientParticle[] {
  const list: AmbientParticle[] = [];
  let seed = 4219;
  const rand = () => {
    seed = (seed * 16807) % 2147483647;
    return (seed - 1) / 2147483646;
  };
  for (let i = 0; i < count; i++) {
    list.push({
      x: rand(),
      y: rand(),
      size: 0.9 + rand() * 1.5,
      speed: 0.007 + rand() * 0.014,
      phase: rand() * Math.PI * 2,
      drift: (rand() - 0.5) * 0.02,
    });
  }
  return list;
}

/**
 * Computes the horizontal anchor X (and atmospheric reference Y) along a pure
 * left-to-right horizontal axis (10% to 90% viewport width).
 */
export function getHorizontalAnchor(
  score: number,
  width: number,
  height: number,
  metaphor: MetaphorId,
): { x: number; y: number } {
  const t = clamp(score / 10, 0, 1);
  const x = lerp(width * 0.1, width * 0.9, t);
  const y = metaphor === 'curtain' ? height * 0.44 : height * 0.47;
  return { x, y };
}

const CURTAIN_PLEAT_WEIGHTS = [0.76, 0.88, 1.04, 0.92, 1.12, 0.98, 1.08, 0.96, 1.16, 1.1] as const;

export function renderSensoryFrame(params: RenderFrameParams): void {
  const {
    ctx,
    width,
    height,
    score,
    velocity,
    metaphor,
    time,
    isDragging,
    horizontalImpulse,
    ripples,
    particles,
    reducedMotion,
  } = params;

  const t = clamp(score / 10, 0, 1);
  const atm = sampleAtmosphere(score, metaphor);

  // 1. Subtle full-viewport archival gallery wash
  const bgGrad = ctx.createLinearGradient(0, 0, width * 0.85, height);
  bgGrad.addColorStop(0, rgbToCss(atm.bgTop));
  bgGrad.addColorStop(0.55, rgbToCss(atm.bgMid));
  bgGrad.addColorStop(1, rgbToCss(atm.bgBottom));
  ctx.fillStyle = bgGrad;
  ctx.fillRect(0, 0, width, height);

  const anchor = getHorizontalAnchor(score, width, height, metaphor);

  if (metaphor === 'curtain') {
    renderCurtainScene(
      ctx,
      width,
      height,
      t,
      anchor.x,
      atm,
      time,
      isDragging,
      velocity,
      horizontalImpulse,
      ripples,
      particles,
      reducedMotion,
    );
  } else {
    renderWaterlineScene(
      ctx,
      width,
      height,
      t,
      anchor.x,
      anchor.y,
      atm,
      time,
      isDragging,
      velocity,
      horizontalImpulse,
      ripples,
      particles,
      reducedMotion,
    );
  }
}

/**
 * Scene 1: 「开帘」 (Sheer Linen Curtain & Architectural Daylight)
 */
function renderCurtainScene(
  ctx: CanvasRenderingContext2D,
  width: number,
  height: number,
  t: number,
  splitX: number,
  atm: AtmosphereColors,
  time: number,
  isDragging: boolean,
  velocity: number,
  horizontalImpulse: number,
  ripples: readonly Ripple[],
  particles: readonly AmbientParticle[],
  reducedMotion: boolean,
): void {
  const railY = width < 640 ? 64 : 84;
  const hemY = height * 0.88;
  const curtainHeight = hemY - railY;

  // 1. Soft architectural window daylight wash across the open plaster wall (0 -> splitX)
  const openWidth = Math.max(0, splitX);
  if (openWidth > 4) {
    ctx.save();
    const slant = Math.min(width * 0.14, 165) * (0.45 + t * 0.55);

    const beamGrad = ctx.createLinearGradient(0, railY, openWidth + slant, height * 0.84);
    beamGrad.addColorStop(0, rgbToCss(atm.lightWash, 0.62 + t * 0.24));
    beamGrad.addColorStop(0.58, rgbToCss(atm.lightWash, 0.28 + t * 0.14));
    beamGrad.addColorStop(1, rgbToCss(atm.lightWash, 0));

    ctx.fillStyle = beamGrad;
    ctx.beginPath();
    ctx.moveTo(0, railY);
    ctx.lineTo(splitX, railY);
    ctx.lineTo(splitX + slant, height);
    ctx.lineTo(0, height);
    ctx.closePath();
    ctx.fill();

    if (openWidth > width * 0.18) {
      const paneTopY = railY + curtainHeight * 0.12;
      const paneBotY = railY + curtainHeight * 0.64;
      const paneGrad = ctx.createLinearGradient(0, paneTopY, openWidth, paneBotY);
      paneGrad.addColorStop(0, rgbToCss(atm.lightWash, 0.14 + t * 0.18));
      paneGrad.addColorStop(0.7, rgbToCss(atm.lightWash, 0.08 + t * 0.12));
      paneGrad.addColorStop(1, rgbToCss(atm.lightWash, 0));

      ctx.fillStyle = paneGrad;
      ctx.beginPath();
      ctx.moveTo(0, paneTopY);
      ctx.lineTo(splitX - 18, paneTopY + 34);
      ctx.lineTo(splitX + slant * 0.42, paneBotY + 34);
      ctx.lineTo(0, paneBotY);
      ctx.closePath();
      ctx.fill();
    }

    const moteLimit = Math.min(16, particles.length);
    for (let i = 0; i < moteLimit; i++) {
      const p = particles[i]!;
      const px = p.x * openWidth;
      const motion = reducedMotion ? 0 : time * p.speed;
      const py = railY + ((((p.y - motion * 0.55) % 1) + 1) % 1) * (height * 0.64);
      const edgeFade = clamp((splitX - px) / 64, 0, 1);
      const alpha =
        edgeFade * (0.06 + t * 0.13) * (0.4 + 0.6 * Math.sin(time * 0.65 + p.phase) ** 2);
      ctx.fillStyle = rgbToCss(atm.particleColor, alpha);
      ctx.beginPath();
      ctx.arc(px, py, p.size, 0, Math.PI * 2);
      ctx.fill();
    }
    ctx.restore();
  }

  // 2. Double-hairline recessed architectural curtain track
  ctx.save();
  const railGrad = ctx.createLinearGradient(width * 0.03, railY, width * 0.97, railY);
  railGrad.addColorStop(0, rgbToCss(atm.accentLine, 0.03));
  railGrad.addColorStop(0.1, rgbToCss(atm.accentLine, 0.22));
  railGrad.addColorStop(0.9, rgbToCss(atm.accentLine, 0.22));
  railGrad.addColorStop(1, rgbToCss(atm.accentLine, 0.03));

  ctx.strokeStyle = railGrad;
  ctx.lineWidth = 1;
  ctx.beginPath();
  ctx.moveTo(width * 0.03, railY);
  ctx.lineTo(width * 0.97, railY);
  ctx.stroke();

  ctx.strokeStyle = rgbToCss(atm.lightWash, 0.45);
  ctx.lineWidth = 1;
  ctx.beginPath();
  ctx.moveTo(width * 0.05, railY + 1);
  ctx.lineTo(width * 0.95, railY + 1);
  ctx.stroke();
  ctx.restore();

  // 3. Organic pleated sheer linen curtain from splitX -> width
  const curtainRight = width;
  const curtainW = Math.max(26, curtainRight - splitX);
  const totalWeight = CURTAIN_PLEAT_WEIGHTS.reduce((sum, w) => sum + w, 0);
  const clothLag = clamp(-velocity * 13 - horizontalImpulse * 0.36, -74, 74);
  const gatherFactor = clamp(1 - curtainW / (width * 0.9), 0, 1);

  ctx.save();

  const edgeShadowW = 36 + gatherFactor * 16;
  const edgeShadow = ctx.createLinearGradient(splitX - edgeShadowW, 0, splitX + 4, 0);
  edgeShadow.addColorStop(0, rgbToCss(atm.accentLine, 0));
  edgeShadow.addColorStop(0.78, rgbToCss(atm.accentLine, 0.045 + (isDragging ? 0.025 : 0)));
  edgeShadow.addColorStop(0.95, rgbToCss(atm.accentLine, 0.08 + (isDragging ? 0.03 : 0)));
  edgeShadow.addColorStop(1, rgbToCss(atm.accentLine, 0));
  ctx.fillStyle = edgeShadow;
  ctx.fillRect(splitX - edgeShadowW, railY, edgeShadowW + 4, curtainHeight * 0.85);

  const baseVeilGrad = ctx.createLinearGradient(splitX, 0, width, 0);
  baseVeilGrad.addColorStop(0, rgbToCss(atm.lightWash, 0.36 + t * 0.14));
  baseVeilGrad.addColorStop(0.22, rgbToCss(atm.surfaceTint, 0.34 + gatherFactor * 0.12));
  baseVeilGrad.addColorStop(1, rgbToCss(atm.surfaceTint, 0.44 + gatherFactor * 0.14));

  const leadingBreeze = reducedMotion
    ? 0
    : Math.sin(time * 0.82) * (4.2 + (1 - gatherFactor) * 3.8);
  const leadBotX = splitX + clothLag + leadingBreeze;
  const leadMidX = (splitX + leadBotX) * 0.5 + clothLag * 0.24;

  ctx.beginPath();
  ctx.moveTo(splitX, railY);
  ctx.lineTo(width, railY);
  ctx.lineTo(width, hemY);
  ctx.lineTo(leadBotX, hemY);
  ctx.quadraticCurveTo(leadMidX, railY + curtainHeight * 0.52, splitX, railY);
  ctx.closePath();
  ctx.fillStyle = baseVeilGrad;
  ctx.fill();

  let accWeight = 0;
  for (let i = 0; i < CURTAIN_PLEAT_WEIGHTS.length; i++) {
    const f0 = accWeight / totalWeight;
    accWeight += CURTAIN_PLEAT_WEIGHTS[i]!;
    const f1 = accWeight / totalWeight;

    const topX0 = splitX + f0 * curtainW;
    const topX1 = splitX + f1 * curtainW;

    const flex0 = Math.pow(1 - f0, 1.35);
    const flex1 = Math.pow(1 - f1, 1.35);
    const breeze0 = reducedMotion
      ? 0
      : Math.sin(time * 0.82 + i * 0.88) * (4.2 + (1 - gatherFactor) * 3.8) * flex0;
    const breeze1 = reducedMotion
      ? 0
      : Math.sin(time * 0.82 + (i + 1) * 0.88) * (4.2 + (1 - gatherFactor) * 3.8) * flex1;

    const botX0 = topX0 + clothLag * flex0 + breeze0;
    const botX1 = topX1 + clothLag * flex1 + breeze1;
    const midX0 = (topX0 + botX0) * 0.5 + clothLag * 0.24 * flex0;
    const midX1 = (topX1 + botX1) * 0.5 + clothLag * 0.24 * flex1;

    const backlit = Math.max(0, 1 - i * 0.42);
    const foldGrad = ctx.createLinearGradient(topX0, 0, topX1, 0);
    const valleyDepth = (0.16 + gatherFactor * 0.12) * (1 - backlit * 0.25);

    foldGrad.addColorStop(0, rgbToCss(atm.surfaceTint, 0.26 + gatherFactor * 0.1));
    foldGrad.addColorStop(0.28, rgbToCss(atm.lightWash, 0.44 + backlit * (0.24 + t * 0.14)));
    foldGrad.addColorStop(0.68, rgbToCss(atm.surfaceTint, 0.36 + valleyDepth));
    foldGrad.addColorStop(0.92, rgbToCss(atm.accentLine, 0.055 + gatherFactor * 0.045));
    foldGrad.addColorStop(1, rgbToCss(atm.surfaceTint, 0.22));

    ctx.beginPath();
    ctx.moveTo(topX0, railY);
    ctx.lineTo(topX1, railY);
    ctx.quadraticCurveTo(midX1, railY + curtainHeight * 0.52, botX1, hemY);
    ctx.lineTo(botX0, hemY);
    ctx.quadraticCurveTo(midX0, railY + curtainHeight * 0.52, topX0, railY);
    ctx.closePath();
    ctx.fillStyle = foldGrad;
    ctx.fill();

    ctx.fillStyle = rgbToCss(atm.accentLine, 0.28);
    ctx.fillRect(topX0 - 0.75, railY - 1.5, 1.5, 4.5);
  }

  const topShadowGrad = ctx.createLinearGradient(0, railY, 0, railY + 46);
  topShadowGrad.addColorStop(0, rgbToCss(atm.accentLine, 0.08));
  topShadowGrad.addColorStop(1, rgbToCss(atm.accentLine, 0));
  ctx.fillStyle = topShadowGrad;
  ctx.fillRect(splitX, railY, curtainW, 46);

  // Seamless lower fade above the bottom score readout
  const hemFadeTop = height * 0.62;
  const hemFade = ctx.createLinearGradient(0, hemFadeTop, 0, height);
  hemFade.addColorStop(0, rgbToCss(atm.bgBottom, 0));
  hemFade.addColorStop(0.45, rgbToCss(atm.bgBottom, 0.48));
  hemFade.addColorStop(0.78, rgbToCss(atm.bgBottom, 0.88));
  hemFade.addColorStop(1, rgbToCss(atm.bgBottom, 0.99));
  ctx.fillStyle = hemFade;
  ctx.fillRect(0, hemFadeTop, width, height - hemFadeTop);

  // Illuminated leading linen hem edge
  const seamGrad = ctx.createLinearGradient(0, railY, 0, height * 0.8);
  seamGrad.addColorStop(0, rgbToCss(atm.accentLine, 0.34));
  seamGrad.addColorStop(0.42, rgbToCss(atm.accentLine, isDragging ? 0.52 : 0.34));
  seamGrad.addColorStop(0.82, rgbToCss(atm.accentLine, 0.1));
  seamGrad.addColorStop(1, rgbToCss(atm.accentLine, 0));

  ctx.strokeStyle = seamGrad;
  ctx.lineWidth = isDragging ? 1.5 : 1.1;
  ctx.beginPath();
  ctx.moveTo(splitX, railY);
  ctx.quadraticCurveTo(leadMidX, railY + curtainHeight * 0.52, leadBotX, height * 0.8);
  ctx.stroke();

  const rimGrad = ctx.createLinearGradient(0, railY, 0, height * 0.76);
  rimGrad.addColorStop(0, rgbToCss(atm.lightWash, 0.55));
  rimGrad.addColorStop(0.45, rgbToCss(atm.lightWash, isDragging ? 0.92 : 0.72));
  rimGrad.addColorStop(1, rgbToCss(atm.lightWash, 0));
  ctx.strokeStyle = rimGrad;
  ctx.lineWidth = 1.2;
  ctx.beginPath();
  ctx.moveTo(splitX - 1.4, railY + 2);
  ctx.quadraticCurveTo(leadMidX - 1.4, railY + curtainHeight * 0.52, leadBotX - 1.4, height * 0.76);
  ctx.stroke();

  ctx.restore();

  for (const r of ripples) {
    const progress = r.radius / Math.max(1, r.maxRadius);
    const spread = r.radius * 0.78;
    const alpha = clamp(r.alpha * (1 - progress) * 0.5, 0, 0.32);
    ctx.save();
    ctx.strokeStyle = rgbToCss(atm.accentLine, alpha);
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(splitX - spread, railY + 14);
    ctx.lineTo(splitX - spread, height * 0.74);
    ctx.moveTo(splitX + spread, railY + 14);
    ctx.lineTo(splitX + spread, height * 0.74);
    ctx.stroke();
    ctx.restore();
  }
}

/**
 * Scene 2: 「浅澜」 (Trackless Horizontal Waterline & Ink-Wash Reflection)
 */
function renderWaterlineScene(
  ctx: CanvasRenderingContext2D,
  width: number,
  height: number,
  t: number,
  focusX: number,
  horizonY: number,
  atm: AtmosphereColors,
  time: number,
  isDragging: boolean,
  velocity: number,
  horizontalImpulse: number,
  ripples: readonly Ripple[],
  particles: readonly AmbientParticle[],
  reducedMotion: boolean,
): void {
  // 1. Painterly misty transition across the horizon
  const hazeTop = horizonY - 90;
  const hazeBot = horizonY + 120;
  const hazeGrad = ctx.createLinearGradient(0, hazeTop, 0, hazeBot);
  hazeGrad.addColorStop(0, rgbToCss(atm.lightWash, 0));
  hazeGrad.addColorStop(0.46, rgbToCss(atm.lightWash, 0.36 + t * 0.16));
  hazeGrad.addColorStop(0.56, rgbToCss(atm.surfaceTint, 0.24));
  hazeGrad.addColorStop(1, rgbToCss(atm.surfaceTint, 0));
  ctx.fillStyle = hazeGrad;
  ctx.fillRect(0, hazeTop, width, hazeBot - hazeTop);

  // 2. Subtle continuous water-plane depth wash
  const waterGrad = ctx.createLinearGradient(0, horizonY - 8, 0, height);
  waterGrad.addColorStop(0, rgbToCss(atm.surfaceTint, 0));
  waterGrad.addColorStop(0.06, rgbToCss(atm.surfaceTint, 0.22));
  waterGrad.addColorStop(0.42, rgbToCss(atm.surfaceTint, 0.12));
  waterGrad.addColorStop(1, rgbToCss(atm.bgBottom, 0));
  ctx.fillStyle = waterGrad;
  ctx.fillRect(0, horizonY - 8, width, height - (horizonY - 8));

  // 3. Elongated horizontal sky-glow & horizon shimmer centered at focusX
  const shimmerHalfW = Math.min(width * 0.36, 390) * (0.76 + t * 0.34);
  const shimmerGrad = ctx.createLinearGradient(
    focusX - shimmerHalfW,
    horizonY,
    focusX + shimmerHalfW,
    horizonY,
  );
  shimmerGrad.addColorStop(0, rgbToCss(atm.lightWash, 0));
  shimmerGrad.addColorStop(0.32, rgbToCss(atm.lightWash, 0.36 + t * 0.2));
  shimmerGrad.addColorStop(0.5, rgbToCss(atm.lightWash, 0.68 + t * 0.26));
  shimmerGrad.addColorStop(0.68, rgbToCss(atm.lightWash, 0.36 + t * 0.2));
  shimmerGrad.addColorStop(1, rgbToCss(atm.lightWash, 0));

  ctx.save();
  const vMask = ctx.createLinearGradient(0, horizonY - 64, 0, horizonY + 48);
  vMask.addColorStop(0, rgbToCss(atm.lightWash, 0));
  vMask.addColorStop(0.56, rgbToCss(atm.lightWash, 0.42 + t * 0.18));
  vMask.addColorStop(1, rgbToCss(atm.lightWash, 0));
  ctx.fillStyle = vMask;
  ctx.fillRect(0, horizonY - 64, width, 112);

  ctx.fillStyle = shimmerGrad;
  ctx.fillRect(focusX - shimmerHalfW, horizonY - 14, shimmerHalfW * 2, 28);
  ctx.restore();

  // 4. Faint cool drizzle threads at lower scores (< 4.0)
  if (t < 0.4) {
    const mistStrength = (1 - t / 0.4) * 0.13;
    const drizzleLimit = Math.min(14, particles.length);
    ctx.save();
    for (let i = 0; i < drizzleLimit; i++) {
      const p = particles[i]!;
      const rx = p.x * width;
      const fall = reducedMotion ? 0 : (time * (0.26 + p.speed * 5.5)) % 1;
      const ry = ((p.y + fall) % 1) * (horizonY - 26);
      const len = 14 + (i % 4) * 8;
      ctx.strokeStyle = rgbToCss(
        atm.accentLine,
        mistStrength * (0.4 + 0.6 * Math.sin(p.phase + time)),
      );
      ctx.lineWidth = 0.75;
      ctx.beginPath();
      ctx.moveTo(rx, ry);
      ctx.lineTo(rx, Math.min(horizonY - 4, ry + len));
      ctx.stroke();
    }
    ctx.restore();
  }

  // 5. Perspective horizontal water ellipses expanding gracefully
  for (const r of ripples) {
    ctx.save();
    ctx.beginPath();
    ctx.ellipse(r.x, r.y, r.radius, r.radius * 0.17, 0, 0, Math.PI * 2);
    ctx.strokeStyle = rgbToCss(atm.accentLine, clamp(r.alpha * 0.66, 0, 0.34));
    ctx.lineWidth = r.lineWidth;
    ctx.stroke();
    ctx.restore();
  }

  // 6. Four perspective-graded water surface contours with Gaussian wave crest at focusX
  const energy = clamp(Math.abs(velocity) * 0.8 + Math.abs(horizontalImpulse) * 0.04, 0, 2.2);
  const sigma = Math.min(width * 0.135, 145);
  const steps = 116;

  const layers = [
    {
      yOffset: 0,
      amp: 6.2 + energy * 4.6 + (isDragging ? 2.6 : 0),
      alpha: isDragging ? 0.56 : 0.44,
      lw: 1.25,
      freq: 0.042,
      hasHighlight: true,
    },
    { yOffset: 10, amp: 4.0 + energy * 3.0, alpha: 0.25, lw: 0.95, freq: 0.035, hasHighlight: false },
    { yOffset: 23, amp: 2.3 + energy * 1.7, alpha: 0.14, lw: 0.8, freq: 0.028, hasHighlight: false },
    { yOffset: 40, amp: 1.2 + energy * 0.9, alpha: 0.075, lw: 0.7, freq: 0.022, hasHighlight: false },
  ] as const;

  for (let l = 0; l < layers.length; l++) {
    const layer = layers[l]!;
    ctx.save();

    const lineGrad = ctx.createLinearGradient(width * 0.04, 0, width * 0.96, 0);
    lineGrad.addColorStop(0, rgbToCss(atm.accentLine, 0));
    lineGrad.addColorStop(0.12, rgbToCss(atm.accentLine, layer.alpha * 0.6));
    lineGrad.addColorStop(0.5, rgbToCss(atm.accentLine, layer.alpha));
    lineGrad.addColorStop(0.88, rgbToCss(atm.accentLine, layer.alpha * 0.6));
    lineGrad.addColorStop(1, rgbToCss(atm.accentLine, 0));

    const ptsY: number[] = [];
    ctx.beginPath();
    for (let s = 0; s <= steps; s++) {
      const x = (s / steps) * width;
      const dx = x - focusX;
      const envelope = Math.exp(-(dx * dx) / (2 * sigma * sigma));
      const phase = reducedMotion ? 0 : time * (1.7 - l * 0.3);
      const crest = Math.cos(dx * layer.freq - Math.sign(velocity || 1) * phase) * 0.55 + 0.45;
      const microSwell = reducedMotion
        ? 0
        : Math.sin(x * 0.011 + time * 0.55 + l * 1.1) * 0.85;
      const y = horizonY + layer.yOffset - envelope * crest * layer.amp + microSwell;
      ptsY.push(y);
      if (s === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
    ctx.strokeStyle = lineGrad;
    ctx.lineWidth = layer.lw;
    ctx.stroke();

    if (layer.hasHighlight) {
      const specGrad = ctx.createLinearGradient(focusX - sigma * 1.3, 0, focusX + sigma * 1.3, 0);
      specGrad.addColorStop(0, rgbToCss(atm.lightWash, 0));
      specGrad.addColorStop(0.5, rgbToCss(atm.lightWash, 0.72 + t * 0.22));
      specGrad.addColorStop(1, rgbToCss(atm.lightWash, 0));
      ctx.beginPath();
      for (let s = 0; s <= steps; s++) {
        const x = (s / steps) * width;
        const y = (ptsY[s] ?? horizonY) - 1.2;
        if (s === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.strokeStyle = specGrad;
      ctx.lineWidth = 1.1;
      ctx.stroke();
    }

    ctx.restore();
  }

  // 7. Staggered silk-thin horizontal water reflections beneath focusX
  const glintSpecs = [
    { dy: 28, len: 68, shift: -6, speed: 0.7 },
    { dy: 44, len: 52, shift: 10, speed: 0.62 },
    { dy: 62, len: 46, shift: -12, speed: 0.78 },
    { dy: 82, len: 36, shift: 7, speed: 0.55 },
    { dy: 104, len: 28, shift: -5, speed: 0.68 },
    { dy: 128, len: 22, shift: 8, speed: 0.5 },
    { dy: 152, len: 16, shift: -3, speed: 0.58 },
  ] as const;

  ctx.save();
  for (let i = 0; i < glintSpecs.length; i++) {
    const g = glintSpecs[i]!;
    const depthRatio = i / (glintSpecs.length - 1);
    const gy = horizonY + g.dy;
    const halfLen = g.len * (0.72 + t * 0.52);
    const sway = reducedMotion ? 0 : Math.sin(time * g.speed + i * 1.45) * (6 + i * 0.8);
    const cx = focusX + g.shift + sway;

    const gGrad = ctx.createLinearGradient(cx - halfLen, gy, cx + halfLen, gy);
    gGrad.addColorStop(0, rgbToCss(atm.lightWash, 0));
    gGrad.addColorStop(0.5, rgbToCss(atm.lightWash, (0.38 + t * 0.42) * (1 - depthRatio * 0.58)));
    gGrad.addColorStop(1, rgbToCss(atm.lightWash, 0));

    ctx.strokeStyle = gGrad;
    ctx.lineWidth = lerp(1.4, 0.85, depthRatio);
    ctx.beginPath();
    ctx.moveTo(cx - halfLen, gy);
    ctx.lineTo(cx + halfLen, gy);
    ctx.stroke();
  }
  ctx.restore();
}
