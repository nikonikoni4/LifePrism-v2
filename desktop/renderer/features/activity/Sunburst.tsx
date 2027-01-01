import { useEffect, useRef } from 'react';
import { init, use } from 'echarts/core';
import { SunburstChart } from 'echarts/charts';
import { TooltipComponent } from 'echarts/components';
import { CanvasRenderer } from 'echarts/renderers';
import { formatDuration } from './data';

use([SunburstChart, TooltipComponent, CanvasRenderer]);

export interface SunburstNode {
  id: string;
  name: string;
  color: string;
  seconds: number;
  children?: readonly SunburstNode[];
}

type Slice = { id: string; name: string; value: number; itemStyle: { color: string }; children?: Slice[] };
function toSlice(group: SunburstNode): Slice {
  return {
    id: group.id,
    name: group.name,
    value: group.seconds,
    itemStyle: { color: group.color },
    children: group.children?.length ? group.children.map(toSlice) : undefined,
  };
}

export function Sunburst({
  groups,
  focus,
  onClick,
  compact = false,
}: {
  compact?: boolean;
  groups: readonly SunburstNode[];
  focus: string | null;
  onClick: (id: string | null) => void;
}) {
  const ref = useRef<HTMLDivElement>(null);
  const onClickRef = useRef(onClick);
  useEffect(() => {
    onClickRef.current = onClick;
  }, [onClick]);
  useEffect(() => {
    const element = ref.current;
    if (!element || !element.clientWidth || !element.clientHeight) return;
    const bg = getComputedStyle(element.closest('.lp-box') ?? element).backgroundColor;
    const borderColor = bg && bg !== 'rgba(0, 0, 0, 0)' && bg !== 'transparent' ? bg : '#fff';
    const chart = init(element);
    const observer = new ResizeObserver(() => chart.resize());
    observer.observe(element);
    // Render user-supplied titles as text, never as tooltip HTML.
    chart.setOption({
      tooltip: {
        trigger: 'item',
        confine: true,
        renderMode: 'richText',
        formatter: (p: { name: string; value: number }) => p.name + ' · ' + formatDuration(p.value),
      },
      series: [
        {
          type: 'sunburst',
          data: groups.map(toSlice),
          // Leave space for both hours and minutes even in the 320px timeline drawer.
          radius: compact ? ['17%', '98%'] : [36, '90%'],
          nodeClick: false,
          label: {
            rotate: compact ? 'radial' : 'tangential',
            minAngle: compact ? 10 : 30,
            fontSize: compact ? 10 : 12,
            formatter: ({ name }: { name: string }) => (name.length > 5 ? name.slice(0, 5) + '...' : name),
          },
          itemStyle: { borderRadius: 4, borderWidth: 2, borderColor },
          emphasis: { focus: 'ancestor' },
        },
      ],
    });
    if (focus) chart.dispatchAction({ type: 'sunburstRootToNode', seriesIndex: 0, targetNodeId: focus });
    chart.on('click', (params) => {
      const slice = params.data as Slice | undefined;
      if (slice?.children?.length) onClickRef.current(slice.id);
      else if (!slice) onClickRef.current(null);
    });
    return () => {
      observer.disconnect();
      chart.dispose();
    };
  }, [groups, focus, compact]);
  return <div className="w-full h-full" ref={ref} />;
}
