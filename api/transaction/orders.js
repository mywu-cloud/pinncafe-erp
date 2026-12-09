// 訂購單（接單 → 烘焙 → 出貨）
//   1. 訂購單只記錄「客戶要什麼」：不扣任何庫存、不立應收、不能收款（不掛預收）
//   2. 出貨 = 轉成銷貨單：銷貨明細帶 order_item_id 指回訂購明細，存檔時才扣熟豆／包材、立應收
//      可部分出貨；已出貨量 = Σ sale_items.qty（order_item_id = 這筆明細），刪除銷貨單 = 出貨量自動退回
//   3. 狀態（存檔欄位）：進行中／結案（不再出貨，剩下的量不算烘焙需求）／取消（沒有出貨過才能取消）
//      進度（計算）：未出貨／部分出貨／已出貨
//   4. 修改：已出貨的明細不能換產品、不能刪除、數量不能低於已出貨量；未出貨的明細可任意改
//   5. 刪除：沒有任何出貨才可刪除
//   6. 烘焙需求（GET /api/orders/demand）：進行中訂單的未出貨量，依熟豆品項加總 kg，扣掉現有熟豆庫存 = 待烘量；
//      用該熟豆品項最近 10 批的失重率反推要投多少生豆，並依最近一批的投入比例列出各生豆需要量與庫存

import { HttpError, json, readJson, toInt, isDate, dateRange, nowTW, round, todayTW } from '../lib/http.js';
import { makeNo, seqOf, lastSeq, seqStatement } from '../lib/docno.js';
import { GRIND_SIZES } from '../master/resources.js';
import { CHANNELS, PAY_METHODS } from './sales.js';

export const ORDER_STATUS = ['進行中', '結案', '取消'];
const EPS = 0.0005;
const DEFAULT_LOSS = 0.15; // 沒有任何烘焙紀錄時的預設失重率

const SHIPPED = (alias) => `COALESCE((SELECT SUM(si.qty) FROM sale_items si WHERE si.order_item_id = ${alias}.item_id), 0)`;

/** 驗證輸入並算出金額 */
async function prepare(db, body, { cur = null } = {}) {
  const order_date = body.order_date;
  if (!isDate(order_date)) throw new HttpError(400, '訂購日期格式錯誤（YYYY-MM-DD）');
  const need_date = body.need_date || null;
  if (need_date && !isDate(need_date)) throw new HttpError(400, '需求日期格式錯誤（YYYY-MM-DD）');

  let customer_id = null;
  if (body.customer_id !== undefined && body.customer_id !== null && body.customer_id !== '') {
    customer_id = toInt(body.customer_id, '客戶');
    if (!(await db.prepare('SELECT 1 FROM customers WHERE customer_id = ?').bind(customer_id).first())) throw new HttpError(400, '客戶不存在');
  }
  const channel = body.channel || 'LINE';
  if (!CHANNELS.includes(channel)) throw new HttpError(400, `通路必須是：${CHANNELS.join('／')}`);
  const payment_method = body.payment_method || '轉帳';
  if (!PAY_METHODS.includes(payment_method)) throw new HttpError(400, `付款方式必須是：${PAY_METHODS.join('／')}`);
  const num = (v, name) => {
    const n = v === undefined || v === null || v === '' ? 0 : Number(v);
    if (!Number.isFinite(n) || n < 0) throw new HttpError(400, `${name}必須是 0 以上的數字`);
    return round(n);
  };
  const discount = num(body.discount, '折扣');
  const shipping_fee = num(body.shipping_fee, '運費');
  if (!Array.isArray(body.items) || body.items.length === 0) throw new HttpError(400, '訂購單至少要有一筆明細');

  const curItems = new Map((cur?.items || []).map((it) => [it.item_id, it]));
  const items = [];
  for (const [i, raw] of body.items.entries()) {
    const line = i + 1;
    const product_id = toInt(raw.product_id, `第 ${line} 筆產品`);
    const prod = await db.prepare('SELECT name FROM products WHERE product_id = ?').bind(product_id).first();
    if (!prod) throw new HttpError(400, `第 ${line} 筆：產品不存在`);
    const qty = Number(raw.qty);
    const unit_price = Number(raw.unit_price);
    if (!Number.isInteger(qty) || qty <= 0) throw new HttpError(400, `第 ${line} 筆：數量必須是大於 0 的整數`);
    if (!Number.isFinite(unit_price) || unit_price < 0) throw new HttpError(400, `第 ${line} 筆：單價不可為負數`);
    const grind_size = (raw.grind_size || '').trim() || null;
    if (grind_size && !GRIND_SIZES.includes(grind_size)) throw new HttpError(400, `第 ${line} 筆：研磨度必須是：${GRIND_SIZES.join('／')}`);
    let item_id = null;
    if (raw.item_id) {
      item_id = Number(raw.item_id);
      const old = curItems.get(item_id);
      if (!old) throw new HttpError(400, `第 ${line} 筆：明細不屬於這張訂購單`);
      if (old.shipped_qty > 0) {
        if (old.product_id !== product_id) throw new HttpError(400, `第 ${line} 筆「${old.product_name}」已出貨 ${old.shipped_qty}，不能更換產品`);
        if (qty < old.shipped_qty) throw new HttpError(400, `第 ${line} 筆「${old.product_name}」已出貨 ${old.shipped_qty}，數量不能少於已出貨量`);
      }
      curItems.delete(item_id);
    }
    items.push({ item_id, line_no: line, product_id, grind_size, qty, unit_price, amount: round(qty * unit_price), note: (raw.note || '').trim() || null });
  }
  for (const old of curItems.values()) { // 被刪掉的明細
    if (old.shipped_qty > 0) throw new HttpError(400, `「${old.product_name}」已出貨 ${old.shipped_qty}，這筆明細不能刪除`);
  }
  const subtotal = round(items.reduce((s, it) => s + it.amount, 0));
  if (discount > subtotal) throw new HttpError(400, '折扣不可大於明細小計');

  // ---- 單號 ----
  const ymd = order_date.replaceAll('-', '');
  let order_no = (body.order_no || '').trim() || cur?.order_no || null;
  let oLast = await lastSeq(db, 'O', ymd);
  if (!order_no) order_no = makeNo('O', ymd, ++oLast);
  else {
    const dup = await db.prepare('SELECT order_id FROM orders WHERE order_no = ?').bind(order_no).first();
    if (dup && dup.order_id !== cur?.order_id) throw new HttpError(409, `訂購單號 ${order_no} 已存在`);
    oLast = Math.max(oLast, seqOf(order_no, 'O', ymd));
  }

  return {
    header: {
      order_no, order_date, need_date, customer_id, channel, payment_method, subtotal, discount, shipping_fee,
      total_amount: round(subtotal - discount + shipping_fee),
      note: (body.note || '').trim() || null,
      subscription_id: body.subscription_id ? Number(body.subscription_id) : cur?.subscription_id ?? null,
    },
    items, removed: [...curItems.keys()], ymd, oLast,
  };
}

function insertItem(db, orderRef, it) {
  return db.prepare(
    `INSERT INTO order_items (order_id, line_no, product_id, grind_size, qty, unit_price, amount, note)
     VALUES (${orderRef}, ?, ?, ?, ?, ?, ?, ?)`,
  );
}

/** 新增訂購單（訂閱產生也用這個）。extra：一起放進同一個 batch 的語句 */
export async function createOrder(db, body, user, extra = []) {
  const p = await prepare(db, body);
  const h = p.header;
  const OID = '(SELECT order_id FROM orders WHERE order_no = ?)';
  await db.batch([
    db.prepare(
      `INSERT INTO orders (order_no, order_date, need_date, customer_id, channel, payment_method, subtotal, discount, shipping_fee, total_amount, subscription_id, note, created_by)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    ).bind(h.order_no, h.order_date, h.need_date, h.customer_id, h.channel, h.payment_method, h.subtotal, h.discount, h.shipping_fee, h.total_amount, h.subscription_id, h.note, user),
    ...p.items.map((it) => insertItem(db, OID, it).bind(h.order_no, it.line_no, it.product_id, it.grind_size, it.qty, it.unit_price, it.amount, it.note)),
    ...(p.oLast > 0 ? [seqStatement(db, 'O', p.ymd, p.oLast)] : []),
    ...extra,
  ]);
  const row = await db.prepare('SELECT order_id FROM orders WHERE order_no = ?').bind(h.order_no).first();
  return getOrder(db, row.order_id);
}

const progressOf = (ordered, shipped) => (shipped <= 0 ? '未出貨' : shipped >= ordered ? '已出貨' : '部分出貨');

export async function getOrder(db, id) {
  const header = await db.prepare(
    `SELECT o.*, c.name AS customer_name, c.price_level FROM orders o LEFT JOIN customers c ON c.customer_id = o.customer_id WHERE o.order_id = ?`,
  ).bind(id).first();
  if (!header) throw new HttpError(404, '找不到訂購單');
  const { results: items } = await db.prepare(
    `SELECT oi.*, p.name AS product_name, p.net_weight_g, p.roasted_bean_id, n.name AS roasted_bean_name, ${SHIPPED('oi')} AS shipped_qty
     FROM order_items oi JOIN products p ON p.product_id = oi.product_id
     LEFT JOIN roasted_beans n ON n.roasted_bean_id = p.roasted_bean_id
     WHERE oi.order_id = ? ORDER BY oi.line_no`,
  ).bind(id).all();
  let ordered = 0, shipped = 0;
  for (const it of items) {
    it.remaining_qty = Math.max(0, it.qty - it.shipped_qty);
    it.remaining_kg = it.roasted_bean_id && it.net_weight_g ? round((it.remaining_qty * it.net_weight_g) / 1000, 3) : 0;
    ordered += it.qty; shipped += Math.min(it.qty, it.shipped_qty);
  }
  const { results: sales } = await db.prepare(
    `SELECT s.sale_id, s.sale_no, s.sale_date, s.total_amount, s.payment_status, SUM(si.qty) AS qty
     FROM sales s JOIN sale_items si ON si.sale_id = s.sale_id
     JOIN order_items oi ON oi.item_id = si.order_item_id
     WHERE oi.order_id = ? GROUP BY s.sale_id ORDER BY s.sale_date, s.sale_id`,
  ).bind(id).all();
  Object.assign(header, {
    items, sales, ordered_qty: ordered, shipped_qty: shipped,
    progress: progressOf(ordered, shipped),
    remaining_kg: round(items.reduce((s, it) => s + it.remaining_kg, 0), 3),
  });
  return header;
}

/** 進行中訂單的未出貨明細（烘焙需求、清單共用）。to：只算需求日 ≤ to（未填需求日的一律算） */
async function openLines(db, to = null) {
  const { results } = await db.prepare(
    `SELECT oi.item_id, oi.order_id, o.order_no, o.order_date, o.need_date, o.customer_id, c.name AS customer_name,
            oi.product_id, p.name AS product_name, p.net_weight_g, p.roasted_bean_id, n.name AS roasted_bean_name,
            oi.grind_size, oi.qty, ${SHIPPED('oi')} AS shipped_qty
     FROM order_items oi
     JOIN orders o ON o.order_id = oi.order_id
     JOIN products p ON p.product_id = oi.product_id
     LEFT JOIN roasted_beans n ON n.roasted_bean_id = p.roasted_bean_id
     LEFT JOIN customers c ON c.customer_id = o.customer_id
     WHERE o.status = '進行中' ${to ? 'AND (o.need_date IS NULL OR o.need_date <= ?)' : ''}
     ORDER BY COALESCE(o.need_date, o.order_date), o.order_id, oi.line_no`,
  ).bind(...(to ? [to] : [])).all();
  return results
    .map((r) => ({ ...r, remaining_qty: r.qty - r.shipped_qty }))
    .filter((r) => r.remaining_qty > 0)
    .map((r) => ({ ...r, remaining_kg: r.roasted_bean_id && r.net_weight_g ? round((r.remaining_qty * r.net_weight_g) / 1000, 3) : 0 }));
}

async function demand(db, url) {
  const to = url.searchParams.get('to') || null;
  if (to && !isDate(to)) throw new HttpError(400, '日期格式錯誤');
  const lines = await openLines(db, to);

  const byBean = new Map();
  const others = []; // 不扣熟豆的產品（器具、禮盒等），或產品沒設定每包淨重
  for (const l of lines) {
    if (!l.roasted_bean_id || !l.net_weight_g) { others.push(l); continue; }
    const b = byBean.get(l.roasted_bean_id) || { roasted_bean_id: l.roasted_bean_id, roasted_bean_name: l.roasted_bean_name, order_kg: 0, lines: [], orders: new Set() };
    b.order_kg = round(b.order_kg + l.remaining_kg, 3);
    b.lines.push(l);
    b.orders.add(l.order_id);
    byBean.set(l.roasted_bean_id, b);
  }

  // 全體平均失重率（某熟豆品項沒有紀錄時用）
  const all = await db.prepare('SELECT SUM(input_total_kg) AS i, SUM(output_kg) AS o FROM roast_batches').first();
  const allLoss = all?.i > 0 ? (all.i - all.o) / all.i : DEFAULT_LOSS;

  const data = [];
  for (const b of byBean.values()) {
    const st = await db.prepare(
      `SELECT COALESCE(SUM(m.qty), 0) AS kg FROM inventory_movements m
       JOIN roasted_lots rl ON rl.roasted_lot_id = m.item_ref_id
       WHERE m.item_type = '熟豆' AND rl.roasted_bean_id = ?`,
    ).bind(b.roasted_bean_id).first();
    const stock_kg = round(st.kg, 3);
    const net_kg = round(Math.max(0, b.order_kg - Math.max(0, stock_kg)), 3);

    const { results: recent } = await db.prepare(
      'SELECT batch_id, roast_date, input_total_kg, output_kg FROM roast_batches WHERE roasted_bean_id = ? ORDER BY roast_date DESC, batch_id DESC LIMIT 10',
    ).bind(b.roasted_bean_id).all();
    const inSum = recent.reduce((s, r) => s + r.input_total_kg, 0);
    const outSum = recent.reduce((s, r) => s + r.output_kg, 0);
    const loss_rate = inSum > 0 ? round((inSum - outSum) / inSum, 4) : round(allLoss, 4);
    const green_kg = net_kg > 0 ? round(net_kg / (1 - loss_rate), 2) : 0;

    // 最近一批的投入比例 → 各生豆需要量與現有庫存
    let recipe = [];
    if (recent.length) {
      const { results: inputs } = await db.prepare(
        `SELECT l.bean_id, g.name AS bean_name, SUM(i.input_kg) AS kg
         FROM roast_batch_inputs i JOIN green_bean_lots l ON l.lot_id = i.lot_id JOIN green_beans g ON g.bean_id = l.bean_id
         WHERE i.batch_id = ? GROUP BY l.bean_id ORDER BY kg DESC`,
      ).bind(recent[0].batch_id).all();
      const tot = inputs.reduce((s, r) => s + r.kg, 0);
      for (const r of inputs) {
        const gs = await db.prepare(
          `SELECT COALESCE(SUM(m.qty), 0) AS kg FROM inventory_movements m JOIN green_bean_lots l ON l.lot_id = m.item_ref_id
           WHERE m.item_type = '生豆' AND l.bean_id = ?`,
        ).bind(r.bean_id).first();
        const share = tot > 0 ? r.kg / tot : 0;
        const need = round(green_kg * share, 2);
        const stock = round(gs.kg, 3);
        recipe.push({ bean_id: r.bean_id, bean_name: r.bean_name, share: round(share, 4), need_kg: need, stock_kg: stock, short_kg: round(Math.max(0, need - stock), 2) });
      }
    }
    data.push({
      roasted_bean_id: b.roasted_bean_id, roasted_bean_name: b.roasted_bean_name,
      order_count: b.orders.size, order_kg: b.order_kg, stock_kg, net_kg, loss_rate,
      loss_basis: recent.length ? `最近 ${recent.length} 批` : (all?.i > 0 ? '全部批次平均' : '預設 15%'),
      green_kg, recipe, last_roast_date: recent[0]?.roast_date || null,
      green_short: recipe.some((r) => r.short_kg > 0),
      earliest_need: b.lines.map((l) => l.need_date).filter(Boolean).sort()[0] || null,
      lines: b.lines,
    });
  }
  data.sort((a, b) => (b.net_kg > 0) - (a.net_kg > 0) || (a.earliest_need || '9999').localeCompare(b.earliest_need || '9999') || b.net_kg - a.net_kg);
  return json({
    to, data, others,
    summary: {
      order_count: new Set(lines.map((l) => l.order_id)).size,
      order_kg: round(data.reduce((s, r) => s + r.order_kg, 0), 3),
      net_kg: round(data.reduce((s, r) => s + r.net_kg, 0), 3),
      green_kg: round(data.reduce((s, r) => s + r.green_kg, 0), 2),
      to_roast: data.filter((r) => r.net_kg > 0).length,
    },
  });
}

export async function handleOrders(id, request, env, user) {
  const db = env.DB;
  const url = new URL(request.url);
  const method = request.method;
  const sp = url.searchParams;

  if (id === 'next-no' && method === 'GET') {
    const date = sp.get('date');
    if (!isDate(date)) throw new HttpError(400, '日期格式錯誤');
    const ymd = date.replaceAll('-', '');
    return json({ data: { order_no: makeNo('O', ymd, (await lastSeq(db, 'O', ymd)) + 1) } });
  }
  if (id === 'demand' && method === 'GET') return demand(db, url);

  // ---- 查詢：view = open（未完成：進行中且還有未出貨，不看日期）／all ----
  if (!id && method === 'GET') {
    const view = sp.get('view') || 'open';
    const where = [];
    const binds = [];
    if (view !== 'open') {
      const { from, to } = dateRange(url);
      if (from) { where.push('o.order_date >= ?'); binds.push(from); }
      if (to) { where.push('o.order_date <= ?'); binds.push(to); }
      if (sp.get('status')) { where.push('o.status = ?'); binds.push(sp.get('status')); }
    } else where.push("o.status = '進行中'");
    const cid = sp.get('customer_id');
    if (cid === 'none') where.push('o.customer_id IS NULL');
    else if (cid) { where.push('o.customer_id = ?'); binds.push(toInt(cid, '客戶')); }
    if (sp.get('product_id')) { where.push('EXISTS (SELECT 1 FROM order_items x WHERE x.order_id = o.order_id AND x.product_id = ?)'); binds.push(toInt(sp.get('product_id'), '產品')); }
    const { results } = await db.prepare(
      `SELECT o.*, c.name AS customer_name,
              (SELECT SUM(oi.qty) FROM order_items oi WHERE oi.order_id = o.order_id) AS ordered_qty,
              (SELECT SUM(MIN(oi.qty, ${SHIPPED('oi')})) FROM order_items oi WHERE oi.order_id = o.order_id) AS shipped_qty,
              (SELECT SUM(MAX(0, oi.qty - ${SHIPPED('oi')}) * COALESCE(p.net_weight_g, 0) * (p.roasted_bean_id IS NOT NULL)) / 1000.0
                 FROM order_items oi JOIN products p ON p.product_id = oi.product_id WHERE oi.order_id = o.order_id) AS remaining_kg,
              (SELECT GROUP_CONCAT(p.name || '×' || oi.qty, '、') FROM order_items oi JOIN products p ON p.product_id = oi.product_id WHERE oi.order_id = o.order_id) AS items_text
       FROM orders o LEFT JOIN customers c ON c.customer_id = o.customer_id
       ${where.length ? 'WHERE ' + where.join(' AND ') : ''}
       ORDER BY ${view === 'open' ? 'COALESCE(o.need_date, o.order_date), o.order_id' : 'o.order_date DESC, o.order_id DESC'}
       LIMIT 2000`,
    ).bind(...binds).all();
    let data = results.map((r) => ({ ...r, remaining_kg: round(r.remaining_kg || 0, 3), progress: progressOf(r.ordered_qty, r.shipped_qty) }));
    if (view === 'open') data = data.filter((r) => r.progress !== '已出貨');
    else if (sp.get('progress')) data = data.filter((r) => r.progress === sp.get('progress'));
    const today = todayTW();
    for (const r of data) r.overdue = r.status === '進行中' && r.progress !== '已出貨' && !!r.need_date && r.need_date < today;
    return json({
      data,
      summary: {
        count: data.length,
        total_amount: round(data.reduce((s, r) => s + r.total_amount, 0)),
        remaining_kg: round(data.reduce((s, r) => s + (r.status === '進行中' ? r.remaining_kg : 0), 0), 3),
        overdue: data.filter((r) => r.overdue).length,
      },
    });
  }

  if (!id && method === 'POST') return json({ data: await createOrder(db, await readJson(request), user) }, 201);

  if (!id) throw new HttpError(405, '不支援的操作');
  const oid = toInt(id, '訂購單');
  if (method === 'GET') return json({ data: await getOrder(db, oid) });

  // ---- 改狀態：結案／取消／重新開啟 ----
  if (method === 'PATCH') {
    const cur = await getOrder(db, oid);
    const { status } = await readJson(request);
    if (!ORDER_STATUS.includes(status)) throw new HttpError(400, `狀態必須是：${ORDER_STATUS.join('／')}`);
    if (status === '取消' && cur.shipped_qty > 0) throw new HttpError(409, '這張訂購單已有出貨，不能取消，請改為「結案」');
    await db.prepare('UPDATE orders SET status = ?, updated_at = ? WHERE order_id = ?').bind(status, nowTW(), oid).run();
    return json({ data: await getOrder(db, oid) });
  }

  if (method === 'PUT') {
    const cur = await getOrder(db, oid);
    if (cur.status === '取消') throw new HttpError(409, '已取消的訂購單不能修改，請先重新開啟');
    const p = await prepare(db, await readJson(request), { cur });
    const h = p.header;
    const stmts = [
      db.prepare(
        `UPDATE orders SET order_no = ?, order_date = ?, need_date = ?, customer_id = ?, channel = ?, payment_method = ?, subtotal = ?, discount = ?,
                shipping_fee = ?, total_amount = ?, note = ?, updated_at = ? WHERE order_id = ?`,
      ).bind(h.order_no, h.order_date, h.need_date, h.customer_id, h.channel, h.payment_method, h.subtotal, h.discount, h.shipping_fee, h.total_amount, h.note, nowTW(), oid),
      ...p.removed.map((iid) => db.prepare('DELETE FROM order_items WHERE item_id = ?').bind(iid)),
      // 行號先移開，避免調整順序時暫時重複
      db.prepare('UPDATE order_items SET line_no = line_no + 10000 WHERE order_id = ?').bind(oid),
    ];
    for (const it of p.items) {
      if (it.item_id) {
        stmts.push(db.prepare('UPDATE order_items SET line_no = ?, product_id = ?, grind_size = ?, qty = ?, unit_price = ?, amount = ?, note = ? WHERE item_id = ?')
          .bind(it.line_no, it.product_id, it.grind_size, it.qty, it.unit_price, it.amount, it.note, it.item_id));
      } else {
        stmts.push(insertItem(db, '?', it).bind(oid, it.line_no, it.product_id, it.grind_size, it.qty, it.unit_price, it.amount, it.note));
      }
    }
    if (p.oLast > 0) stmts.push(seqStatement(db, 'O', p.ymd, p.oLast));
    await db.batch(stmts);
    return json({ data: await getOrder(db, oid) });
  }

  if (method === 'DELETE') {
    const cur = await getOrder(db, oid);
    if (cur.sales.length) throw new HttpError(409, `這張訂購單已出貨（${cur.sales.map((s) => s.sale_no).join('、')}），無法刪除，請改為「結案」`);
    await db.batch([
      db.prepare('DELETE FROM order_items WHERE order_id = ?').bind(oid),
      db.prepare('DELETE FROM orders WHERE order_id = ?').bind(oid),
    ]);
    return json({ ok: true });
  }
  throw new HttpError(405, '不支援的操作');
}
