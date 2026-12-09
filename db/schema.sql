-- =============================================================
-- 咖啡烘豆進銷存系統 — Schema（Cloudflare D1 / SQLite）
-- Phase 1：主檔（供應商、客戶＋喜好、生豆品項、包材、產品）
--          進貨（表頭＋明細）、生豆批號、庫存異動
-- Phase 2：熟豆品項、烘焙批次＋投入明細、熟豆庫存、銷貨（表頭＋明細）
--          既有資料庫升級請先跑 db/migrations/002_phase2.sql 再跑本檔
-- 期初庫存：生豆／包材開帳庫存（movement_type = '期初'）
--          既有資料庫升級請先跑 db/migrations/003_opening_stock.sql 再跑本檔
-- Phase 3：銀行帳戶、銀行收支、收付款沖帳、費用類別、費用支出
--          既有資料庫升級：跑本檔後再跑 db/migrations/004_phase3.sql（重算收付款狀態）
-- Phase 4：配方（包材）、退貨／折讓、發票、訂閱、盤點與庫存調整
--          既有資料庫升級：先跑 db/migrations/005_phase4.sql（加欄位）再跑本檔
-- Phase 5：使用者與角色、操作日誌、銀行對帳單匯入與對帳
--          既有資料庫升級：直接跑本檔（只新增資料表）
-- 規格：ARCHITECTURE.md
--
-- 慣例
--   * 日期 date      → TEXT 'YYYY-MM-DD'
--   * 日期時間 datetime → TEXT 'YYYY-MM-DD HH:MM:SS'（UTC+8 台灣時間）
--   * 金額 / 重量 decimal → REAL（新台幣，進貨一律以台幣輸入）
--   * 布林 bool → INTEGER 0/1
--   * enum → TEXT + CHECK（直接存中文值，與規格一致）
--   * 現有庫存不存欄位，一律由 inventory_movements 加總（見下方 VIEW）
-- =============================================================

PRAGMA foreign_keys = ON;

-- -------------------------------------------------------------
-- 2.1 供應商
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS suppliers (
  supplier_id    INTEGER PRIMARY KEY AUTOINCREMENT,
  name           TEXT    NOT NULL,
  tax_id         TEXT,
  contact_name   TEXT,
  phone          TEXT,
  email          TEXT,
  address        TEXT,
  country        TEXT,
  payment_terms  TEXT,
  bank_info      TEXT,
  note           TEXT,
  is_active      INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  created_at     TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at     TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_suppliers_name ON suppliers(name);

-- -------------------------------------------------------------
-- 2.2 客戶
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS customers (
  customer_id      INTEGER PRIMARY KEY AUTOINCREMENT,
  name             TEXT    NOT NULL,
  customer_type    TEXT    NOT NULL DEFAULT '零售'
                   CHECK (customer_type IN ('零售','批發','咖啡廳','電商')),
  price_level      TEXT    NOT NULL DEFAULT '零售價'
                   CHECK (price_level IN ('零售價','批發價','VIP')),
  tax_id           TEXT,
  phone            TEXT,
  email            TEXT,
  line_id          TEXT,
  shipping_address TEXT,
  payment_terms    TEXT,
  credit_limit     REAL,
  birthday         TEXT,
  source           TEXT,
  note             TEXT,
  is_active        INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  created_at       TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at       TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_customers_name  ON customers(name);
CREATE INDEX IF NOT EXISTS idx_customers_phone ON customers(phone);

-- -------------------------------------------------------------
-- 2.3 客戶喜好（客戶子表，一個客戶可有多筆）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS customer_preferences (
  pref_id           INTEGER PRIMARY KEY AUTOINCREMENT,
  customer_id       INTEGER NOT NULL REFERENCES customers(customer_id) ON DELETE CASCADE,
  roast_level       TEXT CHECK (roast_level IS NULL OR roast_level IN ('淺焙','中焙','中深焙','深焙')),
  flavor_notes      TEXT,
  grind_size        TEXT CHECK (grind_size IS NULL OR grind_size IN ('原豆','手沖','義式','法壓','冷萃')),
  brew_method       TEXT,
  favorite_products TEXT,
  dislikes          TEXT,
  note              TEXT,
  updated_at        TEXT NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_customer_prefs_customer ON customer_preferences(customer_id);

-- -------------------------------------------------------------
-- 2.4 生豆品項
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS green_beans (
  bean_id             INTEGER PRIMARY KEY AUTOINCREMENT,
  name                TEXT    NOT NULL,
  country             TEXT,
  region              TEXT,
  farm                TEXT,
  process             TEXT CHECK (process IS NULL OR process IN ('水洗','日曬','蜜處理','厭氧','其他')),
  variety             TEXT,
  altitude            TEXT,
  crop_year           TEXT,
  cupping_score       REAL,
  default_supplier_id INTEGER REFERENCES suppliers(supplier_id),
  safety_stock_kg     REAL    NOT NULL DEFAULT 0,
  note                TEXT,
  is_active           INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  created_at          TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at          TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_green_beans_name ON green_beans(name);

-- -------------------------------------------------------------
-- 2.7 包材（原 Phase 4，提前至 Phase 1：進貨單可進包材）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS packaging_items (
  packaging_id  INTEGER PRIMARY KEY AUTOINCREMENT,
  name          TEXT    NOT NULL,
  unit          TEXT    NOT NULL DEFAULT '個',
  unit_cost     REAL,
  supplier_id   INTEGER REFERENCES suppliers(supplier_id),
  safety_stock  INTEGER NOT NULL DEFAULT 0,
  note          TEXT,
  is_active     INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  created_at    TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at    TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);

-- -------------------------------------------------------------
-- 2.9 熟豆品項（Phase 2）
--   烘焙批次產出的是「熟豆品項」；同一熟豆可包成不同規格的產品（250g／1kg）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS roasted_beans (
  roasted_bean_id INTEGER PRIMARY KEY AUTOINCREMENT,
  name            TEXT    NOT NULL,
  roast_level     TEXT CHECK (roast_level IS NULL OR roast_level IN ('淺焙','中焙','中深焙','深焙')),
  shelf_life_days INTEGER,                            -- 賞味期（天，烘焙日起算）
  safety_stock_kg REAL    NOT NULL DEFAULT 0,
  note            TEXT,
  is_active       INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  created_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);

-- -------------------------------------------------------------
-- 2.5 產品
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS products (
  product_id      INTEGER PRIMARY KEY AUTOINCREMENT,
  sku             TEXT UNIQUE,
  name            TEXT    NOT NULL,
  category        TEXT    NOT NULL DEFAULT '單品豆'
                  CHECK (category IN ('單品豆','綜合豆','濾掛','禮盒','器具','其他')),
  roast_level     TEXT CHECK (roast_level IS NULL OR roast_level IN ('淺焙','中焙','中深焙','深焙')),
  net_weight_g    INTEGER,
  retail_price    REAL,
  wholesale_price REAL,
  shelf_life_days INTEGER,
  note            TEXT,
  is_active       INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  created_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  -- Phase 2：使用哪個熟豆品項（銷貨時依 數量 × net_weight_g 扣該熟豆庫存；空白 = 不扣熟豆）
  roasted_bean_id INTEGER REFERENCES roasted_beans(roasted_bean_id)
);

-- -------------------------------------------------------------
-- 3.1 進貨（表頭）
--   purchase_no：進貨單號，自動產生 P{YYYYMMDD}-{NN}，存檔前可修改
--   total_amount = Σ明細小計 + shipping_fee + tax_amount
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS purchases (
  purchase_id    INTEGER PRIMARY KEY AUTOINCREMENT,
  purchase_no    TEXT    NOT NULL UNIQUE,
  purchase_date  TEXT    NOT NULL,
  supplier_id    INTEGER NOT NULL REFERENCES suppliers(supplier_id),
  items_amount   REAL    NOT NULL DEFAULT 0,          -- auto 明細小計合計
  shipping_fee   REAL    NOT NULL DEFAULT 0,
  tax_amount     REAL    NOT NULL DEFAULT 0,
  total_amount   REAL    NOT NULL DEFAULT 0,          -- auto
  invoice_no     TEXT,
  payment_status TEXT    NOT NULL DEFAULT '未付'
                 CHECK (payment_status IN ('未付','部分付款','已付清')),
  due_date       TEXT,
  note           TEXT,
  created_by     TEXT,                                -- Cloudflare Access email
  created_at     TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at     TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_purchases_date     ON purchases(purchase_date);
CREATE INDEX IF NOT EXISTS idx_purchases_supplier ON purchases(supplier_id);

-- -------------------------------------------------------------
-- 3.2 進貨明細
--   item_type：生豆 → bean_id 必填、qty 單位 kg，存檔時建立 green_bean_lots
--              包材 → packaging_id 必填、qty 單位依包材主檔
--   alloc_amount：攤入的運費＋稅額（只攤給生豆，依 kg 比例）
--   landed_unit_cost = (amount + alloc_amount) / qty
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS purchase_items (
  item_id          INTEGER PRIMARY KEY AUTOINCREMENT,
  purchase_id      INTEGER NOT NULL REFERENCES purchases(purchase_id) ON DELETE CASCADE,
  line_no          INTEGER NOT NULL DEFAULT 1,
  item_type        TEXT    NOT NULL CHECK (item_type IN ('生豆','包材')),
  bean_id          INTEGER REFERENCES green_beans(bean_id),
  packaging_id     INTEGER REFERENCES packaging_items(packaging_id),
  qty              REAL    NOT NULL CHECK (qty > 0),
  unit_price       REAL    NOT NULL CHECK (unit_price >= 0),
  amount           REAL    NOT NULL,                  -- auto qty × unit_price
  alloc_amount     REAL    NOT NULL DEFAULT 0,        -- auto
  landed_unit_cost REAL    NOT NULL,                  -- auto
  note             TEXT,
  CHECK ( (item_type = '生豆' AND bean_id IS NOT NULL AND packaging_id IS NULL)
       OR (item_type = '包材' AND packaging_id IS NOT NULL AND bean_id IS NULL) )
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_purchase_items_line ON purchase_items(purchase_id, line_no);
CREATE INDEX IF NOT EXISTS idx_purchase_items_bean     ON purchase_items(bean_id);

-- -------------------------------------------------------------
-- 4.1 生豆批號
--   lot_no：自動產生 L{YYYYMMDD}-{NN}，存檔前可修改
--   purchase_item_id 為空 = 期初庫存建立的批號（沒有進貨單）
--   current_kg / status 不存欄位 → 見 v_green_bean_lot_stock
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS green_bean_lots (
  lot_id           INTEGER PRIMARY KEY AUTOINCREMENT,
  lot_no           TEXT    NOT NULL UNIQUE,
  bean_id          INTEGER NOT NULL REFERENCES green_beans(bean_id),
  purchase_item_id INTEGER UNIQUE REFERENCES purchase_items(item_id) ON DELETE CASCADE,
  received_date    TEXT    NOT NULL,
  initial_kg       REAL    NOT NULL CHECK (initial_kg > 0),
  unit_cost        REAL    NOT NULL,                  -- 每 kg 成本（含攤提運費＋稅）
  storage_location TEXT,
  note             TEXT,
  created_at       TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_lots_bean ON green_bean_lots(bean_id);
CREATE INDEX IF NOT EXISTS idx_lots_date ON green_bean_lots(received_date);

-- -------------------------------------------------------------
-- 4.5 庫存異動（核心表）
--   qty：正數 = 入庫、負數 = 出庫
--   item_ref_id：生豆 → lot_id、熟豆 → roasted_lot_id、包材 → packaging_id、成品 → product_id
--   amount = qty × unit_cost（帶正負號，方便加總庫存金額）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS inventory_movements (
  movement_id   INTEGER PRIMARY KEY AUTOINCREMENT,
  movement_date TEXT    NOT NULL,
  item_type     TEXT    NOT NULL CHECK (item_type IN ('生豆','熟豆','包材','成品')),
  item_ref_id   INTEGER NOT NULL,
  movement_type TEXT    NOT NULL CHECK (movement_type IN (
                  '期初','進貨入庫','烘焙投入','烘焙產出','包裝耗用','銷貨出庫','退貨',
                  '盤盈','盤虧','試喝','樣品','報廢')),
  qty           REAL    NOT NULL CHECK (qty <> 0),
  unit_cost     REAL    NOT NULL DEFAULT 0,
  amount        REAL    NOT NULL DEFAULT 0,
  ref_doc_type  TEXT,                                 -- 'purchases'／'roast_batches'／'sales'／'opening'（期初庫存）
  ref_doc_id    INTEGER,
  ref_item_id   INTEGER,                              -- 來源明細（purchase_items.item_id …）
  note          TEXT,
  created_by    TEXT,                                 -- Cloudflare Access email（users 表於 Phase 5）
  created_at    TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_mv_date ON inventory_movements(movement_date);
CREATE INDEX IF NOT EXISTS idx_mv_item ON inventory_movements(item_type, item_ref_id, movement_date);
CREATE INDEX IF NOT EXISTS idx_mv_ref  ON inventory_movements(ref_doc_type, ref_doc_id);

-- -------------------------------------------------------------
-- 單號流水號
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS doc_sequences (
  prefix  TEXT NOT NULL,     -- 'P' 進貨單、'L' 生豆批號、'R' 烘焙批次、'S' 銷貨單、'T' 銀行收支、'E' 費用、'RT' 退貨／折讓、'C' 盤點／調整
  ymd     TEXT NOT NULL,     -- 'YYYYMMDD'
  last_no INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (prefix, ymd)
);

-- =============================================================
-- Phase 2
-- =============================================================

-- -------------------------------------------------------------
-- 4.2 烘焙批次
--   batch_no：自動產生 R{YYYYMMDD}-{NN}，存檔前可修改
--   loss_rate = (input_total_kg − output_kg) / input_total_kg
--   unit_cost = input_total_cost / output_kg（熟豆每 kg 成本）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS roast_batches (
  batch_id         INTEGER PRIMARY KEY AUTOINCREMENT,
  batch_no         TEXT    NOT NULL UNIQUE,
  roast_date       TEXT    NOT NULL,
  roasted_bean_id  INTEGER NOT NULL REFERENCES roasted_beans(roasted_bean_id),
  input_total_kg   REAL    NOT NULL,                  -- auto
  output_kg        REAL    NOT NULL CHECK (output_kg > 0),
  loss_rate        REAL    NOT NULL,                  -- auto
  input_total_cost REAL    NOT NULL,                  -- auto
  unit_cost        REAL    NOT NULL,                  -- auto
  note             TEXT,
  created_by       TEXT,
  created_at       TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at       TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_roast_date ON roast_batches(roast_date);
CREATE INDEX IF NOT EXISTS idx_roast_bean ON roast_batches(roasted_bean_id);

-- -------------------------------------------------------------
-- 4.3 烘焙投入明細（一個批次可投入多個生豆批號）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS roast_batch_inputs (
  input_id  INTEGER PRIMARY KEY AUTOINCREMENT,
  batch_id  INTEGER NOT NULL REFERENCES roast_batches(batch_id) ON DELETE CASCADE,
  line_no   INTEGER NOT NULL DEFAULT 1,
  lot_id    INTEGER NOT NULL REFERENCES green_bean_lots(lot_id),
  input_kg  REAL    NOT NULL CHECK (input_kg > 0),
  unit_cost REAL    NOT NULL,                         -- auto 帶入生豆批號成本
  amount    REAL    NOT NULL                          -- auto input_kg × unit_cost
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_roast_inputs_line ON roast_batch_inputs(batch_id, line_no);
CREATE INDEX IF NOT EXISTS idx_roast_inputs_lot ON roast_batch_inputs(lot_id);

-- -------------------------------------------------------------
-- 4.4 熟豆庫存（一個烘焙批次產出一個熟豆批次；批號 = 烘焙批次編號）
--   current_kg 不存欄位 → 見 v_roasted_lot_stock
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS roasted_lots (
  roasted_lot_id  INTEGER PRIMARY KEY AUTOINCREMENT,
  batch_id        INTEGER NOT NULL UNIQUE REFERENCES roast_batches(batch_id) ON DELETE CASCADE,
  roasted_bean_id INTEGER NOT NULL REFERENCES roasted_beans(roasted_bean_id),
  roast_date      TEXT    NOT NULL,
  best_before     TEXT,                               -- auto 烘焙日 + 熟豆品項賞味天數
  initial_kg      REAL    NOT NULL CHECK (initial_kg > 0),
  unit_cost       REAL    NOT NULL,
  created_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_roasted_lots_bean ON roasted_lots(roasted_bean_id, roast_date);

-- -------------------------------------------------------------
-- 3.3 銷貨（表頭）
--   sale_no：自動產生 S{YYYYMMDD}-{NN}，存檔前可修改
--   total_amount = subtotal − discount + shipping_fee
--   cost_amount  = Σ明細成本（出貨當下的熟豆成本）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS sales (
  sale_id        INTEGER PRIMARY KEY AUTOINCREMENT,
  sale_no        TEXT    NOT NULL UNIQUE,
  sale_date      TEXT    NOT NULL,
  customer_id    INTEGER REFERENCES customers(customer_id),   -- 散客可為空
  channel        TEXT    NOT NULL DEFAULT '門市'
                 CHECK (channel IN ('門市','電話','LINE','官網','蝦皮','批發')),
  subtotal       REAL    NOT NULL DEFAULT 0,          -- auto
  discount       REAL    NOT NULL DEFAULT 0,
  shipping_fee   REAL    NOT NULL DEFAULT 0,
  total_amount   REAL    NOT NULL DEFAULT 0,          -- auto
  cost_amount    REAL    NOT NULL DEFAULT 0,          -- auto
  payment_method TEXT    NOT NULL DEFAULT '現金'
                 CHECK (payment_method IN ('現金','轉帳','LINE Pay','刷卡','貨到付款','月結')),
  payment_status TEXT    NOT NULL DEFAULT '未收'
                 CHECK (payment_status IN ('未收','部分收款','已收清')),
  due_date       TEXT,
  note           TEXT,
  created_by     TEXT,
  created_at     TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at     TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  subscription_id INTEGER REFERENCES subscriptions(subscription_id)   -- Phase 4：由訂閱產生
);
CREATE INDEX IF NOT EXISTS idx_sales_date     ON sales(sale_date);
CREATE INDEX IF NOT EXISTS idx_sales_customer ON sales(customer_id);

-- -------------------------------------------------------------
-- 3.4 銷貨明細
--   deduct_kg：應扣熟豆 kg = qty × 產品 net_weight_g ÷ 1000（產品未指定熟豆品項 → 0）
--   實際扣了哪些熟豆批次記在 inventory_movements（ref_doc_type='sales'、ref_item_id=item_id）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS sale_items (
  item_id     INTEGER PRIMARY KEY AUTOINCREMENT,
  sale_id     INTEGER NOT NULL REFERENCES sales(sale_id) ON DELETE CASCADE,
  line_no     INTEGER NOT NULL DEFAULT 1,
  product_id  INTEGER NOT NULL REFERENCES products(product_id),
  grind_size  TEXT CHECK (grind_size IS NULL OR grind_size IN ('原豆','手沖','義式','法壓','冷萃')),
  qty         INTEGER NOT NULL CHECK (qty > 0),
  unit_price  REAL    NOT NULL CHECK (unit_price >= 0),
  amount      REAL    NOT NULL,                       -- auto qty × unit_price
  deduct_kg   REAL    NOT NULL DEFAULT 0,             -- auto
  unit_cost   REAL    NOT NULL DEFAULT 0,             -- auto 每單位成本 = cost_amount ÷ qty
  cost_amount REAL    NOT NULL DEFAULT 0,             -- auto 熟豆成本 ＋ 包材成本
  note        TEXT,
  packaging_cost REAL NOT NULL DEFAULT 0,             -- Phase 4：依配方扣的包材成本（已含在 cost_amount）
  order_item_id  INTEGER REFERENCES order_items(item_id)  -- 訂購單：由哪一筆訂購明細出貨（可空）
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_sale_items_line ON sale_items(sale_id, line_no);
CREATE INDEX IF NOT EXISTS idx_sale_items_product ON sale_items(product_id);

-- =============================================================
-- Phase 3：財務
-- =============================================================

-- -------------------------------------------------------------
-- 2.8 銀行帳戶（現金、LINE Pay、刷卡收單也各建一個帳戶）
--   帳戶餘額 = opening_balance + Σ入帳 − Σ出帳（txn_date 不可早於 opening_date）
-- -------------------------------------------------------------
-- 金融機構代號（3 碼總機構代號；內建清單由 API 第一次讀取時自動寫入，可自行新增修改）
CREATE TABLE IF NOT EXISTS bank_codes (
  code        TEXT    PRIMARY KEY CHECK (length(code) = 3),
  name        TEXT    NOT NULL,
  category    TEXT    NOT NULL DEFAULT '本國銀行' CHECK (category IN ('本國銀行','外商銀行','郵局','信用合作社','農漁會','其他')),
  is_builtin  INTEGER NOT NULL DEFAULT 0 CHECK (is_builtin IN (0,1)),
  is_active   INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  note        TEXT,
  created_at  TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at  TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);

CREATE TABLE IF NOT EXISTS bank_accounts (
  account_id        INTEGER PRIMARY KEY AUTOINCREMENT,
  account_name      TEXT    NOT NULL,
  account_type      TEXT    NOT NULL DEFAULT '銀行'
                    CHECK (account_type IN ('銀行','現金','LINE Pay','信用卡收單','電商平台')),
  bank_name         TEXT,
  account_no_masked TEXT,                             -- 帳號末四碼（清單顯示用，由 account_no 自動產生）
  bank_code         TEXT,                             -- 3 碼銀行代號（bank_codes）
  branch_name       TEXT,                             -- 分行名稱
  branch_code       TEXT,                             -- 4 碼分行代號（選填）
  account_no        TEXT,                             -- 完整帳號（只存數字）
  account_holder    TEXT,                             -- 戶名
  opening_balance   REAL    NOT NULL DEFAULT 0,
  opening_date      TEXT,
  note              TEXT,
  is_active         INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  created_at        TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at        TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);

-- -------------------------------------------------------------
-- 5.1 銀行收支
--   txn_no：自動產生 T{YYYYMMDD}-{NN}
--   帳戶互轉：一筆出帳＋一筆入帳，transfer_txn_id 互相指向
-- -------------------------------------------------------------
-- 供應商匯款帳戶（一家可多個，一個預設）
CREATE TABLE IF NOT EXISTS supplier_bank_accounts (
  sba_id          INTEGER PRIMARY KEY AUTOINCREMENT,
  supplier_id     INTEGER NOT NULL REFERENCES suppliers(supplier_id),
  bank_code       TEXT    NOT NULL,
  branch_name     TEXT,
  branch_code     TEXT,
  account_no      TEXT    NOT NULL,
  account_holder  TEXT,
  is_default      INTEGER NOT NULL DEFAULT 0 CHECK (is_default IN (0,1)),
  is_active       INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  note            TEXT,
  created_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_sba_supplier ON supplier_bank_accounts(supplier_id);

CREATE TABLE IF NOT EXISTS bank_transactions (
  txn_id          INTEGER PRIMARY KEY AUTOINCREMENT,
  txn_no          TEXT    NOT NULL UNIQUE,
  account_id      INTEGER NOT NULL REFERENCES bank_accounts(account_id),
  txn_date        TEXT    NOT NULL,
  direction       TEXT    NOT NULL CHECK (direction IN ('入帳','出帳')),
  amount          REAL    NOT NULL CHECK (amount > 0),
  category        TEXT    NOT NULL CHECK (category IN ('銷貨收款','進貨付款','費用','轉帳','手續費','利息','其他')),
  customer_id     INTEGER REFERENCES customers(customer_id),
  supplier_id     INTEGER REFERENCES suppliers(supplier_id),
  counterparty    TEXT,
  description     TEXT,
  transfer_txn_id INTEGER,                            -- 帳戶互轉的另一筆
  reconciled      INTEGER NOT NULL DEFAULT 0 CHECK (reconciled IN (0,1)),   -- Phase 5 對帳
  bank_ref_no     TEXT,
  payee_account_id INTEGER REFERENCES supplier_bank_accounts(sba_id),  -- 付款給供應商的收款帳戶
  payee_info      TEXT,                               -- 付款當時的收款帳戶資料（銀行代號、分行、戶名、帳號）
  fee_txn_id      INTEGER,                            -- 這筆付款的匯費（另一筆「手續費」出帳）
  created_by      TEXT,
  created_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_bank_txn_account ON bank_transactions(account_id, txn_date);
CREATE INDEX IF NOT EXISTS idx_bank_txn_date    ON bank_transactions(txn_date);

-- -------------------------------------------------------------
-- 5.3 費用類別
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS expense_categories (
  category_id       INTEGER PRIMARY KEY AUTOINCREMENT,
  name              TEXT    NOT NULL UNIQUE,
  allocate_to_roast INTEGER NOT NULL DEFAULT 0 CHECK (allocate_to_roast IN (0,1)),  -- 新增費用時的預設值
  note              TEXT,
  is_active         INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  created_at        TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at        TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
INSERT OR IGNORE INTO expense_categories (name, allocate_to_roast) VALUES
 ('房租', 0), ('瓦斯', 1), ('電費', 1), ('水費', 0), ('運費', 0), ('平台手續費', 0),
 ('行銷', 0), ('設備維修', 0), ('薪資', 0), ('雜支', 0);

-- -------------------------------------------------------------
-- 5.3 費用支出
--   expense_no：自動產生 E{YYYYMMDD}-{NN}，存檔前可修改
--   只記費用、不動帳戶；付款由銀行出帳沖帳（payment_allocations）
--   allocate_to_roast：是否攤入烘焙成本（Phase 3 只記標記，Phase 5 攤提）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS expenses (
  expense_id        INTEGER PRIMARY KEY AUTOINCREMENT,
  expense_no        TEXT    NOT NULL UNIQUE,
  expense_date      TEXT    NOT NULL,
  category_id       INTEGER NOT NULL REFERENCES expense_categories(category_id),
  amount            REAL    NOT NULL CHECK (amount > 0),
  vendor            TEXT,
  invoice_no        TEXT,
  allocate_to_roast INTEGER NOT NULL DEFAULT 0 CHECK (allocate_to_roast IN (0,1)),
  payment_status    TEXT    NOT NULL DEFAULT '未付' CHECK (payment_status IN ('未付','部分付款','已付清')),
  due_date          TEXT,
  note              TEXT,
  created_by        TEXT,
  created_at        TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at        TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_expenses_date     ON expenses(expense_date);
CREATE INDEX IF NOT EXISTS idx_expenses_category ON expenses(category_id);

-- -------------------------------------------------------------
-- 5.2 收付款沖帳
--   入帳 → 沖銷售單（sales）；出帳 → 沖進貨單（purchases）或費用（expenses）
--   單據 payment_status 依已沖銷金額自動更新
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS payment_allocations (
  allocation_id INTEGER PRIMARY KEY AUTOINCREMENT,
  txn_id        INTEGER NOT NULL REFERENCES bank_transactions(txn_id) ON DELETE CASCADE,
  doc_type      TEXT    NOT NULL CHECK (doc_type IN ('sales','purchases','expenses')),
  doc_id        INTEGER NOT NULL,
  amount        REAL    NOT NULL CHECK (amount > 0)
);
CREATE INDEX IF NOT EXISTS idx_alloc_txn ON payment_allocations(txn_id);
CREATE INDEX IF NOT EXISTS idx_alloc_doc ON payment_allocations(doc_type, doc_id);

-- =============================================================
-- Phase 4
-- =============================================================

-- -------------------------------------------------------------
-- 2.6 配方（只放包材；熟豆仍依 products.roasted_bean_id × net_weight_g）
--   銷貨存檔時：每包用量 × 數量 → 扣包材庫存（包裝耗用），成本算進銷貨成本
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS product_recipes (
  recipe_id    INTEGER PRIMARY KEY AUTOINCREMENT,
  product_id   INTEGER NOT NULL REFERENCES products(product_id) ON DELETE CASCADE,
  packaging_id INTEGER NOT NULL REFERENCES packaging_items(packaging_id),
  qty          REAL    NOT NULL CHECK (qty > 0),           -- 每一個產品單位用幾個
  UNIQUE (product_id, packaging_id)
);

-- -------------------------------------------------------------
-- 3.6 訂閱
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS subscriptions (
  subscription_id INTEGER PRIMARY KEY AUTOINCREMENT,
  customer_id     INTEGER NOT NULL REFERENCES customers(customer_id),
  product_id      INTEGER NOT NULL REFERENCES products(product_id),
  qty             INTEGER NOT NULL DEFAULT 1 CHECK (qty > 0),
  grind_size      TEXT CHECK (grind_size IS NULL OR grind_size IN ('原豆','手沖','義式','法壓','冷萃')),
  unit_price      REAL    NOT NULL CHECK (unit_price >= 0),     -- 每期單價
  shipping_fee    REAL    NOT NULL DEFAULT 0,
  frequency       TEXT    NOT NULL DEFAULT '每月' CHECK (frequency IN ('每週','雙週','每月')),
  next_ship_date  TEXT    NOT NULL,
  start_date      TEXT    NOT NULL,
  end_date        TEXT,
  status          TEXT    NOT NULL DEFAULT '進行中' CHECK (status IN ('進行中','暫停','取消')),
  channel         TEXT    NOT NULL DEFAULT 'LINE' CHECK (channel IN ('門市','電話','LINE','官網','蝦皮','批發')),
  payment_method  TEXT    NOT NULL DEFAULT '轉帳' CHECK (payment_method IN ('現金','轉帳','LINE Pay','刷卡','貨到付款','月結')),
  note            TEXT,
  created_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at      TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_subs_next ON subscriptions(status, next_ship_date);

-- -------------------------------------------------------------
-- 3.8 訂購單（接單 → 烘焙 → 出貨）
--   order_no：自動產生 O{YYYYMMDD}-{NN}；不扣庫存、不立應收
--   出貨 = 轉成銷貨單，sale_items.order_item_id 指回訂購明細；已出貨量 = Σ sale_items.qty
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS orders (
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
);
CREATE INDEX IF NOT EXISTS idx_orders_date     ON orders(order_date);
CREATE INDEX IF NOT EXISTS idx_orders_status   ON orders(status, need_date);
CREATE INDEX IF NOT EXISTS idx_orders_customer ON orders(customer_id);
CREATE INDEX IF NOT EXISTS idx_orders_sub      ON orders(subscription_id);
CREATE TABLE IF NOT EXISTS order_items (
  item_id    INTEGER PRIMARY KEY AUTOINCREMENT,
  order_id   INTEGER NOT NULL REFERENCES orders(order_id) ON DELETE CASCADE,
  line_no    INTEGER NOT NULL DEFAULT 1,
  product_id INTEGER NOT NULL REFERENCES products(product_id),
  grind_size TEXT CHECK (grind_size IS NULL OR grind_size IN ('原豆','手沖','義式','法壓','冷萃')),
  qty        INTEGER NOT NULL CHECK (qty > 0),
  unit_price REAL    NOT NULL CHECK (unit_price >= 0),
  amount     REAL    NOT NULL,
  note       TEXT
);
CREATE INDEX IF NOT EXISTS idx_order_items_order ON order_items(order_id);
CREATE INDEX IF NOT EXISTS idx_sale_items_order_item ON sale_items(order_item_id);
CREATE INDEX IF NOT EXISTS idx_sale_items_order_item ON sale_items(order_item_id);

-- -------------------------------------------------------------
-- 3.5 退貨／折讓
--   return_no：自動產生 RT{YYYYMMDD}-{NN}
--   銷貨退回／銷貨折讓 → sale_id；進貨退出 → purchase_id
--   單據淨額 = 原單合計 − 退貨／折讓合計（收付款狀態依淨額計算）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS returns (
  return_id    INTEGER PRIMARY KEY AUTOINCREMENT,
  return_no    TEXT    NOT NULL UNIQUE,
  return_date  TEXT    NOT NULL,
  return_type  TEXT    NOT NULL CHECK (return_type IN ('銷貨退回','銷貨折讓','進貨退出')),
  sale_id      INTEGER REFERENCES sales(sale_id),
  purchase_id  INTEGER REFERENCES purchases(purchase_id),
  restock      INTEGER NOT NULL DEFAULT 1 CHECK (restock IN (0,1)),   -- 銷貨退回是否回補熟豆庫存
  total_amount REAL    NOT NULL CHECK (total_amount > 0),
  cost_amount  REAL    NOT NULL DEFAULT 0,             -- 回補／退出的庫存成本
  reason       TEXT,
  note         TEXT,
  created_by   TEXT,
  created_at   TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at   TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_returns_date     ON returns(return_date);
CREATE INDEX IF NOT EXISTS idx_returns_sale     ON returns(sale_id);
CREATE INDEX IF NOT EXISTS idx_returns_purchase ON returns(purchase_id);

CREATE TABLE IF NOT EXISTS return_items (
  item_id          INTEGER PRIMARY KEY AUTOINCREMENT,
  return_id        INTEGER NOT NULL REFERENCES returns(return_id) ON DELETE CASCADE,
  line_no          INTEGER NOT NULL DEFAULT 1,
  sale_item_id     INTEGER REFERENCES sale_items(item_id),         -- 銷貨退回
  purchase_item_id INTEGER REFERENCES purchase_items(item_id),     -- 進貨退出
  qty              REAL    NOT NULL CHECK (qty > 0),
  unit_price       REAL    NOT NULL CHECK (unit_price >= 0),
  amount           REAL    NOT NULL,
  restock_kg       REAL    NOT NULL DEFAULT 0,          -- 銷貨退回回補的熟豆 kg
  cost_amount      REAL    NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_return_items_return ON return_items(return_id);

-- -------------------------------------------------------------
-- 3.7 發票（手動登錄，實際開立在原本的發票平台）
--   amount 含稅；sales_amount = 未稅、tax_amount = 稅額（5%）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS invoices (
  invoice_id    INTEGER PRIMARY KEY AUTOINCREMENT,
  sale_id       INTEGER NOT NULL REFERENCES sales(sale_id),
  invoice_no    TEXT    NOT NULL UNIQUE,
  invoice_date  TEXT    NOT NULL,
  invoice_type  TEXT    NOT NULL DEFAULT '電子發票' CHECK (invoice_type IN ('二聯','三聯','電子發票')),
  buyer_tax_id  TEXT,
  buyer_name    TEXT,
  carrier       TEXT,
  amount        REAL    NOT NULL CHECK (amount >= 0),
  sales_amount  REAL    NOT NULL,
  tax_amount    REAL    NOT NULL,
  status        TEXT    NOT NULL DEFAULT '開立' CHECK (status IN ('開立','作廢','折讓')),
  void_date     TEXT,
  void_reason   TEXT,
  note          TEXT,
  created_by    TEXT,
  created_at    TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at    TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_invoices_date ON invoices(invoice_date);
CREATE INDEX IF NOT EXISTS idx_invoices_sale ON invoices(sale_id);

-- -------------------------------------------------------------
-- 4.6 盤點／庫存調整
--   count_no：自動產生 C{YYYYMMDD}-{NN}
--   盤點：輸入實際數量 → 差異產生盤盈／盤虧異動
--   調整：試喝／樣品／報廢 → 出庫異動
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS stock_counts (
  count_id    INTEGER PRIMARY KEY AUTOINCREMENT,
  count_no    TEXT    NOT NULL UNIQUE,
  count_date  TEXT    NOT NULL,
  count_type  TEXT    NOT NULL CHECK (count_type IN ('盤點','調整')),
  item_type   TEXT    NOT NULL CHECK (item_type IN ('生豆','熟豆','包材')),
  note        TEXT,
  created_by  TEXT,
  created_at  TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at  TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_counts_date ON stock_counts(count_date);

CREATE TABLE IF NOT EXISTS stock_count_items (
  item_id     INTEGER PRIMARY KEY AUTOINCREMENT,
  count_id    INTEGER NOT NULL REFERENCES stock_counts(count_id) ON DELETE CASCADE,
  item_ref_id INTEGER NOT NULL,                       -- 生豆批號／熟豆批次／包材
  system_qty  REAL,                                   -- 盤點：帳面數量
  actual_qty  REAL,                                   -- 盤點：實際數量
  diff_qty    REAL    NOT NULL,                       -- 盤點：實際 − 帳面；調整：−出庫數量
  reason      TEXT    NOT NULL CHECK (reason IN ('盤盈','盤虧','試喝','樣品','報廢')),
  unit_cost   REAL    NOT NULL DEFAULT 0,
  amount      REAL    NOT NULL DEFAULT 0,
  note        TEXT
);
CREATE INDEX IF NOT EXISTS idx_count_items_count ON stock_count_items(count_id);

-- =============================================================
-- Phase 5
-- =============================================================

-- -------------------------------------------------------------
-- 6.1 使用者與角色
--   登入仍由 Cloudflare Access 負責；這裡決定登入後能看／能改哪些功能
--   users 為空時，第一個登入的人自動成為管理者
-- -------------------------------------------------------------
-- 商店資料（列印銷貨單抬頭；key / value）
--   key：shop_name、tax_id、phone、address、contact、bank_info、sales_note
--   API 第一次讀取時若資料表不存在會自動建立，既有資料庫不必另外升級
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS shop_settings (
  key        TEXT PRIMARY KEY,
  value      TEXT,
  updated_at TEXT NOT NULL DEFAULT (datetime('now','+8 hours'))
);

-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS users (
  user_id       INTEGER PRIMARY KEY AUTOINCREMENT,
  email         TEXT    NOT NULL UNIQUE COLLATE NOCASE,
  name          TEXT,
  role          TEXT    NOT NULL DEFAULT '門市' CHECK (role IN ('管理者','烘豆師','門市','會計')),
  is_active     INTEGER NOT NULL DEFAULT 1 CHECK (is_active IN (0,1)),
  last_login_at TEXT,
  note          TEXT,
  created_at    TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  updated_at    TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);

-- -------------------------------------------------------------
-- 6.2 操作日誌（所有新增／修改／刪除自動記錄）
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS audit_logs (
  log_id      INTEGER PRIMARY KEY AUTOINCREMENT,
  user_email  TEXT,
  action      TEXT    NOT NULL,                       -- 新增／修改／刪除／其他
  resource    TEXT    NOT NULL,                       -- API 資源，如 sales、purchases
  record_id   TEXT,
  method      TEXT    NOT NULL,
  path        TEXT    NOT NULL,
  summary     TEXT,                                   -- 單號／名稱等
  before_json TEXT,
  after_json  TEXT,
  created_at  TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);
CREATE INDEX IF NOT EXISTS idx_audit_date ON audit_logs(created_at);
CREATE INDEX IF NOT EXISTS idx_audit_res  ON audit_logs(resource, record_id);

-- -------------------------------------------------------------
-- 5.4 銀行對帳
--   bank_import_profiles：每個帳戶的 CSV 欄位對應設定（JSON）
--   bank_statement_lines：匯入的對帳單明細；配對到 bank_transactions 後兩邊都標記已對帳
-- -------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bank_import_profiles (
  account_id INTEGER PRIMARY KEY REFERENCES bank_accounts(account_id),
  mapping    TEXT    NOT NULL,
  updated_at TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);

-- 對帳起點（每個帳戶一筆）：對帳單（存摺）在 open_date 當天結束時的餘額；之後的對帳單明細從這裡逐日核對餘額是否連續
CREATE TABLE IF NOT EXISTS bank_statement_openings (
  account_id    INTEGER PRIMARY KEY REFERENCES bank_accounts(account_id),
  open_date     TEXT    NOT NULL,
  open_balance  REAL    NOT NULL,
  note          TEXT,
  updated_by    TEXT,
  updated_at    TEXT    NOT NULL DEFAULT (datetime('now','+8 hours'))
);

CREATE TABLE IF NOT EXISTS bank_statement_lines (
  line_id        INTEGER PRIMARY KEY AUTOINCREMENT,
  account_id     INTEGER NOT NULL REFERENCES bank_accounts(account_id),
  txn_date       TEXT    NOT NULL,
  direction      TEXT    NOT NULL CHECK (direction IN ('入帳','出帳')),
  amount         REAL    NOT NULL CHECK (amount > 0),
  description    TEXT,
  ref_no         TEXT,
  balance        REAL,                                -- 對帳單上的餘額（若有）
  dedupe_key     TEXT    NOT NULL,                    -- 防止重複匯入
  import_batch   TEXT,
  status         TEXT    NOT NULL DEFAULT '未對帳' CHECK (status IN ('未對帳','已對帳','忽略')),
  matched_txn_id INTEGER REFERENCES bank_transactions(txn_id),
  created_by     TEXT,
  created_at     TEXT    NOT NULL DEFAULT (datetime('now','+8 hours')),
  UNIQUE (account_id, dedupe_key)
);
CREATE INDEX IF NOT EXISTS idx_stmt_account ON bank_statement_lines(account_id, txn_date);
CREATE INDEX IF NOT EXISTS idx_stmt_txn     ON bank_statement_lines(matched_txn_id);

-- =============================================================
-- VIEWS
-- =============================================================

-- 熟豆批次現有庫存（全期間）
DROP VIEW IF EXISTS v_roasted_lot_stock;
CREATE VIEW v_roasted_lot_stock AS
SELECT
  rl.roasted_lot_id, rl.batch_id, rb.batch_no, rl.roasted_bean_id, n.name AS roasted_bean_name,
  rl.roast_date, rl.best_before, rl.initial_kg, rl.unit_cost,
  ROUND(COALESCE(SUM(m.qty), 0), 3)    AS current_kg,
  ROUND(COALESCE(SUM(m.amount), 0), 2) AS current_amount,
  -- 除了烘焙產出之外是否已有其他異動（有 → 烘焙批次鎖定不可改）
  SUM(CASE WHEN m.movement_type <> '烘焙產出' THEN 1 ELSE 0 END) AS other_movement_count
FROM roasted_lots rl
JOIN roast_batches rb ON rb.batch_id = rl.batch_id
JOIN roasted_beans n ON n.roasted_bean_id = rl.roasted_bean_id
LEFT JOIN inventory_movements m
       ON m.item_type = '熟豆' AND m.item_ref_id = rl.roasted_lot_id
GROUP BY rl.roasted_lot_id;

-- 生豆批號現有庫存（全期間）
DROP VIEW IF EXISTS v_green_bean_lot_stock;
CREATE VIEW v_green_bean_lot_stock AS
SELECT
  l.lot_id, l.lot_no, l.bean_id, b.name AS bean_name,
  l.received_date, l.initial_kg, l.unit_cost, l.storage_location,
  ROUND(COALESCE(SUM(m.qty), 0), 3)    AS current_kg,
  ROUND(COALESCE(SUM(m.amount), 0), 2) AS current_amount,
  CASE WHEN COALESCE(SUM(m.qty), 0) > 0.0005 THEN '使用中' ELSE '已用完' END AS status,
  -- 除了進貨入庫／期初之外是否已有其他異動（有 → 進貨單、期初批號鎖定不可改）
  SUM(CASE WHEN m.movement_type NOT IN ('進貨入庫','期初') THEN 1 ELSE 0 END) AS other_movement_count
FROM green_bean_lots l
JOIN green_beans b ON b.bean_id = l.bean_id
LEFT JOIN inventory_movements m
       ON m.item_type = '生豆' AND m.item_ref_id = l.lot_id
GROUP BY l.lot_id;

-- 包材現有庫存
DROP VIEW IF EXISTS v_packaging_stock;
CREATE VIEW v_packaging_stock AS
SELECT
  p.packaging_id, p.name, p.unit, p.safety_stock,
  ROUND(COALESCE(SUM(m.qty), 0), 3)    AS current_qty,
  ROUND(COALESCE(SUM(m.amount), 0), 2) AS current_amount
FROM packaging_items p
LEFT JOIN inventory_movements m
       ON m.item_type = '包材' AND m.item_ref_id = p.packaging_id
GROUP BY p.packaging_id;
