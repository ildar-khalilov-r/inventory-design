-- =====================================================================
--  OPTION B — single ledger
--  Inventory accounting & financial analytics core. PostgreSQL 14+ (tested on 16)
--  Design and terminology: README.md, sections 1–2 and 8.
--
--  Everything that moves stock or money is one row in core.ledger_entry:
--  purchases, sales, returns, write-offs, transfers, marketplace fees,
--  expenses, payouts and system COGS postings. The row's meaning comes from
--  core.entry_type, which also enforces per-type rules (qty/amount presence,
--  signs, required links).
--
--  Kept from option A unchanged: channels, catalog + ID mapping, raw layer,
--  FIFO watermark, period locks, outbox.
--  Replaced by ledger_entry: sale_order, sale_item, sale_return,
--  inventory_receipt, inventory_lot, inventory_movement, fin_transaction,
--  landed_cost_allocation.
--
--  Rules of the ledger
--    * qty   – signed, in product units; NULL when the row does not count units
--    * amount– signed, base currency (+ income, − expense); NULL when money comes later
--    * quantity comes from operational feeds, money from financial reports:
--      a 'sale' row carries qty only, revenue/fees are separate money rows with the
--      same order_ref. entry_type forbids mixing, so nothing is counted twice.
--    * external data is written only through core.upsert_entry() → idempotent
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS core;
CREATE SCHEMA IF NOT EXISTS mart;
CREATE SCHEMA IF NOT EXISTS ops;

-- ---------------------------------------------------------------------
-- 1. Channels and catalog (same as option A)
-- ---------------------------------------------------------------------
CREATE TABLE core.marketplace (
    id    smallint PRIMARY KEY,
    code  text NOT NULL UNIQUE,
    name  text NOT NULL
);

-- Shop: one seller account (cabinet) on a marketplace, any number per marketplace.
-- In the task: Shop_1 = an Ozon account, Shop_2 = a Wildberries account.
CREATE TABLE core.marketplace_account (
    id                  int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_id      smallint NOT NULL REFERENCES core.marketplace,
    name                text NOT NULL,
    external_seller_id  text NOT NULL,
    credentials_ref     text NOT NULL,
    timezone            text NOT NULL DEFAULT 'Europe/Moscow',
    is_active           boolean NOT NULL DEFAULT true,
    UNIQUE (marketplace_id, external_seller_id)
);

CREATE TABLE core.warehouse (
    id                      int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name                    text NOT NULL,
    kind                    text NOT NULL CHECK (kind IN ('own', 'marketplace', 'transit')),
    marketplace_account_id  int REFERENCES core.marketplace_account,
    external_id             text
);

CREATE TABLE core.supplier (
    id          int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text NOT NULL,
    tax_id      text,
    attributes  jsonb NOT NULL DEFAULT '{}'
);

CREATE TABLE core.product (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sku         text NOT NULL UNIQUE,
    name        text NOT NULL,
    attributes  jsonb NOT NULL DEFAULT '{}',
    created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE core.product_listing (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_account_id  int    NOT NULL REFERENCES core.marketplace_account,
    product_id              bigint REFERENCES core.product,      -- NULL until matched
    units_per_listing       int    NOT NULL DEFAULT 1 CHECK (units_per_listing > 0),
    title                   text,
    status                  text,
    matched_at              timestamptz,
    matched_by              text
);
CREATE INDEX ON core.product_listing (product_id);

CREATE TABLE core.listing_identifier (
    marketplace_account_id  int    NOT NULL REFERENCES core.marketplace_account,
    id_type                 text   NOT NULL,
    value                   text   NOT NULL,
    listing_id              bigint NOT NULL REFERENCES core.product_listing,
    PRIMARY KEY (marketplace_account_id, id_type, value)
);
CREATE INDEX ON core.listing_identifier (listing_id);

-- ---------------------------------------------------------------------
-- 2. Entry types: the semantics of the ledger, as data
-- ---------------------------------------------------------------------
CREATE TABLE core.entry_type (
    code           text PRIMARY KEY,
    name           text NOT NULL,
    pnl_line       text NOT NULL CHECK (pnl_line IN
                     ('none', 'revenue', 'refund', 'mp_fees', 'logistics', 'marketing',
                      'cogs', 'opex', 'tax', 'capitalized', 'balance')),
                     -- none = quantity-only; capitalized = goes into stock value; balance = cash movement
    affects_stock  boolean NOT NULL,                 -- counts towards stock on hand
    fifo_role      text NOT NULL CHECK (fifo_role IN ('none', 'layer', 'outflow', 'return')),
    qty_rule       text NOT NULL CHECK (qty_rule IN ('forbidden', 'positive', 'negative', 'optional')),
    amount_rule    text NOT NULL CHECK (amount_rule IN ('forbidden', 'required', 'optional')),
    related_type   text REFERENCES core.entry_type,  -- related_entry_id must point to this type
    needs_product  boolean NOT NULL DEFAULT false,
    owner          text NOT NULL DEFAULT 'core',     -- governance: who may change the meaning
    CHECK (NOT affects_stock OR qty_rule IN ('positive', 'negative')),
    CHECK (fifo_role = 'none' OR affects_stock)
);

-- ---------------------------------------------------------------------
-- 3. The ledger (partitioned by month)
-- ---------------------------------------------------------------------
CREATE SEQUENCE core.ledger_entry_id_seq;

CREATE TABLE core.ledger_entry (
    id                      bigint NOT NULL DEFAULT nextval('core.ledger_entry_id_seq'),
    entry_type              text   NOT NULL REFERENCES core.entry_type,
    marketplace_account_id  int    REFERENCES core.marketplace_account,   -- NULL = company level
    warehouse_id            int    REFERENCES core.warehouse,
    product_id              bigint REFERENCES core.product,
    listing_id              bigint REFERENCES core.product_listing,
    supplier_id             int    REFERENCES core.supplier,
    qty                     int,
    amount                  numeric(14,2),
    currency                char(3) NOT NULL DEFAULT 'RUB',
    occurred_at             timestamptz NOT NULL,
    accounting_period       date NOT NULL,
    order_ref               text,          -- posting_number / srid: groups one order's rows
    related_entry_id        bigint,        -- return → sale, freight → purchase (checked by trigger)
    source                  text NOT NULL, -- 'ozon_api', 'wb_api', 'manual', 'system_fifo'
    external_id             text,
    source_version          int  NOT NULL DEFAULT 1,
    attributes              jsonb NOT NULL DEFAULT '{}',   -- type-specific fields
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (id, occurred_at)
) PARTITION BY RANGE (occurred_at);

CREATE INDEX ON core.ledger_entry (id);                                   -- lookups by id
CREATE INDEX ON core.ledger_entry (product_id, occurred_at, id);          -- FIFO
CREATE INDEX ON core.ledger_entry (marketplace_account_id, order_ref);    -- order matching
CREATE INDEX ON core.ledger_entry (accounting_period, marketplace_account_id, entry_type);  -- P&L
CREATE INDEX ON core.ledger_entry (related_entry_id) WHERE related_entry_id IS NOT NULL;

CREATE TABLE core.ledger_entry_default PARTITION OF core.ledger_entry DEFAULT;

CREATE OR REPLACE FUNCTION core.ensure_ledger_partitions(p_from date, p_to date)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE m date := date_trunc('month', p_from)::date;
BEGIN
    WHILE m < p_to LOOP
        EXECUTE format('CREATE TABLE IF NOT EXISTS core.ledger_entry_%s PARTITION OF core.ledger_entry '
                       'FOR VALUES FROM (%L) TO (%L)',
                       to_char(m, 'YYYYMM'), m, (m + interval '1 month')::date);
        m := (m + interval '1 month')::date;
    END LOOP;
END $$;

SELECT core.ensure_ledger_partitions('2025-01-01', '2028-01-01');   -- a scheduled job keeps this ahead

-- Natural-key registry. A partitioned table can only enforce uniqueness that includes
-- the partition key, and occurred_at may change retroactively, so idempotency lives here.
CREATE TABLE core.ledger_key (
    source       text   NOT NULL,
    account_key  int    NOT NULL,          -- marketplace_account_id, 0 = company level
    external_id  text   NOT NULL,
    entry_type   text   NOT NULL,
    entry_id     bigint NOT NULL,
    occurred_at  timestamptz NOT NULL,     -- locates the partition
    PRIMARY KEY (source, account_key, external_id, entry_type)
);

-- ---------------------------------------------------------------------
-- 4. FIFO results and control tables
-- ---------------------------------------------------------------------
-- Which cost layer (purchase entry) each stock entry consumed (qty > 0)
-- or gave back to (qty < 0, restocked returns). Derived, rebuilt by fifo_recalc().
CREATE TABLE core.fifo_allocation (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entry_id      bigint NOT NULL,          -- sale / writeoff / return entry
    lot_entry_id  bigint,                   -- purchase entry; NULL = shortage
    product_id    bigint NOT NULL REFERENCES core.product,
    qty           int    NOT NULL,
    unit_cost     numeric(14,4),
    occurred_at   timestamptz NOT NULL,
    calc_at       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON core.fifo_allocation (lot_entry_id);
CREATE INDEX ON core.fifo_allocation (product_id, occurred_at);
CREATE INDEX ON core.fifo_allocation (entry_id);

CREATE TABLE core.fifo_dirty (
    product_id  bigint PRIMARY KEY REFERENCES core.product,
    dirty_from  timestamptz NOT NULL,
    marked_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE core.period_lock (
    period     date PRIMARY KEY,
    locked_at  timestamptz NOT NULL DEFAULT now(),
    locked_by  text NOT NULL
);

CREATE TABLE core.outbox (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_type      text NOT NULL,
    aggregate_type  text NOT NULL,
    aggregate_id    bigint NOT NULL,
    payload         jsonb NOT NULL DEFAULT '{}',
    occurred_at     timestamptz NOT NULL DEFAULT now(),
    published_at    timestamptz
);
CREATE INDEX outbox_unpublished ON core.outbox (id) WHERE published_at IS NULL;

-- Order lifecycle is state, not a ledger fact. Kept outside the core for operational
-- analytics (buyout rate, cancellations, in transit). Optional.
CREATE TABLE ops.order_status (
    marketplace_account_id  int  NOT NULL REFERENCES core.marketplace_account,
    order_ref               text NOT NULL,
    status                  text NOT NULL,     -- 'ordered','in_transit','delivered','cancelled','returned'
    ordered_at              timestamptz NOT NULL,
    status_changed_at       timestamptz NOT NULL,
    attributes              jsonb NOT NULL DEFAULT '{}',
    PRIMARY KEY (marketplace_account_id, order_ref)
);

-- ---------------------------------------------------------------------
-- 5. Integration (raw layer — same as option A)
-- ---------------------------------------------------------------------
CREATE TABLE raw.sync_state (
    marketplace_account_id  int  NOT NULL REFERENCES core.marketplace_account,
    stream                  text NOT NULL,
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

CREATE TABLE raw.api_record (
    id                      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    marketplace_account_id  int    NOT NULL REFERENCES core.marketplace_account,
    stream                  text   NOT NULL,
    entity_key              text   NOT NULL,
    payload                 jsonb  NOT NULL,
    payload_hash            bytea  NOT NULL,
    sync_run_id             bigint NOT NULL REFERENCES raw.sync_run,
    fetched_at              timestamptz NOT NULL DEFAULT now(),
    normalized_at           timestamptz,
    normalize_error         text,      -- e.g. listing not matched yet → retried later
    UNIQUE (marketplace_account_id, stream, entity_key, payload_hash)
);
CREATE INDEX api_record_pending ON raw.api_record (id) WHERE normalized_at IS NULL;

-- =====================================================================
--  Integrity: per-type rules (replace the constraints typed tables gave)
-- =====================================================================
CREATE OR REPLACE FUNCTION core.trg_validate_entry() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    t         core.entry_type;
    rel_type  text;
BEGIN
    SELECT * INTO t FROM core.entry_type WHERE code = NEW.entry_type;

    IF (t.qty_rule = 'forbidden' AND NEW.qty IS NOT NULL)
       OR (t.qty_rule = 'positive' AND (NEW.qty IS NULL OR NEW.qty <= 0))
       OR (t.qty_rule = 'negative' AND (NEW.qty IS NULL OR NEW.qty >= 0)) THEN
        RAISE EXCEPTION 'entry type "%": qty % violates rule "%"', NEW.entry_type, NEW.qty, t.qty_rule;
    END IF;

    IF (t.amount_rule = 'forbidden' AND NEW.amount IS NOT NULL)
       OR (t.amount_rule = 'required' AND NEW.amount IS NULL) THEN
        RAISE EXCEPTION 'entry type "%": amount % violates rule "%"', NEW.entry_type, NEW.amount, t.amount_rule;
    END IF;

    IF t.needs_product AND NEW.product_id IS NULL THEN
        RAISE EXCEPTION 'entry type "%" requires product_id', NEW.entry_type;
    END IF;

    IF NEW.related_entry_id IS NOT NULL THEN
        SELECT entry_type INTO rel_type FROM core.ledger_entry WHERE id = NEW.related_entry_id;
        IF rel_type IS NULL THEN
            RAISE EXCEPTION 'related entry % does not exist', NEW.related_entry_id;
        END IF;
        IF t.related_type IS NOT NULL AND rel_type <> t.related_type THEN
            RAISE EXCEPTION 'entry type "%" must relate to "%", got "%"', NEW.entry_type, t.related_type, rel_type;
        END IF;
    END IF;

    NEW.updated_at := now();
    RETURN NEW;
END $$;

CREATE TRIGGER validate_entry BEFORE INSERT OR UPDATE ON core.ledger_entry
    FOR EACH ROW EXECUTE FUNCTION core.trg_validate_entry();

-- Idempotent write path for all external data. Re-sending the same record is a no-op;
-- a changed record updates the row in place (old versions stay in raw.api_record) and
-- bumps source_version. Concurrent first inserts of one key fail on ledger_key's PK
-- and the normalizer retries.
CREATE OR REPLACE FUNCTION core.upsert_entry(
    p_source            text,
    p_account_id        int,
    p_external_id       text,
    p_entry_type        text,
    p_occurred_at       timestamptz,
    p_qty               int,
    p_amount            numeric,
    p_product_id        bigint  DEFAULT NULL,
    p_listing_id        bigint  DEFAULT NULL,
    p_order_ref         text    DEFAULT NULL,
    p_related_entry_id  bigint  DEFAULT NULL,
    p_warehouse_id      int     DEFAULT NULL,
    p_supplier_id       int     DEFAULT NULL,
    p_accounting_period date    DEFAULT NULL,
    p_attributes        jsonb   DEFAULT '{}'
) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    k        core.ledger_key;
    v_id     bigint;
    v_period date := COALESCE(p_accounting_period, date_trunc('month', p_occurred_at)::date);
BEGIN
    SELECT * INTO k FROM core.ledger_key
     WHERE source = p_source AND account_key = COALESCE(p_account_id, 0)
       AND external_id = p_external_id AND entry_type = p_entry_type
       FOR UPDATE;

    IF NOT FOUND THEN
        INSERT INTO core.ledger_entry
               (entry_type, marketplace_account_id, warehouse_id, product_id, listing_id, supplier_id,
                qty, amount, occurred_at, accounting_period, order_ref, related_entry_id,
                source, external_id, attributes)
        VALUES (p_entry_type, p_account_id, p_warehouse_id, p_product_id, p_listing_id, p_supplier_id,
                p_qty, p_amount, p_occurred_at, v_period, p_order_ref, p_related_entry_id,
                p_source, p_external_id, p_attributes)
        RETURNING id INTO v_id;

        INSERT INTO core.ledger_key VALUES
            (p_source, COALESCE(p_account_id, 0), p_external_id, p_entry_type, v_id, p_occurred_at);
        RETURN v_id;
    END IF;

    UPDATE core.ledger_entry e
       SET qty = p_qty, amount = p_amount, occurred_at = p_occurred_at, accounting_period = v_period,
           product_id = p_product_id, listing_id = p_listing_id, warehouse_id = p_warehouse_id,
           supplier_id = p_supplier_id, order_ref = p_order_ref, related_entry_id = p_related_entry_id,
           attributes = p_attributes, source_version = e.source_version + 1
     WHERE e.id = k.entry_id AND e.occurred_at = k.occurred_at
       AND ROW(e.qty, e.amount, e.occurred_at, e.accounting_period, e.product_id, e.listing_id,
               e.warehouse_id, e.supplier_id, e.order_ref, e.related_entry_id, e.attributes)
           IS DISTINCT FROM
           ROW(p_qty, p_amount::numeric(14,2), p_occurred_at, v_period, p_product_id, p_listing_id,
               p_warehouse_id, p_supplier_id, p_order_ref, p_related_entry_id, p_attributes);

    IF FOUND AND k.occurred_at <> p_occurred_at THEN
        UPDATE core.ledger_key SET occurred_at = p_occurred_at
         WHERE source = k.source AND account_key = k.account_key
           AND external_id = k.external_id AND entry_type = k.entry_type;
    END IF;

    RETURN k.entry_id;
END $$;

-- =====================================================================
--  FIFO engine on the ledger
-- =====================================================================
CREATE OR REPLACE FUNCTION core.mark_fifo_dirty(p_product_id bigint, p_from timestamptz)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO core.fifo_dirty (product_id, dirty_from) VALUES (p_product_id, p_from)
    ON CONFLICT (product_id) DO UPDATE
       SET dirty_from = LEAST(core.fifo_dirty.dirty_from, EXCLUDED.dirty_from),
           marked_at  = now();
$$;

-- An entry changes FIFO if it is a layer / outflow / return, or if it is capitalized
-- into a purchase (freight): then the purchase date is the watermark.
CREATE OR REPLACE FUNCTION core.ledger_mark_dirty(e core.ledger_entry) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    t   core.entry_type;
    ts  timestamptz;
BEGIN
    IF e.product_id IS NULL THEN RETURN; END IF;
    SELECT * INTO t FROM core.entry_type WHERE code = e.entry_type;
    IF t.fifo_role <> 'none' THEN
        PERFORM core.mark_fifo_dirty(e.product_id, e.occurred_at);
    ELSIF t.pnl_line = 'capitalized' AND t.related_type = 'purchase' THEN
        SELECT occurred_at INTO ts FROM core.ledger_entry WHERE id = e.related_entry_id;
        PERFORM core.mark_fifo_dirty(e.product_id, COALESCE(ts, e.occurred_at));
    END IF;
END $$;

CREATE OR REPLACE FUNCTION core.trg_ledger_fifo_dirty() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE'
       AND ROW(OLD.entry_type, OLD.product_id, OLD.qty, OLD.amount, OLD.occurred_at, OLD.related_entry_id)
           IS NOT DISTINCT FROM
           ROW(NEW.entry_type, NEW.product_id, NEW.qty, NEW.amount, NEW.occurred_at, NEW.related_entry_id) THEN
        RETURN NULL;                                  -- nothing FIFO-relevant changed
    END IF;
    IF TG_OP IN ('UPDATE', 'DELETE') THEN PERFORM core.ledger_mark_dirty(OLD); END IF;
    IF TG_OP IN ('UPDATE', 'INSERT') THEN PERFORM core.ledger_mark_dirty(NEW); END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER fifo_dirty AFTER INSERT OR UPDATE OR DELETE ON core.ledger_entry
    FOR EACH ROW EXECUTE FUNCTION core.trg_ledger_fifo_dirty();

-- Cost layers = purchase-type entries; unit cost includes capitalized costs linked to them.
CREATE VIEW core.cost_layer AS
SELECT e.id          AS lot_entry_id,
       e.product_id,
       e.occurred_at AS received_at,
       e.qty         AS qty_received,
       round((-e.amount + COALESCE((SELECT -sum(x.amount)
                                      FROM core.ledger_entry x
                                      JOIN core.entry_type tx ON tx.code = x.entry_type
                                     WHERE x.related_entry_id = e.id
                                       AND tx.pnl_line = 'capitalized'
                                       AND tx.related_type = 'purchase'), 0)) / e.qty, 4) AS unit_cost
  FROM core.ledger_entry e
  JOIN core.entry_type t ON t.code = e.entry_type
 WHERE t.fifo_role = 'layer';

-- Same rules as option A: outflows consume the oldest layer received no later than the
-- outflow; restocked returns go back to the layers the related sale consumed (newest
-- first) at original cost; missing stock → shortage row.
CREATE OR REPLACE FUNCTION core.fifo_recalc(p_product_id bigint, p_from timestamptz DEFAULT '-infinity')
RETURNS int LANGUAGE plpgsql AS $$
DECLARE
    m        record;
    l        record;
    need     int;
    take     int;
    n_moves  int := 0;
BEGIN
    PERFORM pg_advisory_xact_lock(p_product_id);

    DELETE FROM core.fifo_allocation
     WHERE product_id = p_product_id AND occurred_at >= p_from;

    FOR m IN
        SELECT e.*, t.fifo_role
          FROM core.ledger_entry e
          JOIN core.entry_type t ON t.code = e.entry_type
         WHERE e.product_id = p_product_id
           AND e.occurred_at >= p_from
           AND t.fifo_role IN ('outflow', 'return')
         ORDER BY e.occurred_at, e.id
    LOOP
        n_moves := n_moves + 1;

        IF m.fifo_role = 'return' THEN
            need := m.qty;
            FOR l IN
                SELECT a.lot_entry_id, a.unit_cost, sum(a.qty) AS out_qty, max(cl.received_at) AS rcv
                  FROM core.fifo_allocation a
                  JOIN core.cost_layer cl ON cl.lot_entry_id = a.lot_entry_id
                 WHERE m.related_entry_id IS NOT NULL
                   AND (a.entry_id = m.related_entry_id
                        OR a.entry_id IN (SELECT r.id FROM core.ledger_entry r
                                           WHERE r.related_entry_id = m.related_entry_id
                                             AND r.product_id = p_product_id))
                 GROUP BY a.lot_entry_id, a.unit_cost
                HAVING sum(a.qty) > 0
                 ORDER BY max(cl.received_at) DESC, a.lot_entry_id DESC
            LOOP
                EXIT WHEN need = 0;
                take := LEAST(need, l.out_qty);
                INSERT INTO core.fifo_allocation (entry_id, lot_entry_id, product_id, qty, unit_cost, occurred_at)
                VALUES (m.id, l.lot_entry_id, p_product_id, -take, l.unit_cost, m.occurred_at);
                need := need - take;
            END LOOP;

            IF need > 0 THEN                              -- unlinked return: newest known cost
                SELECT lot_entry_id, unit_cost INTO l FROM core.cost_layer
                 WHERE product_id = p_product_id AND received_at <= m.occurred_at
                 ORDER BY received_at DESC, lot_entry_id DESC LIMIT 1;
                INSERT INTO core.fifo_allocation (entry_id, lot_entry_id, product_id, qty, unit_cost, occurred_at)
                VALUES (m.id, l.lot_entry_id, p_product_id, -need, l.unit_cost, m.occurred_at);
            END IF;

        ELSE
            need := -m.qty;
            FOR l IN
                SELECT cl.lot_entry_id, cl.unit_cost,
                       cl.qty_received - COALESCE((SELECT sum(a.qty) FROM core.fifo_allocation a
                                                    WHERE a.lot_entry_id = cl.lot_entry_id), 0) AS remaining
                  FROM core.cost_layer cl
                 WHERE cl.product_id = p_product_id
                   AND cl.received_at <= m.occurred_at
                 ORDER BY cl.received_at, cl.lot_entry_id
            LOOP
                EXIT WHEN need = 0;
                CONTINUE WHEN l.remaining <= 0;
                take := LEAST(need, l.remaining);
                INSERT INTO core.fifo_allocation (entry_id, lot_entry_id, product_id, qty, unit_cost, occurred_at)
                VALUES (m.id, l.lot_entry_id, p_product_id, take, l.unit_cost, m.occurred_at);
                need := need - take;
            END LOOP;

            IF need > 0 THEN
                INSERT INTO core.fifo_allocation (entry_id, lot_entry_id, product_id, qty, unit_cost, occurred_at)
                VALUES (m.id, NULL, p_product_id, need, NULL, m.occurred_at);
            END IF;
        END IF;
    END LOOP;

    INSERT INTO core.outbox (event_type, aggregate_type, aggregate_id, payload)
    VALUES ('cogs.recalculated', 'product', p_product_id, jsonb_build_object('from', p_from));

    RETURN n_moves;
END $$;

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

-- COGS goes into the same ledger as 'cogs' entries. Locked month → delta in first open month.
CREATE OR REPLACE FUNCTION core.post_cogs(p_period date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_target date := p_period;
BEGIN
    IF EXISTS (SELECT 1 FROM core.period_lock WHERE period = p_period) THEN
        SELECT min(g)::date INTO v_target
          FROM generate_series(p_period, p_period + interval '10 years', interval '1 month') g
         WHERE NOT EXISTS (SELECT 1 FROM core.period_lock pl WHERE pl.period = g::date);
    ELSE
        DELETE FROM core.ledger_entry
         WHERE entry_type = 'cogs' AND source = 'system_fifo'
           AND accounting_period = p_period
           AND (attributes ->> 'for_period')::date = p_period;
    END IF;

    INSERT INTO core.ledger_entry
           (entry_type, marketplace_account_id, product_id, amount, occurred_at,
            accounting_period, source, attributes)
    SELECT 'cogs', x.acc, x.product_id, x.delta,
           v_target + interval '1 month' - interval '1 second', v_target, 'system_fifo',
           jsonb_build_object('for_period', p_period, 'is_adjustment', v_target <> p_period)
      FROM (
        SELECT COALESCE(c.acc, p.acc) AS acc,
               COALESCE(c.product_id, p.product_id) AS product_id,
               COALESCE(c.amount, 0) - COALESCE(p.amount, 0) AS delta
          FROM (SELECT e.marketplace_account_id AS acc, a.product_id,
                       -sum(a.qty * a.unit_cost) AS amount
                  FROM core.fifo_allocation a
                  JOIN core.ledger_entry e ON e.id = a.entry_id
                 WHERE a.occurred_at >= p_period
                   AND a.occurred_at <  p_period + interval '1 month'
                   AND a.unit_cost IS NOT NULL
                 GROUP BY 1, 2) c
          FULL JOIN
               (SELECT marketplace_account_id AS acc, product_id, sum(amount) AS amount
                  FROM core.ledger_entry
                 WHERE entry_type = 'cogs' AND source = 'system_fifo'
                   AND (attributes ->> 'for_period')::date = p_period
                 GROUP BY 1, 2) p
            ON c.acc IS NOT DISTINCT FROM p.acc AND c.product_id = p.product_id
      ) x
     WHERE x.delta <> 0;
END $$;

-- =====================================================================
--  Semantic layer: the only things dashboards and analysts query
-- =====================================================================

-- One row per order × product: quantities from operational rows, money from report rows,
-- cost from FIFO. money_pending = sold but the financial report has not arrived yet.
CREATE VIEW mart.order_economics AS
WITH rows AS (
    SELECT e.marketplace_account_id, e.order_ref, e.product_id, e.entry_type, e.qty, e.amount, e.occurred_at,
           t.pnl_line
      FROM core.ledger_entry e
      JOIN core.entry_type t ON t.code = e.entry_type
     WHERE e.order_ref IS NOT NULL
), cost AS (
    SELECT e.marketplace_account_id, e.order_ref, e.product_id,
           sum(a.qty * a.unit_cost)  AS cogs,
           bool_or(a.lot_entry_id IS NULL) AS cogs_incomplete
      FROM core.fifo_allocation a
      JOIN core.ledger_entry e ON e.id = a.entry_id
     WHERE e.order_ref IS NOT NULL
     GROUP BY 1, 2, 3
), agg AS (
    SELECT marketplace_account_id, order_ref, product_id,
           min(occurred_at) FILTER (WHERE entry_type = 'sale')                    AS sold_at,
           COALESCE(-sum(qty) FILTER (WHERE entry_type = 'sale'), 0)              AS units_sold,
           COALESCE(sum(qty) FILTER (WHERE entry_type IN ('return', 'return_defect')), 0) AS units_returned,
           COALESCE(sum(amount) FILTER (WHERE pnl_line IN ('revenue', 'refund')), 0)    AS revenue,
           COALESCE(sum(amount) FILTER (WHERE pnl_line IN ('mp_fees', 'logistics', 'marketing')), 0) AS mp_costs,
           count(*) FILTER (WHERE pnl_line = 'revenue')                           AS revenue_rows
      FROM rows
     GROUP BY 1, 2, 3
)
SELECT g.marketplace_account_id, g.order_ref, g.product_id, g.sold_at,
       g.units_sold, g.units_returned, g.revenue, g.mp_costs,
       COALESCE(c.cogs, 0)                                     AS cogs,
       g.revenue + g.mp_costs - COALESCE(c.cogs, 0)            AS gross_profit,
       (g.units_sold > 0 AND g.revenue_rows = 0)               AS money_pending,
       COALESCE(c.cogs_incomplete, false)                      AS cogs_incomplete
  FROM agg g
  LEFT JOIN cost c USING (marketplace_account_id, order_ref, product_id);

-- Reported P&L reads the ledger, including posted COGS.
CREATE VIEW mart.pnl_monthly AS
SELECT e.accounting_period AS period, e.marketplace_account_id, t.pnl_line, sum(e.amount) AS amount
  FROM core.ledger_entry e
  JOIN core.entry_type t ON t.code = e.entry_type
 WHERE t.pnl_line NOT IN ('none', 'capitalized', 'balance')
 GROUP BY 1, 2, 3;

CREATE VIEW mart.stock_on_hand AS
SELECT e.product_id, e.warehouse_id, sum(e.qty) AS qty
  FROM core.ledger_entry e
  JOIN core.entry_type t ON t.code = e.entry_type
 WHERE t.affects_stock
 GROUP BY 1, 2;

CREATE VIEW mart.stock_valuation AS
SELECT cl.product_id, cl.lot_entry_id, cl.received_at, cl.unit_cost,
       cl.qty_received - COALESCE(sum(a.qty), 0)                  AS qty_on_hand,
       (cl.qty_received - COALESCE(sum(a.qty), 0)) * cl.unit_cost AS value
  FROM core.cost_layer cl
  LEFT JOIN core.fifo_allocation a ON a.lot_entry_id = cl.lot_entry_id
 GROUP BY cl.product_id, cl.lot_entry_id, cl.received_at, cl.unit_cost, cl.qty_received;

-- Dashboard rollup: day × shop × product × type. Refreshed after each sync / FIFO run
-- (REFRESH MATERIALIZED VIEW CONCURRENTLY), or incrementally for recent days at scale.
CREATE MATERIALIZED VIEW mart.daily_rollup AS
SELECT (e.occurred_at AT TIME ZONE 'Europe/Moscow')::date AS day,
       COALESCE(e.marketplace_account_id, 0)               AS account_key,
       COALESCE(e.product_id, 0)                           AS product_key,
       e.entry_type,
       t.pnl_line,
       sum(e.qty)    AS qty,
       sum(e.amount) AS amount,
       count(*)      AS entries
  FROM core.ledger_entry e
  JOIN core.entry_type t ON t.code = e.entry_type
 GROUP BY 1, 2, 3, 4, 5;
CREATE UNIQUE INDEX ON mart.daily_rollup (day, account_key, product_key, entry_type);

-- =====================================================================
--  Reference data
-- =====================================================================
INSERT INTO core.marketplace (id, code, name) VALUES
    (1, 'ozon', 'Ozon'),
    (2, 'wb',   'Wildberries');

INSERT INTO core.entry_type
    (code, name, pnl_line, affects_stock, fifo_role, qty_rule, amount_rule, related_type, needs_product) VALUES
    -- stock + cost layers
    ('purchase',        'Goods received from supplier', 'capitalized', true,  'layer',   'positive',  'required',  NULL,       true),
    ('adjustment_in',   'Stock surplus (stocktake)',    'capitalized', true,  'layer',   'positive',  'required',  NULL,       true),
    ('freight_in',      'Inbound freight / customs',    'capitalized', false, 'none',    'forbidden', 'required',  'purchase', true),
    -- stock outflows / inflows (quantity only; money comes from reports)
    ('sale',            'Sold and delivered',           'none',        true,  'outflow', 'negative',  'forbidden', NULL,       true),
    ('writeoff',        'Write-off',                    'none',        true,  'outflow', 'negative',  'forbidden', NULL,       true),
    ('adjustment_out',  'Stock shortage (stocktake)',   'none',        true,  'outflow', 'negative',  'forbidden', NULL,       true),
    ('return',          'Return put back to stock',     'none',        true,  'return',  'positive',  'forbidden', 'sale',     true),
    ('return_defect',   'Return not resellable',        'none',        false, 'none',    'positive',  'forbidden', 'sale',     true),
    ('transfer_out',    'Transfer between warehouses',  'none',        true,  'none',    'negative',  'forbidden', NULL,       true),
    ('transfer_in',     'Transfer between warehouses',  'none',        true,  'none',    'positive',  'forbidden', NULL,       true),
    -- money from marketplace reports
    ('revenue',         'Sales revenue (seller share)', 'revenue',     false, 'none',    'forbidden', 'required',  NULL,       false),
    ('revenue_estimate','Estimated revenue (accrual)',  'revenue',     false, 'none',    'forbidden', 'required',  NULL,       false),
    ('refund',          'Refund on return',             'refund',      false, 'none',    'forbidden', 'required',  NULL,       false),
    ('mp_commission',   'Marketplace commission',       'mp_fees',     false, 'none',    'forbidden', 'required',  NULL,       false),
    ('mp_acquiring',    'Acquiring',                    'mp_fees',     false, 'none',    'forbidden', 'required',  NULL,       false),
    ('mp_penalty',      'Fines and penalties',          'mp_fees',     false, 'none',    'forbidden', 'required',  NULL,       false),
    ('mp_logistics',    'Delivery logistics',           'logistics',   false, 'none',    'forbidden', 'required',  NULL,       false),
    ('mp_return_logistics','Return logistics',          'logistics',   false, 'none',    'forbidden', 'required',  NULL,       false),
    ('mp_storage',      'Storage',                      'logistics',   false, 'none',    'forbidden', 'required',  NULL,       false),
    ('mp_ads',          'Marketplace advertising',      'marketing',   false, 'none',    'forbidden', 'required',  NULL,       false),
    ('mp_payout',       'Payout to bank account',       'balance',     false, 'none',    'forbidden', 'required',  NULL,       false),
    -- own expenses and system postings
    ('opex',            'Operating expense',            'opex',        false, 'none',    'forbidden', 'required',  NULL,       false),
    ('cogs',            'Cost of goods sold (FIFO)',    'cogs',        false, 'none',    'forbidden', 'required',  NULL,       false);
