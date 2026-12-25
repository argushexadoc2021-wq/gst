import { defineConfig } from 'vitest/config';
import react from '@vitejs/plugin-react';
import path from 'node:path';
export default defineConfig({
  plugins: [react()],
  resolve: { alias: { '@': path.resolve(__dirname, 'src') } },
  server: { port: 5180, strictPort: true },
  build: { chunkSizeWarningLimit: 900, rollupOptions: { output: { manualChunks: { react: ['react', 'react-dom', 'react-router-dom'], supabase: ['@supabase/supabase-js', '@tanstack/react-query'] } } } },
  test: { environment: 'node', hookTimeout: 30000, testTimeout: 20000 },
});
