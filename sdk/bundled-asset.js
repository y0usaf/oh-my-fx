export function bundledAssetUrl(asset) {
  if (asset.protocol !== "" || typeof asset.href !== "string" ||
      typeof __webpack_base_uri__ === "undefined" || typeof __webpack_public_path__ !== "string" ||
      !asset.href.startsWith(__webpack_public_path__)) {
    throw new TypeError("Bundled asset URL has no filesystem mapping");
  }
  return new URL(asset.href.slice(__webpack_public_path__.length), __webpack_base_uri__);
}
