import React from 'react';
import type { PageComponentProps } from '@renderer/shared/navigation';

function makePlaceholder(title: string, description: string) {
  const Page: React.FC<PageComponentProps> = () => (
    <div className="h-full w-full flex items-center justify-center bg-[#F8FAFC] text-[#172437] p-8">
      <div className="max-w-md w-full rounded-xl border border-[#DCE3EC] bg-white p-7 text-center space-y-2.5">
        <h1 className="text-lg font-semibold">{title}</h1>
        <p className="text-xs text-[#526176] leading-relaxed">{description}</p>
        <p className="text-xs text-[#7D8B9D]">
          该入口已通过静态装配接入导航框架，后续直接按 `features/diary` 示范模板替换真实实现。
        </p>
      </div>
    </div>
  );
  return Page;
}

export const RecordsPlaceholderPage = makePlaceholder(
  '自定义记录（待接入）',
  '四段式 Apple 手记模型（媒体 + 轻量 MD + text/integer/float 字段 + 外部导入隔离区）。',
);

export const ActivityPlaceholderPage = makePlaceholder(
  '电脑活动（待接入）',
  'Windows 窗口采集 + 独立 AI 分类 Workflow + 时间线/使用统计/分类管理/本地截图浏览。',
);
