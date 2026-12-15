import React from 'react';
import { ArrowLeft } from 'lucide-react';
import type { PageComponentProps } from '@renderer/shared/navigation';

function createMindSpacePlaceholder(title: string, subtitle: string) {
  const PlaceholderPage: React.FC<PageComponentProps> = ({ nav }) => (
    <div className="lp-theme-editorial h-full w-full flex flex-col items-center justify-center p-8">
      <div className="max-w-md w-full rounded-xl border border-[#E2DAC9] bg-[#FAF8F3] p-7 text-center space-y-3">
        <h1 className="font-editorial text-2xl font-medium text-[#2E2923]">{title}</h1>
        <p className="text-xs text-[#665D53] leading-relaxed">{subtitle}</p>
        <p className="text-xs text-[#8F8475]">
          本轮 MVP 优先以「日记」作为完整前后端示范模块，该子模块将沿用同一架构模板依次接入。
        </p>
        {nav.canGoBack && (
          <button
            type="button"
            onClick={nav.goBack}
            className="mt-2 inline-flex items-center gap-1.5 text-xs px-4 py-2 rounded bg-[#8A6734] text-[#FAF8F3] hover:bg-[#755526] cursor-pointer"
          >
            <ArrowLeft className="w-3.5 h-3.5" />
            <span>返回{nav.backLabel ?? '心灵空间'}</span>
          </button>
        )}
      </div>
    </div>
  );
  return PlaceholderPage;
}

export const ValuesPlaceholderPage = createMindSpacePlaceholder(
  '本心 · 个人价值场',
  '将直接承接 .scratch/价值界面mvp 的三层空间景深原型并接入本地 SQLite 与双端同步。',
);

export const CommitmentsPlaceholderPage = createMindSpacePlaceholder(
  '承诺清单 · 即将接入',
  '沿用原仓库轻量承诺清单（生效中 / 已完成 / 已调整归档）并供习惯与自定义记录选用文本快照。',
);
