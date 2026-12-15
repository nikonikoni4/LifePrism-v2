export type MetaphorId = 'curtain' | 'waterline';

export interface MetaphorMeta {
  id: MetaphorId;
  label: string;
  subtitle: string;
  gestureHint: string;
}

export interface RGB {
  r: number;
  g: number;
  b: number;
}

export interface AtmosphereColors {
  bgTop: RGB;
  bgMid: RGB;
  bgBottom: RGB;
  surfaceTint: RGB;
  lightWash: RGB;
  accentLine: RGB;
  particleColor: RGB;
}

export interface AdaptiveInk {
  isDarkSurface: boolean;
  primary: string;
  secondary: string;
  muted: string;
  hairline: string;
  buttonBg: string;
  buttonText: string;
  contrastRatio: number;
}

export interface SensoryMoodDescriptor {
  label: string;
  whisper: string;
  bandIndex: number;
}

export interface Ripple {
  id: number;
  x: number;
  y: number;
  radius: number;
  maxRadius: number;
  alpha: number;
  lineWidth: number;
  speed: number;
}

export interface PhysicsState {
  current: number;
  target: number;
  velocity: number;
}
