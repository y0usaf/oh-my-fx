import type { FxProviderCredentials, FxFetch } from "./libfx.cjs";

export interface GrokRequestOptions {
  fetch?: FxFetch;
  signal?: AbortSignal;
}

export interface GrokSignIn {
  readonly url: string;
  readonly state: string;
  readonly verifier: string;
  readonly redirectUri: string;
}

export interface GrokDeviceSignIn {
  readonly verificationUrl: string;
  readonly userCode: string;
  readonly deviceCode: string;
  readonly intervalMs: number;
  readonly expiresAt: number;
}

export type GrokSignInErrorCode =
  | "LIBFX_GROK_SIGN_IN_INVALID_ADDRESS"
  | "LIBFX_GROK_SIGN_IN_STATE_MISMATCH"
  | "LIBFX_GROK_SIGN_IN_DENIED"
  | "LIBFX_GROK_SIGN_IN_EXPIRED"
  | "LIBFX_GROK_SIGN_IN_FAILED"
  | "LIBFX_GROK_DEVICE_CODE_UNAVAILABLE"
  | "LIBFX_GROK_DEVICE_CODE_EXPIRED"
  | "LIBFX_GROK_ACCOUNT_UNAVAILABLE"
  | "LIBFX_GROK_ACCOUNT_CHANGED"
  | "LIBFX_GROK_REFRESH_FAILED";

export declare function startSignIn(): Promise<GrokSignIn>;

export declare function finishSignIn(signIn: GrokSignIn, address: string, options?: GrokRequestOptions): Promise<FxProviderCredentials>;

export declare function startDeviceSignIn(options?: GrokRequestOptions): Promise<GrokDeviceSignIn>;

export declare function pollDeviceSignIn(device: GrokDeviceSignIn, options?: GrokRequestOptions): Promise<FxProviderCredentials | null>;

export declare function completeDeviceSignIn(device: GrokDeviceSignIn, options?: GrokRequestOptions): Promise<FxProviderCredentials>;

export declare function refreshCredentials(credentials: FxProviderCredentials, options?: GrokRequestOptions): Promise<FxProviderCredentials>;
