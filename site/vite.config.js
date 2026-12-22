import { defineConfig } from "vite";
import { popcorn } from "@swmansion/popcorn/vite";

export default defineConfig({
  base: "/kadex/",
  plugins: [popcorn({ rootDir: "./wasm" })],
  build: {
    target: "esnext",
    outDir: "dist/kadex",
  },
});
