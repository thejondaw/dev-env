/**
 * Integration tests - API with a REAL PostgreSQL
 *
 * Needs database connection from environment (same variables as in production):
 *   DBHOST, DBPORT, DB, DBUSER, DBPASS
 *
 * Locally:  docker compose up -d postgres && npm run test:integration (see docker-compose.yaml)
 * CI:       PostgreSQL service container (.github/workflows/_app.yaml)
 */
const request = require('supertest');
const { Client } = require('pg');

const app = require('../../src/app');

const db = {
  host: process.env.DBHOST,
  port: process.env.DBPORT,
  database: process.env.DB,
  user: process.env.DBUSER,
  password: process.env.DBPASS,
};

// Without database settings the suite is skipped (unit tests still run)
const describeWithDatabase = db.host ? describe : describe.skip;

describeWithDatabase('GET /api/status with PostgreSQL', () => {
  beforeAll(async () => {
    // Fail fast with a clear message if database is not reachable
    const client = new Client(db);
    await client.connect();
    await client.end();
  });

  test('returns database time close to current time', async () => {
    const res = await request(app).get('/api/status').timeout(5000);

    expect(res.status).toBe(200);
    expect(res.body).toHaveLength(1);

    const dbTime = new Date(res.body[0].time).getTime();
    expect(Math.abs(Date.now() - dbTime)).toBeLessThan(60 * 1000);
  });

  test('serves sequential requests (new pool per request is closed correctly)', async () => {
    for (let i = 0; i < 5; i += 1) {
      // eslint-disable-next-line no-await-in-loop
      const res = await request(app).get('/api/status').timeout(5000);
      expect(res.status).toBe(200);
    }
  });

  test('serves parallel requests', async () => {
    const responses = await Promise.all(
      Array.from({ length: 10 }, () => request(app).get('/api/status').timeout(5000)),
    );

    responses.forEach((res) => expect(res.status).toBe(200));
  });
});
