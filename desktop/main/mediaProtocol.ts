import { protocol } from 'electron';
import { MEDIA_PROTOCOL_SCHEME } from '@bridge/channels';
import type { BackendProcessManager } from './backendProcess';

const ALLOWED_ID_RE = /^[A-Za-z0-9._:-]{1,128}$/;

export function registerMediaProtocolPrivileges(): void {
  protocol.registerSchemesAsPrivileged([
    {
      scheme: MEDIA_PROTOCOL_SCHEME,
      privileges: {
        standard: true,
        secure: true,
        supportFetchAPI: true,
        stream: true,
        corsEnabled: true,
      },
    },
  ]);
}

export function installMediaProtocolHandler(backend: BackendProcessManager): void {
  protocol.handle(MEDIA_PROTOCOL_SCHEME, async (request) => {
    const method = request.method.toUpperCase();
    if (method !== 'GET' && method !== 'HEAD') {
      return new Response('Method Not Allowed', { status: 405 });
    }

    let parsed: URL;
    try {
      parsed = new URL(request.url);
    } catch {
      return new Response('Bad Request', { status: 400 });
    }

    // URL format: lifeprism-media://attachment/<connectionGen>/<attachmentId>
    if (parsed.hostname !== 'attachment') {
      return new Response('Not Found', { status: 404 });
    }
    const parts = parsed.pathname.split('/').filter(Boolean);
    if (parts.length !== 2) {
      return new Response('Not Found', { status: 404 });
    }
    const [rawGen, encodedId] = parts;
    let rawAttachmentId: string;
    try {
      rawAttachmentId = decodeURIComponent(encodedId ?? '');
    } catch {
      return new Response('Invalid media reference', { status: 400 });
    }
    if (!rawGen || !rawAttachmentId || !/^\d+$/.test(rawGen) || !ALLOWED_ID_RE.test(rawAttachmentId)) {
      return new Response('Invalid media reference', { status: 400 });
    }

    const conn = backend.getActiveConnection();
    if (!conn || String(conn.connectionGen) !== rawGen) {
      return new Response('Media reference expired for current connection', { status: 410 });
    }

    const upstreamHeaders = new Headers();
    upstreamHeaders.set('X-LifePrism-Token', conn.localApiToken);
    const rangeHeader = request.headers.get('range');
    if (rangeHeader) {
      upstreamHeaders.set('Range', rangeHeader);
    }

    try {
      const upstream = await fetch(
        `${conn.localUrl}/api/v1/media/${encodeURIComponent(rawAttachmentId)}/content`,
        {
          method,
          headers: upstreamHeaders,
          redirect: 'error',
          signal: request.signal,
        },
      );

      const responseHeaders = new Headers();
      for (const name of [
        'content-type',
        'content-length',
        'content-range',
        'accept-ranges',
        'etag',
        'cache-control',
        'content-security-policy',
        'x-content-type-options',
        'content-disposition',
      ]) {
        const value = upstream.headers.get(name);
        if (value !== null) {
          responseHeaders.set(name, value);
        }
      }

      return new Response(method === 'HEAD' ? null : upstream.body, {
        status: upstream.status,
        headers: responseHeaders,
      });
    } catch {
      return new Response('Media stream unavailable', { status: 503 });
    }
  });
}
