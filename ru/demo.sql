-- Пример для варианта A. Один товар закупили трижды по разным ценам и продавали
-- на Ozon (Shop_1) и Wildberries (Shop_2) под разными идентификаторами. После возврата
-- и закрытия января поступил запоздавший документ о закупке, из-за которого пересчитали FIFO.
SET timezone = 'Europe/Moscow';

INSERT INTO core.marketplace_account (marketplace_id, name, external_seller_id, credentials_ref)
VALUES (1, 'Shop_1 (Ozon)', '111', 'vault:ozon/111'),
       (2, 'Shop_2 (WB)',   '222', 'vault:wb/222');
INSERT INTO core.warehouse (name, kind) VALUES ('Main', 'own');
INSERT INTO core.supplier (name) VALUES ('Supplier LLC');
INSERT INTO core.product (sku, name) VALUES ('MUG-001', 'Ceramic mug 350 ml');

-- Один товар с разными идентификаторами на двух площадках
INSERT INTO core.product_listing (marketplace_account_id, product_id, title) VALUES
    (1, 1, 'Mug on Ozon'), (2, 1, 'Mug on WB');
INSERT INTO core.listing_identifier VALUES
    (1, 'ozon_offer_id', 'MUG-001-OZ', 1), (1, 'ozon_sku', '987654321', 1),
    (2, 'wb_nm_id', '123456', 2),         (2, 'barcode', '4600000000017', 2);

-- Два поступления по разным ценам
INSERT INTO core.inventory_receipt (warehouse_id, received_at) VALUES
    (1, '2026-01-01 10:00'), (1, '2026-01-10 10:00');
INSERT INTO core.inventory_lot (receipt_id, product_id, qty_received, unit_purchase_cost, unit_landed_cost, received_at) VALUES
    (1, 1, 10, 100, 100, '2026-01-01 10:00'),
    (2, 1, 10, 120, 120, '2026-01-10 10:00');

-- Продажи в обоих магазинах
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

-- Движения запасов, которые записывает нормализатор
INSERT INTO core.inventory_movement (product_id, warehouse_id, marketplace_account_id, movement_type, qty, occurred_at, lot_id, source_type, source_id) VALUES
    (1, 1, NULL, 'receipt', 10, '2026-01-01 10:00', 1, 'inventory_lot', 1),
    (1, 1, NULL, 'receipt', 10, '2026-01-10 10:00', 2, 'inventory_lot', 2),
    (1, 1, 1, 'sale',   -4, '2026-01-05', NULL, 'sale_item', 1),
    (1, 1, 2, 'sale',   -8, '2026-01-12', NULL, 'sale_item', 2),
    (1, 1, 2, 'return',  2, '2026-01-15', NULL, 'sale_return', 1),
    (1, 1, 1, 'sale',  -10, '2026-01-20', NULL, 'sale_item', 3);

-- Строки финансовых отчётов. По заказу Ozon 0002-OZ отчёт ещё не поступил.
INSERT INTO core.fin_transaction (source, external_id, marketplace_account_id, category_code, amount, occurred_at, accounting_period, sale_item_id) VALUES
    ('wb_api', 'rrd-1', 2, 'revenue', 3120, '2026-01-12', '2026-01-01', 2),
    ('wb_api', 'rrd-2', 2, 'mp_commission', -624, '2026-01-12', '2026-01-01', 2),
    ('wb_api', 'rrd-3', 2, 'mp_logistics',  -400, '2026-01-12', '2026-01-01', 2),
    ('wb_api', 'rrd-4', 2, 'refund',  -780, '2026-01-15', '2026-01-01', 2),
    ('ozon_api', 'op-1', 1, 'revenue',       1600, '2026-01-06', '2026-01-01', 1),
    ('ozon_api', 'op-2', 1, 'mp_commission', -240, '2026-01-06', '2026-01-01', 1),
    ('ozon_api', 'op-3', 1, 'mp_logistics',  -150, '2026-01-06', '2026-01-01', 1);

SELECT core.fifo_process_dirty() AS products_recalculated;
\echo '--- Распределение по партиям после первого расчёта FIFO'
SELECT a.movement_id, mv.movement_type, a.lot_id, a.qty, a.unit_cost
  FROM core.cogs_allocation a JOIN core.inventory_movement mv ON mv.id = a.movement_id ORDER BY a.id;

SELECT core.post_cogs('2026-01-01');
INSERT INTO core.period_lock (period, locked_by) VALUES ('2026-01-01', 'accountant');
\echo '--- Отчёт о прибылях и убытках на момент закрытия января'
SELECT * FROM mart.pnl_monthly ORDER BY period, marketplace_account_id, pnl_line;

-- В феврале ввели пропущенную накладную от 3 января на 5 шт. по 80 ₽.
-- WB скорректировал объём январской продажи с 8 до 7 шт.
INSERT INTO core.inventory_receipt (warehouse_id, received_at) VALUES (1, '2026-01-03 09:00');
INSERT INTO core.inventory_lot (receipt_id, product_id, qty_received, unit_purchase_cost, unit_landed_cost, received_at)
VALUES (3, 1, 5, 80, 80, '2026-01-03 09:00');
UPDATE core.sale_item SET qty = 7 WHERE id = 2;
UPDATE core.inventory_movement SET qty = -7 WHERE source_type = 'sale_item' AND source_id = 2;

\echo '--- Дата начала пересчёта FIFO'
SELECT * FROM core.fifo_dirty;
SELECT core.fifo_process_dirty() AS products_recalculated;
\echo '--- Распределение по партиям после исправлений задним числом'
SELECT a.movement_id, mv.movement_type, a.lot_id, a.qty, a.unit_cost
  FROM core.cogs_allocation a JOIN core.inventory_movement mv ON mv.id = a.movement_id ORDER BY a.id;

SELECT core.post_cogs('2026-01-01');
\echo '--- Январские показатели не изменились, разница отражена в феврале'
SELECT * FROM mart.pnl_monthly ORDER BY period, marketplace_account_id, pnl_line;
\echo '--- Финансовый результат по строкам продаж'
SELECT sale_item_id, external_order_id, units, revenue, mp_costs, cogs, gross_profit, cogs_incomplete
  FROM mart.sale_item_economics ORDER BY sale_item_id;
\echo '--- Оценка остатков'
SELECT * FROM mart.stock_valuation ORDER BY received_at;
