import { defineConfig } from "vite";
import { popcorn } from "@swmansion/popcorn/vite";

export default defineConfig(({ isPreview }) => ({
  base: "/kadex/",
  // The preview has to behave like GitHub Pages: missing files are 404s, and
  // there are no isolation headers, which the Popcorn plugin would add.
  appType: "mpa",
  plugins: [!isPreview && popcorn({ rootDir: "./wasm" })],
  build: {
    target: "esnext",
    outDir: "dist/kadex",
  },
  preview: {
    host: "127.0.0.1",
    strictPort: true,
  },
}));
