import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createApp } from '../src/app.js';
import { connectDatabase } from '../src/db.js';
import { configuredGeminiPreview, GeminiPreview } from '../src/gemini-preview.js';
import { migrate } from '../src/migrate.js';

const url = process.env.TEST_DATABASE_URL;
if (url && !new URL(url).pathname.endsWith('_test')) throw new Error('Use a dedicated test database.');
const db = connectDatabase(url ?? 'postgresql://localhost/unused_test');
before(async () => { if (url) await migrate(db); });
after(async () => { await db.end(); });

test('disabled by default, rejects live deployment, and authenticates before using Gemini', async () => {
  assert.equal(configuredGeminiPreview(db, {}, false), undefined);
  const account = randomUUID();
  const env = { GEMINI_PREVIEW_ENABLED: 'true', GEMINI_PREVIEW_API_KEY: 'test-only',
    GEMINI_PREVIEW_ACCOUNTS: account, GEMINI_PREVIEW_FREE_TIER_CONFIRMED: 'true' };
  assert.throws(() => configuredGeminiPreview(db, env, false), { code: 'gemini_preview_configuration' });
  assert.throws(() => configuredGeminiPreview(db, { ...env, GEMINI_PREVIEW_FREE_TIER_CONFIRMED: '' }, true),
    { code: 'gemini_preview_configuration' });
  const geminiPreview = configuredGeminiPreview(db, env, true)!;
  for (const [preview, status] of [[undefined, 503], [geminiPreview, 401]] as const) {
    const app = createApp({ db, auth: {}, geminiPreview: preview });
    try {
      for (const path of ['/v1/gemini/live-token', '/v1/gemini/text']) {
        const reply = await app.inject({ method: 'POST', url: path, payload: {} });
        assert.equal(reply.statusCode, status);
      }
    } finally {
      await app.close();
    }
  }
  await assert.rejects(geminiPreview.live(randomUUID(), { instructions: 'Test' }, new AbortController().signal),
    { code: 'gemini_preview_unavailable' });
});

test('concurrent requests reach Gemini only within quota and mint single-use locked grants', { skip: !url }, async () => {
  const account = randomUUID();
  let calls = 0;
  const transport: typeof fetch = async (path, init) => {
    calls++;
    assert.equal(path, 'https://generativelanguage.googleapis.com/v1beta/auth_tokens');
    assert.equal(init?.redirect, 'error');
    const body = JSON.parse(String(init?.body));
    assert.equal(body.uses, 1);
    assert.equal(body.bidiGenerateContentSetup.model, 'models/gemini-3.8-live');
    assert.deepEqual(body.bidiGenerateContentSetup.generationConfig.responseModalities, ['AUDIO']);
    assert.ok(Date.parse(body.expireTime) - Date.parse(body.newSessionExpireTime) <= 180_000);
    return Response.json({ name: 'auth_tokens/example' });
  };
  const service = new GeminiPreview(db, 'test-only', new Set([account]), transport);
  const results = await Promise.allSettled(Array.from({ length: 6 }, () =>
    service.live(account, { instructions: 'Test' }, new AbortController().signal)));
  assert.equal(calls, 3);
  assert.equal(results.filter(result => result.status === 'fulfilled').length, 3);
  for (const result of results) if (result.status === 'rejected') assert.equal(result.reason.code, 'gemini_preview_limit');
});

test('structured evaluations use Flash-Lite with bounded output and no enabled tools', { skip: !url }, async () => {
  const account = randomUUID();
  const schema = { type: 'object', properties: { outcome: { type: 'string' } } };
  const transport: typeof fetch = async (path, init) => {
    assert.equal(path, 'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent');
    const body = JSON.parse(String(init?.body));
    assert.equal(body.tools, undefined);
    assert.equal(body.generationConfig.maxOutputTokens, 2200);
    assert.equal(body.generationConfig.thinkingConfig.thinkingLevel, 'MINIMAL');
    assert.equal(body.generationConfig.responseMimeType, 'application/json');
    assert.deepEqual(body.generationConfig.responseJsonSchema, schema);
    return Response.json({ candidates: [{ finishReason: 'STOP', content: { parts: [{ text: '{"outcome":"success"}' }] } }] });
  };
  const service = new GeminiPreview(db, 'test-only', new Set([account]), transport);
  const result = await service.text(account, { instructions: 'Evaluate', input: 'Practice', schema },
    new AbortController().signal);
  assert.deepEqual(result.candidates, [{ finishReason: 'STOP', content: { parts: [{ text: '{"outcome":"success"}' }] } }]);
});
