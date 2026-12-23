// @vitest-environment node
import { mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { expect, it } from 'vitest';
import { chatCommand, type Send } from '@bridge/chat';
import { BackendProcessManager } from '../../main/backendProcess';
import { LocalApiClient } from '../../main/localApiClient';
import { assertNotRealUserDataPath } from '../../main/pathPolicy';

it('keeps private sessions out of IPC and resumes the same streamed chat after a restart', async () => {
  const temp = await mkdtemp(join(tmpdir(), 'lifeprism-chat-test-'));
  assertNotRealUserDataPath(temp, 'chat temp root');
  const manager = new BackendProcessManager({
    repoRoot: resolve(__dirname, '../../..'), dataDir: join(temp, 'data'),
    enableSyncHost: false, enableDiaryMirror: false, onStatusChange: () => undefined,
  });
  const requests: string[] = [];
  const model = createServer(async (req, res) => {
    let text = '';
    req.setEncoding('utf8');
    for await (const part of req) text += part;
    requests.push(text);
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    const event = (content: string) => 'data: ' + JSON.stringify({ choices: [{ delta: { content } }] }) + '\n\n';
    res.write(event('你好'));
    if (requests.length !== 2) res.end(event('。') + 'data: [DONE]\n\n');
  });
  try {
    await new Promise<void>((done) => model.listen(0, '127.0.0.1', done));
    const address = model.address();
    if (!address || typeof address === 'string') throw new Error('missing port');
    const api = new LocalApiClient(manager);
    const { instanceId, connectionGen } = await manager.start();
    if (!instanceId) throw new Error('missing instance');
    await api.settings({
      kind: 'save', data: {
        instance_id: instanceId, revision: 0, credential: null,
        config: {
          providers: [{
            id: 'local', name: 'local', adapter: 'openai', base_url: 'http://127.0.0.1:' + address.port,
            models: [{ name: 'demo', temperature: null, max_tokens: 100 }], timeout: 10, retries: 0,
          }],
          classification_model: null, default_model: { provider_id: 'local', model: 'demo' },
        },
      },
    });
    const context = { generation: connectionGen, instance_id: instanceId };
    const send: Send = { kind: 'send', ...context, revision: 1, run_id: 'first', question: '提问', reference: '摘要', retry_of: null };
    expect(chatCommand.safeParse({ ...send, session_id: 'other' }).success).toBe(false);
    const deltas: string[] = [];
    const ignore = () => undefined;
    expect(await api.chat(send, (event) => {
      if ('delta' in event) deltas.push(event.delta);
    })).toMatchObject({ state: 'completed', answer: '你好。' });
    expect(deltas).toEqual(['你好', '。']);
    await api.chat(send, ignore);
    expect(requests).toHaveLength(1);

    let stop: Promise<unknown> | undefined;
    const next = { ...send, run_id: 'second', question: '接着说', reference: null };
    const result = await api.chat(next, (event) => {
      if ('delta' in event && !stop) stop = api.chat({ ...context, kind: 'stop', run_id: 'second' }, ignore);
    });
    expect(result).toMatchObject({ state: 'cancelled', answer: '' });
    expect(await stop).toMatchObject({ state: 'cancelled' });
    const restarted = await manager.restart();
    expect(restarted.instanceId).toBe(instanceId);
    await expect(api.chat(next, ignore)).rejects.toThrow('连接');
    const generation = restarted.connectionGen;
    await api.chat({ ...next, generation, run_id: 'third', retry_of: 'second' }, ignore);
    expect(requests).toHaveLength(3);
    const report = await api.settings({
      kind: 'monitor',
      data: { start: 0, end: 4102444800000, offset: 0, limit: 15, tool: null, model: null },
    });
    expect(report).toMatchObject({
      totals: { total: 3, completed: 2, cancelled: 1, input_tokens: null, output_tokens: null },
      by_tool: [],
      models: ['demo'],
    });
    expect(JSON.stringify(report)).not.toMatch(/提问|摘要|接着说|你好/);
    // This test restarts a real backend process. Only its local clock can change between requests.
    const clock = /本机当前时间：\d{4}-\d\d-\d\dT\d\d:\d\d/u;
    const retryPayload = (raw: string) => {
      const { messages } = JSON.parse(raw) as { messages: { role: string; content: string }[] };
      expect(messages.slice(0, -1).every(m => !m.content.includes('<environment>'))).toBe(true);
      const current = messages.at(-1)!;
      expect(current.role).toBe('user');
      expect(current.content).toMatch(clock);
      expect(current.content).toMatch(/时区：UTC[+-]\d\d:\d\d\n<\/environment>$/u);
      return raw.replace(clock, '本机当前时间：<minute>');
    };
    expect(retryPayload(requests[2]!)).toBe(retryPayload(requests[1]!));
    expect(JSON.parse(requests[2]!).messages[1].content).toContain('摘要');
    expect(await api.chat({ ...context, generation, kind: 'history' }, ignore)).toMatchObject({
      bot_name: '小屿',
      turns: [{ run_id: 'first', state: 'completed' }, { run_id: 'third', state: 'completed' }],
    });
    expect(await api.chat({ ...context, generation, kind: 'settings' }, ignore)).toMatchObject({
      instance_id: instanceId,
      bot_name: '小屿',
      agents_md: '',
    });
    expect(
      await api.chat(
        {
          ...context,
          generation,
          kind: 'saveSettings',
          bot_name: '阿默',
          agents_md: '# 习惯\n简洁回复',
        },
        ignore,
      ),
    ).toMatchObject({
      instance_id: instanceId,
      bot_name: '阿默',
      agents_md: '# 习惯\n简洁回复',
    });
    await api.chat({ ...next, generation, run_id: 'fourth', retry_of: null, question: '测试提醒' }, ignore);
    const fourthMessages = JSON.parse(requests[3]!).messages;
    expect(fourthMessages[0].content).toContain('阿默');
    const jpeg = Buffer.from([255, 216, 255, 65, 255, 217]).toString('base64');
    const withImage = { ...next, generation, run_id: 'photo', question: '描述这张图', images: [jpeg] };
    expect(chatCommand.safeParse(withImage).success).toBe(true);
    const resultWithImage = await api.chat(withImage, ignore);
    expect(resultWithImage).toMatchObject({ state: 'completed', image_ids: [expect.any(String)] });
    expect(JSON.parse(requests[4]!).messages.at(-1).content).toEqual([
      { type: 'image_url', image_url: { url: 'data:image/jpeg;base64,' + jpeg } },
      { type: 'text', text: expect.stringMatching(/^描述这张图\n\n<environment>\n当前运行平台：Windows\n/u) },
    ]);
    const page = await api.chat({ ...context, generation, kind: 'history' }, ignore);
    expect('turns' in page && page.turns.at(-1)).toEqual(resultWithImage);
    expect(JSON.stringify(page)).not.toContain(jpeg);
    expect(JSON.stringify(page)).not.toContain('<environment>');
    expect(fourthMessages[1]).toEqual({
      role: 'user',
      content: '<system-reminder># 习惯\n简洁回复</system-reminder>',
    });
  } finally {
    model.closeAllConnections();
    model.close();
    await manager.stop();
    await rm(temp, { recursive: true, force: true });
  }
}, 45000);
