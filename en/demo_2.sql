-- Option B demo: the same scenario as demo.sql (Shop_1 = Ozon, Shop_2 = WB), written through the
-- single ledger. Expected: identical FIFO results (January COGS 2,200 → true 1,880, adjustments +220 / +100).
SET timezone = 'Europe/Moscow';

INSERT INTO core.marketplace_account (marketplace_id, name, external_seller_id, credentials_ref)
VALUES (1, 'Shop_1 (Ozon)', '111', 'vault:ozon/111'),
       (2, 'Shop_2 (WB)',   '222', 'vault:wb/222');
INSERT INTO core.warehouse (name, kind) VALUES ('Main', 'own');
INSERT INTO core.supplier (name) VALUES ('Supplier LLC');
INSERT INTO core.product (sku, name) VALUES ('MUG-001', 'Ceramic mug 350 ml');
INSERT INTO core.product_listing (marketplace_account_id, product_id, title) VALUES
    (1, 1, 'Mug on Ozon'), (2, 1, 'Mug on WB');
INSERT INTO core.listing_identifier VALUES
    (1, 'ozon_offer_id', 'MUG-001-OZ', 1), (2, 'wb_nm_id', '123456', 2);

-- Purchases (cost layers): qty +, amount − (money out)
SELECT core.upsert_entry('manual', NULL, 'GRN-1', 'purchase', '2026-01-01 10:00', 10, -1000, 1,
                         p_warehouse_id => 1, p_supplier_id => 1);
SELECT core.upsert_entry('manual', NULL, 'GRN-2', 'purchase', '2026-01-10 10:00', 10, -1200, 1,
                         p_warehouse_id => 1, p_supplier_id => 1);

-- Sales: quantity rows from the operational feeds
SELECT core.upsert_entry('ozon_api', 1, '0001-OZ:1', 'sale', '2026-01-05', -4, NULL, 1, 1, '0001-OZ', p_warehouse_id => 1);
SELECT core.upsert_entry('wb_api',   2, 'srid-WB-1', 'sale', '2026-01-12', -8, NULL, 1, 2, 'srid-WB-1', p_warehouse_id => 1) AS wb_sale \gset
SELECT core.upsert_entry('ozon_api', 1, '0002-OZ:1', 'sale', '2026-01-20', -10, NULL, 1, 1, '0002-OZ', p_warehouse_id => 1);
SELECT core.upsert_entry('wb_api',   2, 'ret-WB-1', 'return', '2026-01-15', 2, NULL, 1, 2, 'srid-WB-1', :wb_sale, p_warehouse_id => 1);

-- Money rows from financial reports (same order_ref). Ozon order 0002 has no report yet.
SELECT core.upsert_entry('wb_api',   2, 'rrd-1', 'revenue',       '2026-01-12', NULL, 3120, 1, 2, 'srid-WB-1');
SELECT core.upsert_entry('wb_api',   2, 'rrd-2', 'mp_commission', '2026-01-12', NULL, -624, 1, 2, 'srid-WB-1');
SELECT core.upsert_entry('wb_api',   2, 'rrd-3', 'mp_logistics',  '2026-01-12', NULL, -400, 1, 2, 'srid-WB-1');
SELECT core.upsert_entry('wb_api',   2, 'rrd-4', 'refund',        '2026-01-15', NULL, -780, 1, 2, 'srid-WB-1');
SELECT core.upsert_entry('ozon_api', 1, 'op-1',  'revenue',       '2026-01-06', NULL, 1600, 1, 1, '0001-OZ');
SELECT core.upsert_entry('ozon_api', 1, 'op-2',  'mp_commission', '2026-01-06', NULL, -240, 1, 1, '0001-OZ');
SELECT core.upsert_entry('ozon_api', 1, 'op-3',  'mp_logistics',  '2026-01-06', NULL, -150, 1, 1, '0001-OZ');

SELECT core.fifo_process_dirty() AS products_recalculated;
\echo '--- Allocations after first FIFO run'
SELECT a.entry_id, e.entry_type, a.lot_entry_id, a.qty, a.unit_cost
  FROM core.fifo_allocation a JOIN core.ledger_entry e ON e.id = a.entry_id ORDER BY a.id;

SELECT core.post_cogs('2026-01-01');
INSERT INTO core.period_lock (period, locked_by) VALUES ('2026-01-01', 'accountant');
\echo '--- January P&L as reported (then locked)'
SELECT * FROM mart.pnl_monthly ORDER BY period, marketplace_account_id, pnl_line;

-- February: late purchase dated 3 Jan, and WB corrects its sale from 8 to 7
SELECT core.upsert_entry('manual', NULL, 'GRN-3', 'purchase', '2026-01-03 09:00', 5, -400, 1,
                         p_warehouse_id => 1, p_supplier_id => 1);
SELECT core.upsert_entry('wb_api', 2, 'srid-WB-1', 'sale', '2026-01-12', -7, NULL, 1, 2, 'srid-WB-1', p_warehouse_id => 1);
-- Same record re-sent by the next sync: must be a no-op
SELECT core.upsert_entry('wb_api', 2, 'srid-WB-1', 'sale', '2026-01-12', -7, NULL, 1, 2, 'srid-WB-1', p_warehouse_id => 1);
\echo '--- Corrected WB sale: one row, version 2 (re-send did not create a row or bump version)'
SELECT id, entry_type, qty, source_version FROM core.ledger_entry WHERE source = 'wb_api' AND external_id = 'srid-WB-1';

\echo '--- Watermark before recalculation'
SELECT product_id, dirty_from FROM core.fifo_dirty;
SELECT core.fifo_process_dirty() AS products_recalculated;
\echo '--- Allocations after retroactive changes'
SELECT a.entry_id, e.entry_type, a.lot_entry_id, a.qty, a.unit_cost
  FROM core.fifo_allocation a JOIN core.ledger_entry e ON e.id = a.entry_id ORDER BY a.id;

SELECT core.post_cogs('2026-01-01');
\echo '--- P&L: January unchanged, difference posted to February'
SELECT * FROM mart.pnl_monthly ORDER BY period, marketplace_account_id, pnl_line;
\echo '--- Order economics (0002-OZ: sold, money pending)'
SELECT order_ref, units_sold, units_returned, revenue, mp_costs, cogs, gross_profit, money_pending
  FROM mart.order_economics ORDER BY sold_at;
\echo '--- Stock'
SELECT * FROM mart.stock_on_hand;
SELECT product_id, lot_entry_id, received_at, unit_cost, qty_on_hand, value
  FROM mart.stock_valuation ORDER BY received_at;

REFRESH MATERIALIZED VIEW mart.daily_rollup;
\echo '--- Dashboard rollup, January by shop and P&L line'
SELECT account_key, pnl_line, sum(qty) AS qty, sum(amount) AS amount
  FROM mart.daily_rollup WHERE day < '2026-02-01' GROUP BY 1, 2 ORDER BY 1, 2;

\echo '--- Per-type rules: a sale row carrying money is rejected'
DO $$ BEGIN
    PERFORM core.upsert_entry('wb_api', 2, 'bad-1', 'sale', '2026-01-25', -1, 500, 1, 2, 'x');
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'rejected: %', SQLERRM;
END $$;
