import { useEffect, useRef } from 'react';
import type { DayPhase } from './dayPhase';

export function Landscape({ phase }: { phase: DayPhase }) {
  const ref = useRef<HTMLCanvasElement>(null);
  useEffect(() => {
    const canvas = ref.current;
    if (!canvas || typeof ResizeObserver === 'undefined') return;
    let frame = 0;
    function redraw() {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(() => draw(canvas!, phase));
    }
    const observer = new ResizeObserver(redraw);
    observer.observe(canvas);
    redraw();
    return () => {
      observer.disconnect();
      cancelAnimationFrame(frame);
    };
  }, [phase]);
  return (
    <div className="lp-sky" aria-hidden="true">
      <canvas ref={ref} />
    </div>
  );
}

// Deterministic ridges, reflections and paper grain, scaled to the header.
function draw(sky: HTMLCanvasElement, phase: DayPhase) {
  const width = sky.offsetWidth,
    height = sky.offsetHeight;
  if (!width || !height) return;
  const W = Math.round((width * 298) / height),
    H = 298,
    scale = 2;
  sky.width = scale * W;
  sky.height = scale * H;
  const ctx = sky.getContext('2d')!;
  if (!ctx) return;
  ctx.scale(scale, scale);
  let seed = 930;
  function rand() {
    seed = (Math.imul(1664525, seed) + 1013904223) >>> 0;
    return seed / 4294967296;
  }
  const color = (day: string, night: string, dawn = day, dusk = day) => {
    switch (phase) {
      case 'dawn': return dawn;
      case 'day': return day;
      case 'dusk': return dusk;
      case 'night': return night;
    }
  };
  const grad = (x: number, y: number, X: number, Y: number, arr: [number, string][]) => {
    const g = ctx.createLinearGradient(x, y, X, Y);
    arr.forEach(([t, c]) => g.addColorStop(t, c));
    return g;
  };
  function disc(x: number, y: number, r: number, fill: string | CanvasGradient) {
    ctx.fillStyle = fill;
    ctx.beginPath();
    ctx.arc(x, y, r, 0, Math.PI * 2);
    ctx.fill();
  }
  function stroke(x: number, y: number, X: number, Y: number, fill: string | CanvasGradient, sz: number) {
    ctx.beginPath();
    ctx.moveTo(x, y);
    ctx.lineTo(X, Y);
    ctx.lineWidth = sz;
    ctx.strokeStyle = fill;
    ctx.stroke();
  }
  const sun = W * (width < 431 ? 0.759 : phase === 'dawn' ? 0.62 : phase === 'dusk' ? 0.67 : 0.648);
  const sunY = width < 431 ? 61 : { dawn: 103, day: 76, dusk: 101, night: 84 }[phase];
  const fog = color('#f5f7f6', '#182534', '#faf5f2', '#fbf1ea');
  ctx.fillStyle = grad(0, 0, 0, H, [
    [0, color('#ccdedd', '#14283e', '#c4cce3', '#c6b5c9')],
    [0.31, color('#f7ede1', '#45546b', '#f7dcd8', '#f6b798')],
    [0.56, color('#f6f1e9', '#30495d', '#fff0dc', '#ffdfb7')],
    [1, fog],
  ]);
  ctx.fillRect(0, 0, W, H);
  const halo = ctx.createRadialGradient(sun, sunY, 4, sun, sunY, 206);
  halo.addColorStop(0, color('#fff1c5', '#aabed56b', '#fff2cc', '#ffdf83'));
  halo.addColorStop(0.36, color('#ffe6c5ab', '#7197b33b', '#ffe0c6cd', '#ffb362aa'));
  halo.addColorStop(1, '#ffddad00');
  disc(sun, sunY, 207, halo);
  disc(sun, sunY, 21, color('#fffdf3', '#faf1dc', '#fff9ef', '#fff1bd'));
  for (let i = 0; i < 250; i++) {
    const x = W * rand(),
      y = 20 + rand() * 91;
    stroke(
      x,
      y,
      x + rand() * 115,
      y - 0.3 - rand() * 4,
      color('#fffdfa28', '#ffffff09'),
      0.3 + rand() * 2,
    );
  }
  const pine = (x: number, y: number, h: number, c: string | CanvasGradient) => {
    const w = h * (0.117 + rand() * 0.078),
      lean = (rand() - 0.5) * w * 0.5;
    stroke(x, y, x + lean, y - h, c, h * 0.016);
    ctx.fillStyle = c;
    ctx.beginPath();
    ctx.moveTo(x + lean, y - h);
    for (const s of [1, -1]) {
      for (let j = 1; j <= 24; j++) {
        const frac = s === 1 ? j / 25 : (25 - j) / 25;
        const cy = y - h + h * frac * 0.89,
          dx = x + lean * (1 - frac);
        const r = w * (0.09 + frac) * (0.4 + rand() * 0.63);
        ctx.lineTo(dx + s * r * 0.36, cy - h * 0.043);
        ctx.lineTo(dx + s * r * 0.76, cy);
        ctx.lineTo(dx + s * r, cy + h * 0.03 * rand());
        ctx.lineTo(dx + s * r * 0.65, cy + h * 0.02);
      }
      if (s === 1) ctx.lineTo(x, y - h * 0.08);
    }
    ctx.closePath();
    ctx.fill();
  };
  function ridge(
    points: [number, number][],
    grain: number,
    upper: string,
    lower: string,
    base: number,
    trees = 0,
  ) {
    const line = [];
    const wave = Array.from({ length: 8 }, (_, k) =>
      Array.from({ length: Math.ceil(W / (1 << k)) + 2 }, () => rand() - 0.5),
    );
    let a = 0;
    ctx.beginPath();
    ctx.moveTo(0, base);
    for (let x = 0; x <= W; x++) {
      const t = x / W;
      while (points[a + 1]![0] < t) a++;
      const [x1, y1] = points[a]!,
        [x2, y2] = points[a + 1]!,
        d = (t - x1) / (x2 - x1);
      const n = wave.reduce((v, s, k) => {
        const j = x / (1 << k),
          i = j | 0;
        return v + (s[i]! + (s[i + 1]! - s[i]!) * (j - i)) * (1 + k * 0.48);
      }, 0);
      const y = Math.min(base, y1 + (y2 - y1) * (d * 0.7 + 0.3 * d * d * (3 - 2 * d)) + grain * n);
      line.push(y);
      ctx.lineTo(x, y);
    }
    ctx.lineTo(W, base);
    ctx.closePath();
    ctx.fillStyle = grad(0, Math.min(...points.map((v) => v[1])), 0, base, [
      [0, upper],
      [1, lower],
    ]);
    ctx.fill();
    if (trees) {
      for (let x = 0; x < W; x += 0.4 + rand() * 1.4) {
        const top = line[Math.floor(x)]!;
        if (top > base - 3) continue;
        const h = (0.12 + Math.pow(rand(), 2) * 0.94) * trees * Math.min(1, (base - top) / 27);
        ctx.globalAlpha = 0.33 + rand() * 0.4;
        pine(x, top + 2, h + 2, upper);
      }
      ctx.globalAlpha = 1;
    }
    ctx.save();
    ctx.clip();
    for (let k = 0; k < 360; k++) {
      const x = Math.floor(rand() * W),
        y = line[x]! + rand() * 52;
      stroke(x, y, x + rand() * 58, y + rand() * 5, color('#fff8ed14', '#faffe509'), rand() * 3);
    }
    ctx.restore();
  }
  ridge(
    [
      [0, 55],
      [0.12, 75],
      [0.27, 109],
      [0.39, 85],
      [0.425, 94],
      [0.494, 70],
      [0.533, 89],
      [0.556, 83],
      [0.633, 126],
      [0.694, 114],
      [0.764, 76],
      [0.794, 82],
      [0.873, 49],
      [0.94, 72],
      [1, 42],
    ],
    1.32,
    color('#9ab2b59c', '#62768d', '#a396b190', '#a5727c89'),
    color('#f4eeea', '#465366', '#ffe7de', '#ffddbd'),
    162,
  );
  ridge(
    [
      [0, 88],
      [0.17, 115],
      [0.24, 104],
      [0.32, 121],
      [0.41, 101],
      [0.48, 119],
      [0.51, 113],
      [0.61, 145],
      [0.688, 124],
      [0.742, 111],
      [0.79, 96],
      [0.82, 105],
      [0.936, 74],
      [1, 88],
    ],
    1.1,
    color('#9ebfc4', '#435d74', '#a9b2c8', '#ac8390'),
    color('#f4f1e9', '#455467', '#fbefec', '#f8c9af'),
    164,
    3,
  );
  ridge(
    [
      [0, 87],
      [0.07, 116],
      [0.145, 133],
      [0.24, 124],
      [0.32, 142],
      [0.388, 127],
      [0.432, 134],
      [0.52, 142],
      [0.576, 157],
      [0.628, 154],
      [0.76, 132],
      [0.86, 94],
      [0.93, 99],
      [1, 66],
    ],
    0.87,
    color('#7c9eae', '#2b485f', '#8594b0', '#736886'),
    color('#ebeff0', '#435568', '#f7efec', '#f8cbbb'),
    173,
    7,
  );
  const water = 161;
  ctx.fillStyle = grad(0, water, 0, H, [
    [0, color('#e6edef', '#3c5366', '#f9e5dc', '#ffd6b4')],
    [0.36, color('#d8e3e7', '#2a4155', '#dde1ef', '#e6bdb8')],
    [1, fog],
  ]);
  ctx.fillRect(0, water, W, H - water);
  const reflect = ctx.createRadialGradient(sun, water, 1, sun, water, 130);
  reflect.addColorStop(0, color('#fff0d7', '#faebcf29', '#fff1d6', '#fff1a8'));
  reflect.addColorStop(1, '#ffedca00');
  ctx.fillStyle = reflect;
  ctx.fillRect(sun - 130, water, 260, H - water);
  for (let i = 0; i < 1000; i++) {
    const x = W * rand(),
      y = water + rand() * rand() * 99;
    stroke(
      x,
      y,
      x + rand() ** 2 * 61,
      y,
      color(i % 2 ? '#ffffff68' : '#83a1b024', i % 2 ? '#c9e4ef19' : '#1e314533'),
      rand() + 0.2,
    );
  }
  for (let i = 0; i < 55; i++) {
    const x = sun + (rand() - 0.5) * 57 - 8,
      y = water + rand() * 51;
    stroke(x, y, x + rand() * 17, y, '#fff8e8b8', rand() * 1.5);
  }
  ridge(
    [
      [0, 108],
      [0.12, 143],
      [0.31, 154],
      [0.467, 169],
      [0.523, 179],
      [0.581, 188],
      [0.72, 187],
      [0.791, 159],
      [0.875, 136],
      [0.944, 112],
      [1, 108],
    ],
    0.65,
    color('#4f7d87', '#173849', '#667e9b', '#645c75'),
    color('#b3c8ce', '#2b4351', '#cecfe0', '#d3a6a7'),
    182,
    16,
  );
  ridge(
    [
      [0, 127],
      [0.118, 180],
      [0.27, 184],
      [0.43, 218],
      [0.55, 294],
      [0.7, 290],
      [0.8, 182],
      [0.92, 154],
      [1, 124],
    ],
    0.85,
    color('#3b666e', '#122d40', '#4d617b', '#423856'),
    color('#b0c6cf', '#203c50', '#b5c6d7', '#b88d93'),
    270,
    29,
  );
  for (let i = 0; i < 52; i++) {
    const x = W * (0.915 + rand() * 0.1);
    const base = 202 + rand() * 44;
    pine(
      x,
      base,
      base - 165 + (x / W - 0.915) * 410 + rand() * 40,
      grad(0, 100, 0, 229, [
        [0, color('#466479', '#122637', '#546986', '#4d3a54')],
        [0.48, color('#55768baf', '#1b3044c4', '#6a7198af', '#735472af')],
        [1, '#658ba000'],
      ]),
    );
  }
  ctx.fillStyle = grad(0, 182, 0, 265, [
    [0, '#ffffff00'],
    [1, fog],
  ]);
  ctx.fillRect(0, 182, W, 116);
  const front = grad(0, 0, W, 0, [
    [0, color('#f3f5efe6', '#1d2c3fed', '#fbf6f5ec', '#fff3e9ed')],
    [0.17, color('#f4f5efea', '#202f43de', '#f6eff0ed', '#fff0e2e3')],
    [0.4, color('#f6f7f574', '#20324761', '#fff7f476', '#ffebd976')],
    [0.62, '#ffffff00'],
  ]);
  ctx.fillStyle = front;
  ctx.fillRect(0, 0, W, H);
  const bird = (x: number, y: number, s: number, r: number) => {
    ctx.save();
    ctx.translate(x * W, y);
    ctx.rotate(r);
    ctx.scale(s, s);
    ctx.beginPath();
    ctx.moveTo(-9, -3.7);
    ctx.quadraticCurveTo(-3, -3.2, 0, 0.4);
    ctx.quadraticCurveTo(4, -3.5, 9, -2.5);
    ctx.quadraticCurveTo(3, -1.7, 0, 2.5);
    ctx.quadraticCurveTo(-3, -1.8, -9, -3.7);
    ctx.fillStyle = color('#506477', '#d1d7dc');
    ctx.fill();
    ctx.restore();
  };
  if (width > 430) {
    bird(0.513, 51, 0.8, -0.23);
    bird(0.542, 43, 0.56, 0.13);
    bird(0.563, 60, 0.5, -0.07);
    bird(0.483, 58, 0.4, 0.2);
  }
  const ship = W * 0.596;
  ctx.save();
  ctx.translate(ship, 176);
  ctx.fillStyle = color('#4a6874', '#b6c3cb');
  ctx.beginPath();
  ctx.moveTo(-14, -1);
  ctx.lineTo(13, -1);
  ctx.lineTo(7, 2);
  ctx.lineTo(-9, 2);
  ctx.closePath();
  ctx.fill();
  stroke(1, 0, 1, -27, color('#607986', '#d6dce2'), 0.9);
  ctx.beginPath();
  ctx.moveTo(-11, -3);
  ctx.quadraticCurveTo(-1, -18, 0, -26);
  ctx.lineTo(0, -3);
  ctx.closePath();
  ctx.fillStyle = color('#bc835d', '#edb798');
  ctx.fill();
  ctx.beginPath();
  ctx.moveTo(3, -23);
  ctx.lineTo(11, -3);
  ctx.lineTo(3, -3);
  ctx.closePath();
  ctx.fillStyle = '#fcfbf0';
  ctx.fill();
  stroke(-10, 5, 8, 5, '#9da6a4', 0.9);
  stroke(-21, 4, -12, 4, '#b1b8bc', 0.8);
  ctx.restore();
  const pic = ctx.getImageData(0, 0, sky.width, sky.height);
  for (let i = 0; i < pic.data.length; i += 4) {
    const n = (rand() - 0.5) * 9;
    for (let c = 0; c < 3; c++) pic.data[i + c] = pic.data[i + c]! + n;
  }
  ctx.putImageData(pic, 0, 0);
}
