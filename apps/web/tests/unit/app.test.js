/**
 * Unit tests - Web with a fake API server (no real API or database needed)
 *
 * test.failing(...) documents a KNOWN BUG: the test describes correct behavior and currently fails.
 * When the bug is fixed, Jest reports it - then change test.failing to test.
 */
const http = require('http');
const path = require('path');
const { spawn } = require('child_process');
const request = require('supertest');

// Fake API - every test sets what /api/status answers
let apiResponse = { status: 200, body: [] };
const fakeApi = http.createServer((req, res) => {
  if (req.url !== '/api/status') {
    res.writeHead(404).end();
    return;
  }
  res.writeHead(apiResponse.status, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify(apiResponse.body));
});

let app;

beforeAll((done) => {
  fakeApi.listen(0, '127.0.0.1', () => {
    // API_HOST is read when routes are loaded - set it before requiring the app
    process.env.API_HOST = `http://127.0.0.1:${fakeApi.address().port}`;
    jest.isolateModules(() => {
      app = require('../../src/app'); // eslint-disable-line global-require
    });
    // Same as in container (Dockerfile: NODE_ENV=production) - affects error pages
    app.set('env', 'production');
    done();
  });
});

afterAll((done) => {
  fakeApi.close(done);
});

describe('GET /', () => {
  test('renders page with time from API', async () => {
    apiResponse = { status: 200, body: [{ time: '2026-11-29T12:00:00.000Z' }] };

    const res = await request(app).get('/');

    expect(res.status).toBe(200);
    expect(res.headers['content-type']).toMatch(/text\/html/);
    expect(res.text).toContain('Three-Tier Architecture');
    expect(res.text).toContain('2026-11-29T12:00:00.000Z');
  });

  test('returns 500 when API answers with error', async () => {
    apiResponse = { status: 500, body: { message: 'database down' } };

    const res = await request(app).get('/');

    expect(res.status).toBe(500);
    expect(res.text).toMatch(/error running request/);
  });

  test('returns 500 when API is unreachable', async () => {
    const savedHost = process.env.API_HOST;
    process.env.API_HOST = 'http://127.0.0.1:1'; // Nothing listens on port 1
    let isolatedApp;
    jest.isolateModules(() => {
      isolatedApp = require('../../src/app'); // eslint-disable-line global-require
    });
    process.env.API_HOST = savedHost;

    const res = await request(isolatedApp).get('/');

    expect(res.status).toBe(500);
  });

  // KNOWN BUG: API returns empty list -> body[0] is undefined -> uncaught TypeError -> whole process crashes
  // Tested in a separate process: the crash would kill the test runner itself
  test.failing('survives empty API response', async () => {
    apiResponse = { status: 200, body: [] };
    const port = await freePort();
    const web = spawn(process.execPath, [path.join(__dirname, '../../src/bin/www')], {
      env: { ...process.env, PORT: String(port), NODE_ENV: 'production' },
      stdio: 'ignore',
    });

    try {
      await waitForPort(port);
      await request(`http://127.0.0.1:${port}`).get('/').timeout(1000).catch(() => {});
      await new Promise((resolve) => { setTimeout(resolve, 300); });

      expect(web.exitCode).toBeNull(); // Still running
    } finally {
      web.kill();
    }
  });
});

describe('Static files', () => {
  test('serves image', async () => {
    const res = await request(app).get('/images/nyan.gif');

    expect(res.status).toBe(200);
    expect(res.headers['content-type']).toBe('image/gif');
  });

  test('serves stylesheet', async () => {
    const res = await request(app).get('/stylesheets/style.css');

    expect(res.status).toBe(200);
    expect(res.headers['content-type']).toMatch(/text\/css/);
  });
});

describe('Unknown routes', () => {
  test('return 404', async () => {
    const res = await request(app).get('/does-not-exist');

    expect(res.status).toBe(404);
  });

  test('do not leak stack trace in production', async () => {
    const res = await request(app).get('/does-not-exist');

    expect(res.text).not.toMatch(/at .+\.js:\d+/);
  });

  // KNOWN BUG: error handler calls res.render({...}) without view name -> views/error.jade is never used,
  // Express default handler answers instead (and logs TypeError on every 404)
  test.failing('render error page from template', async () => {
    const res = await request(app).get('/does-not-exist');

    expect(res.text).toMatch(/<h1>Not Found<\/h1>/);
  });
});

// ===================== Helpers ===================== //

function freePort() {
  return new Promise((resolve) => {
    const server = http.createServer().listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

async function waitForPort(port, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      // eslint-disable-next-line no-await-in-loop
      await request(`http://127.0.0.1:${port}`).get('/images/nyan.gif').timeout(200);
      return;
    } catch {
      // eslint-disable-next-line no-await-in-loop
      await new Promise((resolve) => { setTimeout(resolve, 100); });
    }
  }
  throw new Error(`web didn't start on port ${port}`);
}
