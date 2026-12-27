import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

export default defineConfig({
  base: '/admin/',
  plugins: [svelte()],
  server: {
    proxy: {
      '/ready': 'http://127.0.0.1:8080',
      '/api/admin': 'http://127.0.0.1:8080'
    }
  }
});
