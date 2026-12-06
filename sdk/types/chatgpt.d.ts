import type { FxProviderCredentials, FxFetch } from "./libfx.cjs";

export interface ChatgptRequestOptions {
  fetch?: FxFetch;
  signal?: AbortSignal;
}

export interface ChatgptSignIn {
  readonly url: string;
  readonly state: string;
  readonly verifier: string;
}

export interface ChatgptDeviceSignIn {
  readonly verificationUrl: string;
  readonly userCode: string;
  readonly deviceAuthId: string;
  readonly intervalMs: number;
  readonly expiresAt: number;
}

export type ChatgptSignInErrorCode =
  | "LIBFX_CHATGPT_SIGN_IN_INVALID_ADDRESS"
  | "LIBFX_CHATGPT_SIGN_IN_STATE_MISMATCH"
  | "LIBFX_CHATGPT_SIGN_IN_DENIED"
  | "LIBFX_CHATGPT_SIGN_IN_EXPIRED"
  | "LIBFX_CHATGPT_SIGN_IN_FAILED"
  | "LIBFX_CHATGPT_DEVICE_CODE_UNAVAILABLE"
  | "LIBFX_CHATGPT_DEVICE_CODE_EXPIRED"
  | "LIBFX_CHATGPT_REFRESH_FAILED";

export declare function startSignIn(): Promise<ChatgptSignIn>;

export declare function finishSignIn(signIn: ChatgptSignIn, address: string, options?: ChatgptRequestOptions): Promise<FxProviderCredentials>;

export declare function startDeviceSignIn(options?: ChatgptRequestOptions): Promise<ChatgptDeviceSignIn>;

export declare function pollDeviceSignIn(device: ChatgptDeviceSignIn, options?: ChatgptRequestOptions): Promise<FxProviderCredentials | null>;

export declare function completeDeviceSignIn(device: ChatgptDeviceSignIn, options?: ChatgptRequestOptions): Promise<FxProviderCredentials>;

export declare function refreshCredentials(credentials: FxProviderCredentials, options?: ChatgptRequestOptions): Promise<FxProviderCredentials>;
