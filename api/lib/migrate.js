// 資料庫自動升級
//   新增的資料表／欄位在第一個 API 請求時自動補上（每個 Worker 執行個體只檢查一次），
//   不必另外到遠端 D1 跑 migration。內容與 db/migrations/007_orders.sql 相同。

export const ORDER_DDL = [
  `CREATE TABLE IF NOT EXISTS orders (
    order_id        INTEGER PRIMARY KEY AUTOINCREMENT,
    order_no        TEXT    NOT NULL UNIQUE,
    order_date      TEXT    NOT NULL,
    need_date       TEXT,
    customer_id     INTEGER REFERENCES customers(customer_id),
    channel         TEXT    NOT NULL DEFAULT 'LINE' CHECK (channel IN ('門市','電話','LINE','官網','蝦皮','批發')),
    payment_method  TEXT    NOT NULL DEFAULT '轉帳' CHECK (payment_method IN ('現金','轉帳','LINE Pay','刷卡','貨到付款','月結')),
    subtotal        REAL    NOT NULL DEFAULT 0,
    discount        REAL    NOT NULL DEFAULT 0,
    shipping_fee    REAL    NOT NULL DEFAULT 0,
    total_amount    REAL    NOT NULL DEFAULT 0,
    status          TEXT    NOT NULL DEFAULT '進行中' CHECK (status IN ('進行中','結案','取消')),
    subscription_id INTEGER REFERENCES subscriptions(subscription_id),
    note            TEXT,
    created_by      TEXT,
    created_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
    updated_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
  )`,
  'CREATE INDEX IF NOT EXISTS idx_orders_date     ON orders(order_date)',
  'CREATE INDEX IF NOT EXISTS idx_orders_status   ON orders(status, need_date)',
  'CREATE INDEX IF NOT EXISTS idx_orders_customer ON orders(customer_id)',
  'CREATE INDEX IF NOT EXISTS idx_orders_sub      ON orders(subscription_id)',
  `CREATE TABLE IF NOT EXISTS order_items (
    item_id    INTEGER PRIMARY KEY AUTOINCREMENT,
    order_id   INTEGER NOT NULL REFERENCES orders(order_id) ON DELETE CASCADE,
    line_no    INTEGER NOT NULL DEFAULT 1,
    product_id INTEGER NOT NULL REFERENCES products(product_id),
    grind_size TEXT CHECK (grind_size IS NULL OR grind_size IN ('原豆','手沖','義式','法壓','冷萃')),
    qty        INTEGER NOT NULL CHECK (qty > 0),
    unit_price REAL    NOT NULL CHECK (unit_price >= 0),
    amount     REAL    NOT NULL,
    note       TEXT
  )`,
  'CREATE INDEX IF NOT EXISTS idx_order_items_order ON order_items(order_id)',
];

let ready = false;

export async function ensureSchema(db) {
  if (ready) return;
  const t = await db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'order_items'").first();
  const { results: cols } = await db.prepare('PRAGMA table_info(sale_items)').all();
  if (!cols.length) { ready = true; return; } // 還沒建資料庫（請先跑 schema.sql）
  const stmts = [];
  if (!t) stmts.push(...ORDER_DDL);
  if (!cols.some((c) => c.name === 'order_item_id')) stmts.push('ALTER TABLE sale_items ADD COLUMN order_item_id INTEGER REFERENCES order_items(item_id)');
  if (stmts.length) {
    stmts.push('CREATE INDEX IF NOT EXISTS idx_sale_items_order_item ON sale_items(order_item_id)');
    for (const sql of stmts) {
      try { await db.prepare(sql).run(); }
      catch (e) { if (!/duplicate column/i.test(String(e?.message))) throw e; } // 另一個執行個體同時升級
    }
  }
  ready = true;
}
