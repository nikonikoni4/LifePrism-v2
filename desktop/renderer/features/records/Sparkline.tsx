export function Sparkline({ values, color }: { values: number[]; color: string }) {
  if (values.length < 2) return null;
  const min = values.reduce((a, b) => Math.min(a, b)),
    max = values.reduce((a, b) => Math.max(a, b));
  const points = values.map((value, i) => [
    3 + (i * 394) / (values.length - 1),
    max === min ? 36 : 64 - ((value - min) * 56) / (max - min),
  ]);
  const delta = values.at(-1)! - values.at(-2)!;
  return (
    <div className="cr-trend">
      最近 {values.length} 次 ·{' '}
      {delta === 0
        ? '与上次持平'
        : '较上次' + (delta > 0 ? '增加 ' : '下降 ') + Number(Math.abs(delta).toPrecision(5))}
      <svg aria-label="近期趋势" viewBox="0 0 400 72" preserveAspectRatio="none">
        <path d="M3 8H397 M3 36H397 M3 64H397" stroke="#e9e8e4" strokeDasharray="4 4" />
        <polyline
          points={points.map((p) => p.join(',')).join(' ')}
          fill="none"
          stroke={color}
          strokeWidth="2"
        />
        <circle cx="397" cy={points.at(-1)![1]} r="3" fill={color} />
      </svg>
    </div>
  );
}
