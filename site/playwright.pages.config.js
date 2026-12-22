import { defineConfig } from "@playwright/test";

const baseURL = "http://127.0.0.1:4189/kadex/";

export default defineConfig({
  testDir: "./tests/pages",
  workers: 1,
  timeout: 120_000,
  projects: ["chromium", "firefox", "webkit"].map((browserName) => ({
    name: browserName,
    use: { browserName },
  })),
  use: { baseURL },
  webServer: {
    // Vite and Wrangler would supply isolation headers and mask boot failures.
    command: "python3 -m http.server 4189 --bind 127.0.0.1 --directory dist-pages",
    stderr: "ignore",
    url: baseURL,
  },
});
