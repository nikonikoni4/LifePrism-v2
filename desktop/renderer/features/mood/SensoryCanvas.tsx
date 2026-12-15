import React, { useEffect, useRef } from 'react';
import { ambientTone } from './sensoryAudio';
import { clamp, getSensoryMoodDescriptor } from './sensoryPalette';
import { createRipple, pointerToScore, stepMoodPhysics, stepRipples } from './sensoryPhysics';
import {
  createAmbientParticles,
  getHorizontalAnchor,
  renderSensoryFrame,
} from './sensoryRenderer';
import type { MetaphorId, PhysicsState, Ripple } from './sensoryTypes';

export interface SensoryCanvasProps {
  score: number; // 0..100 integer
  metaphor: MetaphorId;
  soundEnabled: boolean;
  sealPulseCount: number;
  interactive?: boolean;
  onScoreChange: (nextScore: number) => void;
  onDragStateChange: (dragging: boolean) => void;
}

export const SensoryCanvas: React.FC<SensoryCanvasProps> = ({
  score,
  metaphor,
  soundEnabled,
  sealPulseCount,
  interactive = true,
  onScoreChange,
  onDragStateChange,
}) => {
  const score10 = clamp(score, 0, 100) / 10;
  const containerRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const physicsRef = useRef<PhysicsState>({ current: score10, target: score10, velocity: 0 });
  const metaphorRef = useRef<MetaphorId>(metaphor);
  const soundEnabledRef = useRef<boolean>(soundEnabled);
  const interactiveRef = useRef<boolean>(interactive);
  const onScoreChangeRef = useRef(onScoreChange);
  const onDragStateChangeRef = useRef(onDragStateChange);

  const isDraggingRef = useRef(false);
  const activePointerIdRef = useRef<number | null>(null);
  const lastPointerRef = useRef<{ x: number; y: number; time: number } | null>(null);
  const horizontalImpulseRef = useRef(0);
  const ripplesRef = useRef<Ripple[]>([]);
  const particlesRef = useRef(createAmbientParticles(24));
  const lastReportedScoreRef = useRef(Math.round(clamp(score, 0, 100)));
  const lastRippleDistRef = useRef(0);
  const hasCanvasLoopRef = useRef(false);
  const holdTargetReadoutRef = useRef(false);

  useEffect(() => {
    const incoming100 = Math.round(clamp(score, 0, 100));
    if (incoming100 === lastReportedScoreRef.current) return;
    lastReportedScoreRef.current = incoming100;
    holdTargetReadoutRef.current = false;
    if (!isDraggingRef.current) {
      physicsRef.current.target = incoming100 / 10;
    }
  }, [score]);

  useEffect(() => {
    metaphorRef.current = metaphor;
  }, [metaphor]);

  useEffect(() => {
    soundEnabledRef.current = soundEnabled;
  }, [soundEnabled]);

  useEffect(() => {
    interactiveRef.current = interactive;
  }, [interactive]);

  useEffect(() => {
    onScoreChangeRef.current = onScoreChange;
    onDragStateChangeRef.current = onDragStateChange;
  }, [onScoreChange, onDragStateChange]);

  // Quiet sealing pulse across the scene when saving a mood entry
  useEffect(() => {
    if (sealPulseCount <= 0) return;
    const canvas = canvasRef.current;
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    const width = rect.width || window.innerWidth || 1000;
    const height = rect.height || window.innerHeight || 700;
    const anchor = getHorizontalAnchor(
      physicsRef.current.current,
      width,
      height,
      metaphorRef.current,
    );
    ripplesRef.current = [
      ...ripplesRef.current.slice(-10),
      createRipple(anchor.x, anchor.y, 1.8, true),
    ];
  }, [sealPulseCount]);

  // Mount canvas animation loop scoped to container bounds (never leaks outside MoodPage)
  useEffect(() => {
    const canvas = canvasRef.current;
    const container = containerRef.current;
    if (!canvas || !container) return;

    let ctx: CanvasRenderingContext2D | null;
    try {
      ctx = canvas.getContext('2d', { alpha: false });
    } catch {
      ctx = null;
    }
    if (!ctx) return;
    const safeCtx = ctx;
    hasCanvasLoopRef.current = true;

    const reducedMotionQuery =
      typeof window.matchMedia === 'function'
        ? window.matchMedia('(prefers-reduced-motion: reduce)')
        : null;
    let reducedMotion = reducedMotionQuery?.matches ?? false;
    const handleMotionChange = (e: MediaQueryListEvent) => {
      reducedMotion = e.matches;
    };
    reducedMotionQuery?.addEventListener('change', handleMotionChange);

    let width = container.clientWidth || window.innerWidth || 1000;
    let height = container.clientHeight || window.innerHeight || 700;
    let dpr = Math.min(window.devicePixelRatio || 1, 1.5);

    const resize = () => {
      width = container.clientWidth || window.innerWidth || 1000;
      height = container.clientHeight || window.innerHeight || 700;
      dpr = Math.min(window.devicePixelRatio || 1, 1.5);
      canvas.width = Math.round(width * dpr);
      canvas.height = Math.round(height * dpr);
      canvas.style.width = `${width}px`;
      canvas.style.height = `${height}px`;
      safeCtx.setTransform(dpr, 0, 0, dpr, 0, 0);
    };

    resize();
    window.addEventListener('resize', resize);
    const resizeObserver =
      typeof ResizeObserver !== 'undefined' ? new ResizeObserver(resize) : null;
    resizeObserver?.observe(container);

    let rafId = 0;
    let prevDrawTime = 0;
    let ambientRippleTimer = 0;

    const loop = (now: number) => {
      const activelyDragging = isDraggingRef.current || Math.abs(physicsRef.current.velocity) > 0.04;
      const minInterval = activelyDragging ? 22 : 42;
      if (prevDrawTime !== 0 && now - prevDrawTime < minInterval) {
        rafId = window.requestAnimationFrame(loop);
        return;
      }

      const dt = prevDrawTime === 0 ? 1 / 60 : Math.min((now - prevDrawTime) / 1000, 0.05);
      prevDrawTime = now;
      const elapsed = now / 1000;

      const nextPhysics = stepMoodPhysics(physicsRef.current, dt, metaphorRef.current);
      physicsRef.current = nextPhysics;

      horizontalImpulseRef.current *= Math.pow(0.08, dt);

      if (metaphorRef.current === 'waterline' && !reducedMotion) {
        ambientRippleTimer += dt;
        const interval = nextPhysics.current < 3.5 ? 2.6 : 4.0;
        if (ambientRippleTimer >= interval) {
          ambientRippleTimer = 0;
          const anchor = getHorizontalAnchor(nextPhysics.current, width, height, 'waterline');
          const offsetX = (Math.random() - 0.5) * 180;
          ripplesRef.current = [
            ...ripplesRef.current.slice(-10),
            createRipple(clamp(anchor.x + offsetX, width * 0.1, width * 0.9), anchor.y, 0.5, false),
          ];
        }
      }

      ripplesRef.current = stepRipples(ripplesRef.current, dt);

      renderSensoryFrame({
        ctx: safeCtx,
        width,
        height,
        score: nextPhysics.current,
        velocity: nextPhysics.velocity,
        metaphor: metaphorRef.current,
        time: elapsed,
        isDragging: isDraggingRef.current,
        horizontalImpulse: horizontalImpulseRef.current,
        ripples: ripplesRef.current,
        particles: particlesRef.current,
        reducedMotion,
      });

      const rounded100 = Math.round(clamp(nextPhysics.current, 0, 10) * 10);
      if (holdTargetReadoutRef.current) {
        if (Math.abs(nextPhysics.current - nextPhysics.target) < 0.05) {
          holdTargetReadoutRef.current = false;
        }
      } else if (rounded100 !== lastReportedScoreRef.current) {
        lastReportedScoreRef.current = rounded100;
        onScoreChangeRef.current(rounded100);
      }

      rafId = window.requestAnimationFrame(loop);
    };

    rafId = window.requestAnimationFrame(loop);

    return () => {
      hasCanvasLoopRef.current = false;
      window.cancelAnimationFrame(rafId);
      window.removeEventListener('resize', resize);
      resizeObserver?.disconnect();
      reducedMotionQuery?.removeEventListener('change', handleMotionChange);
    };
  }, []);

  const updateFromPointer = (clientX: number, clientY: number, isInitialTouch: boolean) => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    const nextTarget = pointerToScore(clientX, clientY, rect, metaphorRef.current);
    physicsRef.current.target = nextTarget;

    const now = performance.now();
    const prev = lastPointerRef.current;
    if (prev) {
      const dx = clientX - prev.x;
      const dtMs = Math.max(8, now - prev.time);
      const speed = clamp(Math.abs(dx) / dtMs, 0.2, 2.2);

      horizontalImpulseRef.current = clamp(horizontalImpulseRef.current + dx * 0.85, -140, 140);

      lastRippleDistRef.current += Math.abs(dx);
      if (metaphorRef.current === 'waterline' && lastRippleDistRef.current > 34) {
        lastRippleDistRef.current = 0;
        const anchor = getHorizontalAnchor(
          physicsRef.current.current,
          rect.width,
          rect.height,
          'waterline',
        );
        ripplesRef.current = [
          ...ripplesRef.current.slice(-12),
          createRipple(anchor.x, anchor.y, speed * 1.05, false),
        ];
      }
    }

    if (isInitialTouch && metaphorRef.current === 'waterline') {
      const anchor = getHorizontalAnchor(nextTarget, rect.width, rect.height, 'waterline');
      ripplesRef.current = [
        ...ripplesRef.current.slice(-10),
        createRipple(anchor.x, anchor.y, 1.0, false),
      ];
    }

    lastPointerRef.current = { x: clientX, y: clientY, time: now };
    ambientTone.playGlidePulse(nextTarget, soundEnabledRef.current);
  };

  const handlePointerDown = (e: React.PointerEvent<HTMLCanvasElement>) => {
    if (!interactiveRef.current) return;
    if (e.button !== 0 && e.pointerType === 'mouse') return;
    isDraggingRef.current = true;
    holdTargetReadoutRef.current = false;
    activePointerIdRef.current = e.pointerId;
    lastRippleDistRef.current = 0;
    if (typeof e.currentTarget.setPointerCapture === 'function') {
      e.currentTarget.setPointerCapture(e.pointerId);
    }
    onDragStateChangeRef.current(true);
    updateFromPointer(e.clientX, e.clientY, true);
  };

  const handlePointerMove = (e: React.PointerEvent<HTMLCanvasElement>) => {
    if (!isDraggingRef.current || activePointerIdRef.current !== e.pointerId) return;
    updateFromPointer(e.clientX, e.clientY, false);
  };

  const finishPointer = (e: React.PointerEvent<HTMLCanvasElement>) => {
    if (activePointerIdRef.current !== e.pointerId) return;
    isDraggingRef.current = false;
    activePointerIdRef.current = null;
    lastPointerRef.current = null;
    onDragStateChangeRef.current(false);

    const canvas = canvasRef.current;
    if (canvas && metaphorRef.current === 'waterline') {
      const rect = canvas.getBoundingClientRect();
      const anchor = getHorizontalAnchor(
        physicsRef.current.target,
        rect.width,
        rect.height,
        'waterline',
      );
      ripplesRef.current = [
        ...ripplesRef.current.slice(-10),
        createRipple(anchor.x, anchor.y, 0.8, false),
      ];
    }
    if (!hasCanvasLoopRef.current) {
      const finalScore100 = Math.round(clamp(physicsRef.current.target, 0, 10) * 10);
      lastReportedScoreRef.current = finalScore100;
      onScoreChangeRef.current(finalScore100);
    }
  };

  const handleKeyDown = (e: React.KeyboardEvent<HTMLDivElement>) => {
    if (!interactiveRef.current) return;
    let delta = 0;
    if (e.key === 'ArrowRight' || e.key === 'ArrowUp') delta = 0.5;
    else if (e.key === 'ArrowLeft' || e.key === 'ArrowDown') delta = -0.5;
    else if (e.key === 'PageUp') delta = 1.5;
    else if (e.key === 'PageDown') delta = -1.5;
    else if (e.key === 'Home') {
      e.preventDefault();
      physicsRef.current.target = 0;
      lastReportedScoreRef.current = 0;
      holdTargetReadoutRef.current = true;
      onScoreChange(0);
      return;
    } else if (e.key === 'End') {
      e.preventDefault();
      physicsRef.current.target = 10;
      lastReportedScoreRef.current = 100;
      holdTargetReadoutRef.current = true;
      onScoreChange(100);
      return;
    }

    if (delta !== 0) {
      e.preventDefault();
      const next10 = clamp(physicsRef.current.target + delta, 0, 10);
      const next100 = Math.round(next10 * 10);
      physicsRef.current.target = next100 / 10;
      lastReportedScoreRef.current = next100;
      holdTargetReadoutRef.current = true;
      horizontalImpulseRef.current = delta * 36;
      onScoreChange(next100);
      ambientTone.playGlidePulse(next100 / 10, soundEnabledRef.current);
    }
  };

  const clampedScore100 = Math.round(clamp(score, 0, 100));
  const descriptor = getSensoryMoodDescriptor(clampedScore100 / 10);

  return (
    <div
      ref={containerRef}
      className="absolute inset-0 z-0 select-none"
      data-testid="sensory-canvas"
      data-score={String(clampedScore100)}
      data-metaphor={metaphor}
    >
      <canvas
        ref={canvasRef}
        onPointerDown={handlePointerDown}
        onPointerMove={handlePointerMove}
        onPointerUp={finishPointer}
        onPointerCancel={finishPointer}
        className={`block h-full w-full touch-none ${interactive ? 'cursor-ew-resize' : 'pointer-events-none'}`}
        aria-hidden="true"
      />

      {/* Ultra-light archival washi paper grain overlay */}
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-0 opacity-[0.028] mix-blend-multiply"
        style={{
          backgroundImage:
            "url(\"data:image/svg+xml,%3Csvg viewBox='0 0 160 160' xmlns='http://www.w3.org/2000/svg'%3E%3Cfilter id='n'%3E%3CfeTurbulence type='fractalNoise' baseFrequency='0.85' numOctaves='2' stitchTiles='stitch'/%3E%3C/filter%3E%3Crect width='100%25' height='100%25' filter='url(%23n)'/%3E%3C/svg%3E\")",
        }}
      />

      {/* Keyboard & screen-reader accessible horizontal slider counterpart */}
      {interactive && (
        <div
          role="slider"
          tabIndex={0}
          data-testid="mood-sensory-slider"
          aria-orientation="horizontal"
          aria-label="心情分数调节"
          aria-valuemin={0}
          aria-valuemax={100}
          aria-valuenow={clampedScore100}
          aria-valuetext={`${clampedScore100}分，${descriptor.label}`}
          onKeyDown={handleKeyDown}
          className="sr-only focus-visible:not-sr-only focus-visible:absolute focus-visible:bottom-28 focus-visible:left-1/2 focus-visible:-translate-x-1/2 focus-visible:z-30 focus-visible:px-4 focus-visible:py-2 focus-visible:rounded-md focus-visible:bg-stone-900/90 focus-visible:text-stone-100 focus-visible:text-xs focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-stone-400"
        >
          使用左右方向键微调当前心情（当前 {clampedScore100} · {descriptor.label}）
        </div>
      )}
    </div>
  );
};
