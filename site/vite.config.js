import { defineConfig } from "vite";
import { popcorn } from "@swmansion/popcorn/vite";

export default defineConfig({
  plugins: [popcorn({ rootDir: "./wasm" })],
  build: {
    target: "esnext",
  },
});
