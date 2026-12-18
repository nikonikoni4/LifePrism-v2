import type { Widget } from '@bridge/home';

export function defaultWidgets(): Widget[] {
  return [
    { id: 'diary', kind: 'diary', size: 'm' },
    { id: 'mood', kind: 'mood', size: 's' },
    { id: 'activity', kind: 'activity', size: 'l' },
    { id: 'record', kind: 'record', size: 's', config: null },
  ];
}

export function moveWidget(items: Widget[], from: number, to: number) {
  const card = items[from];
  if (!card || !items[to] || from === to) return items;
  const result = items.slice();
  result.splice(from, 1);
  result.splice(to, 0, card);
  return result;
}

// Wide cards start a new row. The large chart can sit beside a stack of
// small cards. Keep the saved order unchanged when the window narrows.
export function arrange(items: Widget[], width: number) {
  const cells = new Map<string, { area: string; tall: number }>();
  let row = 1;
  let columns = 'even';
  function place(item: Widget, col: number, span: number, offset = 0, tall = 1) {
    cells.set(item.id, { area: [row + offset, col, 'span ' + tall, 'span ' + span].join(' / '), tall });
  }
  for (let i = 0; i < items.length;) {
    const item = items[i]!;
    if (item.size === 'm') {
      place(item, 1, 2);
      row++;
      i++;
      continue;
    }
    let j = i + 1;
    while (j < items.length && items[j]?.size !== 'm') j++;
    const group = items.slice(i, j);
    const bigIndex = group.findIndex((w) => w.size === 'l');
    const big = group[bigIndex];
    const small = group.filter((w) => w.size === 's');
    function pairs(cards: Widget[]) {
      cards.forEach((w, k) => place(w, (k % 2) + 1, 1, Math.floor(k / 2)));
      row += Math.ceil(cards.length / 2);
    }
    if (big && width >= 672 && small.length >= 2 && bigIndex < 2) {
      const left = bigIndex === 0;
      columns = left ? 'flip' : '';
      const height = Math.min(3, small.length);
      place(big, left ? 1 : 2, 1, 0, height);
      small.slice(0, height).forEach((w, k) => place(w, left ? 2 : 1, 1, k));
      row += height;
      pairs(small.slice(height));
    } else if (big) {
      // At narrow widths keep the two neighbouring summaries together.
      const split = bigIndex === 1 && small.length >= 2 ? 2 : bigIndex;
      pairs(small.slice(0, split));
      place(big, 1, 2);
      row++;
      pairs(small.slice(split));
    } else pairs(small);
    i = j;
  }
  return { cells, columns };
}
