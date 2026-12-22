// Decodes a submitted screenshot and names why one is left off its issue.

const MAX_SCREENSHOT_BYTES = 2 * 1024 * 1024;

// `skipped` is returned to the client. `detail` is only logged, so it must never
// carry the token or anything the player sent.
export interface ScreenshotSkip {
  skipped: "too-large" | "empty" | "upload-failed";
  detail: string;
}

export type ScreenshotResult = { url: string } | ScreenshotSkip;

// Throws when the data is not valid base64.
export function decodeScreenshot(
  dataUrl: string,
): { bytes: Uint8Array<ArrayBuffer> } | ScreenshotSkip {
  const base64 = dataUrl.includes(",") ? dataUrl.split(",")[1] : dataUrl;
  if (!base64) return { skipped: "empty", detail: "no image data" };

  const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
  if (bytes.length > MAX_SCREENSHOT_BYTES)
    return {
      skipped: "too-large",
      detail: `${bytes.length} bytes, limit ${MAX_SCREENSHOT_BYTES}`,
    };
  return { bytes };
}
