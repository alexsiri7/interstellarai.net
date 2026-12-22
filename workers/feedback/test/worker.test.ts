import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { test, type TestContext } from "node:test";

// Node has no "cloudflare:workers", and the worker's own imports leave out the
// extension for wrangler's bundler to resolve.
registerHooks({
  resolve(specifier, context, next) {
    if (specifier === "cloudflare:workers")
      return { url: "data:text/javascript,export class DurableObject {}", shortCircuit: true };
    const fromWorker = context.parentURL?.includes("/feedback/src/");
    return next(fromWorker ? `${specifier}.ts` : specifier, context);
  },
});

interface Worker {
  fetch(req: Request, env: unknown): Promise<Response>;
}

// Not a literal specifier: tsc would then check the worker here too, without the
// Workers types it needs.
const entry = new URL("../src/index.ts", import.meta.url).href;
const { default: worker } = (await import(entry)) as { default: Worker };

const REPO = "alexsiri7/cosmic-match";
const IMAGE_URL = "https://github.com/user-attachments/assets/1";
const PNG = "data:image/png;base64,aGk=";

const env = {
  FEEDBACK_TOKEN: "test-token",
  FEEDBACK_QUOTA: {
    idFromName: (name: string) => name,
    get: () => ({ admit: async () => ({ admitted: true, retryAfter: 0 }) }),
  },
};

async function submit(
  t: TestContext,
  screenshot: string | undefined,
  upload: () => Response = () => Response.json({ href: IMAGE_URL }),
) {
  const filed: string[] = [];
  t.mock.method(globalThis, "fetch", async (url: string, init?: RequestInit) => {
    if (url === `https://api.github.com/repos/${REPO}`) return Response.json({ id: 1 });
    if (url === `https://api.github.com/repos/${REPO}/issues`) {
      filed.push(JSON.parse(String(init?.body)).body);
      return Response.json({ html_url: "https://github.com/issue/7", number: 7 }, { status: 201 });
    }
    return upload();
  });
  const warn = t.mock.method(console, "warn", () => {});

  const res = await worker.fetch(
    new Request("https://feedback.example/", {
      method: "POST",
      headers: { "Content-Type": "application/json", "CF-Connecting-IP": "192.0.2.1" },
      body: JSON.stringify({ repo: REPO, type: "bug", message: "hi", screenshot }),
    }),
    env,
  );
  return {
    status: res.status,
    body: await res.json(),
    filed,
    warnings: warn.mock.calls.map((call) => String(call.arguments[0])),
  };
}

const created = { success: true, issueUrl: "https://github.com/issue/7", issueNumber: 7 };

test("an uploaded screenshot is in the issue and reported as attached", async (t) => {
  const { status, body, filed, warnings } = await submit(t, PNG);
  assert.equal(status, 201);
  assert.deepEqual(body, { ...created, screenshot: "attached" });
  assert.equal(filed.length, 1);
  assert.ok(filed[0].includes(IMAGE_URL));
  assert.deepEqual(warnings, []);
});

test("a submission without a screenshot reports nothing about one", async (t) => {
  const { status, body, warnings } = await submit(t, undefined);
  assert.equal(status, 201);
  assert.deepEqual(body, created);
  assert.deepEqual(warnings, []);
});

const networkFailure = () => {
  throw new TypeError("fetch failed");
};

const skips: [string, string, string, (() => Response)?][] = [
  ["holds no data", "empty", "data:image/png;base64,"],
  ["is not base64", "upload-failed", "data:image/png;base64,!!!"],
  ["cannot reach GitHub", "upload-failed", PNG, networkFailure],
  ["is refused by GitHub", "upload-failed", PNG, () => new Response(null, { status: 422 })],
  ["gets no URL from GitHub", "upload-failed", PNG, () => Response.json({})],
];

for (const [what, reason, screenshot, upload] of skips) {
  test(`a screenshot that ${what} is logged and reported, and the issue still filed`, async (t) => {
    const { status, body, filed, warnings } = await submit(t, screenshot, upload);
    assert.equal(status, 201);
    assert.deepEqual(body, { ...created, screenshot: reason });
    assert.equal(filed.length, 1);
    assert.equal(warnings.length, 1);
    assert.ok(warnings[0].includes(reason));
  });
}
