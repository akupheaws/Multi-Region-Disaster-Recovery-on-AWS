import pg from 'pg';
import { OrderError } from './order.mjs';

function receipt(row) {
  if (!row) return null;
  const order = { id: row.id, items: row.items, region: row.region, recordedAt: row.recorded_at.toISOString() };
  if (order.items.length === 1) Object.assign(order, order.items[0]);
  return order;
}

export function postgresStore(config, region) {
  const pool = new pg.Pool({
    ...config,
    max: 8,
    idleTimeoutMillis: 5000,
    maxLifetimeSeconds: 30
  });
  pool.on('error', error => console.error(JSON.stringify({ event: 'idle_db_connection_closed', region, code: error.code })));

  async function query(text, args = []) {
    const client = await pool.connect();
    let discard = false;
    try {
      return (await client.query(text, args)).rows;
    } catch (error) {
      if (error.code === 'P2001') {
        throw new OrderError(409, 'out_of_stock', 'One or more items are out of stock in that quantity.');
      }
      if (error.code === 'P2002') {
        throw new OrderError(409, 'order_conflict', 'This order ID belongs to a different checkout.');
      }
      // Reconnect through the global writer endpoint after transport, timeout, or role errors.
      discard = true;
      throw error;
    } finally {
      client.release(discard);
    }
  }

  return {
    async ready() {
      try {
        return (await query('SELECT checkout.writer_ready() AS ready'))[0]?.ready === true;
      } catch {
        return false;
      }
    },
    async get(id) {
      return receipt((await query('SELECT * FROM checkout.get_order($1)', [id]))[0]);
    },
    async place(input) {
      const [row] = await query(
        'SELECT * FROM checkout.place_order($1, $2::jsonb, $3)',
        [input.id, JSON.stringify(input.items), region]
      );
      return { order: receipt(row), replay: row.replayed };
    },
    close: () => pool.end()
  };
}
