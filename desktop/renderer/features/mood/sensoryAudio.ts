import { clamp } from './sensoryPalette';

// Subtle procedural Web Audio ambient synthesizer (muted by default; opt-in by user).
// Uses pentatonic harmonic frequencies so gliding or recording sounds calm and organic.
class AmbientToneEngine {
  private ctx: AudioContext | null = null;
  private lastTickTime = 0;

  private ensureContext(): AudioContext | null {
    if (typeof window === 'undefined') return null;
    const AudioCtx =
      window.AudioContext ||
      (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
    if (!AudioCtx) return null;
    if (!this.ctx) {
      this.ctx = new AudioCtx();
    }
    if (this.ctx.state === 'suspended') {
      void this.ctx.resume();
    }
    return this.ctx;
  }

  /** Soft glassy resonance as the user glides across score thresholds */
  playGlidePulse(score10: number, enabled: boolean): void {
    if (!enabled) return;
    const nowMs = performance.now();
    if (nowMs - this.lastTickTime < 150) return;
    this.lastTickTime = nowMs;

    const ctx = this.ensureContext();
    if (!ctx) return;

    const t = ctx.currentTime;
    const osc = ctx.createOscillator();
    const gain = ctx.createGain();

    const normalized = clamp(score10 / 10, 0, 1);
    const freq = 196 * Math.pow(2.67, normalized);

    osc.type = 'sine';
    osc.frequency.setValueAtTime(freq, t);

    gain.gain.setValueAtTime(0.0001, t);
    gain.gain.exponentialRampToValueAtTime(0.025, t + 0.03);
    gain.gain.exponentialRampToValueAtTime(0.0001, t + 0.42);

    osc.connect(gain);
    gain.connect(ctx.destination);

    osc.start(t);
    osc.stop(t + 0.45);
  }

  /** Warm harmonic chime when sealing a mood record */
  playSealChime(score10: number, enabled: boolean): void {
    if (!enabled) return;
    const ctx = this.ensureContext();
    if (!ctx) return;

    const t = ctx.currentTime;
    const normalized = clamp(score10 / 10, 0, 1);
    const baseFreq = 220 * Math.pow(2.2, normalized);

    [1, 1.5].forEach((ratio, idx) => {
      const osc = ctx.createOscillator();
      const gain = ctx.createGain();
      osc.type = 'sine';
      osc.frequency.setValueAtTime(baseFreq * ratio, t + idx * 0.08);

      gain.gain.setValueAtTime(0.0001, t + idx * 0.08);
      gain.gain.exponentialRampToValueAtTime(idx === 0 ? 0.045 : 0.022, t + idx * 0.08 + 0.05);
      gain.gain.exponentialRampToValueAtTime(0.0001, t + idx * 0.08 + 1.4);

      osc.connect(gain);
      gain.connect(ctx.destination);

      osc.start(t + idx * 0.08);
      osc.stop(t + idx * 0.08 + 1.5);
    });
  }
}

export const ambientTone = new AmbientToneEngine();
