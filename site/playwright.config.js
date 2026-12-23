import { defineConfig } from "@playwright/test";

const baseURL = "http://127.0.0.1:4173/kadex/";

export default defineConfig({
  testDir: "./tests/e2e",
  fullyParallel: true,
  workers: process.env.CI ? 2 : undefined,
  timeout: 120_000,
  projects: [
    { name: "chromium", use: { browserName: "chromium" } },
    { name: "firefox", use: { browserName: "firefox" }, testMatch: "boot.spec.js" },
    { name: "webkit", use: { browserName: "webkit" }, testMatch: "boot.spec.js" },
  ],
  use: {
    baseURL,
    viewport: { width: 1440, height: 1000 },
  },
  webServer: {
    command: "npm run serve -- 4173",
    stderr: "ignore",
    url: baseURL,
    reuseExistingServer: !process.env.CI,
  },
});
