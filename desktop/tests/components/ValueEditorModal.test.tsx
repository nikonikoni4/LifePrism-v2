import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ValueEditorModal, type ValueModalMode } from '@renderer/features/values/ValueEditorModal';

afterEach(cleanup);

function setup(mode: ValueModalMode) {
  const handlers = {
    onSaveValue: vi.fn(),
    onSaveScenario: vi.fn(),
    onDeleteValue: vi.fn(),
    onDeleteScenario: vi.fn(),
    onClose: vi.fn(),
  };
  render(<ValueEditorModal mode={mode} submitting={false} {...handlers} />);
  return handlers;
}

function click(name: string) {
  fireEvent.click(screen.getByRole('button', { name }));
}

describe('价值长文本编辑', () => {
  it('在原表单和大编辑框之间保留选区，Esc 仅返回表单', () => {
    const handlers = setup({ kind: 'create-value' });
    fireEvent.change(screen.getByPlaceholderText('如：自由、健康、诚实'), {
      target: { value: '倾听' },
    });
    const inline = screen.getByLabelText<HTMLTextAreaElement>('一句话本质阐述');
    fireEvent.change(inline, { target: { value: '理解对方的感受' } });
    inline.setSelectionRange(2, 4, 'backward');
    click('展开编辑一句话本质阐述');
    const dialog = screen.getByRole<HTMLDialogElement>('dialog');
    const editor = within(dialog).getByRole<HTMLTextAreaElement>('textbox');
    expect(editor).toHaveFocus();
    expect(editor.maxLength).toBe(400);
    expect(editor.selectionStart).toBe(2);
    expect(editor.selectionEnd).toBe(4);
    expect(editor.selectionDirection).toBe('backward');
    expect(within(dialog).queryByText('预览')).toBeNull();
    const text = '听完再回应。\n留一点时间。';
    fireEvent.change(editor, { target: { value: text } });
    expect(within(dialog).getByText(text.length + ' / 400 字')).toBeVisible();
    editor.setSelectionRange(0, 5);
    // jsdom has no layout. Closing a real dialog makes its textarea unmeasurable.
    Object.defineProperties(editor, {
      clientHeight: { value: 400 },
      scrollHeight: { get: () => dialog.hasAttribute('open') ? 1400 : 0 },
    });
    Object.defineProperties(inline, {
      clientHeight: { value: 80 },
      scrollHeight: { value: 2080 },
    });
    dialog.close = () => dialog.removeAttribute('open');
    editor.scrollTop = 700;
    fireEvent(dialog, new Event('cancel', { cancelable: true }));
    expect(inline.scrollTop).toBe(1400);
    expect(inline).toHaveFocus();
    expect(inline).toHaveValue(text);
    expect(inline.selectionStart).toBe(0);
    expect(inline.selectionEnd).toBe(5);
    expect(handlers.onClose).not.toHaveBeenCalled();
    expect(handlers.onSaveValue).not.toHaveBeenCalled();
    click('保存');
    expect(handlers.onSaveValue).toHaveBeenCalledWith(expect.objectContaining({ essence: text }));
  });

  it('独立编辑践行的三个字段，返回或完成均不会触发提交', () => {
    const handlers = setup({
      kind: 'create-scenario',
      value: {
        id: 'test', keyword: '倾听', roman: 'I', english: '', essence: '', accent: '#2B4C6F',
        haloRgb: '', worldNorm: { x: 0, y: 0, z: 0 }, mobileNorm: { x: 0, y: 0 },
        sortOrder: 0, scenarios: [],
      },
    });
    expect(screen.getByLabelText('触发情景')).toBeRequired();
    click('角色');
    for (const [name, text, limit] of [
      ['所处角色', '朋友', 200],
      ['核心践行承诺', '先听再说', 400],
      ['深入体悟', '听完\n再回应', 1000],
    ] as const) {
      const inline = screen.getByLabelText<HTMLTextAreaElement>(name);
      expect(inline.maxLength).toBe(limit);
      click('展开编辑' + name);
      const editor = screen.getByLabelText<HTMLTextAreaElement>('编辑' + name);
      expect(editor.maxLength).toBe(limit);
      fireEvent.change(editor, { target: { value: text } });
      click(name === '所处角色' ? '返回表单' : '完成编辑');
      expect(inline).toHaveValue(text);
    }
    expect(handlers.onSaveScenario).not.toHaveBeenCalled();
    click('保存');
    expect(handlers.onSaveScenario).toHaveBeenCalledWith(expect.objectContaining({
      kind: 'role', context: '朋友', commitment: '先听再说', practice: '听完\n再回应',
    }));
  });
});
