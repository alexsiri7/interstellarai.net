// The worker sends no CORS headers, so a browser must preflight a cross-site
// POST before sending it — unless the content type is one it may send without
// asking, such as text/plain. Admitting only JSON keeps web pages out.
export function isJson(contentType: string | null): boolean {
  return contentType?.split(";")[0].trim().toLowerCase() === "application/json";
}
