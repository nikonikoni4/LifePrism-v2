import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type {
  DesktopBridgeApi,
  MediaAttachmentDto,
  MoodEntryDto,
  MoodFactorDto,
  MoodWordDto,
} from '@bridge/types';
import { MoodPage } from '@renderer/features/mood/MoodPage';
import { useBackendStatusStore } from '@renderer/platform/backendStore';

const NOW_DAY = new Date();
const MORNING_ISO = new Date(
  NOW_DAY.getFullYear(),
  NOW_DAY.getMonth(),
  NOW_DAY.getDate(),
  9,
  15,
  0,
).toISOString();
const EVENING_ISO = new Date(
  NOW_DAY.getFullYear(),
  NOW_DAY.getMonth(),
  NOW_DAY.getDate(),
  20,
  40,
  0,
).toISOString();

const INITIAL_WORDS: MoodWordDto[] = [
  {
    id: 'preset-word-joy',
    name: '喜悦',
    icon: 'Sun',
    color: '#fed7aa',
    suggested_score: 90,
    sort_order: 0,
    created_at: '2000-01-01T00:00:00.000000Z',
    updated_at: '2000-01-01T00:00:00.000000Z',
    sync_seq: 1,
  },
  {
    id: 'preset-word-sad',
    name: '难受',
    icon: 'Cloud',
    color: '#93c5fd',
    suggested_score: 25,
    sort_order: 1,
    created_at: '2000-01-01T00:00:00.000000Z',
    updated_at: '2000-01-01T00:00:00.000000Z',
    sync_seq: 2,
  },
];

const INITIAL_FACTORS: MoodFactorDto[] = [
  {
    id: 'preset-factor-work',
    name: '工作',
    sort_order: 0,
    created_at: '2000-01-01T00:00:00.000000Z',
    updated_at: '2000-01-01T00:00:00.000000Z',
    sync_seq: 3,
  },
  {
    id: 'preset-factor-sleep',
    name: '睡眠',
    sort_order: 1,
    created_at: '2000-01-01T00:00:00.000000Z',
    updated_at: '2000-01-01T00:00:00.000000Z',
    sync_seq: 4,
  },
];

const INITIAL_ENTRIES: MoodEntryDto[] = [
  {
    id: 'mood-entry-evening',
    score: 88,
    mood_words: ['喜悦'],
    factors: ['工作'],
    content: '晚上完成了核心模块',
    occurred_at: EVENING_ISO,
    created_at: EVENING_ISO,
    updated_at: EVENING_ISO,
    updated_by: 'win#a1b2c3d4e5f6',
    sync_seq: 11,
  },
  {
    id: 'mood-entry-morning',
    score: 30,
    mood_words: ['难受'],
    factors: ['睡眠'],
    content: '早上没睡够有点难受',
    occurred_at: MORNING_ISO,
    created_at: MORNING_ISO,
    updated_at: MORNING_ISO,
    updated_by: 'win#a1b2c3d4e5f6',
    sync_seq: 10,
  },
];

const INITIAL_MEDIA: MediaAttachmentDto[] = [
  {
    id: 'att-mood-1',
    owner_type: 'mood_entry',
    owner_id: 'mood-entry-evening',
    sha256: 'a'.repeat(64),
    media_kind: 'image',
    ext: 'jpg',
    mime_type: 'image/jpeg',
    size_bytes: 1024,
    sort_order: 0,
    transcript_text: null,
    created_at: EVENING_ISO,
    updated_at: EVENING_ISO,
    updated_by: 'win#a1b2c3d4e5f6',
    deleted_at: null,
    sync_seq: 12,
  },
];

function createMoodMockBridge() {
  const entries = [...INITIAL_ENTRIES];
  const createEntry = vi.fn(async (input) => {
    const created: MoodEntryDto = {
      id: input.id ?? 'mood-created-1',
      score: input.score,
      mood_words: input.moodWords ?? [],
      factors: input.factors ?? [],
      content: input.content ?? '',
      occurred_at: input.occurredAt ?? EVENING_ISO,
      created_at: EVENING_ISO,
      updated_at: EVENING_ISO,
      updated_by: 'win#a1b2c3d4e5f6',
      sync_seq: 20,
    };
    entries.unshift(created);
    return created;
  });

  const mediaList = vi.fn(async (params: { ownerType: string; ownerId?: string }) => {
    if (!params.ownerId) return INITIAL_MEDIA;
    return INITIAL_MEDIA.filter((m) => m.owner_id === params.ownerId);
  });

  const bridge: DesktopBridgeApi = {
    home: vi.fn().mockResolvedValue(null),
    activity: vi.fn(),
    habits: vi.fn(),
    timeBlocks: vi.fn().mockResolvedValue({ items: [], total: 0 }),
    settings: vi.fn(),
    chat: {
      history: vi.fn(),
      send: vi.fn(),
      stop: vi.fn(),
      settings: vi.fn(),
      saveSettings: vi.fn(),
      decision: vi.fn(),
      openAgentDir: vi.fn(),
    },
    backend: {
      getStatus: vi.fn(async () => ({
        state: 'ready' as const,
        connectionGen: 1,
        instanceId: 'win#a1b2c3d4e5f6',
        mirrorEnabled: false,
        syncEnabled: false,
        errorCode: null,
        errorDetail: null,
      })),
      getHealth: vi.fn(),
      restart: vi.fn(),
      onStatusChanged: vi.fn(() => () => {}),
      onDataChanged: vi.fn(() => () => {}),
    },
    diary: {
      list: vi.fn(async () => []),
      getSnapshot: vi.fn(),
      save: vi.fn(),
      delete: vi.fn(),
      listConflicts: vi.fn(async () => []),
      resolveConflict: vi.fn(),
      reconcileMirror: vi.fn(),
      saveDraft: vi.fn(),
      loadDraft: vi.fn(),
      clearDraft: vi.fn(),
      listDrafts: vi.fn(async () => []),
      saveConflictIntent: vi.fn(),
      loadConflictIntent: vi.fn(),
      listConflictIntents: vi.fn(async () => []),
      clearConflictIntent: vi.fn(),
    },
    media: {
      list: mediaList,
      pickAndUpload: vi.fn(async () => ({
        ok: true as const,
        cancelled: true as const,
        items: [] as [],
      })),
      uploadFromClipboard: vi.fn(async () => ({
        ok: true as const,
        empty: true as const,
        items: [] as [],
        failures: [] as [],
      })),
      uploadBytes: vi.fn(async () => ({
        ok: true as const,
        empty: false as const,
        items: [],
        failures: [],
      })),
      delete: vi.fn(async (id) => ({ id, deleted: true })),
      updateSortOrder: vi.fn(),
      updateTranscript: vi.fn(),
    },
    mood: {
      listEntries: vi.fn(async () => [...entries]),
      createEntry,
      updateEntry: vi.fn(),
      deleteEntry: vi.fn(async (id) => ({ id, deleted: true })),
      listWords: vi.fn(async () => [...INITIAL_WORDS]),
      createWord: vi.fn(async (input) => ({
        id: 'word-new',
        name: input.name,
        icon: input.icon ?? 'Sparkles',
        color: input.color ?? '#94a3b8',
        suggested_score: input.suggestedScore ?? 50,
        sort_order: 2,
        created_at: EVENING_ISO,
        updated_at: EVENING_ISO,
        sync_seq: 30,
      })),
      updateWord: vi.fn(),
      reorderWords: vi.fn(async () => [...INITIAL_WORDS]),
      deleteWord: vi.fn(async (id) => ({ id, deleted: true })),
      listFactors: vi.fn(async () => [...INITIAL_FACTORS]),
      createFactor: vi.fn(async (input) => ({
        id: 'factor-new',
        name: input.name,
        sort_order: 2,
        created_at: EVENING_ISO,
        updated_at: EVENING_ISO,
        sync_seq: 31,
      })),
      updateFactor: vi.fn(),
      reorderFactors: vi.fn(async () => [...INITIAL_FACTORS]),
      deleteFactor: vi.fn(async (id) => ({ id, deleted: true })),
    },
    values: {
      getUniverse: vi.fn().mockResolvedValue({ values: [], filaments: [] }),
      createValue: vi.fn(),
      updateValue: vi.fn(),
      deleteValue: vi.fn(),
      createScenario: vi.fn(),
      updateScenario: vi.fn(),
      deleteScenario: vi.fn(),
      createFilament: vi.fn(),
      deleteFilament: vi.fn(),
    },
    records: { load: vi.fn(), change: vi.fn() },
    commitments: {
      list: vi.fn().mockResolvedValue({ items: [], total: 0 }),
      create: vi.fn(),
      update: vi.fn(),
      delete: vi.fn(),
    },
    shell: { openExternalSafe: vi.fn(async () => ({ opened: true })) },
    window: {
      onFlushBeforeQuit: vi.fn(() => () => {}),
      confirmQuitReady: vi.fn(async () => {}),
      onFocusRevalidate: vi.fn(() => () => {}),
    },
  };

  return { bridge, createEntry, mediaList };
}

function renderMoodPage() {
  const queryClient = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  });
  return render(
    <QueryClientProvider client={queryClient}>
      <MoodPage
        params={{}}
        nav={{
          visitId: 'visit-mood-1',
          canGoBack: true,
          backLabel: '心灵空间',
          pushTarget: vi.fn(),
          replaceTarget: vi.fn(),
          goBack: vi.fn(),
          selectSpace: vi.fn(),
        }}
      />
    </QueryClientProvider>,
  );
}

describe('MoodPage UI behavior (score slider, media support, mood-internal stats & scatter click)', () => {
  beforeEach(() => {
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue(null);
    useBackendStatusStore.getState().setStatus({
      state: 'ready',
      connectionGen: 1,
      instanceId: 'win#a1b2c3d4e5f6',
      mirrorEnabled: false,
      syncEnabled: false,
      errorCode: null,
      errorDetail: null,
    });
  });

  afterEach(() => {
    delete window.lifeprism;
    vi.restoreAllMocks();
  });

  it('supports 开帘/浅澜 sensory canvas, keyboard 0-100 score slider, and full 3-step flow with MediaStrip', async () => {
    const { bridge, createEntry } = createMoodMockBridge();
    window.lifeprism = bridge;

    renderMoodPage();

    const canvasWrap = await screen.findByTestId('sensory-canvas');
    expect(canvasWrap).toHaveAttribute('data-metaphor', 'curtain');
    expect(screen.getByTestId('mood-score-readout')).toHaveTextContent('64');

    // Switch metaphor to 浅澜 (waterline)
    fireEvent.click(screen.getByTestId('mood-metaphor-waterline'));
    expect(screen.getByTestId('sensory-canvas')).toHaveAttribute('data-metaphor', 'waterline');

    // Adjust score via keyboard slider (+5 twice: 64 -> 74)
    const sensorySlider = screen.getByTestId('mood-sensory-slider');
    fireEvent.keyDown(sensorySlider, { key: 'ArrowRight' });
    fireEvent.keyDown(sensorySlider, { key: 'ArrowRight' });
    expect(screen.getByTestId('mood-score-readout')).toHaveTextContent('74');

    // Step 1 -> Step 2 (select mood word & factor) -> Step 3 (note + MediaStrip)
    fireEvent.click(screen.getByTestId('mood-step1-next-btn'));
    expect(await screen.findByTestId('mood-step-tags')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /喜悦/ }));
    fireEvent.click(screen.getByRole('button', { name: '工作' }));
    fireEvent.click(screen.getByTestId('mood-step2-next-btn'));

    expect(await screen.findByTestId('mood-step-write')).toBeInTheDocument();
    expect(screen.getByTestId('media-strip')).toBeInTheDocument();

    fireEvent.change(screen.getByLabelText('心情备注'), {
      target: { value: '顺滑的一天' },
    });
    fireEvent.click(screen.getByTestId('mood-submit-btn'));

    await waitFor(() => {
      expect(createEntry).toHaveBeenCalledTimes(1);
    });
    expect(await screen.findByText('已保存 · 74 喜悦')).toBeVisible();
    expect(createEntry).toHaveBeenCalledWith(
      expect.objectContaining({
        score: 74,
        moodWords: ['喜悦'],
        factors: ['工作'],
        content: '顺滑的一天',
      }),
    );
  });

  it('finds the visible description of a quick entry and clears the search with Escape', async () => {
    const { bridge, createEntry } = createMoodMockBridge();
    await createEntry({ score: 64 });
    window.lifeprism = bridge;
    renderMoodPage();
    await screen.findByTestId('mood-step-score');
    fireEvent.click(screen.getByTestId('mood-nav-record'));
    await screen.findByTestId('mood-entry-card-mood-created-1');
    fireEvent.click(screen.getByRole('button', { name: '搜索心情记录' }));
    const search = screen.getByRole('textbox', { name: '搜索心情记录' });
    fireEvent.change(search, { target: { value: '舒朗' } });
    expect(screen.getByTestId('mood-entry-card-mood-created-1')).toHaveTextContent('舒朗');
    expect(screen.queryByTestId('mood-entry-card-mood-entry-evening')).not.toBeInTheDocument();
    fireEvent.keyDown(search, { key: 'Escape' });
    expect(screen.getByTestId('mood-entry-card-mood-entry-evening')).toBeVisible();
    expect(screen.queryByRole('textbox', { name: '搜索心情记录' })).not.toBeInTheDocument();
  });

  it('shows strictly mood-internal tag capsules (no external Life Factors), renders preloaded media without N+1, and focuses exact clicked scatter dot', async () => {
    const { bridge, mediaList } = createMoodMockBridge();
    window.lifeprism = bridge;

    renderMoodPage();
    await screen.findByTestId('mood-step-score');

    fireEvent.click(screen.getByTestId('mood-nav-record'));
    expect(await screen.findByTestId('mood-chart-panel')).toBeInTheDocument();

    // No external "Life Factors" / screen time tab exists
    expect(screen.queryByText(/Life Factors/i)).not.toBeInTheDocument();
    expect(screen.getByTestId('mood-stats-tab-words')).toBeInTheDocument();
    expect(screen.getByTestId('mood-stats-tab-factors')).toBeInTheDocument();

    // Both mood-word capsules appear with counts
    expect(await screen.findByTestId('mood-tag-capsule-words-难受')).toHaveTextContent('难受1');
    expect(screen.getByTestId('mood-tag-capsule-words-喜悦')).toHaveTextContent('喜悦1');

    // Switch to factor stats tab -> shows factor capsules
    fireEvent.click(screen.getByTestId('mood-stats-tab-factors'));
    expect(await screen.findByTestId('mood-tag-capsule-factors-工作')).toHaveTextContent('工作1');
    expect(screen.getByTestId('mood-tag-capsule-factors-睡眠')).toHaveTextContent('睡眠1');

    // Timeline renders both entries + attached media strip via ONE single batch query (no N+1)
    expect(screen.getByTestId('mood-entry-card-mood-entry-evening')).toBeInTheDocument();
    expect(screen.getByTestId('mood-entry-card-mood-entry-morning')).toBeInTheDocument();
    expect(mediaList).toHaveBeenCalledWith({ ownerType: 'mood_entry' });
    expect(mediaList).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: '趋势' }));
    expect(screen.getByRole('button', { name: '趋势' })).toHaveAttribute('aria-pressed', 'true');
    // Click specific morning scatter dot -> right timeline shows ONLY that specific entry
    fireEvent.click(screen.getByTestId('mood-scatter-dot-mood-entry-morning'));
    expect(screen.getByTestId('mood-entry-card-mood-entry-morning')).toBeInTheDocument();
    expect(screen.queryByTestId('mood-entry-card-mood-entry-evening')).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: '记录' })).toHaveAttribute('aria-pressed', 'true');

    // Click same dot again -> restores full timeline
    fireEvent.click(screen.getByTestId('mood-scatter-dot-mood-entry-morning'));
    expect(screen.getByTestId('mood-entry-card-mood-entry-evening')).toBeInTheDocument();
    expect(screen.getByTestId('mood-entry-card-mood-entry-morning')).toBeInTheDocument();
  });
});
