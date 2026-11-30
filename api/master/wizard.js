// 從生豆批次建立熟豆品項＋產品（主檔精靈）
//   POST /api/item-wizard
//   { items: [{ roasted_name, roast_level?, shelf_life_days?, products: [{ name, net_weight_g, category?, retail_price?, wholesale_price?, sku? }] }] }
//   - 熟豆品項名稱已存在 → 沿用既有的熟豆品項（不重複建立）
//   - 產品名稱已存在 → 略過（回傳 skipped_products）
//   - 全部在同一個 batch（交易）內完成，任何一筆錯誤就全部不寫入
import { HttpError, json, readJson } from '../lib/http.js';
import { resources } from './resources.js';
import { clean } from './crud.js';

const norm = (s) => String(s ?? '').trim();

export async function handleItemWizard(id, request, env) {
  if (id || request.method !== 'POST') throw new HttpError(405, '不支援的操作');
  const db = env.DB;
  const body = await readJson(request);
  if (!Array.isArray(body.items) || !body.items.length) throw new HttpError(400, '請至少選擇一個生豆品項');
  if (body.items.length > 200) throw new HttpError(400, '一次最多 200 個熟豆品項');

  const rbFields = resources['roasted-beans'].fields;
  const pdFields = resources.products.fields;

  const existingRb = new Map((await db.prepare('SELECT roasted_bean_id, name FROM roasted_beans').all()).results.map((r) => [norm(r.name), r.roasted_bean_id]));
  const existingPd = new Set((await db.prepare('SELECT name FROM products').all()).results.map((r) => norm(r.name)));
  const existingSku = new Set((await db.prepare('SELECT sku FROM products WHERE sku IS NOT NULL').all()).results.map((r) => norm(r.sku)));

  const stmts = [];
  const newRb = new Set();
  const newPd = new Set();
  const result = { created_roasted: [], reused_roasted: [], created_products: [], skipped_products: [] };

  body.items.forEach((it, i) => {
    const line = `第 ${i + 1} 筆`;
    const rbName = norm(it.roasted_name);
    if (!rbName) throw new HttpError(400, `${line}：熟豆品項名稱必填`);
    let rb;
    try { rb = clean(rbFields, { name: rbName, roast_level: it.roast_level, shelf_life_days: it.shelf_life_days }); }
    catch (e) { throw new HttpError(400, `${line}（${rbName}）：${e.message}`); }

    if (existingRb.has(rbName)) {
      if (!result.reused_roasted.includes(rbName)) result.reused_roasted.push(rbName);
    } else if (!newRb.has(rbName)) {
      newRb.add(rbName);
      result.created_roasted.push(rbName);
      const cols = Object.keys(rb);
      stmts.push(db.prepare(`INSERT INTO roasted_beans (${cols.join(', ')}) VALUES (${cols.map(() => '?').join(', ')})`).bind(...cols.map((c) => rb[c])));
    }

    for (const [j, p0] of (Array.isArray(it.products) ? it.products : []).entries()) {
      const pName = norm(p0.name);
      if (!pName) throw new HttpError(400, `${line}（${rbName}）第 ${j + 1} 個產品：產品名稱必填`);
      if (existingPd.has(pName) || newPd.has(pName)) { result.skipped_products.push(pName); continue; }
      let p;
      try {
        p = clean(pdFields, {
          name: pName, sku: p0.sku, category: p0.category || '單品豆', roast_level: p0.roast_level ?? it.roast_level,
          net_weight_g: p0.net_weight_g, retail_price: p0.retail_price, wholesale_price: p0.wholesale_price,
          shelf_life_days: p0.shelf_life_days ?? it.shelf_life_days,
        });
      } catch (e) { throw new HttpError(400, `產品「${pName}」：${e.message}`); }
      if (!(p.net_weight_g > 0)) throw new HttpError(400, `產品「${pName}」：每包淨重（g）必填，銷貨時才能換算要扣多少熟豆`);
      if (p.sku && existingSku.has(p.sku)) throw new HttpError(400, `產品「${pName}」：料號 ${p.sku} 已被其他產品使用`);
      if (p.sku) existingSku.add(p.sku);
      newPd.add(pName);
      result.created_products.push(pName);
      delete p.roasted_bean_id;
      const cols = Object.keys(p);
      stmts.push(db.prepare(
        `INSERT INTO products (${cols.join(', ')}, roasted_bean_id)
         VALUES (${cols.map(() => '?').join(', ')}, (SELECT MAX(roasted_bean_id) FROM roasted_beans WHERE TRIM(name) = ?))`,
      ).bind(...cols.map((c) => p[c]), rbName));
    }
  });

  if (!stmts.length) throw new HttpError(400, '沒有需要建立的資料（熟豆品項與產品名稱都已存在）');
  await db.batch(stmts);
  return json({ data: result }, 201);
}
