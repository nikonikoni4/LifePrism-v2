import type { Widget } from '@bridge/home';

export function moveWidget(items: Widget[], from: number, to: number) {
  const card = items[from];
  if (!card || !items[to] || from === to) return items;
  const result = items.slice();
  result.splice(from, 1);
  result.splice(to, 0, card);
  return result;
}

// Wide cards start a new row. A large card can sit beside a stack of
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
    let hasLarge = item.size === 'l';
    while (j < items.length && items[j]?.size !== 'm') {
      if (items[j]?.size === 'l') {
        if (hasLarge) break;
        hasLarge = true;
      }
      j++;
    }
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

// Large charts may share a row or sit beside two summaries. Only sizes affect placement.
export function arrangeReport(items: Widget[], width: number) {
  const cells = new Map<string, { area: string; tall: number }>();
  const columns = items[0]?.size === 'l' ? 'charts' : 'even';
  let row = 1;
  function place(w: Widget, col: number, span: number, tall = 1) {
    cells.set(w.id, { area: [row, col, 'span ' + tall, 'span ' + span].join(' / '), tall });
  }
  for (let i = 0; i < items.length;) {
    const a = items[i]!,
      b = items[i + 1],
      c = items[i + 2];
    if (width < 834 || a.size === 'm' || !b || b.size === 'm') {
      place(a, 1, 2);
      i++;
      row++;
    } else if (
      a.size === 'l' &&
      b.size === 's' &&
      c?.size === 's' &&
      (!items[i + 3] || items[i + 3]?.size === 'm')
    ) {
      place(a, 1, 1, 2);
      place(b, 2, 1);
      row++;
      place(c, 2, 1);
      row++;
      i += 3;
    } else {
      place(a, 1, 1);
      place(b, 2, 1);
      row++;
      i += 2;
    }
  }
  return { cells, columns };
}
