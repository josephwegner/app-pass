const { defineConfig, devices } = require('@playwright/test');

module.exports = defineConfig({
  testDir: './test/browser',
  workers: 1,
  timeout: 50_000,
  use: {
    ...devices['Desktop Chrome'],
    baseURL: 'http://127.0.0.1:3100',
    ...(process.env.APPPASS_CHROME ? { channel: 'chrome' } : {}),
    trace: 'retain-on-failure',
  },
  webServer: {
    command: 'bin/dev',
    url: 'http://127.0.0.1:3100/healthz',
    timeout: 50_000,
    env: {
      PORT: '3100',
      APPPASS_BASE_URL: 'http://127.0.0.1:3100',
      APPPASS_DEMO: 'true',
      DATABASE_URL: process.env.APPPASS_BROWSER_DATABASE_URL || 'postgresql:///app_pass_browser_test',
    },
  },
});
