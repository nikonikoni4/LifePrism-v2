import { useEffect, useRef } from 'react';
import { init, use } from 'echarts/core';
import { SunburstChart } from 'echarts/charts';
import { TooltipComponent } from 'echarts/components';
import { CanvasRenderer } from 'echarts/renderers';
import { formatDuration } from './data';
import type { Segment } from './overviewData';

use([SunburstChart, TooltipComponent, CanvasRenderer]);
type Slice = { id: string; name: string; value: number; itemStyle: { color: string }; children?: Slice[] };
function toSlice(group: Segment): Slice {
  return {
    id: group.id,
    name: group.name,
    value: group.seconds,
    itemStyle: { color: group.color },
    children: group.children?.map(toSlice),
  };
}

export function Sunburst({
  groups,
  focus,
  onClick,
  compact = false,
}: {
  compact?: boolean;
  groups: Segment[];
  focus: string | null;
  onClick: (id: string | null) => void;
}) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const element = ref.current;
    if (!element || !element.clientWidth || !element.clientHeight) return;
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
          radius: compact ? ['17%', '98%'] : ['15%', '90%'],
          nodeClick: false,
          label: {
            rotate: 'radial',
            minAngle: 10,
            fontSize: 10,
            formatter: ({ name }: { name: string }) => (name.length > 5 ? name.slice(0, 5) + '...' : name),
          },
          itemStyle: { borderRadius: 4, borderWidth: 2, borderColor: '#fff' },
          emphasis: { focus: 'ancestor' },
        },
      ],
    });
    if (focus) chart.dispatchAction({ type: 'sunburstRootToNode', seriesIndex: 0, targetNodeId: focus });
    chart.on('click', (params) => {
      const slice = params.data as Slice | undefined;
      if (slice?.children?.length) onClick(slice.id);
      else if (!slice) onClick(null);
    });
    return () => {
      observer.disconnect();
      chart.dispose();
    };
  }, [groups, focus, onClick, compact]);
  return <div className="w-full h-full" ref={ref} />;
}
