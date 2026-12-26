import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Edit2, Plus, Trash2, X } from 'lucide-react';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import type { PageComponentProps } from '@renderer/shared/navigation';
import { valuesApi } from './api';
import { AltitudeRuler } from './AltitudeRuler';
import { renderSpatialField } from './SpatialFieldCanvas';
import {
  type CameraState,
  DEPTH_ZOOM_LEVELS,
  type Vec2,
  type ViewportSize,
  deriveDepthLayer,
  findNearestValueId,
  getAmbientDrift,
  getCameraTargetForSelection,
  getL1WorldPosition,
  getL2ScenarioWorldPosition,
  getPeripheralHorizonPositions,
  isCompactViewport,
  projectWorldToScreen,
  resolveWheelDepthTransition,
  stepCamera,
} from './spatialEngine';
import type { CoreValue, ScenarioKind, ValueFilament, ValueScenario } from './types';
import { ValueEditorModal, type ValueModalMode } from './ValueEditorModal';

function readViewport(el: HTMLElement | null): ViewportSize {
  if (el && el.clientWidth > 0 && el.clientHeight > 0) {
    return { width: el.clientWidth, height: el.clientHeight };
  }
  if (typeof window === 'undefined') {
    return { width: 1280, height: 800 };
  }
  return { width: window.innerWidth, height: window.innerHeight };
}

export const ValuesPage: React.FC<PageComponentProps<'mindspace.values'>> = ({ nav, params }) => {
  const backendStatus = useBackendStatusStore((s) => s.status);
  const containerRef = useRef<HTMLDivElement | null>(null);
  const [viewport, setViewport] = useState<ViewportSize>(() => readViewport(null));

  const [values, setValues] = useState<CoreValue[]>([]);
  const [filaments, setFilaments] = useState<ValueFilament[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const [modalMode, setModalMode] = useState<ValueModalMode | null>(null);

  const [activeValueId, setActiveValueId] = useState<string | null>(params.valueId ?? null);
  const [activeScenarioId, setActiveScenarioId] = useState<string | null>(null);
  const [hoveredValueId, setHoveredValueId] = useState<string | null>(null);
  const [hoveredScenarioId, setHoveredScenarioId] = useState<string | null>(null);

  const revision = useBackendStatusStore((s) => s.revisions.values ?? 0);
  const version = `${backendStatus.connectionGen}:${backendStatus.instanceId}:${revision}`;
  const latest = useRef<{ version: string } | null>(null);
  const loadUniverse = useCallback(async () => {
    const request = { version };
    latest.current = request;
    try {
      const data = await valuesApi.getUniverse();
      if (latest.current !== request) return;
      setValues(data.values);
      setFilaments(data.filaments);
      setError(null);
    } catch (err) {
      if (latest.current !== request) return;
      setError(err instanceof Error ? err.message : '加载价值场失败');
    } finally {
      if (latest.current === request) setLoading(false);
    }
  }, [version]);

  const editing = Boolean(modalMode || submitting);
  useEffect(() => {
    if (backendStatus.state !== 'ready') latest.current = null;
    else if (!editing && latest.current?.version !== version) void loadUniverse();
  }, [backendStatus.state, loadUniverse, version, editing]);

  const depth = deriveDepthLayer(activeValueId, activeScenarioId);

  const activeValue: CoreValue | null = useMemo(
    () => values.find((v) => v.id === activeValueId) ?? null,
    [values, activeValueId],
  );

  const activeScenario: ValueScenario | null = useMemo(
    () => activeValue?.scenarios.find((s) => s.id === activeScenarioId) ?? null,
    [activeValue, activeScenarioId],
  );

  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const l1Refs = useRef<Record<string, HTMLDivElement | null>>({});
  const l2Refs = useRef<Record<string, HTMLDivElement | null>>({});

  const cameraRef = useRef<CameraState>({
    x: { value: 0, velocity: 0 },
    y: { value: 0, velocity: 0 },
    zoom: { value: DEPTH_ZOOM_LEVELS.l1, velocity: 0 },
  });

  const panOffsetRef = useRef<Vec2>({ x: 0, y: 0 });
  const dragRef = useRef({
    active: false,
    moved: false,
    startX: 0,
    startY: 0,
    originPanX: 0,
    originPanY: 0,
  });

  const pointerRef = useRef<Vec2 | null>(null);
  const wheelLockRef = useRef<number>(0);

  const stateRef = useRef({
    viewport,
    values,
    filaments,
    activeValueId,
    activeScenarioId,
    hoveredValueId,
    hoveredScenarioId,
    activeValue,
    depth,
  });

  useEffect(() => {
    stateRef.current = {
      viewport,
      values,
      filaments,
      activeValueId,
      activeScenarioId,
      hoveredValueId,
      hoveredScenarioId,
      activeValue,
      depth,
    };
  }, [
    viewport,
    values,
    filaments,
    activeValueId,
    activeScenarioId,
    hoveredValueId,
    hoveredScenarioId,
    activeValue,
    depth,
  ]);

  useEffect(() => {
    panOffsetRef.current = { x: 0, y: 0 };
  }, [activeValueId, activeScenarioId]);

  useEffect(() => {
    const updateSize = () => setViewport(readViewport(containerRef.current));
    updateSize();
    window.addEventListener('resize', updateSize);
    return () => window.removeEventListener('resize', updateSize);
  }, []);

  const handleSelectValue = useCallback((valueId: string) => {
    setActiveValueId((prev) => {
      if (prev === valueId) {
        if (stateRef.current.activeScenarioId) {
          setActiveScenarioId(null);
          return prev;
        }
        return null;
      }
      setActiveScenarioId(null);
      return valueId;
    });
  }, []);

  const handleSelectScenario = useCallback((scenarioId: string) => {
    setActiveScenarioId((prev) => (prev === scenarioId ? null : scenarioId));
  }, []);

  const handleZoomToL1 = useCallback(() => {
    setActiveScenarioId(null);
    setActiveValueId(null);
  }, []);

  const handleZoomToL2 = useCallback(() => {
    setActiveScenarioId(null);
  }, []);

  const handleVoidClick = useCallback(() => {
    if (dragRef.current.moved) return;
    if (stateRef.current.activeScenarioId) {
      setActiveScenarioId(null);
    } else if (stateRef.current.activeValueId) {
      setActiveValueId(null);
    }
  }, []);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (modalMode) return;
      const {
        values: curValues,
        activeValueId: curValId,
        activeScenarioId: curScId,
        activeValue: curVal,
      } = stateRef.current;

      if (e.key === 'Escape') {
        if (document.activeElement instanceof HTMLElement) {
          document.activeElement.blur();
        }
        if (curScId) {
          setActiveScenarioId(null);
        } else if (curValId) {
          setActiveValueId(null);
        }
        return;
      }

      if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') {
        const dir = e.key === 'ArrowRight' ? 1 : -1;
        if (curVal && curScId && curVal.scenarios.length > 0) {
          e.preventDefault();
          const idx = curVal.scenarios.findIndex((s) => s.id === curScId);
          const nextSc =
            curVal.scenarios[(idx + dir + curVal.scenarios.length) % curVal.scenarios.length];
          if (nextSc) setActiveScenarioId(nextSc.id);
        } else if (curValId && curValues.length > 0) {
          e.preventDefault();
          const idx = curValues.findIndex((v) => v.id === curValId);
          const nextVal = curValues[(idx + dir + curValues.length) % curValues.length];
          if (nextVal) {
            setActiveValueId(nextVal.id);
            setActiveScenarioId(null);
          }
        }
      }
    };

    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [modalMode]);

  const handleWheel = useCallback(
    (e: React.WheelEvent<HTMLDivElement>) => {
      if (modalMode) return;
      if (Math.abs(e.deltaY) < 12) return;
      const now = performance.now();
      if (now - wheelLockRef.current < 380) return;

      const s = stateRef.current;
      const cam = {
        x: cameraRef.current.x.value,
        y: cameraRef.current.y.value,
        zoom: cameraRef.current.zoom.value,
      };
      const pointerPos = pointerRef.current ?? {
        x: s.viewport.width * 0.5,
        y: s.viewport.height * 0.5,
      };
      const nearest = findNearestValueId(s.values, pointerPos, cam, s.viewport);
      const next = resolveWheelDepthTransition({
        deltaY: e.deltaY,
        activeValueId: s.activeValueId,
        activeScenarioId: s.activeScenarioId,
        hoveredValueId: s.hoveredValueId,
        hoveredScenarioId: s.hoveredScenarioId,
        nearestValueId: nearest,
        defaultFirstScenarioId: s.activeValue?.scenarios[0]?.id ?? null,
      });

      if (next.activeValueId !== s.activeValueId || next.activeScenarioId !== s.activeScenarioId) {
        wheelLockRef.current = now;
        setActiveValueId(next.activeValueId);
        setActiveScenarioId(next.activeScenarioId);
      }
    },
    [modalMode],
  );

  const handlePointerDown = useCallback((e: React.PointerEvent<HTMLDivElement>) => {
    if (e.button !== 0) return;
    if ((e.target as HTMLElement).closest('button')) return;
    dragRef.current = {
      active: true,
      moved: false,
      startX: e.clientX,
      startY: e.clientY,
      originPanX: panOffsetRef.current.x,
      originPanY: panOffsetRef.current.y,
    };
  }, []);

  const handlePointerMove = useCallback((e: React.PointerEvent<HTMLDivElement>) => {
    const rect = containerRef.current?.getBoundingClientRect();
    const localX = rect ? e.clientX - rect.left : e.clientX;
    const localY = rect ? e.clientY - rect.top : e.clientY;
    pointerRef.current = { x: localX, y: localY };

    if (!dragRef.current.active) return;
    const dx = e.clientX - dragRef.current.startX;
    const dy = e.clientY - dragRef.current.startY;
    if (Math.hypot(dx, dy) > 5) {
      dragRef.current.moved = true;
    }
    const zoom = Math.max(0.8, cameraRef.current.zoom.value);
    const maxPan = stateRef.current.activeValueId ? 110 : 210;
    panOffsetRef.current = {
      x: Math.max(-maxPan, Math.min(maxPan, dragRef.current.originPanX - dx / zoom)),
      y: Math.max(-maxPan, Math.min(maxPan, dragRef.current.originPanY - dy / zoom)),
    };
  }, []);

  const handlePointerUp = useCallback(() => {
    dragRef.current.active = false;
    window.setTimeout(() => {
      dragRef.current.moved = false;
    }, 30);
  }, []);

  const handlePointerLeave = useCallback(() => {
    dragRef.current.active = false;
    pointerRef.current = null;
  }, []);

  // Single unified demand-aware physics + canvas + DOM projection loop (exact MVP physics)
  useEffect(() => {
    let rafId = 0;
    let lastTime = performance.now();
    let lastRenderTime = 0;
    const startTime = lastTime;

    const reducedMotion =
      typeof window !== 'undefined' &&
      typeof window.matchMedia === 'function' &&
      window.matchMedia('(prefers-reduced-motion: reduce)').matches;

    const tick = (now: number) => {
      const dt = Math.min(0.05, Math.max(0.001, (now - lastTime) / 1000));
      lastTime = now;
      const elapsed = (now - startTime) / 1000;

      const {
        viewport: vp,
        values: curValues,
        filaments: curFilaments,
        activeValueId: curValId,
        activeScenarioId: curScId,
        hoveredValueId: hovValId,
        hoveredScenarioId: hovScId,
        activeValue: curVal,
        depth: curDepth,
      } = stateRef.current;

      const target = getCameraTargetForSelection(
        curValues,
        curValId,
        curScId,
        panOffsetRef.current,
        vp,
      );

      if (reducedMotion) {
        cameraRef.current = {
          x: { value: target.x, velocity: 0 },
          y: { value: target.y, velocity: 0 },
          zoom: { value: target.zoom, velocity: 0 },
        };
      } else {
        cameraRef.current = stepCamera(cameraRef.current, target, dt);
      }

      const cam = {
        x: cameraRef.current.x.value,
        y: cameraRef.current.y.value,
        zoom: cameraRef.current.zoom.value,
      };

      const isMoving =
        Math.abs(cameraRef.current.x.velocity) > 0.08 ||
        Math.abs(cameraRef.current.y.velocity) > 0.08 ||
        Math.abs(cameraRef.current.zoom.velocity) > 0.003 ||
        Math.abs(cam.x - target.x) > 0.25 ||
        Math.abs(cam.y - target.y) > 0.25 ||
        Math.abs(cam.zoom - target.zoom) > 0.003 ||
        dragRef.current.active;

      if (!isMoving && now - lastRenderTime < 50) {
        rafId = window.requestAnimationFrame(tick);
        return;
      }
      lastRenderTime = now;

      const ptr = pointerRef.current;
      const parallaxNormX = ptr ? (ptr.x / Math.max(1, vp.width) - 0.5) * 2 : 0;
      const parallaxNormY = ptr ? (ptr.y / Math.max(1, vp.height) - 0.5) * 2 : 0;

      const horizonMap = curValId ? getPeripheralHorizonPositions(curValues, curValId, vp) : null;

      const l2Blend = Math.max(
        0,
        Math.min(1, (cam.zoom - DEPTH_ZOOM_LEVELS.l1) / (DEPTH_ZOOM_LEVELS.l2 - DEPTH_ZOOM_LEVELS.l1)),
      );

      const compact = isCompactViewport(vp);
      const l1ScreenPositions: Record<string, Vec2> = {};

      // Position every L1 node with smooth l2Blend, hover dimming & parallax
      curValues.forEach((val, idx) => {
        const el = l1Refs.current[val.id];
        const worldPos = getL1WorldPosition(val, vp);
        const drift = reducedMotion
          ? { x: 0, y: 0 }
          : getAmbientDrift(idx, elapsed, curValId ? 2.0 : 4.8);
        const parallaxFactor = curValId ? 4 : 10 * val.worldNorm.z;

        const projected = projectWorldToScreen(worldPos, cam, vp, 1);
        let sx = projected.x + drift.x - parallaxNormX * parallaxFactor;
        let sy = projected.y + drift.y - parallaxNormY * parallaxFactor;

        const isActive = curValId === val.id;
        const isHovered = hovValId === val.id;

        let scale = 1;
        let opacity = 1;

        if (!curValId) {
          scale = isHovered ? 1.07 : hovValId ? 0.94 : 1.0;
          opacity = isHovered ? 1 : hovValId ? 0.38 : 0.96;
        } else if (isActive) {
          if (curDepth === 'focus') {
            const parentSpot = compact
              ? { x: vp.width * 0.5, y: 80 }
              : { x: vp.width * 0.5, y: 88 };
            sx = parentSpot.x;
            sy = parentSpot.y;
            scale = 0.62;
            opacity = isHovered ? 0.92 : 0.56;
          } else {
            scale = compact ? 0.86 : 1.02;
            opacity = 1;
          }
        } else if (horizonMap) {
          const hSpot = horizonMap[val.id];
          if (hSpot) {
            sx = projected.x * (1 - l2Blend) + hSpot.x * l2Blend - parallaxNormX * 3;
            sy = projected.y * (1 - l2Blend) + hSpot.y * l2Blend - parallaxNormY * 3;
            scale = curDepth === 'focus' ? 0.52 : compact ? 0.54 : 0.58;
            opacity = curDepth === 'focus' ? 0.0 : isHovered ? 0.96 : 0.44;
          }
        }

        l1ScreenPositions[val.id] = { x: sx, y: sy };

        if (el) {
          const nextTransform = `translate3d(${sx.toFixed(1)}px, ${sy.toFixed(1)}px, 0) translate(-50%, -50%) scale(${scale.toFixed(3)})`;
          const nextOpacity = opacity.toFixed(3);
          const nextPe = opacity < 0.08 ? 'none' : 'auto';
          if (el.style.transform !== nextTransform) el.style.transform = nextTransform;
          if (el.style.opacity !== nextOpacity) el.style.opacity = nextOpacity;
          if (el.style.pointerEvents !== nextPe) el.style.pointerEvents = nextPe;
        }
      });

      // Position L2 scenario nodes with radialBloom, focusBlend & sibling peripheral layout
      const l2ScreenPositions: Record<string, Vec2> = {};
      if (curVal) {
        const anchorScreen = l1ScreenPositions[curVal.id];
        const focusBlend = Math.max(
          0,
          Math.min(
            1,
            (cam.zoom - DEPTH_ZOOM_LEVELS.l2) / (DEPTH_ZOOM_LEVELS.focus - DEPTH_ZOOM_LEVELS.l2),
          ),
        );
        const radialBloom = 0.72 + 0.28 * l2Blend;

        curVal.scenarios.forEach((sc, idx) => {
          const el = l2Refs.current[sc.id];
          const worldPos = getL2ScenarioWorldPosition(curVal, sc, idx, vp);
          const drift = reducedMotion ? { x: 0, y: 0 } : getAmbientDrift(idx + 10, elapsed, 2.2);

          const projected = projectWorldToScreen(worldPos, cam, vp, 1);
          const isFocused = curScId === sc.id;
          const isHovered = hovScId === sc.id;

          let sx = anchorScreen
            ? anchorScreen.x + (projected.x - anchorScreen.x) * radialBloom + drift.x - parallaxNormX * 4
            : projected.x + drift.x - parallaxNormX * 4;
          let sy = anchorScreen
            ? anchorScreen.y + (projected.y - anchorScreen.y) * radialBloom + drift.y - parallaxNormY * 4
            : projected.y + drift.y - parallaxNormY * 4;

          let scale = 0.88 + 0.12 * l2Blend;
          let opacity = l2Blend;

          if (curDepth === 'focus') {
            if (isFocused) {
              const centerX = vp.width * 0.5;
              const centerY = compact ? vp.height * 0.47 : vp.height * 0.5;
              sx = projected.x * (1 - focusBlend) + centerX * focusBlend;
              sy = projected.y * (1 - focusBlend) + centerY * focusBlend;
              scale = 1.0 + 0.04 * focusBlend;
              opacity = 1;
            } else {
              if (compact) {
                opacity = 0;
              } else {
                const siblingOrder = curVal.scenarios
                  .filter((item) => item.id !== curScId)
                  .findIndex((item) => item.id === sc.id);
                const siblingSpots: Vec2[] = [
                  { x: vp.width * 0.14, y: vp.height * 0.48 },
                  { x: vp.width * 0.86, y: vp.height * 0.48 },
                  { x: vp.width * 0.5, y: vp.height * 0.82 },
                ];
                const spot = siblingSpots[siblingOrder] ?? { x: sx, y: sy };
                sx = projected.x * (1 - focusBlend) + spot.x * focusBlend;
                sy = projected.y * (1 - focusBlend) + spot.y * focusBlend;
                scale = isHovered ? 0.84 : 0.78;
                opacity = isHovered ? 0.86 : 0.3;
              }
            }
          } else if (hovScId) {
            scale = isHovered ? 1.03 : 0.97;
            opacity = isHovered ? 1 : 0.55 * l2Blend;
          }

          l2ScreenPositions[sc.id] = { x: sx, y: sy };

          if (el) {
            const nextTransform = `translate3d(${sx.toFixed(1)}px, ${sy.toFixed(1)}px, 0) translate(-50%, -50%) scale(${scale.toFixed(3)})`;
            const nextOpacity = opacity.toFixed(3);
            const nextPe = opacity < 0.12 ? 'none' : 'auto';
            if (el.style.transform !== nextTransform) el.style.transform = nextTransform;
            if (el.style.opacity !== nextOpacity) el.style.opacity = nextOpacity;
            if (el.style.pointerEvents !== nextPe) el.style.pointerEvents = nextPe;
          }
        });
      }

      const canvas = canvasRef.current;
      if (canvas) {
        const dpr = Math.min(window.devicePixelRatio || 1, 1.5);
        const targetW = Math.max(1, Math.round(vp.width * dpr));
        const targetH = Math.max(1, Math.round(vp.height * dpr));
        if (canvas.width !== targetW || canvas.height !== targetH) {
          canvas.width = targetW;
          canvas.height = targetH;
        }
        const ctx = canvas.getContext('2d');
        if (ctx) {
          ctx.save();
          ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
          renderSpatialField(ctx, {
            camera: cam,
            viewport: vp,
            timeSeconds: elapsed,
            pointer: ptr,
            depth: curDepth,
            values: curValues,
            filaments: curFilaments,
            activeValue: curVal,
            activeScenarioId: curScId,
            hoveredValueId: hovValId,
            hoveredScenarioId: hovScId,
            l1ScreenPositions,
            l2ScreenPositions,
          });
          ctx.restore();
        }
      }

      rafId = window.requestAnimationFrame(tick);
    };

    rafId = window.requestAnimationFrame(tick);
    return () => window.cancelAnimationFrame(rafId);
  }, []);

  // CRUD handlers
  const handleSaveValue = async (data: {
    valueId?: string;
    keyword: string;
    english: string;
    essence: string;
    accent: string;
  }) => {
    setSubmitting(true);
    try {
      if (data.valueId) {
        await valuesApi.updateValue({
          valueId: data.valueId,
          keyword: data.keyword,
          english: data.english,
          essence: data.essence,
          accent: data.accent,
          connectionGen: backendStatus.connectionGen,
          expectedInstanceId: backendStatus.instanceId ?? undefined,
        });
      } else {
        const angle = (values.length * 1.15) % (Math.PI * 2);
        await valuesApi.createValue({
          keyword: data.keyword,
          english: data.english,
          essence: data.essence,
          accent: data.accent,
          world_x: Number((Math.cos(angle) * 0.65).toFixed(2)),
          world_y: Number((Math.sin(angle) * 0.55).toFixed(2)),
          world_z: 1.0,
          mobile_x: Number((Math.cos(angle) * 0.45).toFixed(2)),
          mobile_y: Number((Math.sin(angle) * 0.55).toFixed(2)),
          connectionGen: backendStatus.connectionGen,
          expectedInstanceId: backendStatus.instanceId ?? undefined,
        });
      }
      setModalMode(null);
      await loadUniverse();
    } catch (err) {
      setError(err instanceof Error ? err.message : '保存核心价值失败');
    } finally {
      setSubmitting(false);
    }
  };

  const handleDeleteValue = async (valueId: string) => {
    setSubmitting(true);
    try {
      await valuesApi.deleteValue(
        valueId,
        backendStatus.connectionGen,
        backendStatus.instanceId ?? undefined,
      );
      if (activeValueId === valueId) {
        setActiveValueId(null);
        setActiveScenarioId(null);
      }
      setModalMode(null);
      await loadUniverse();
    } catch (err) {
      setError(err instanceof Error ? err.message : '删除核心价值失败');
    } finally {
      setSubmitting(false);
    }
  };

  const handleSaveScenario = async (data: {
    scenarioId?: string;
    valueId: string;
    kind: ScenarioKind;
    context: string;
    commitment: string;
    practice: string;
  }) => {
    setSubmitting(true);
    try {
      if (data.scenarioId) {
        await valuesApi.updateScenario({
          scenarioId: data.scenarioId,
          kind: data.kind,
          context: data.context,
          commitment: data.commitment,
          practice: data.practice,
          connectionGen: backendStatus.connectionGen,
          expectedInstanceId: backendStatus.instanceId ?? undefined,
        });
      } else {
        await valuesApi.createScenario({
          valueId: data.valueId,
          kind: data.kind,
          context: data.context,
          commitment: data.commitment,
          practice: data.practice,
          connectionGen: backendStatus.connectionGen,
          expectedInstanceId: backendStatus.instanceId ?? undefined,
        });
      }
      setModalMode(null);
      await loadUniverse();
    } catch (err) {
      setError(err instanceof Error ? err.message : '保存践行条目失败');
    } finally {
      setSubmitting(false);
    }
  };

  const handleDeleteScenario = async (scenarioId: string) => {
    setSubmitting(true);
    try {
      await valuesApi.deleteScenario(
        scenarioId,
        backendStatus.connectionGen,
        backendStatus.instanceId ?? undefined,
      );
      if (activeScenarioId === scenarioId) {
        setActiveScenarioId(null);
      }
      setModalMode(null);
      await loadUniverse();
    } catch (err) {
      setError(err instanceof Error ? err.message : '删除践行条目失败');
    } finally {
      setSubmitting(false);
    }
  };

  const handleDeleteValueWithConfirm = (val: CoreValue, e: React.MouseEvent) => {
    e.stopPropagation();
    if (submitting) return;
    if (!window.confirm(`确定要删除核心价值「${val.keyword}」及其下所有践行吗？`)) return;
    void handleDeleteValue(val.id);
  };

  const handleDeleteScenarioWithConfirm = (sc: ValueScenario, e: React.MouseEvent) => {
    e.stopPropagation();
    if (submitting) return;
    if (!window.confirm(`确定要删除践行「${sc.context}」吗？`)) return;
    void handleDeleteScenario(sc.id);
  };

  const compact = isCompactViewport(viewport);

  return (
    <div
      ref={containerRef}
      data-testid="values-page"
      data-depth={depth}
      data-active-value={activeValueId ?? ''}
      data-active-scenario={activeScenarioId ?? ''}
      onClick={handleVoidClick}
      onWheel={handleWheel}
      onPointerDown={handlePointerDown}
      onPointerMove={handlePointerMove}
      onPointerUp={handlePointerUp}
      onPointerLeave={handlePointerLeave}
      style={{
        backgroundColor: '#F6F3EC',
        backgroundImage:
          'radial-gradient(circle at 22% 18%, rgba(255, 253, 248, 0.92) 0%, rgba(246, 243, 236, 0) 58%), radial-gradient(circle at 82% 84%, rgba(226, 218, 203, 0.42) 0%, rgba(246, 243, 236, 0) 52%)',
      }}
      className="relative w-full h-full overflow-hidden select-none text-[#1C1917] cursor-grab active:cursor-grabbing"
    >
      {/* Retina 2D Spatial Canvas */}
      <canvas
        ref={canvasRef}
        className="pointer-events-none absolute inset-0 w-full h-full z-0"
        aria-hidden="true"
      />

      {/* Top Navigation & Subtle Management Actions */}
      <div className="pointer-events-none absolute inset-x-0 top-5 z-30 flex items-center justify-between px-6 md:px-10">
        <div className="flex items-center gap-5">
          <div
            className="hidden sm:block transition-opacity duration-500"
            style={{ opacity: depth === 'l1' ? 1 : 0 }}
          >
            <span className="font-editorial text-xs font-semibold tracking-[0.28em] text-[#292524]">
              本心 · 个人价值场
            </span>
          </div>
        </div>

        <div className="pointer-events-auto flex items-center gap-2">
          {depth === 'l1' && (
            <button
              type="button"
              onClick={(e) => {
                e.stopPropagation();
                setModalMode({ kind: 'create-value' });
              }}
              className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-full text-xs tracking-wider bg-white/70 hover:bg-white border border-[#DDD5C7] text-[#44403C] transition-colors cursor-pointer"
            >
              <Plus className="w-3.5 h-3.5" />
              <span>新增价值</span>
            </button>
          )}
          {depth === 'l2' && activeValue && (
            <>
              <button
                type="button"
                onClick={(e) => {
                  e.stopPropagation();
                  setModalMode({ kind: 'edit-value', value: activeValue });
                }}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-full text-xs tracking-wider bg-white/70 hover:bg-white border border-[#DDD5C7] text-[#44403C] transition-colors cursor-pointer"
              >
                <Edit2 className="w-3 h-3" />
                <span>编辑价值</span>
              </button>
              <button
                type="button"
                onClick={(e) => handleDeleteValueWithConfirm(activeValue, e)}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-full text-xs tracking-wider bg-white/70 hover:bg-[#FEF2F2] border border-[#DDD5C7] hover:border-[#E5B8B8] text-[#8C3B3B] transition-colors cursor-pointer"
              >
                <Trash2 className="w-3 h-3" />
                <span>删除价值</span>
              </button>
              <button
                type="button"
                onClick={(e) => {
                  e.stopPropagation();
                  setModalMode({ kind: 'create-scenario', value: activeValue });
                }}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-full text-xs tracking-wider bg-[#1C1917] text-[#F6F3EC] hover:bg-[#292524] transition-colors cursor-pointer"
              >
                <Plus className="w-3.5 h-3.5" />
                <span>新增践行</span>
              </button>
            </>
          )}
          {depth === 'focus' && activeValue && activeScenario && (
            <>
              <button
                type="button"
                onClick={(e) => {
                  e.stopPropagation();
                  setModalMode({
                    kind: 'edit-scenario',
                    value: activeValue,
                    scenario: activeScenario,
                  });
                }}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-full text-xs tracking-wider bg-white/75 hover:bg-white border border-[#DDD5C7] text-[#44403C] transition-colors cursor-pointer"
              >
                <Edit2 className="w-3 h-3" />
                <span>编辑践行</span>
              </button>
              <button
                type="button"
                onClick={(e) => handleDeleteScenarioWithConfirm(activeScenario, e)}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-full text-xs tracking-wider bg-white/75 hover:bg-[#FEF2F2] border border-[#DDD5C7] hover:border-[#E5B8B8] text-[#8C3B3B] transition-colors cursor-pointer"
              >
                <Trash2 className="w-3 h-3" />
                <span>删除践行</span>
              </button>
            </>
          )}
          <button
            type="button"
            onClick={(e) => {
              e.stopPropagation();
              if (nav.canGoBack) nav.goBack();
              else nav.selectSpace('mindspace');
            }}
            aria-label={'返回' + (nav.backLabel ?? '心灵空间')}
            title={'返回' + (nav.backLabel ?? '心灵空间')}
            className="p-2 rounded-full text-[#57534E] hover:text-[#1C1917] hover:bg-black/5 transition-colors cursor-pointer"
          >
            <X className="w-5 h-5" />
          </button>
        </div>
      </div>

      {error && (
        <div className="fixed top-6 left-1/2 -translate-x-1/2 z-50 px-4 py-2 rounded bg-[#9F3A3A] text-white text-xs shadow">
          {error}
        </div>
      )}

      {loading && (
        <div className="absolute inset-0 z-20 flex items-center justify-center">
          <span className="font-editorial text-sm tracking-[0.25em] text-[#78716C] animate-pulse">
            展开价值场…
          </span>
        </div>
      )}

      {/* L1 Core Value Nodes — pure unboxed floating typography */}
      <section aria-label="一级核心价值" className="absolute inset-0 z-10 pointer-events-none">
        {values.map((val) => {
          const isActive = activeValueId === val.id;
          const isHovered = hoveredValueId === val.id;
          const isPeripheral = activeValueId !== null && !isActive;

          return (
            <div
              key={val.id}
              ref={(node) => {
                l1Refs.current[val.id] = node;
              }}
              role="button"
              tabIndex={0}
              aria-pressed={isActive}
              onClick={(e) => {
                e.stopPropagation();
                handleSelectValue(val.id);
              }}
              onKeyDown={(e) => {
                if (e.key === 'Enter' || e.key === ' ') {
                  e.preventDefault();
                  handleSelectValue(val.id);
                }
              }}
              onMouseEnter={() => setHoveredValueId(val.id)}
              onMouseLeave={() => setHoveredValueId((prev) => (prev === val.id ? null : prev))}
              onFocus={() => setHoveredValueId(val.id)}
              onBlur={() => setHoveredValueId((prev) => (prev === val.id ? null : prev))}
              className="group will-change-transform absolute left-0 top-0 flex flex-col items-center text-center bg-transparent border-0 p-3 cursor-pointer transition-colors duration-200 focus:outline-none"
              style={{
                minWidth: isPeripheral ? '56px' : '110px',
                minHeight: '48px',
              }}
            >
              <span
                className="flex items-center gap-2 text-[11px] tracking-[0.26em] transition-colors duration-200"
                style={{
                  color: isActive || isHovered ? val.accent : '#8C857B',
                }}
              >
                <span
                  aria-hidden="true"
                  className="inline-block w-1.5 h-1.5 rounded-full transition-transform duration-300"
                  style={{
                    backgroundColor: val.accent,
                    opacity: isActive || isHovered ? 0.9 : 0.45,
                    transform: isActive || isHovered ? 'scale(1.25)' : 'scale(0.85)',
                  }}
                />
                <span>{val.roman}</span>
              </span>

              <span
                className="font-editorial mt-1 font-semibold tracking-[0.18em] leading-none transition-colors duration-300 whitespace-nowrap"
                style={{
                  fontSize: compact
                    ? isPeripheral
                      ? '1.35rem'
                      : '2.15rem'
                    : isActive && depth === 'l2'
                      ? '3.25rem'
                      : '2.75rem',
                  color: isActive || isHovered ? val.accent : '#1C1917',
                  paddingLeft: '0.18em',
                }}
              >
                {val.keyword}
              </span>

              {!isPeripheral && val.english && (
                <span className="italic mt-1.5 text-[12px] tracking-[0.18em] text-[#78716C]">
                  {val.english}
                </span>
              )}

              {!isPeripheral && depth !== 'focus' && (isActive || isHovered) && val.essence && (
                <span className="mt-3 max-w-[260px] md:max-w-[295px] text-[12.5px] md:text-[13.5px] leading-[1.78] text-[#57534E] font-normal transition-opacity duration-300">
                  <span
                    aria-hidden="true"
                    className="block mx-auto mb-2.5 h-px w-6"
                    style={{ backgroundColor: val.accent, opacity: 0.45 }}
                  />
                  {val.essence}
                </span>
              )}

              {/* Subtle inline Edit / Delete actions on hover in L1 or L2 */}
              {!isPeripheral && depth !== 'focus' && isHovered && (
                <div className="mt-2.5 flex items-center gap-2">
                  <button
                    type="button"
                    onClick={(e) => {
                      e.stopPropagation();
                      setModalMode({ kind: 'edit-value', value: val });
                    }}
                    className="inline-flex items-center gap-1 px-2 py-0.5 rounded text-[11px] bg-white/80 hover:bg-white border border-[#DDD5C7] text-[#57534E] hover:text-[#1C1917] cursor-pointer"
                    title="编辑价值"
                  >
                    <Edit2 className="w-3 h-3" />
                    <span>编辑</span>
                  </button>
                  <button
                    type="button"
                    onClick={(e) => handleDeleteValueWithConfirm(val, e)}
                    className="inline-flex items-center gap-1 px-2 py-0.5 rounded text-[11px] bg-white/80 hover:bg-[#FEF2F2] border border-[#DDD5C7] hover:border-[#E5B8B8] text-[#8C3B3B] cursor-pointer"
                    title="删除价值"
                  >
                    <Trash2 className="w-3 h-3" />
                    <span>删除</span>
                  </button>
                </div>
              )}
            </div>
          );
        })}
      </section>

      {/* L2 Situational & Role Commitments — pure unboxed radial typography */}
      {activeValue && (
        <section
          aria-label={`${activeValue.keyword}的二级情景与角色践行`}
          className="absolute inset-0 z-20 pointer-events-none"
        >
          {activeValue.scenarios.map((sc) => {
            const isFocused = activeScenarioId === sc.id;
            const isHovered = hoveredScenarioId === sc.id;
            const kindLabel = sc.kind === 'situation' ? '情景' : '角色';

            const alignClass =
              isFocused || compact
                ? 'items-center text-center'
                : sc.quadrant === 0 || sc.quadrant === 2
                  ? 'items-end text-right'
                  : 'items-start text-left';

            return (
              <div
                key={sc.id}
                ref={(node) => {
                  l2Refs.current[sc.id] = node;
                }}
                role="button"
                tabIndex={0}
                aria-expanded={isFocused}
                onClick={(e) => {
                  e.stopPropagation();
                  handleSelectScenario(sc.id);
                }}
                onKeyDown={(e) => {
                  if (e.key === 'Enter' || e.key === ' ') {
                    e.preventDefault();
                    handleSelectScenario(sc.id);
                  }
                }}
                onMouseEnter={() => setHoveredScenarioId(sc.id)}
                onMouseLeave={() =>
                  setHoveredScenarioId((prev) => (prev === sc.id ? null : prev))
                }
                onFocus={() => setHoveredScenarioId(sc.id)}
                onBlur={() => setHoveredScenarioId((prev) => (prev === sc.id ? null : prev))}
                className={`will-change-transform absolute left-0 top-0 flex flex-col ${alignClass} bg-transparent border-0 p-2.5 cursor-pointer transition-colors duration-200 focus:outline-none`}
                style={{
                  width: isFocused
                    ? compact
                      ? 'min(86vw, 340px)'
                      : '460px'
                    : compact
                      ? 'min(84vw, 315px)'
                      : '310px',
                }}
              >
                <span className="flex items-center gap-1.5 text-[11.5px] md:text-[12px] tracking-[0.06em] leading-snug">
                  <span className="font-medium shrink-0" style={{ color: activeValue.accent }}>
                    {kindLabel}
                  </span>
                  <span aria-hidden="true" className="text-[#A8A29E]">
                    ·
                  </span>
                  <span
                    className="transition-colors duration-200"
                    style={{
                      color: isFocused || isHovered ? '#292524' : '#57534E',
                    }}
                  >
                    {sc.context}
                  </span>
                </span>

                <span
                  className="font-editorial mt-1.5 md:mt-2 font-normal leading-[1.68] transition-colors duration-200"
                  style={{
                    fontSize: isFocused
                      ? compact
                        ? '1.25rem'
                        : '1.55rem'
                      : compact
                        ? '0.94rem'
                        : '1.05rem',
                    color: isFocused || isHovered ? '#1C1917' : '#292524',
                  }}
                >
                  {sc.commitment}
                </span>

                {isFocused && sc.practice && (
                  <span className="mt-5 flex flex-col items-center">
                    <span
                      aria-hidden="true"
                      className="mb-4 h-px w-10"
                      style={{ backgroundColor: activeValue.accent, opacity: 0.45 }}
                    />
                    <span className="text-[13.5px] md:text-[15px] leading-[1.9] text-[#57534E] font-normal max-w-[400px]">
                      {sc.practice}
                    </span>
                    <span className="mt-6 text-[11px] tracking-[0.18em] text-[#8C857B]">
                      再触此处或空白处退回情景场
                    </span>
                  </span>
                )}

                {/* Subtle inline Edit / Delete actions on hover in L2 */}
                {!isFocused && isHovered && (
                  <div className="mt-2 flex items-center gap-2">
                    <button
                      type="button"
                      onClick={(e) => {
                        e.stopPropagation();
                        setModalMode({
                          kind: 'edit-scenario',
                          value: activeValue,
                          scenario: sc,
                        });
                      }}
                      className="inline-flex items-center gap-1 px-2 py-0.5 rounded text-[11px] bg-white/80 hover:bg-white border border-[#DDD5C7] text-[#57534E] hover:text-[#1C1917] cursor-pointer"
                      title="编辑践行"
                    >
                      <Edit2 className="w-3 h-3" />
                      <span>编辑</span>
                    </button>
                    <button
                      type="button"
                      onClick={(e) => handleDeleteScenarioWithConfirm(sc, e)}
                      className="inline-flex items-center gap-1 px-2 py-0.5 rounded text-[11px] bg-white/80 hover:bg-[#FEF2F2] border border-[#DDD5C7] hover:border-[#E5B8B8] text-[#8C3B3B] cursor-pointer"
                      title="删除践行"
                    >
                      <Trash2 className="w-3 h-3" />
                      <span>删除</span>
                    </button>
                  </div>
                )}
              </div>
            );
          })}
        </section>
      )}

      {/* Bottom Spatial Altitude Ruler */}
      <AltitudeRuler
        depth={depth}
        activeValue={activeValue}
        activeScenario={activeScenario}
        onZoomToL1={handleZoomToL1}
        onZoomToL2={handleZoomToL2}
      />

      {/* Create / Edit Modal */}
      {modalMode && (
        <ValueEditorModal
          mode={modalMode}
          submitting={submitting}
          onClose={() => setModalMode(null)}
          onSaveValue={handleSaveValue}
          onDeleteValue={handleDeleteValue}
          onSaveScenario={handleSaveScenario}
          onDeleteScenario={handleDeleteScenario}
        />
      )}
    </div>
  );
};

export default ValuesPage;
