import type { CardProps } from '@renderer/shared/widgets';
import { Summary, Loading, preview } from '@renderer/shared/ui/Summary';
import { useQuery } from '@tanstack/react-query';
import { Compass, Leaf } from 'lucide-react';
import { Forest } from '@renderer/shared/ui/Illustrations';
import { valuesApi } from '@renderer/features/values';
import { commitmentsApi } from '@renderer/features/commitments';

export function PrincipleHome({ widget, frame, instance, update }: CardProps) {
  if (widget.kind !== 'principle') return null;
  const values = widget.source === 'values';
  return frame({
    name: values ? '个人价值' : '生效承诺',
    target: values
      ? { targetId: 'mindspace.values', params: {} }
      : { targetId: 'mindspace.commitments', params: {} },
    tools: (
      <select
        aria-label="切换展示内容"
        data-choose=""
        value={widget.source}
        onChange={(e) =>
          update({ ...widget, source: e.target.value === 'values' ? 'values' : 'commitments' })
        }
      >
        <option value="values">个人价值</option>
        <option value="commitments">生效承诺</option>
      </select>
    ),
    children: <PrincipleCard source={widget.source} wide={widget.size === 'm'} instance={instance} />,
  });
}
export function PrincipleCard({
  source,
  wide,
  instance,
}: {
  source: 'values' | 'commitments';
  wide: boolean;
  instance: string;
}) {
  const values = useQuery({
    queryKey: ['values', instance, 'home'],
    queryFn: valuesApi.getUniverse,
    enabled: source === 'values',
  });
  const commitments = useQuery({
    queryKey: ['commitments', instance, 'home'],
    queryFn: () => commitmentsApi.list('active'),
    enabled: source === 'commitments',
  });
  if (source === 'values') {
    if (!values.data) return <Loading failed={values.isError} retry={values.refetch} />;
    const value = values.data.values[0];
    const scenario = value?.scenarios.find((item) => item.practice || item.commitment);
    return (
      <Summary
        title={value?.keyword || '还没有个人价值'}
        excerpt={value?.essence.slice(0, 240)}
        art={<Forest />}
        meta={
          value && (
            <span>
              <Compass className="lp-i" />
              {value.scenarios.length} 个生活场景
            </span>
          )
        }
      >
        {wide && (
          <div className="words">
            <div className="extra-label">如何践行</div>
            <p>{scenario?.practice || scenario?.commitment || '暂无践行场景'}</p>
          </div>
        )}
      </Summary>
    );
  }
  if (!commitments.data) return <Loading failed={commitments.isError} retry={commitments.refetch} />;
  const entry = commitments.data.items[0];
  const text = preview(entry?.content ?? '');
  return (
    <Summary
      title={text.title || '暂无生效承诺'}
      excerpt={text.excerpt || entry?.status_note}
      art={<Forest />}
      meta={
        entry && (
          <span>
            <Leaf className="lp-i" />共 {commitments.data.total} 条生效承诺
          </span>
        )
      }
    >
      {wide && (
        <div className="words">
          <div className="extra-label">我看重的价值</div>
          <p>{entry?.value_label || '暂无关联价值'}</p>
        </div>
      )}
    </Summary>
  );
}
