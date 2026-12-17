-- Option A demo: one product, bought 3 times at different prices, sold on Ozon (Shop_1)
-- and Wildberries (Shop_2) under different IDs, a return, then a late purchase
-- document that changes FIFO retroactively after January was closed.
SET timezone = 'Europe/Moscow';

INSERT INTO core.marketplace_account (marketplace_id, name, external_seller_id, credentials_ref)
VALUES (1, 'Shop_1 (Ozon)', '111', 'vault:ozon/111'),
       (2, 'Shop_2 (WB)',   '222', 'vault:wb/222');
INSERT INTO core.warehouse (name, kind) VALUES ('Main', 'own');
INSERT INTO core.supplier (name) VALUES ('Supplier LLC');
INSERT INTO core.product (sku, name) VALUES ('MUG-001', 'Ceramic mug 350 ml');

-- Same product, different identifiers per marketplace
INSERT INTO core.product_listing (marketplace_account_id, product_id, title) VALUES
    (1, 1, 'Mug on Ozon'), (2, 1, 'Mug on WB');
INSERT INTO core.listing_identifier VALUES
    (1, 'ozon_offer_id', 'MUG-001-OZ', 1), (1, 'ozon_sku', '987654321', 1),
    (2, 'wb_nm_id', '123456', 2),         (2, 'barcode', '4600000000017', 2);

-- Two receipts at different prices
INSERT INTO core.inventory_receipt (warehouse_id, received_at) VALUES
    (1, '2026-01-01 10:00'), (1, '2026-01-10 10:00');
INSERT INTO core.inventory_lot (receipt_id, product_id, qty_received, unit_purchase_cost, unit_landed_cost, received_at) VALUES
    (1, 1, 10, 100, 100, '2026-01-01 10:00'),
    (2, 1, 10, 120, 120, '2026-01-10 10:00');

-- Sales on both shops
INSERT INTO core.sale_order (marketplace_account_id, external_order_id, fulfillment_scheme, ordered_at, status) VALUES
    (1, '0001-OZ', 'FBO', '2026-01-04', 'delivered'),
    (2, 'srid-WB-1', 'FBO', '2026-01-11', 'delivered'),
    (1, '0002-OZ', 'FBS', '2026-01-19', 'delivered');
INSERT INTO core.sale_item (sale_order_id, external_line_id, listing_id, qty, price, sold_at, status) VALUES
    (1, '1', 1, 4,  400, '2026-01-05', 'delivered'),
    (2, '1', 2, 8,  390, '2026-01-12', 'delivered'),
    (3, '1', 1, 10, 410, '2026-01-20', 'delivered');
INSERT INTO core.sale_return (marketplace_account_id, external_return_id, sale_item_id, listing_id, qty, returned_at, disposition)
VALUES (2, 'ret-WB-1', 2, 2, 2, '2026-01-15', 'restock');

-- Stock ledger (what the normalizer writes)
INSERT INTO core.inventory_movement (product_id, warehouse_id, marketplace_account_id, movement_type, qty, occurred_at, lot_id, source_type, source_id) VALUES
    (1, 1, NULL, 'receipt', 10, '2026-01-01 10:00', 1, 'inventory_lot', 1),
    (1, 1, NULL, 'receipt', 10, '2026-01-10 10:00', 2, 'inventory_lot', 2),
    (1, 1, 1, 'sale',   -4, '2026-01-05', NULL, 'sale_item', 1),
    (1, 1, 2, 'sale',   -8, '2026-01-12', NULL, 'sale_item', 2),
    (1, 1, 2, 'return',  2, '2026-01-15', NULL, 'sale_return', 1),
    (1, 1, 1, 'sale',  -10, '2026-01-20', NULL, 'sale_item', 3);

-- Money lines from financial reports (Ozon order 0002-OZ has no report yet)
INSERT INTO core.fin_transaction (source, external_id, marketplace_account_id, category_code, amount, occurred_at, accounting_period, sale_item_id) VALUES
    ('wb_api', 'rrd-1', 2, 'revenue', 3120, '2026-01-12', '2026-01-01', 2),
    ('wb_api', 'rrd-2', 2, 'mp_commission', -624, '2026-01-12', '2026-01-01', 2),
    ('wb_api', 'rrd-3', 2, 'mp_logistics',  -400, '2026-01-12', '2026-01-01', 2),
    ('wb_api', 'rrd-4', 2, 'refund',  -780, '2026-01-15', '2026-01-01', 2),
    ('ozon_api', 'op-1', 1, 'revenue',       1600, '2026-01-06', '2026-01-01', 1),
    ('ozon_api', 'op-2', 1, 'mp_commission', -240, '2026-01-06', '2026-01-01', 1),
    ('ozon_api', 'op-3', 1, 'mp_logistics',  -150, '2026-01-06', '2026-01-01', 1);

SELECT core.fifo_process_dirty() AS products_recalculated;
\echo '--- Allocations after first FIFO run'
SELECT a.movement_id, mv.movement_type, a.lot_id, a.qty, a.unit_cost
  FROM core.cogs_allocation a JOIN core.inventory_movement mv ON mv.id = a.movement_id ORDER BY a.id;

SELECT core.post_cogs('2026-01-01');
INSERT INTO core.period_lock (period, locked_by) VALUES ('2026-01-01', 'accountant');
\echo '--- January P&L as reported (then locked)'
SELECT * FROM mart.pnl_monthly ORDER BY period, marketplace_account_id, pnl_line;

-- February: a forgotten purchase document dated 3 Jan (5 pcs @ 80) is entered,
-- and WB retroactively corrects the January sale from 8 to 7 pcs.
INSERT INTO core.inventory_receipt (warehouse_id, received_at) VALUES (1, '2026-01-03 09:00');
INSERT INTO core.inventory_lot (receipt_id, product_id, qty_received, unit_purchase_cost, unit_landed_cost, received_at)
VALUES (3, 1, 5, 80, 80, '2026-01-03 09:00');
UPDATE core.sale_item SET qty = 7 WHERE id = 2;
UPDATE core.inventory_movement SET qty = -7 WHERE source_type = 'sale_item' AND source_id = 2;

\echo '--- Watermark before recalculation'
SELECT * FROM core.fifo_dirty;
SELECT core.fifo_process_dirty() AS products_recalculated;
\echo '--- Allocations after retroactive changes'
SELECT a.movement_id, mv.movement_type, a.lot_id, a.qty, a.unit_cost
  FROM core.cogs_allocation a JOIN core.inventory_movement mv ON mv.id = a.movement_id ORDER BY a.id;

SELECT core.post_cogs('2026-01-01');
\echo '--- P&L: January unchanged, difference posted to February'
SELECT * FROM mart.pnl_monthly ORDER BY period, marketplace_account_id, pnl_line;
\echo '--- Unit economics per sale line'
SELECT sale_item_id, external_order_id, units, revenue, mp_costs, cogs, gross_profit, cogs_incomplete
  FROM mart.sale_item_economics ORDER BY sale_item_id;
\echo '--- Stock valuation'
SELECT * FROM mart.stock_valuation ORDER BY received_at;
