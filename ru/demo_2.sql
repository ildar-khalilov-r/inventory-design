-- Пример для варианта B. Сценарий из demo.sql (Shop_1 — Ozon, Shop_2 — WB) в едином журнале.
-- Ожидаем те же результаты FIFO. Себестоимость за январь меняется с 2 200 до 1 880 ₽, корректировки +220 и +100 ₽.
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

-- Поступления формируют партии. Количество положительное, сумма закупки отрицательная.
SELECT core.upsert_entry('manual', NULL, 'GRN-1', 'purchase', '2026-01-01 10:00', 10, -1000, 1,
                         p_warehouse_id => 1, p_supplier_id => 1);
SELECT core.upsert_entry('manual', NULL, 'GRN-2', 'purchase', '2026-01-10 10:00', 10, -1200, 1,
                         p_warehouse_id => 1, p_supplier_id => 1);

-- Количество проданных товаров по оперативным данным
SELECT core.upsert_entry('ozon_api', 1, '0001-OZ:1', 'sale', '2026-01-05', -4, NULL, 1, 1, '0001-OZ', p_warehouse_id => 1);
SELECT core.upsert_entry('wb_api',   2, 'srid-WB-1', 'sale', '2026-01-12', -8, NULL, 1, 2, 'srid-WB-1', p_warehouse_id => 1) AS wb_sale \gset
SELECT core.upsert_entry('ozon_api', 1, '0002-OZ:1', 'sale', '2026-01-20', -10, NULL, 1, 1, '0002-OZ', p_warehouse_id => 1);
SELECT core.upsert_entry('wb_api',   2, 'ret-WB-1', 'return', '2026-01-15', 2, NULL, 1, 2, 'srid-WB-1', :wb_sale, p_warehouse_id => 1);

-- Денежные операции из финансовых отчётов с тем же order_ref. По заказу Ozon 0002-OZ отчёта пока нет.
SELECT core.upsert_entry('wb_api',   2, 'rrd-1', 'revenue',       '2026-01-12', NULL, 3120, 1, 2, 'srid-WB-1');
SELECT core.upsert_entry('wb_api',   2, 'rrd-2', 'mp_commission', '2026-01-12', NULL, -624, 1, 2, 'srid-WB-1');
SELECT core.upsert_entry('wb_api',   2, 'rrd-3', 'mp_logistics',  '2026-01-12', NULL, -400, 1, 2, 'srid-WB-1');
SELECT core.upsert_entry('wb_api',   2, 'rrd-4', 'refund',        '2026-01-15', NULL, -780, 1, 2, 'srid-WB-1');
SELECT core.upsert_entry('ozon_api', 1, 'op-1',  'revenue',       '2026-01-06', NULL, 1600, 1, 1, '0001-OZ');
SELECT core.upsert_entry('ozon_api', 1, 'op-2',  'mp_commission', '2026-01-06', NULL, -240, 1, 1, '0001-OZ');
SELECT core.upsert_entry('ozon_api', 1, 'op-3',  'mp_logistics',  '2026-01-06', NULL, -150, 1, 1, '0001-OZ');

SELECT core.fifo_process_dirty() AS products_recalculated;
\echo '--- Распределение по партиям после первого расчёта FIFO'
SELECT a.entry_id, e.entry_type, a.lot_entry_id, a.qty, a.unit_cost
  FROM core.fifo_allocation a JOIN core.ledger_entry e ON e.id = a.entry_id ORDER BY a.id;

SELECT core.post_cogs('2026-01-01');
INSERT INTO core.period_lock (period, locked_by) VALUES ('2026-01-01', 'accountant');
\echo '--- Отчёт о прибылях и убытках на момент закрытия января'
SELECT * FROM mart.pnl_monthly ORDER BY period, marketplace_account_id, pnl_line;

-- В феврале ввели накладную от 3 января, а WB скорректировал объём продажи с 8 до 7 шт.
SELECT core.upsert_entry('manual', NULL, 'GRN-3', 'purchase', '2026-01-03 09:00', 5, -400, 1,
                         p_warehouse_id => 1, p_supplier_id => 1);
SELECT core.upsert_entry('wb_api', 2, 'srid-WB-1', 'sale', '2026-01-12', -7, NULL, 1, 2, 'srid-WB-1', p_warehouse_id => 1);
-- Следующая синхронизация повторно передаёт ту же запись, данные должны остаться прежними.
SELECT core.upsert_entry('wb_api', 2, 'srid-WB-1', 'sale', '2026-01-12', -7, NULL, 1, 2, 'srid-WB-1', p_warehouse_id => 1);
\echo '--- Исправленная продажа WB осталась в одной строке с версией 2 после повторной загрузки'
SELECT id, entry_type, qty, source_version FROM core.ledger_entry WHERE source = 'wb_api' AND external_id = 'srid-WB-1';

\echo '--- Дата начала пересчёта FIFO'
SELECT product_id, dirty_from FROM core.fifo_dirty;
SELECT core.fifo_process_dirty() AS products_recalculated;
\echo '--- Распределение по партиям после исправлений задним числом'
SELECT a.entry_id, e.entry_type, a.lot_entry_id, a.qty, a.unit_cost
  FROM core.fifo_allocation a JOIN core.ledger_entry e ON e.id = a.entry_id ORDER BY a.id;

SELECT core.post_cogs('2026-01-01');
\echo '--- Январские показатели не изменились, разница отражена в феврале'
SELECT * FROM mart.pnl_monthly ORDER BY period, marketplace_account_id, pnl_line;
\echo '--- Результат по заказам (по продаже 0002-OZ ожидаем финансовый отчёт)'
SELECT order_ref, units_sold, units_returned, revenue, mp_costs, cogs, gross_profit, money_pending
  FROM mart.order_economics ORDER BY sold_at;
\echo '--- Остатки товаров'
SELECT * FROM mart.stock_on_hand;
SELECT product_id, lot_entry_id, received_at, unit_cost, qty_on_hand, value
  FROM mart.stock_valuation ORDER BY received_at;

REFRESH MATERIALIZED VIEW mart.daily_rollup;
\echo '--- Сводка за январь по магазинам и статьям отчёта о прибылях и убытках'
SELECT account_key, pnl_line, sum(qty) AS qty, sum(amount) AS amount
  FROM mart.daily_rollup WHERE day < '2026-02-01' GROUP BY 1, 2 ORDER BY 1, 2;

\echo '--- Проверка правил отклоняет запись о продаже с указанной суммой'
DO $$ BEGIN
    PERFORM core.upsert_entry('wb_api', 2, 'bad-1', 'sale', '2026-01-25', -1, 500, 1, 2, 'x');
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'rejected: %', SQLERRM;
END $$;
