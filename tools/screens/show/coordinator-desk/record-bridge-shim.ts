// tools/screens/show/coordinator-desk/record-bridge-shim.ts
//
// Bridges Composer's voice-record action directly into xdive.app's native
// CoreAudio / Parakeet / Live voice pipeline over WKScriptMessageHandler
// (`window.webkit.messageHandlers.xdiveLayer`), avoiding a duplicate browser
// MediaRecorder inside WKWebView.

export type CaptureType = { media_type: string; extension: string };

export type CaptureSource = {
  id: string;
  label: string;
  icon: string;
  ask: string;
  device: string;
  check_quiet: boolean;
  listed?: boolean;
  preview: 'waveform' | 'video';
  mirrored: boolean;
  file_name: string;
  types: CaptureType[];
};

export interface RecordedCapture {
  file: File;
  durationMs: number;
}

export interface Capture {
  source: CaptureSource;
  stream: MediaStream;
  elapsedMs: () => number;
  stop: () => Promise<RecordedCapture>;
  discard: () => void;
}

export interface CaptureCallbacks {
  onEnded?: (recorded: RecordedCapture, said: string) => void;
  onProblem?: (said: string) => void;
}

const VOICE_SOURCE: CaptureSource = {
  id: 'voice',
  label: 'Talk live',
  icon: 'Mic',
  ask: 'native-xdive-mic',
  device: 'audioinput',
  check_quiet: false,
  listed: true,
  preview: 'waveform',
  mirrored: false,
  file_name: 'voice-turn.webm',
  types: [{ media_type: 'audio/webm', extension: 'webm' }],
};

export const CAPTURE_SOURCES: CaptureSource[] = [VOICE_SOURCE];

type NativeBridgeWindow = Window & {
  webkit?: {
    messageHandlers?: {
      xdiveLayer?: { postMessage?: (msg: unknown) => void };
    };
  };
};

function postNativeMic(active: boolean): boolean {
  if (typeof window === 'undefined') return false;
  const handler = (window as NativeBridgeWindow).webkit?.messageHandlers?.xdiveLayer;
  if (!handler?.postMessage) return false;
  handler.postMessage({ type: 'desk:mic', payload: { active } });
  return true;
}

export function canCapture(source: CaptureSource): boolean {
  if (source.id !== 'voice') return false;
  if (typeof window === 'undefined') return false;
  return Boolean((window as NativeBridgeWindow).webkit?.messageHandlers?.xdiveLayer?.postMessage);
}

export function problemWords(error: unknown, _source: CaptureSource): string {
  if (error instanceof Error && error.message.trim()) return error.message;
  return 'Could not open the xdive microphone.';
}

export async function startCapture(
  source: CaptureSource,
  callbacks?: CaptureCallbacks,
): Promise<Capture> {
  const startedAt = Date.now();
  if (!postNativeMic(true)) {
    const err = new Error('Native xdive microphone is available inside xdive.app.');
    callbacks?.onProblem?.(err.message);
    throw err;
  }

  let closed = false;
  const emptyStream = typeof MediaStream !== 'undefined' ? new MediaStream() : ({} as MediaStream);

  const closeNative = () => {
    if (closed) return;
    closed = true;
    postNativeMic(false);
  };

  return {
    source,
    stream: emptyStream,
    elapsedMs: () => Math.max(0, Date.now() - startedAt),
    stop: async () => {
      closeNative();
      // Native CoreAudio streams transcripts directly into desk_events; return an
      // empty zero-byte placeholder so Composer's size > 0 filter adds no duplicate file.
      return {
        file: new File([], source.file_name, { type: 'audio/webm' }),
        durationMs: Math.max(0, Date.now() - startedAt),
      };
    },
    discard: () => {
      closeNative();
    },
  };
}
