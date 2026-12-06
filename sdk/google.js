import { tokenString } from "./subscription.js";

const googleOrigin = "https://generativelanguage.googleapis.com";
const interactionsPath = "/v1beta/interactions";
const interactionsEndpoint = `${googleOrigin}${interactionsPath}`;

function endpointOf(url) {
  try {
    const parsed = new URL(String(url));
    return `${parsed.origin}${parsed.pathname}`;
  } catch {
    return null;
  }
}

export function isGoogleRequest(url) {
  return endpointOf(url) === interactionsEndpoint;
}

export function googleApiKeySpec(sessionId) {
  return {
    provider: "google",
    matches: isGoogleRequest,
    sessionId: () => sessionId(),
    normalize(value) {
      if (!value || typeof value !== "object" || Array.isArray(value)) {
        throw new TypeError('credentials() must return { apiKey } for provider "google"');
      }
      if (value.accessToken !== undefined && value.apiKey === undefined) {
        throw new TypeError('provider "google" supports only the Gemini API key route ({ apiKey }); Google plan credentials are not supported');
      }
      return { accessToken: tokenString(value.apiKey, "apiKey", true, "Google") };
    },
    authorize(headers, _endpoint, credentials) {
      headers.set("x-goog-api-key", credentials.accessToken);
    },
  };
}
