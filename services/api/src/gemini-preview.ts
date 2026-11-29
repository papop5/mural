import { transaction, type Database } from './db.js';
import { ServiceError } from './errors.js';

const HOST = 'https://generativelanguage.googleapis.com';
export const LIVE_MODEL = 'gemini-3.8-live';
const TEXT_MODEL = 'gemini-3.5-flash-lite';
const MAX_LIVE_SECONDS = 180;
const VOICE = 'Puck';

function object(value: unknown): Record<string, unknown> | undefined {
  return value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : undefined;
}

function boundedText(value: unknown, bytes: number): string {
  if (typeof value !== 'string' || !value.trim() || Buffer.byteLength(value, 'utf8') > bytes)
    throw new ServiceError('invalid_request', 400);
  return value;
}

export function configuredGeminiPreview(db: Database, env: NodeJS.ProcessEnv, sandbox: boolean) {
  if (env.GEMINI_PREVIEW_ENABLED !== 'true') return undefined;
  const key = env.GEMINI_PREVIEW_API_KEY;
  const accounts = new Set((env.GEMINI_PREVIEW_ACCOUNTS ?? '').split(',').map(value => value.trim().toLowerCase()));
  if (!sandbox || env.GEMINI_PREVIEW_FREE_TIER_CONFIRMED !== 'true' || !key || !accounts.size ||
      [...accounts].some(value => !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(value)))
    throw new ServiceError('gemini_preview_configuration', 503);
  return new GeminiPreview(db, key, accounts);
}

export class GeminiPreview {
  constructor(private readonly db: Database, private readonly key: string,
              private readonly accounts: ReadonlySet<string>, private readonly transport: typeof fetch = fetch) {}

  private async reserve(account: string, kind: 'live' | 'text') {
    if (!this.accounts.has(account)) throw new ServiceError('gemini_preview_unavailable', 403);
    const limits = kind === 'live' ? { account: 3, global: 12 } : { account: 20, global: 80 };
    await transaction(this.db, async sql => {
      for (const [scope, limit] of [[kind, limits.global], [`${kind}:${account}`, limits.account]]) {
        const result = await sql.query(`
          INSERT INTO gemini_preview_quota(day, scope, requests)
          VALUES ((now() AT TIME ZONE 'UTC')::date, $1, 1)
          ON CONFLICT (day, scope) DO UPDATE SET requests = gemini_preview_quota.requests + 1
          WHERE gemini_preview_quota.requests < $2
        `, [scope, limit]);
        if (!result.rowCount) throw new ServiceError('gemini_preview_limit', 429);
      }
    });
  }

  async prune() {
    await this.db.query("DELETE FROM gemini_preview_quota WHERE day < (now() AT TIME ZONE 'UTC')::date");
  }

  private async post(path: string, body: Record<string, unknown>, signal: AbortSignal) {
    try {
      const response = await this.transport(HOST + path, {
        method: 'POST', redirect: 'error', cache: 'no-store',
        headers: { 'content-type': 'application/json', 'x-goog-api-key': this.key },
        body: JSON.stringify(body), signal: AbortSignal.any([signal, AbortSignal.timeout(25_000)]),
      });
      if (!response.ok) {
        await response.body?.cancel();
        if (response.status === 429) throw new ServiceError('gemini_preview_limit', 429);
        throw new Error();
      }
      const result = object(await response.json());
      if (!result) throw new Error();
      return result;
    } catch (error) {
      if (error instanceof ServiceError) throw error;
      throw new ServiceError('gemini_preview_provider_unavailable', 502);
    }
  }

  async live(account: string, value: unknown, signal: AbortSignal) {
    const instructions = boundedText(object(value)?.instructions, 16_000);
    signal.throwIfAborted();
    await this.reserve(account, 'live');
    const now = Date.now();
    const expiresAt = new Date(now + MAX_LIVE_SECONDS * 1000).toISOString();
    const result = await this.post('/v1beta/auth_tokens', {
      uses: 1,
      expireTime: expiresAt,
      newSessionExpireTime: new Date(now + 35_000).toISOString(),
      bidiGenerateContentSetup: {
        model: `models/${LIVE_MODEL}`,
        generationConfig: { responseModalities: ['AUDIO'], maxOutputTokens: 1024,
          speechConfig: { voiceConfig: { prebuiltVoiceConfig: { voiceName: VOICE } } } },
        systemInstruction: { parts: [{ text: instructions }] },
        inputAudioTranscription: {},
        outputAudioTranscription: {},
      },
    }, signal);
    if (typeof result.name !== 'string' || !/^auth_tokens\/[\w.-]+$/.test(result.name))
      throw new ServiceError('gemini_preview_provider_unavailable', 502);
    return { token: result.name, model: LIVE_MODEL, expiresAt };
  }

  async text(account: string, value: unknown, signal: AbortSignal) {
    const body = object(value);
    const instructions = boundedText(body?.instructions, 8_000);
    const input = boundedText(body?.input, 24_000);
    const schema = body?.schema === undefined ? undefined : object(body.schema);
    if (body?.schema !== undefined && (!schema || Buffer.byteLength(JSON.stringify(schema)) > 8_000))
      throw new ServiceError('invalid_request', 400);
    signal.throwIfAborted();
    await this.reserve(account, 'text');
    const result = await this.post(`/v1beta/models/${TEXT_MODEL}:generateContent`, {
      systemInstruction: { parts: [{ text: instructions }] },
      contents: [{ role: 'user', parts: [{ text: input }] }],
      generationConfig: {
        maxOutputTokens: schema ? 2200 : 1200, thinkingConfig: { thinkingLevel: 'MINIMAL' },
        ...(schema ? { responseMimeType: 'application/json', responseJsonSchema: schema } : {}),
      },
    }, signal);
    return { candidates: result.candidates, usageMetadata: result.usageMetadata };
  }
}
