-- =====================================================================
-- ВАРИАНТ A — отдельные таблицы по видам операций
-- Ядро товарного учёта и финансовой аналитики. PostgreSQL 14+ (проверено на версии 16).
-- Архитектура и термины приведены в README.md, разделы 1–2 и 7.
-- Для каждого вида данных есть своя таблица. Поступления формируют партии (inventory_lot),
-- заказы и возвраты хранятся в sale_order, sale_item и sale_return, движения запасов —
-- в inventory_movement, денежные операции — в fin_transaction, распределения FIFO — в cogs_allocation.
--
-- Слои данных
-- raw   — исходные ответы API маркетплейсов и состояние синхронизации
-- core  — каталог, закупки, партии, продажи, возвраты, движения запасов,
--         распределения FIFO и денежные операции в едином формате
-- mart  — витрины для аналитики (обычные и материализованные представления)
--
-- Соглашения
--   * Денежные суммы храним в numeric(14,2), стоимость единицы — в numeric(14,4). Базовая валюта — рубль.
--   * На складе учитываем целые единицы товара. Упаковки пересчитываем в штуки.
--   * Повторная загрузка данных маркетплейса обновляет запись по естественному ключу,
--     например (marketplace_account_id, external_id).
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS core;
CREATE SCHEMA IF NOT EXISTS mart;

-- ---------------------------------------------------------------------
-- 1. Каналы продаж
-- ---------------------------------------------------------------------
CREATE TABLE core.marketplace (
    id    smallint PRIMARY KEY,
    code  text NOT NULL UNIQUE,                 -- 'ozon', 'wb', в дальнейшем 'ym', 'own_site' и др.
    name  text NOT NULL
);

-- Магазин — один кабинет продавца. На одной площадке может быть несколько кабинетов.
-- В примере Shop_1 — кабинет Ozon, Shop_2 — кабинет Wildberries.
CREATE TABLE core.marketplace_account (
    id                  int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_id      smallint NOT NULL REFERENCES core.marketplace,
    name                text NOT NULL,
    external_seller_id  text NOT NULL,          -- Client-Id на Ozon или идентификатор продавца на WB
    credentials_ref     text NOT NULL,          -- ссылка на ключ в хранилище секретов
    timezone            text NOT NULL DEFAULT 'Europe/Moscow',
    is_active           boolean NOT NULL DEFAULT true,
    UNIQUE (marketplace_id, external_seller_id)
);

CREATE TABLE core.warehouse (
    id                      int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name                    text NOT NULL,
    kind                    text NOT NULL CHECK (kind IN ('own', 'marketplace', 'transit')),
    marketplace_account_id  int REFERENCES core.marketplace_account,   -- для складов FBO/FBW
    external_id             text
);

-- ---------------------------------------------------------------------
-- 2. Каталог и сопоставление идентификаторов
-- ---------------------------------------------------------------------
-- Внутренний товар — единица закупки, складского учёта и расчёта себестоимости по FIFO.
CREATE TABLE core.product (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sku         text NOT NULL UNIQUE,           -- внутренний артикул
    name        text NOT NULL,
    attributes  jsonb NOT NULL DEFAULT '{}',
    created_at  timestamptz NOT NULL DEFAULT now()
);

-- Предложение в конкретном магазине (карточка Ozon или карточка WB с указанием размера).
-- Синхронизация создаёт его автоматически. Поле product_id остаётся NULL, пока товар
-- не сопоставят по штрихкоду, offer_id или вручную. Загрузка остальных данных продолжается.
CREATE TABLE core.product_listing (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_account_id  int    NOT NULL REFERENCES core.marketplace_account,
    product_id              bigint REFERENCES core.product,
    units_per_listing       int    NOT NULL DEFAULT 1 CHECK (units_per_listing > 0),  -- число единиц товара в упаковке
    title                   text,
    status                  text,
    matched_at              timestamptz,
    matched_by              text                                    -- 'rule:barcode', 'user:42'
);
CREATE INDEX ON core.product_listing (product_id);

-- Внешние идентификаторы предложения. В разных источниках встречаются разные ключи.
-- Ozon — offer_id, product_id, sku (FBO/FBS). WB — nmID, chrtID, штрихкод, vendorCode.
CREATE TABLE core.listing_identifier (
    marketplace_account_id  int    NOT NULL REFERENCES core.marketplace_account,
    id_type                 text   NOT NULL,          -- 'ozon_offer_id', 'ozon_sku', 'wb_nm_id', 'barcode' ...
    value                   text   NOT NULL,
    listing_id              bigint NOT NULL REFERENCES core.product_listing,
    PRIMARY KEY (marketplace_account_id, id_type, value)
);
CREATE INDEX ON core.listing_identifier (listing_id);

-- ---------------------------------------------------------------------
-- 3. Закупки и поступления (партии для FIFO)
-- ---------------------------------------------------------------------
CREATE TABLE core.supplier (
    id          int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text NOT NULL,
    tax_id      text,
    attributes  jsonb NOT NULL DEFAULT '{}'
);

CREATE TABLE core.purchase_order (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    supplier_id  int  NOT NULL REFERENCES core.supplier,
    number       text NOT NULL,
    order_date   date NOT NULL,
    currency     char(3) NOT NULL DEFAULT 'RUB',
    fx_rate      numeric(14,6) NOT NULL DEFAULT 1,     -- курс пересчёта в базовую валюту
    status       text NOT NULL DEFAULT 'open',
    UNIQUE (supplier_id, number)
);

CREATE TABLE core.purchase_order_line (
    id                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    purchase_order_id  bigint NOT NULL REFERENCES core.purchase_order,
    product_id         bigint NOT NULL REFERENCES core.product,
    qty                int    NOT NULL CHECK (qty > 0),
    unit_price         numeric(14,4) NOT NULL CHECK (unit_price >= 0)   -- в валюте заказа поставщику
);

CREATE TABLE core.inventory_receipt (
    id                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    purchase_order_id  bigint REFERENCES core.purchase_order,
    warehouse_id       int    NOT NULL REFERENCES core.warehouse,
    document_no        text,
    received_at        timestamptz NOT NULL
);

-- Партия FIFO — одна строка на товар в поступлении. Три закупки одного товара
-- по разным ценам образуют три партии.
CREATE TABLE core.inventory_lot (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    receipt_id              bigint NOT NULL REFERENCES core.inventory_receipt,
    purchase_order_line_id  bigint REFERENCES core.purchase_order_line,
    product_id              bigint NOT NULL REFERENCES core.product,
    qty_received            int    NOT NULL CHECK (qty_received > 0),
    unit_purchase_cost      numeric(14,4) NOT NULL,   -- цена по накладной в базовой валюте
    unit_landed_cost        numeric(14,4) NOT NULL,   -- с учётом доставки, пошлин и маркировки
    received_at             timestamptz NOT NULL      -- дата поступления задаёт порядок FIFO
);
CREATE INDEX ON core.inventory_lot (product_id, received_at, id);

-- ---------------------------------------------------------------------
-- 4. Продажи и возвраты по оперативным данным маркетплейсов
-- ---------------------------------------------------------------------
CREATE TABLE core.sale_order (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_account_id  int  NOT NULL REFERENCES core.marketplace_account,
    external_order_id       text NOT NULL,          -- Ozon posting_number / WB srid
    fulfillment_scheme      text NOT NULL CHECK (fulfillment_scheme IN ('FBO', 'FBS', 'DBS', 'OTHER')),
    ordered_at              timestamptz NOT NULL,
    status                  text NOT NULL,
    source_version          int  NOT NULL DEFAULT 1,   -- увеличивается при изменении записи
    updated_at              timestamptz NOT NULL DEFAULT now(),
    UNIQUE (marketplace_account_id, external_order_id)
);

CREATE TABLE core.sale_item (
    id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sale_order_id     bigint NOT NULL REFERENCES core.sale_order,
    external_line_id  text   NOT NULL,
    listing_id        bigint NOT NULL REFERENCES core.product_listing,
    qty               int    NOT NULL CHECK (qty > 0),          -- количество в единицах предложения
    price             numeric(14,2) NOT NULL,                    -- цена, которую заплатил покупатель
    currency          char(3) NOT NULL DEFAULT 'RUB',
    sold_at           timestamptz,                               -- момент признания продажи при доставке
    status            text NOT NULL,                             -- 'ordered','delivered','cancelled'
    UNIQUE (sale_order_id, external_line_id)
);

CREATE TABLE core.sale_return (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_account_id  int    NOT NULL REFERENCES core.marketplace_account,
    external_return_id      text   NOT NULL,
    sale_item_id            bigint REFERENCES core.sale_item,   -- NULL, если площадка не указала связь
    listing_id              bigint NOT NULL REFERENCES core.product_listing,
    qty                     int    NOT NULL CHECK (qty > 0),
    returned_at             timestamptz NOT NULL,
    disposition             text NOT NULL CHECK (disposition IN ('restock', 'defect', 'lost', 'pending')),
    UNIQUE (marketplace_account_id, external_return_id)
);

-- ---------------------------------------------------------------------
-- 5. Журнал движения запасов и FIFO
-- ---------------------------------------------------------------------
-- Каждое движение отражается количеством со знаком в единицах товара. Нормализатор
-- создаёт движения по партиям, строкам продаж, возвратам и ручным документам.
-- При исправлении задним числом он обновляет движение по ключу источника.
CREATE TABLE core.inventory_movement (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id              bigint NOT NULL REFERENCES core.product,
    warehouse_id            int    REFERENCES core.warehouse,
    marketplace_account_id  int    REFERENCES core.marketplace_account,   -- разрез аналитики
    movement_type           text   NOT NULL CHECK (movement_type IN
                              ('receipt', 'sale', 'return', 'writeoff',
                               'adjustment_in', 'adjustment_out', 'transfer_in', 'transfer_out')),
    qty                     int    NOT NULL CHECK (qty <> 0),
    occurred_at             timestamptz NOT NULL,
    lot_id                  bigint REFERENCES core.inventory_lot ON DELETE CASCADE,  -- только для поступлений
    source_type             text   NOT NULL,     -- 'inventory_lot','sale_item','sale_return','manual'
    source_id               bigint NOT NULL,
    is_voided               boolean NOT NULL DEFAULT false,   -- например, продажу отменили после доставки
    created_at              timestamptz NOT NULL DEFAULT now(),
    UNIQUE (source_type, source_id, movement_type)
);
CREATE INDEX ON core.inventory_movement (product_id, occurred_at, id);

-- Результат FIFO показывает, из какой партии списали товар (qty > 0) или в какую
-- вернули (qty < 0). Функция core.fifo_recalc() заново строит эти распределения.
-- Остаток партии равен qty_received − sum(allocation.qty).
CREATE TABLE core.cogs_allocation (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    movement_id  bigint NOT NULL REFERENCES core.inventory_movement ON DELETE CASCADE,
    product_id   bigint NOT NULL REFERENCES core.product,
    lot_id       bigint REFERENCES core.inventory_lot ON DELETE CASCADE,  -- NULL при нехватке товара
    qty          int    NOT NULL,
    unit_cost    numeric(14,4),                                           -- при нехватке себестоимость неизвестна
    occurred_at  timestamptz NOT NULL,
    calc_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON core.cogs_allocation (lot_id);
CREATE INDEX ON core.cogs_allocation (product_id, occurred_at);
CREATE INDEX ON core.cogs_allocation (movement_id);

-- Самая ранняя дата, с которой нужно пересчитать FIFO по товару.
CREATE TABLE core.fifo_dirty (
    product_id  bigint PRIMARY KEY REFERENCES core.product,
    dirty_from  timestamptz NOT NULL,
    marked_at   timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- 6. Денежные операции
-- ---------------------------------------------------------------------
-- Чтобы добавить новый вид комиссии маркетплейса, достаточно одной записи в справочнике.
CREATE TABLE core.fin_category (
    code         text PRIMARY KEY,
    name         text NOT NULL,
    pnl_line     text NOT NULL CHECK (pnl_line IN
                   ('revenue', 'refund', 'mp_fees', 'logistics', 'marketing', 'cogs',
                    'opex', 'tax', 'capitalized', 'balance')),
    -- 'capitalized' включается в стоимость партии, 'balance' отражает выплаты вне отчёта о прибыли
    parent_code  text REFERENCES core.fin_category
);

-- Здесь хранятся строки финансовых отчётов, расходы, внесённые вручную, и системные проводки.
-- Необязательные внешние ключи позволяют, например, привязать плату за логистику WB к строке продажи.
CREATE TABLE core.fin_transaction (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source                  text NOT NULL,       -- 'ozon_api','wb_api','manual','bank','system_fifo'
    external_id             text,                -- operation_id на Ozon или rrd_id на WB, при ручном вводе возможен NULL
    marketplace_account_id  int REFERENCES core.marketplace_account,
    category_code           text NOT NULL REFERENCES core.fin_category,
    amount                  numeric(14,2) NOT NULL,      -- сумма со знаком, доход «+», расход «−»
    currency                char(3) NOT NULL DEFAULT 'RUB',
    occurred_at             timestamptz NOT NULL,
    accounting_period       date NOT NULL,               -- первый день отчётного месяца
    sale_order_id           bigint REFERENCES core.sale_order,
    sale_item_id            bigint REFERENCES core.sale_item,
    sale_return_id          bigint REFERENCES core.sale_return,
    product_id              bigint REFERENCES core.product,
    receipt_id              bigint REFERENCES core.inventory_receipt,
    attributes              jsonb NOT NULL DEFAULT '{}',
    source_version          int NOT NULL DEFAULT 1,
    created_at              timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX fin_transaction_natural_key
    ON core.fin_transaction (source, marketplace_account_id, external_id)
    WHERE external_id IS NOT NULL;
CREATE INDEX ON core.fin_transaction (accounting_period, marketplace_account_id);
CREATE INDEX ON core.fin_transaction (sale_item_id);

-- Доставка и таможенные пошлины распределяются между партиями и входят в их стоимость.
CREATE TABLE core.landed_cost_allocation (
    fin_transaction_id  bigint NOT NULL REFERENCES core.fin_transaction,
    lot_id              bigint NOT NULL REFERENCES core.inventory_lot ON DELETE CASCADE,
    amount              numeric(14,2) NOT NULL,
    PRIMARY KEY (fin_transaction_id, lot_id)
);

-- Закрытые месяцы. Функция post_cogs() относит разницу в себестоимости
-- за закрытый месяц на первый открытый месяц.
CREATE TABLE core.period_lock (
    period     date PRIMARY KEY,
    locked_at  timestamptz NOT NULL DEFAULT now(),
    locked_by  text NOT NULL
);

-- Транзакционная очередь исходящих событий для модулей и шины сообщений.
CREATE TABLE core.outbox (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_type      text NOT NULL,      -- 'sale_item.upserted', 'lot.created', 'cogs.recalculated' ...
    aggregate_type  text NOT NULL,
    aggregate_id    bigint NOT NULL,
    payload         jsonb NOT NULL DEFAULT '{}',
    occurred_at     timestamptz NOT NULL DEFAULT now(),
    published_at    timestamptz
);
CREATE INDEX outbox_unpublished ON core.outbox (id) WHERE published_at IS NULL;

-- ---------------------------------------------------------------------
-- 7. Интеграция (слой raw)
-- ---------------------------------------------------------------------
-- Для каждой пары «магазин и поток» храним курсор и глубину повторной загрузки.
-- При каждом запуске перечитываем этот период, чтобы обнаружить изменения задним числом.
CREATE TABLE raw.sync_state (
    marketplace_account_id  int  NOT NULL REFERENCES core.marketplace_account,
    stream                  text NOT NULL,   -- 'ozon.postings_fbo','ozon.finance','wb.sales','wb.report_detail'
    cursor                  jsonb NOT NULL DEFAULT '{}',
    lookback                interval NOT NULL DEFAULT '30 days',
    last_success_at         timestamptz,
    PRIMARY KEY (marketplace_account_id, stream)
);

CREATE TABLE raw.sync_run (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_account_id  int  NOT NULL REFERENCES core.marketplace_account,
    stream                  text NOT NULL,
    window_from             timestamptz,
    window_to               timestamptz,
    started_at              timestamptz NOT NULL DEFAULT now(),
    finished_at             timestamptz,
    status                  text NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'ok', 'failed')),
    fetched                 int NOT NULL DEFAULT 0,
    changed                 int NOT NULL DEFAULT 0,
    error                   text
);

-- Архив уникальных вариантов записи API. Хеш содержимого исключает дубликаты.
-- Архив позволяет повторно обработать данные и изучить изменения.
-- При росте объёма можно секционировать таблицу по месяцу fetched_at.
CREATE TABLE raw.api_record (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_account_id  int    NOT NULL REFERENCES core.marketplace_account,
    stream                  text   NOT NULL,
    entity_key              text   NOT NULL,   -- естественный ключ в пределах потока
    payload                 jsonb  NOT NULL,
    payload_hash            bytea  NOT NULL,
    sync_run_id             bigint NOT NULL REFERENCES raw.sync_run,
    fetched_at              timestamptz NOT NULL DEFAULT now(),
    normalized_at           timestamptz,       -- NULL до обработки нормализатором
    normalize_error         text,              -- например, после сопоставления товара запись обрабатывают повторно
    UNIQUE (marketplace_account_id, stream, entity_key, payload_hash)
);
CREATE INDEX api_record_pending ON raw.api_record (id) WHERE normalized_at IS NULL;

-- =====================================================================
-- Расчёт себестоимости по FIFO
-- =====================================================================

-- При изменении партии или движения пересчёт начинается с самой ранней затронутой даты.
CREATE OR REPLACE FUNCTION core.mark_fifo_dirty(p_product_id bigint, p_from timestamptz)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO core.fifo_dirty (product_id, dirty_from) VALUES (p_product_id, p_from)
    ON CONFLICT (product_id) DO UPDATE
       SET dirty_from = LEAST(core.fifo_dirty.dirty_from, EXCLUDED.dirty_from),
           marked_at  = now();
$$;

CREATE OR REPLACE FUNCTION core.trg_fifo_dirty() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    ts_col text := CASE TG_TABLE_NAME WHEN 'inventory_lot' THEN 'received_at' ELSE 'occurred_at' END;
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        PERFORM core.mark_fifo_dirty(OLD.product_id, (to_jsonb(OLD) ->> ts_col)::timestamptz);
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        PERFORM core.mark_fifo_dirty(NEW.product_id, (to_jsonb(NEW) ->> ts_col)::timestamptz);
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER fifo_dirty AFTER INSERT OR UPDATE OR DELETE ON core.inventory_lot
    FOR EACH ROW EXECUTE FUNCTION core.trg_fifo_dirty();
CREATE TRIGGER fifo_dirty AFTER INSERT OR UPDATE OR DELETE ON core.inventory_movement
    FOR EACH ROW EXECUTE FUNCTION core.trg_fifo_dirty();

-- Перестраиваем распределения FIFO по одному товару начиная с p_from.
-- Более ранние распределения сохраняем, поскольку последующие события на них не влияют.
--   * Списываем товар из самой ранней доступной партии, поступившей не позднее
--     момента списания. Для недостающего количества создаём строку с lot_id = NULL.
--   * Возврат восстанавливает партии продажи по исходной стоимости, начиная с последней.
--     Если продажа неизвестна, используем последнюю поступившую партию.
CREATE OR REPLACE FUNCTION core.fifo_recalc(p_product_id bigint, p_from timestamptz DEFAULT '-infinity')
RETURNS int LANGUAGE plpgsql AS $$
DECLARE
    m        record;
    l        record;
    need     int;
    take     int;
    n_moves  int := 0;
    v_sale_item bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(p_product_id);

    DELETE FROM core.cogs_allocation
     WHERE product_id = p_product_id AND occurred_at >= p_from;

    FOR m IN
        SELECT * FROM core.inventory_movement
         WHERE product_id = p_product_id
           AND occurred_at >= p_from
           AND NOT is_voided
           AND movement_type IN ('sale', 'writeoff', 'adjustment_out', 'return')
         ORDER BY occurred_at, id
    LOOP
        n_moves := n_moves + 1;

        IF m.movement_type = 'return' THEN
            need := m.qty;                                   -- положительное количество
            SELECT sale_item_id INTO v_sale_item FROM core.sale_return WHERE id = m.source_id;

            -- сколько единиц из каждой партии по этой строке продажи ещё не вернули
            FOR l IN
                SELECT a.lot_id, a.unit_cost, sum(a.qty) AS out_qty, max(lot.received_at) AS rcv
                  FROM core.cogs_allocation a
                  JOIN core.inventory_movement mv ON mv.id = a.movement_id
                  JOIN core.inventory_lot lot     ON lot.id = a.lot_id
                 WHERE v_sale_item IS NOT NULL
                   AND (   (mv.source_type = 'sale_item'   AND mv.source_id = v_sale_item)
                        OR (mv.source_type = 'sale_return' AND mv.source_id IN
                              (SELECT id FROM core.sale_return WHERE sale_item_id = v_sale_item)))
                 GROUP BY a.lot_id, a.unit_cost
                HAVING sum(a.qty) > 0
                 ORDER BY max(lot.received_at) DESC, a.lot_id DESC
            LOOP
                EXIT WHEN need = 0;
                take := LEAST(need, l.out_qty);
                INSERT INTO core.cogs_allocation (movement_id, product_id, lot_id, qty, unit_cost, occurred_at)
                VALUES (m.id, p_product_id, l.lot_id, -take, l.unit_cost, m.occurred_at);
                need := need - take;
            END LOOP;

            IF need > 0 THEN                                 -- для возврата без связи с продажей берём последнюю известную стоимость
                SELECT id, unit_landed_cost INTO l FROM core.inventory_lot
                 WHERE product_id = p_product_id AND received_at <= m.occurred_at
                 ORDER BY received_at DESC, id DESC LIMIT 1;
                INSERT INTO core.cogs_allocation (movement_id, product_id, lot_id, qty, unit_cost, occurred_at)
                VALUES (m.id, p_product_id, l.id, -need, l.unit_landed_cost, m.occurred_at);
            END IF;

        ELSE
            need := -m.qty;                                  -- списания отражаются со знаком минус
            FOR l IN
                SELECT lot.id, lot.unit_landed_cost,
                       lot.qty_received - COALESCE((SELECT sum(a.qty) FROM core.cogs_allocation a
                                                     WHERE a.lot_id = lot.id), 0) AS remaining
                  FROM core.inventory_lot lot
                 WHERE lot.product_id = p_product_id
                   AND lot.received_at <= m.occurred_at
                 ORDER BY lot.received_at, lot.id
            LOOP
                EXIT WHEN need = 0;
                CONTINUE WHEN l.remaining <= 0;
                take := LEAST(need, l.remaining);
                INSERT INTO core.cogs_allocation (movement_id, product_id, lot_id, qty, unit_cost, occurred_at)
                VALUES (m.id, p_product_id, l.id, take, l.unit_landed_cost, m.occurred_at);
                need := need - take;
            END LOOP;

            IF need > 0 THEN                                 -- объём продаж превышает известное количество поступившего товара
                INSERT INTO core.cogs_allocation (movement_id, product_id, lot_id, qty, unit_cost, occurred_at)
                VALUES (m.id, p_product_id, NULL, need, NULL, m.occurred_at);
            END IF;
        END IF;
    END LOOP;

    INSERT INTO core.outbox (event_type, aggregate_type, aggregate_id, payload)
    VALUES ('cogs.recalculated', 'product', p_product_id, jsonb_build_object('from', p_from));

    RETURN n_moves;
END $$;

-- Обработка очереди пересчёта. Можно запускать несколько обработчиков параллельно.
CREATE OR REPLACE FUNCTION core.fifo_process_dirty() RETURNS int LANGUAGE plpgsql AS $$
DECLARE d record; n int := 0;
BEGIN
    FOR d IN SELECT * FROM core.fifo_dirty FOR UPDATE SKIP LOCKED LOOP
        DELETE FROM core.fifo_dirty WHERE product_id = d.product_id;
        PERFORM core.fifo_recalc(d.product_id, d.dirty_from);
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- Отражаем себестоимость проданных товаров за месяц в журнале денежных операций.
-- Для открытого месяца заменяем его проводки по себестоимости.
-- Для закрытого месяца проводим разницу в первом открытом месяце.
-- Поле for_period указывает, к какому месяцу относится корректировка.
CREATE OR REPLACE FUNCTION core.post_cogs(p_period date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_target date := p_period;
BEGIN
    IF EXISTS (SELECT 1 FROM core.period_lock WHERE period = p_period) THEN
        SELECT min(g)::date INTO v_target
          FROM generate_series(p_period, p_period + interval '10 years', interval '1 month') g
         WHERE NOT EXISTS (SELECT 1 FROM core.period_lock pl WHERE pl.period = g::date);
    ELSE
        DELETE FROM core.fin_transaction
         WHERE source = 'system_fifo' AND accounting_period = p_period
           AND (attributes ->> 'for_period')::date = p_period;
    END IF;

    INSERT INTO core.fin_transaction
           (source, marketplace_account_id, category_code, amount, occurred_at,
            accounting_period, product_id, attributes)
    SELECT 'system_fifo', x.acc, 'cogs', x.delta, now(), v_target, x.product_id,
           jsonb_build_object('for_period', p_period, 'is_adjustment', v_target <> p_period)
      FROM (
        SELECT COALESCE(c.acc, p.acc) AS acc,
               COALESCE(c.product_id, p.product_id) AS product_id,
               COALESCE(c.amount, 0) - COALESCE(p.amount, 0) AS delta
          FROM (SELECT mv.marketplace_account_id AS acc, a.product_id,
                       -sum(a.qty * a.unit_cost) AS amount
                  FROM core.cogs_allocation a
                  JOIN core.inventory_movement mv ON mv.id = a.movement_id
                 WHERE a.occurred_at >= p_period
                   AND a.occurred_at <  p_period + interval '1 month'
                   AND a.unit_cost IS NOT NULL
                 GROUP BY 1, 2) c
          FULL JOIN
               (SELECT marketplace_account_id AS acc, product_id, sum(amount) AS amount
                  FROM core.fin_transaction
                 WHERE source = 'system_fifo'
                   AND (attributes ->> 'for_period')::date = p_period
                 GROUP BY 1, 2) p
            ON c.acc IS NOT DISTINCT FROM p.acc AND c.product_id = p.product_id
      ) x
     WHERE x.delta <> 0;
END $$;

-- =====================================================================
-- Аналитические витрины
-- =====================================================================

-- Финансовый результат по строке продажи. Суммы берём из отчётов маркетплейсов,
-- себестоимость — из распределений FIFO с учётом возвратов на склад.
CREATE VIEW mart.sale_item_economics AS
WITH cogs AS (
    SELECT CASE WHEN mv.source_type = 'sale_item' THEN mv.source_id ELSE r.sale_item_id END AS sale_item_id,
           sum(a.qty * a.unit_cost)  AS cogs,
           bool_or(a.lot_id IS NULL) AS has_shortage
      FROM core.cogs_allocation a
      JOIN core.inventory_movement mv ON mv.id = a.movement_id
      LEFT JOIN core.sale_return r ON mv.source_type = 'sale_return' AND r.id = mv.source_id
     WHERE mv.source_type IN ('sale_item', 'sale_return')
     GROUP BY 1
), money AS (
    SELECT t.sale_item_id,
           sum(t.amount) FILTER (WHERE c.pnl_line IN ('revenue', 'refund')) AS revenue,
           sum(t.amount) FILTER (WHERE c.pnl_line IN ('mp_fees', 'logistics', 'marketing', 'tax')) AS mp_costs
      FROM core.fin_transaction t
      JOIN core.fin_category c ON c.code = t.category_code
     WHERE t.sale_item_id IS NOT NULL
     GROUP BY 1
)
SELECT si.id                                   AS sale_item_id,
       so.marketplace_account_id,
       so.external_order_id,
       pl.product_id,
       si.sold_at,
       si.qty * pl.units_per_listing           AS units,
       COALESCE(m.revenue, 0)                  AS revenue,
       COALESCE(m.mp_costs, 0)                 AS mp_costs,
       COALESCE(c.cogs, 0)                     AS cogs,
       COALESCE(m.revenue, 0) + COALESCE(m.mp_costs, 0) - COALESCE(c.cogs, 0) AS gross_profit,
       COALESCE(c.has_shortage, false)         AS cogs_incomplete
  FROM core.sale_item si
  JOIN core.sale_order so      ON so.id = si.sale_order_id
  JOIN core.product_listing pl ON pl.id = si.listing_id
  LEFT JOIN cogs  c ON c.sale_item_id = si.id
  LEFT JOIN money m ON m.sale_item_id = si.id;

-- Отчёт о прибылях и убытках по данным журнала денежных операций.
CREATE VIEW mart.pnl_monthly AS
SELECT t.accounting_period AS period,
       t.marketplace_account_id,
       c.pnl_line,
       sum(t.amount)       AS amount
  FROM core.fin_transaction t
  JOIN core.fin_category c ON c.code = t.category_code
 WHERE c.pnl_line NOT IN ('balance', 'capitalized')
 GROUP BY 1, 2, 3;

-- Остаток и его стоимость по FIFO в разрезе партий.
CREATE VIEW mart.stock_valuation AS
SELECT lot.product_id, lot.id AS lot_id, lot.received_at, lot.unit_landed_cost,
       lot.qty_received - COALESCE(sum(a.qty), 0)                          AS qty_on_hand,
       (lot.qty_received - COALESCE(sum(a.qty), 0)) * lot.unit_landed_cost AS value
  FROM core.inventory_lot lot
  LEFT JOIN core.cogs_allocation a ON a.lot_id = lot.id
 GROUP BY lot.id;

-- =====================================================================
-- Справочные данные
-- =====================================================================
INSERT INTO core.marketplace (id, code, name) VALUES
    (1, 'ozon', 'Ozon'),
    (2, 'wb',   'Wildberries');

INSERT INTO core.fin_category (code, name, pnl_line) VALUES
    ('revenue',        'Sales revenue (seller share)',    'revenue'),
    ('refund',         'Refund on return',                'refund'),
    ('mp_commission',  'Marketplace commission',          'mp_fees'),
    ('mp_acquiring',   'Acquiring',                       'mp_fees'),
    ('mp_penalty',     'Fines and penalties',             'mp_fees'),
    ('mp_logistics',   'Delivery / last-mile logistics',  'logistics'),
    ('mp_return_logistics', 'Return logistics',           'logistics'),
    ('mp_storage',     'Storage at MP warehouse',         'logistics'),
    ('mp_ads',         'Marketplace advertising',         'marketing'),
    ('cogs',           'Cost of goods sold (FIFO)',       'cogs'),
    ('freight_in',     'Inbound freight (to lot cost)',   'capitalized'),
    ('opex',           'Operating expense',         'opex'),
    ('mp_payout',      'Payout to bank account',          'balance');
