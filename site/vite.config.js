import { defineConfig } from "vite";
import { popcorn } from "@swmansion/popcorn/vite";

export default defineConfig(({ mode }) => {
  const pages = mode === "pages";
  return {
    base: pages ? "/kadex/" : "/",
    publicDir: pages ? "pages" : "public",
    plugins: [popcorn({ rootDir: "./wasm" })],
    build: {
      target: "esnext",
      outDir: pages ? "dist-pages/kadex" : "dist",
    },
  };
});
