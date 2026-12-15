import React from 'react';

interface ErrorBoundaryProps {
  children: React.ReactNode;
  scopeLabel?: string;
  onReset?: () => void;
}

interface ErrorBoundaryState {
  hasError: boolean;
  errorMessage: string;
}

export class ErrorBoundary extends React.Component<ErrorBoundaryProps, ErrorBoundaryState> {
  constructor(props: ErrorBoundaryProps) {
    super(props);
    this.state = { hasError: false, errorMessage: '' };
  }

  static getDerivedStateFromError(error: Error): ErrorBoundaryState {
    return {
      hasError: true,
      errorMessage: error.message || '未知界面异常',
    };
  }

  private readonly handleRetry = () => {
    this.setState({ hasError: false, errorMessage: '' });
    this.props.onReset?.();
  };

  override render(): React.ReactNode {
    if (!this.state.hasError) {
      return this.props.children;
    }

    return (
      <div className="h-full w-full flex items-center justify-center p-8 bg-[#f5f2ea] text-[#2e2923]">
        <div className="max-w-md w-full rounded-xl border border-[#e2dac9] bg-[#faf8f3] p-6 space-y-3">
          <h2 className="font-editorial text-lg font-medium">
            {this.props.scopeLabel ? `${this.props.scopeLabel}遇到异常` : '页面渲染遇到异常'}
          </h2>
          <p className="text-xs text-[#665d53] leading-relaxed">
            已将异常隔离在当前视图，不会影响已保存的数据或本地应急草稿。
          </p>
          <p className="text-xs font-mono text-[#9e4732] bg-[#f5ece8] rounded px-3 py-2 break-all">
            {this.state.errorMessage}
          </p>
          <button
            type="button"
            onClick={this.handleRetry}
            className="text-xs px-4 py-2 rounded bg-[#8a6734] text-[#faf8f3] hover:bg-[#755526] cursor-pointer"
          >
            重试加载
          </button>
        </div>
      </div>
    );
  }
}
