/**
 * Unit tests - API routes with mocked PostgreSQL client (no database needed)
 *
 * test.failing(...) documents a KNOWN BUG: the test describes correct behavior and currently fails.
 * When the bug is fixed, Jest reports it - then change test.failing to test.
 */
const request = require('supertest');

// Mock "pg": every test controls what the database returns
const mockQuery = jest.fn();
const mockConnect = jest.fn();
jest.mock('pg', () => ({
  Pool: jest.fn().mockImplementation(() => ({
    connect: mockConnect,
    end: jest.fn(),
  })),
}));

const app = require('../../src/app');

// Database answers successfully
function databaseReturns(rows) {
  mockConnect.mockImplementation((callback) => {
    const client = { query: (sql, cb) => mockQuery(sql, cb) };
    callback(null, client, jest.fn());
  });
  mockQuery.mockImplementation((sql, cb) => cb(null, { rows }));
}

beforeEach(() => {
  jest.clearAllMocks();
  jest.spyOn(console, 'error').mockImplementation(() => {});
  jest.spyOn(console, 'log').mockImplementation(() => {});
});

describe('GET /api/status', () => {
  test('returns current time from database', async () => {
    const time = '2026-11-29T12:00:00.000Z';
    databaseReturns([{ time }]);

    const res = await request(app).get('/api/status');

    expect(res.status).toBe(200);
    expect(res.body).toEqual([{ time }]);
  });

  test('queries database time', async () => {
    databaseReturns([{ time: 'now' }]);

    await request(app).get('/api/status');

    expect(mockQuery).toHaveBeenCalledWith('SELECT now() as time', expect.any(Function));
  });

  test('responds with JSON', async () => {
    databaseReturns([{ time: 'now' }]);

    const res = await request(app).get('/api/status');

    expect(res.headers['content-type']).toMatch(/application\/json/);
  });

  // KNOWN BUG: on connection error the handler only logs - request hangs until client timeout
  test.failing('responds 5xx when database is unreachable', async () => {
    mockConnect.mockImplementation((callback) => callback(new Error('ECONNREFUSED')));

    const res = await request(app).get('/api/status').timeout(1000);

    expect(res.status).toBeGreaterThanOrEqual(500);
  });

  // KNOWN BUG: on query error the handler only logs - request hangs until client timeout
  test.failing('responds 5xx when query fails', async () => {
    mockConnect.mockImplementation((callback) => {
      callback(null, { query: (sql, cb) => cb(new Error('syntax error')) }, jest.fn());
    });

    const res = await request(app).get('/api/status').timeout(1000);

    expect(res.status).toBeGreaterThanOrEqual(500);
  });
});

describe('Unknown routes', () => {
  test('return 404 with JSON message', async () => {
    const res = await request(app).get('/does-not-exist');

    expect(res.status).toBe(404);
    expect(res.body.message).toBe('Not Found');
  });

  test('do not leak stack trace outside development', async () => {
    const res = await request(app).get('/does-not-exist');

    expect(res.body.error).toEqual({});
    expect(JSON.stringify(res.body)).not.toMatch(/at .+\.js:\d+/);
  });
});
