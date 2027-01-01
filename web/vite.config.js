import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

export default defineConfig(({ command }) => ({
  base: '/admin/',
  plugins: [svelte({
    configFile: false,
    onwarn(warning, report) {
      if (command === 'build') {
        const location = [warning.filename, warning.start?.line, warning.start?.column].join(':');
        throw new Error(`${location} [${warning.code}] ${warning.message}`);
      }
      report(warning);
    }
  })],
  server: {
    proxy: {
      '/ready': 'http://127.0.0.1:8080',
      '/api/admin': 'http://127.0.0.1:8080'
    }
  }
}));
