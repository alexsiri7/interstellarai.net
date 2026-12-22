import { defineConfig } from "astro/config";
import sitemap from "@astrojs/sitemap";

export default defineConfig({
  site: "https://www.interstellarai.net",
  trailingSlash: "ignore",
  // Vite inlines small assets as data: URIs, which the CSP in public/_headers
  // (font-src 'self') blocks.
  vite: { build: { assetsInlineLimit: 0 } },
  integrations: [
    sitemap({
      // 404 is a real page in the build output but must never be indexed.
      filter: (page) => !page.endsWith("/404"),
    }),
  ],
});
