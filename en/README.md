# Inventory Accounting & Financial Analytics — Core Design

[Short version](README_SHORT.md) · [По-русски](../ru/README.md) · [All versions](../README.md)

| File | Content |
|---|---|
| [README_SHORT.md](README_SHORT.md) | Architecture and worked FIFO example at a glance |
| [schema.sql](schema.sql) | **Option A — typed tables**. PostgreSQL DDL, FIFO engine and analytics views |
| [demo.sql](demo.sql) · [Output](demo_output.txt) | Option A worked example |
| [schema_2.sql](schema_2.sql) | **Option B — single ledger**. PostgreSQL DDL, FIFO engine and analytics views |
| [demo_2.sql](demo_2.sql) · [Output](demo_2_output.txt) | Option B applied to the same scenario |

**Scope of the SQL examples**

The architecture describes the intended system. The SQL files demonstrate the data model, FIFO calculations and reports. The connectors, scheduler, reconciliation and event relay are design proposals. Four limits matter when interpreting the examples.

- Both options protect closed months only when posting COGS through `post_cogs()`. A late fee or revenue edit can still change a closed month’s P&L.
- The raw archive stores distinct payloads per source key. If a quantity changes from 8 to 7 and back to 8, the final observation has the same hash as the first and is lost.
- In demo A the late purchase adds a lot without a receipt movement. The lots show six units left, while the movement ledger totals one.
- In B the natural key includes `entry_type`. Reclassifying a restocked return as defective can count it twice. The link check verifies the related type but does not check the product or cap the returned quantity.

**Contents**
1. [Two design options](#1-two-design-options)
2. [Terminology](#2-terminology)
3. [Architecture](#3-architecture-shared)
4. [FIFO and retroactive changes](#4-fifo-and-retroactive-changes-shared)
5. [Ozon and Wildberries integration](#5-ozon-and-wildberries-integration-shared)
6. [Adding modules without reworking the core](#6-adding-modules-without-reworking-the-core-shared)
7. [Option A — typed tables](#7-option-a--typed-tables-schemasql)
8. [Option B — single ledger](#8-option-b--single-ledger-schema_2sql)
9. [Rationale for the technical choices](#9-rationale-for-the-technical-choices)
10. [Running the examples](#10-running-the-examples)

---

## 1. Two design options

### Context

- **Shops.** Shop_1 is an Ozon seller account and Shop_2 is a Wildberries seller account. Either marketplace can have any number of shops.
- **Same product, different IDs and prices.** One product can be listed in many shops under different marketplace IDs, at a different price in each shop.
- **Inputs.** The system receives purchases, sales, returns and expenses. COGS uses FIFO, and marketplace data can change retroactively.

### Shared foundation

Both options share the same accounting model and processing pipeline.

1. **One product, many listings.** A *product* is the internal SKU. A *listing* is that product in one shop, and it carries all of that shop's external IDs (Ozon `offer_id` / `sku`, WB `nmID` / `chrtID` / barcode). Every incoming fact is resolved to a product through the listing.
2. **Each purchase is a cost layer.** Buying the same product three times at three prices gives three layers. FIFO consumes the oldest layer first.
3. **FIFO results are derived and can be rebuilt.** A retroactive change moves a per-product *watermark* back in time, and the product's FIFO allocations are rebuilt from that point.
4. **Raw → core → mart layers.** Marketplace payloads are stored unchanged and versioned. The core holds clean facts written idempotently. Dashboards read marts.
5. **Period closing.** The policy calls for late corrections in the first open month. The SQL implements this policy for COGS.
6. **Platform.** PostgreSQL, a modular monolith, one connector per marketplace, and a transactional outbox for module events.

### The difference: how facts are stored

- **Option A — typed tables (`schema.sql`).** Each kind of fact has its own table: orders and order lines, returns, receipts and cost layers, stock movements, and money lines. Relationships are foreign keys, and a sale is linked to its money when the money is written.
- **Option B — single ledger (`schema_2.sql`).** Every event that moves stock or money is one row in `ledger_entry`, and its meaning comes from `entry_type`. A trigger applies the rules for each type. A sale's quantity row and its money rows share an order reference and are matched when read.

| | Option A — typed tables | Option B — single ledger |
|---|---|---|
| Core tables | 22 | 14 (+1 optional `ops.order_status`) |
| One sale is stored as | Order + order line, a stock movement, money lines (+ return rows) | One `sale` entry (quantity) + money entries with the same `order_ref` |
| Sale ↔ money matching | On write (money lines reference the order line) | On read (`GROUP BY order_ref` in a mart view) |
| New marketplace fee type | `INSERT` into `fin_category` | `INSERT` into `entry_type` |
| New kind of stock event | New `movement_type` value (schema change) | `INSERT` into `entry_type` |
| Integrity | Typed columns and foreign keys | Per-type rules in a trigger + one write function |
| Order lifecycle (cancelled, in transit, bought out) | `sale_order.status` | Separate `ops.order_status`, outside the accounting core |
| Sale of a not-yet-matched listing | Saved against the listing | Waits in the raw layer until the listing is matched |
| Dashboards | Marts built from joins across several tables | Marts built from one table + a daily rollup |
| Large volumes | Several medium-sized tables | One large table partitioned by month |
| Verified | `demo.sql` | `demo_2.sql`: matching FIFO, P&L and lot valuation results |

### Recommendation

**Option B** fits this task better. The product is mainly accounting and analytics, and marketplaces keep adding fee and operation types. Option B depends on three parts being treated as core, not optional:
- the per-type validation rules,
- one idempotent write path (`upsert_entry`),
- a curated mart layer that dashboards and analysts read instead of the raw ledger.

| Choose **A** when… | Choose **B** when… |
|---|---|
| Operational screens (order cards, return processing) are a big part of the product | The product is mainly accounting and analytics |
| Many type-specific fields must be validated and filtered | New fee and operation types appear often |
| Several teams write ad-hoc SQL against the core | All reads go through a curated mart layer |
| The order lifecycle is a core concern | Order status can live in a side module |

Sections 3–6 apply to both options. [Section 7](#7-option-a--typed-tables-schemasql) presents Option A. [Section 8](#8-option-b--single-ledger-schema_2sql) covers Option B and its trade-offs.

---

## 2. Terminology

The same terms are used in this document, in both schemas and in both demos.

| Term | Meaning | Option A | Option B |
|---|---|---|---|
| **Marketplace** | Ozon, Wildberries, … | `marketplace` | `marketplace` |
| **Shop** | One seller account on a marketplace (Shop_1 = Ozon, Shop_2 = WB) | `marketplace_account` | `marketplace_account` |
| **Product** | Internal SKU, the unit of stock and cost | `product` | `product` |
| **Listing** | A product as it appears in one shop. Carries external IDs and `units_per_listing` (multipacks) | `product_listing`, `listing_identifier` | same |
| **Order reference** | The marketplace's order key: Ozon `posting_number`, WB `srid` | `sale_order.external_order_id` | `ledger_entry.order_ref` |
| **Cost layer** (lot) | One purchase of one product at one unit cost | `inventory_lot` | `purchase` entry, exposed as view `core.cost_layer` |
| **Landed cost** | Purchase price + capitalized freight and customs | `landed_cost_allocation` → `unit_landed_cost` | `freight_in` entries linked to the purchase |
| **Stock movement** | A signed quantity change in product units | `inventory_movement` | Entry whose type has `affects_stock` |
| **Money line** | A signed amount from a marketplace report, an expense or a system posting | `fin_transaction` | Entry with `amount` |
| **Category / entry type** | The meaning of a money line or entry, and its P&L line | `fin_category` | `entry_type` |
| **FIFO allocation** | Which cost layer each sold or returned unit came from | `cogs_allocation` | `fifo_allocation` |
| **Shortage** | Units sold with no known stock; the allocation has no cost layer until the purchase is entered | `lot_id IS NULL` | `lot_entry_id IS NULL` |
| **Watermark** | The earliest time from which a product's FIFO must be rebuilt | `fifo_dirty` | `fifo_dirty` |
| **Period lock** | A closed month; later corrections go to the first open month | `period_lock` | `period_lock` |
| **Raw record** | A versioned copy of an API payload | `raw.api_record` | `raw.api_record` |
| **Mart** | A read model for dashboards and analysts | `mart.*` views | `mart.*` views + `mart.daily_rollup` |

The financial categories shared by both options are `revenue`, `refund`, `mp_commission`, `mp_acquiring`, `mp_penalty`, `mp_logistics`, `mp_return_logistics`, `mp_storage`, `mp_ads`, `mp_payout`, `freight_in`, `opex`, `cogs`. Option B adds stock types (`purchase`, `sale`, `return`, `return_defect`, `writeoff`, `adjustment_in` / `adjustment_out`, `transfer_in` / `transfer_out`) and `revenue_estimate`.

---

## 3. Architecture (shared)

```mermaid
flowchart LR
    subgraph SRC["Sources"]
        OZ["Ozon Seller API"]
        WB["Wildberries API"]
        MAN["Manual / CSV<br/>purchases, expenses"]
        EXT["Future: 1C, bank,<br/>other marketplaces"]
    end

    subgraph INT["Integration layer (anti-corruption)"]
        SCH["Scheduler<br/>per shop x stream"]
        OZC["Ozon connector"]
        WBC["WB connector"]
        RAW[("raw.api_record<br/>versioned payloads")]
        NORM["Normalizer<br/>ID mapping + idempotent upsert"]
    end

    subgraph CORE["Core (PostgreSQL core.*)"]
        CAT["Catalog:<br/>products, listings, IDs"]
        FACTS[("Facts: purchases, sales,<br/>returns, stock, money<br/>A: typed tables<br/>B: ledger_entry")]
        FIFO["FIFO engine<br/>watermark recalc"]
        LOCK["Period locks<br/>COGS posting"]
        OUT[("Outbox")]
    end

    subgraph USE["Consumers"]
        BUS{{"Event bus"}}
        MART[("Marts: P&L,<br/>unit economics, stock")]
        API["Core API"]
        BI["BI / dashboards"]
        MOD["Plug-in modules"]
    end

    SCH --> OZC & WBC
    OZ --> OZC --> RAW
    WB --> WBC --> RAW
    RAW --> NORM
    EXT -.->|new connector| RAW
    MAN --> API
    NORM --> CAT & FACTS
    API --> CAT & FACTS
    FACTS --> FIFO --> LOCK --> FACTS
    CAT & FACTS & FIFO --> OUT --> BUS --> MOD
    FACTS & FIFO --> MART --> BI
    API --> MOD
```

**Deployment.** Start as a modular monolith: one service and one PostgreSQL database, with a separate schema per layer. The API, sync workers, normalizer, FIFO worker and outbox relay are process types of the same codebase. Each module owns its tables and modules talk through events, so a module can be split out later without changing the data model.

---

## 4. FIFO and retroactive changes (shared)

| Event | Behaviour |
|---|---|
| Sale / write-off | Consume the oldest cost layer with remaining stock that was received *no later than* the event |
| Not enough stock (purchase not entered yet) | Shortage allocation without a cost layer. The sale is flagged `cogs_incomplete` and fixed automatically when the purchase is entered |
| Restocked return | Units go back into the cost layers the original sale consumed (newest first), at the **original** cost |
| Defective / lost return | No stock effect. The cost stays expensed, and the refund and return logistics arrive as money lines |
| Return with no link to its sale | Goes back at the cost of the newest layer received before the return |
| Retroactive change to any cost layer, stock event or capitalized freight | A trigger moves the product's watermark back to the earliest affected time. The worker deletes allocations from that point and replays events in `(occurred_at, id)` order |
| Closed month affected | `post_cogs()` posts only the *difference*, in the first open month, tagged `for_period` |

Recalculation runs per product under an advisory lock, so FIFO workers run in parallel without conflicts.

**Worked example** (`demo.sql` and `demo_2.sql` give the same numbers):
1. The seller receives 10 mugs at ₽100 each and another 10 at ₽120. Shop_1 (Ozon) sells 14 and Shop_2 (WB) sells 8. Two mugs from one WB order come back into stock. January closes with ₽2,200 in cost of goods sold (COGS).
2. In February the seller records a late receipt dated 3 January for 5 mugs at ₽80. WB corrects a sale from 8 units to 7.
3. FIFO is recalculated from 3 January. Corrected COGS is ₽1,880.
4. January’s COGS postings remain unchanged. The February adjustment is +₽320 (+₽220 for Shop_1 and +₽100 for Shop_2). The remaining six mugs are valued at ₽720.

---

## 5. Ozon and Wildberries integration (shared)

### Pipeline (the same for every marketplace)

1. **Scheduler.** Creates one job per *(shop, stream)*. Streams are small units such as `ozon.postings_fbo`, `ozon.postings_fbs`, `ozon.returns`, `ozon.finance_transactions`, `ozon.catalog`, `wb.orders`, `wb.sales`, `wb.report_detail` (sales report details), `wb.cards` and `wb.stocks`. Rate limits apply per seller account, so each shop has its own limit, and scheduling is fair so one large shop can't hold up the others.
2. **Connector.** Fetches a time window, handling auth, pagination, rate limits, retries with backoff, and splitting windows to fit API limits. It writes payloads to `raw.api_record` with a content hash. A new hash for that record creates a new raw version. The current key does not capture a return to a previous hash.
3. **Look-back window.** Each run re-reads `[cursor − lookback, now]`. The look-back is set per stream: around 7 days for orders, and 30–90 days for finance data. This can catch retroactive changes within the window. Weekly and monthly reports are re-read until the marketplace marks them final.
4. **Normalizer.** Converts marketplace payloads into canonical facts:
   - resolves external IDs to listings and products,
   - converts listing units to product units,
   - maps marketplace operation types to category / entry type codes, using a mapping table per marketplace,
   - updates records by source key and increments `source_version` on changes. For B, the key includes `(source, shop, external_id, entry_type)`.

   Changed stock facts move the FIFO watermark automatically. Payloads that fail (an unknown operation type, or an unmatched listing in Option B) keep `normalize_error` and are retried, so the sync itself never stops.
5. **Reconciliation.** A nightly check compares system stock with the marketplace stock API, and money lines with marketplace payouts. Any difference becomes an alert, never a silent fix.

Quantity comes from the operational feed (orders/sales), and money from the financial report (Ozon finance transactions, WB realization report). This keeps the quantity feed from duplicating the revenue in the financial report.

### Marketplace specifics, isolated in connectors

| | Ozon Seller API | Wildberries API |
|---|---|---|
| Auth | `Client-Id` + `Api-Key` headers per shop | Token per shop, scoped by API category (content, statistics, finance …) |
| Orders / sales | Posting lists (FBO and FBS separately); order reference = `posting_number` | Orders and sales feeds; order reference = `srid` |
| Money | Finance transaction list: each operation has an `operation_id` and a breakdown by service | Detailed sales reports use `rrdId` for a report line, covering sales, returns, logistics, penalties and storage |
| Identifiers | `offer_id`, `product_id`, `sku` | `nmID`, `chrtID`, barcode, `vendorCode` |
| Particularities | Limits on request windows and cursor or offset pagination | Method-specific rate limits. Daily and weekly reports can be corrected later |

A WB card ID (`nmID`) can cover multiple sizes. Where the SKU is size-specific, the connector must resolve `chrtID` or a size barcode and keep ambiguous card-level records pending. The prototype lookup maps each identifier to one listing. [WB identifier guide](https://dev.wildberries.ru/knowledge-base/articles/01a10373-5002-714f-a3f6-e360746c9076) · [WB sales report guide](https://dev.wildberries.ru/knowledge-base/articles/01a20b21-e05e-7cbf-89e4-8ac1dac520aa)

The core receives canonical facts. Endpoint versions are pinned inside each connector, because both vendors deprecate API versions regularly. Upgrading a version only touches the connector.

**Connector contract** (the same for every marketplace):

```text
interface MarketplaceConnector {
  streams(): StreamSpec[]                       // name, natural key, default lookback, rate limit
  fetch(shop, stream, window, cursor) -> AsyncIterator<RawRecord>, nextCursor
  normalize(stream, payload) -> CanonicalFact[] // ListingFact | SaleFact | ReturnFact | MoneyFact | StockFact
}
```

`CanonicalFact` is the boundary between connectors and the core. Option A writes it to typed tables and Option B to `ledger_entry`, so connectors are identical in both options.

**Adding a shop** is configuration, not code: a row in `marketplace_account` plus its credentials in the secrets vault. Sync jobs for its streams start automatically.

---

## 6. Adding modules without reworking the core (shared)

| Mechanism | What it enables |
|---|---|
| **Connector interface + raw layer** | A new marketplace or source (Yandex Market, own site, 1C, bank statements) is one connector plus rows in `marketplace` and the operation-type mapping. The core doesn't change |
| **Domain events (transactional outbox)** | Events such as `cogs.recalculated` (emitted by the FIFO engine in both schemas), `period.locked`, and fact-change events (A: `sale_item.upserted`, `lot.created`; B: `entry.upserted`). Modules (repricing, demand forecasting, ad analytics, tax, alerts) subscribe to them, own their own schema, and never write to `core.*` |
| **Data-driven types** | A new fee or expense type is one `INSERT` into the category / entry type table. Extra dimensions go in `attributes jsonb`; a frequently used one is promoted to a column through an additive migration |
| **Read models** | Analytics modules build their own marts and materialized views from core facts and events. Core tables stay focused on writes |
| **Additive-only core migrations** | Columns and tables are only added, never repurposed, so older modules keep working |
| **Versioned core API** | External modules and the UI use the API and events, not direct table access |

Examples:
- **Kits / bundles:** a `listing_component(listing_id, product_id, qty)` table that the normalizer uses to split a sale into its components. FIFO doesn't change.
- **Listing price history** (for repricing and price analytics): a `listing_price(listing_id, valid_from, valid_to, list_price, sale_price)` table, fed from the marketplaces' price APIs.
- **Several legal entities:** a `legal_entity` table linked to shops and purchases, with FIFO keyed by (legal entity, product).
- **Per-warehouse FIFO:** add the warehouse to the cost-layer selection.

---

## 7. Option A — typed tables (`schema.sql`)

### Entities

| Area | Table | Purpose |
|---|---|---|
| Channels | `marketplace`, `marketplace_account` | Marketplaces and shops (credentials kept in a vault) |
| | `warehouse` | Own warehouse, marketplace FBO/FBW warehouses |
| Catalog | `product` | Product: internal SKU |
| | `product_listing` | Listing in one shop; `units_per_listing` for multipacks; `product_id` NULL until matched |
| | `listing_identifier` | (shop, id_type, value) → listing; resolves any external ID |
| Purchasing | `supplier`, `purchase_order`, `purchase_order_line` | What was ordered and at what price (`fx_rate` for foreign currency) |
| | `inventory_receipt` | Goods physically received (date, warehouse) |
| | `inventory_lot` | Cost layer: product, qty, purchase cost, landed cost, received_at |
| Sales | `sale_order`, `sale_item` | Order (by order reference) and its lines, each pointing to a listing |
| | `sale_return` | Return with disposition: restock / defect / lost / pending |
| Stock | `inventory_movement` | Stock movements: one signed row per receipt, sale, return, write-off, adjustment or transfer |
| | `cogs_allocation` | FIFO allocations: movement × cost layer × qty × unit cost |
| | `fifo_dirty` | Watermark per product |
| Money | `fin_category` | Categories mapped to P&L lines |
| | `fin_transaction` | Money lines (marketplace reports, manual expenses, COGS postings) with optional dimensions: shop, order, order line, return, product, receipt |
| | `landed_cost_allocation` | Freight/customs money lines spread over cost layers |
| | `period_lock` | Closed months |
| Platform | `raw.sync_state`, `raw.sync_run`, `raw.api_record` | Sync cursors, run log, raw records |
| | `core.outbox` | Domain events |
| Marts | `mart.sale_item_economics`, `mart.pnl_monthly`, `mart.stock_valuation` | Unit economics per order line, reported P&L, stock value by cost layer |

### ERD

```mermaid
erDiagram
    MARKETPLACE ||--o{ MARKETPLACE_ACCOUNT : "has shops"
    MARKETPLACE_ACCOUNT ||--o{ PRODUCT_LISTING : lists
    PRODUCT |o--o{ PRODUCT_LISTING : "sold as"
    PRODUCT_LISTING ||--|{ LISTING_IDENTIFIER : "known by"

    SUPPLIER ||--o{ PURCHASE_ORDER : supplies
    PURCHASE_ORDER ||--|{ PURCHASE_ORDER_LINE : contains
    INVENTORY_RECEIPT ||--|{ INVENTORY_LOT : creates
    PURCHASE_ORDER_LINE |o--o{ INVENTORY_LOT : "received as"
    PRODUCT ||--o{ INVENTORY_LOT : "cost layers"

    MARKETPLACE_ACCOUNT ||--o{ SALE_ORDER : receives
    SALE_ORDER ||--|{ SALE_ITEM : contains
    PRODUCT_LISTING ||--o{ SALE_ITEM : "sold via"
    SALE_ITEM |o--o{ SALE_RETURN : "returned as"

    PRODUCT ||--o{ INVENTORY_MOVEMENT : moves
    INVENTORY_LOT ||..o| INVENTORY_MOVEMENT : "source: receipt"
    SALE_ITEM ||..o| INVENTORY_MOVEMENT : "source: sale"
    SALE_RETURN ||..o| INVENTORY_MOVEMENT : "source: return"
    INVENTORY_MOVEMENT ||--o{ COGS_ALLOCATION : "costed by"
    INVENTORY_LOT |o--o{ COGS_ALLOCATION : "consumed by"

    FIN_CATEGORY ||--o{ FIN_TRANSACTION : classifies
    MARKETPLACE_ACCOUNT |o--o{ FIN_TRANSACTION : "charged to"
    SALE_ITEM |o--o{ FIN_TRANSACTION : "revenue and fees"
    FIN_TRANSACTION ||--o{ LANDED_COST_ALLOCATION : "capitalized"
    INVENTORY_LOT ||--o{ LANDED_COST_ALLOCATION : "absorbs"

    MARKETPLACE_ACCOUNT ||--o{ SYNC_STATE : syncs
    SYNC_RUN ||--o{ API_RECORD : fetched

    PRODUCT {
        bigint id PK
        text sku UK
        text name
        jsonb attributes
    }
    PRODUCT_LISTING {
        bigint id PK
        int marketplace_account_id FK
        bigint product_id FK "NULL until matched"
        int units_per_listing
    }
    LISTING_IDENTIFIER {
        int marketplace_account_id PK
        text id_type PK "ozon_offer_id, wb_nm_id, barcode"
        text value PK
        bigint listing_id FK
    }
    INVENTORY_LOT {
        bigint id PK
        bigint product_id FK
        int qty_received
        numeric unit_purchase_cost
        numeric unit_landed_cost
        timestamptz received_at "FIFO order"
    }
    SALE_ITEM {
        bigint id PK
        bigint sale_order_id FK
        bigint listing_id FK
        int qty
        numeric price
        timestamptz sold_at
    }
    INVENTORY_MOVEMENT {
        bigint id PK
        bigint product_id FK
        text movement_type
        int qty "signed"
        timestamptz occurred_at
        text source_type UK
        bigint source_id UK
    }
    COGS_ALLOCATION {
        bigint id PK
        bigint movement_id FK
        bigint lot_id FK "NULL = shortage"
        int qty "negative for returns"
        numeric unit_cost
    }
    FIN_TRANSACTION {
        bigint id PK
        text source UK
        text external_id UK
        text category_code FK
        numeric amount "signed"
        date accounting_period
        bigint sale_item_id FK
        bigint product_id FK
    }
    API_RECORD {
        bigint id PK
        text stream
        text entity_key
        jsonb payload
        bytea payload_hash
    }
```

### How receipts, products, sales and money link together

```mermaid
flowchart LR
    POL["purchase_order_line<br/>10 pcs @ 100"] --> LOT["inventory_lot<br/>cost layer"]
    REC["inventory_receipt<br/>date, warehouse"] --> LOT
    FRT["fin_transaction<br/>freight_in"] -- "landed_cost_allocation" --> LOT
    LOT --> PRD["product<br/>MUG-001"]
    ID1["listing_identifier<br/>Ozon offer_id"] --> L1["listing in Shop_1"]
    ID2["listing_identifier<br/>WB nmID"] --> L2["listing in Shop_2"]
    L1 & L2 --> PRD
    SI["sale_item"] --> L1
    SI --> MV["inventory_movement<br/>sale, -4"]
    MV --> ALLOC["cogs_allocation<br/>4 x layer 1 @ 100"]
    ALLOC --> LOT
    FEE["fin_transaction<br/>revenue, commission, logistics"] --> SI
    ALLOC -- "post_cogs()" --> COGS["fin_transaction<br/>cogs"]
```

- **Product ↔ shops.** An incoming external ID resolves through `listing_identifier` to a listing, and the listing resolves to a product. An unknown ID auto-creates a listing with `product_id = NULL`. The sale is still saved against the listing and appears in a "needs matching" queue. Once it's matched, FIFO is recalculated.
- **Receipt → stock → sale.** Each receipt line becomes a cost layer. Sales, returns and write-offs become stock movements in product units (`qty × units_per_listing`). The FIFO engine links each outflow to cost layers in `cogs_allocation`.
- **Money.** Marketplace report lines, manual expenses and COGS postings are all `fin_transaction` rows. Each carries as many dimensions as its source provides: a commission attaches to an order line, while storage attaches only to a shop and product. The P&L is one `GROUP BY`.
- **Source of truth for revenue.** Revenue comes from the marketplace financial report, not the order price. The order price is operational data; the report is what the marketplace actually settles.
- **Polymorphic movement source.** `inventory_movement.source_type / source_id` keeps one stock table for all document types. The cost is that there's no database-level FK to the source; integrity comes from the normalizer and a uniqueness constraint.

---

## 8. Option B — single ledger (`schema_2.sql`)

### Structure

Every event that moves stock or money is one row in `core.ledger_entry`: purchases, sales, returns, write-offs, transfers, marketplace fees, expenses, payouts and COGS postings. `core.entry_type` gives each row its meaning (P&L line, stock effect, FIFO role) and its validation rules.

| Compared with Option A | |
|---|---|
| Replaced by `ledger_entry` | `sale_order`, `sale_item`, `sale_return`, `inventory_receipt`, `inventory_lot`, `inventory_movement`, `fin_transaction`, `landed_cost_allocation` |
| Reshaped | `fin_category` → `entry_type` (adds stock, FIFO and validation rules); `cogs_allocation` → `fifo_allocation`; cost layers become a view (`core.cost_layer`) |
| Added | `ledger_key` (idempotency registry), `ops.order_status` (optional, outside the core) |
| Moved out of the core | `purchase_order(_line)`: procurement documents go to a module; a `purchase` entry carries supplier, quantity and cost |
| Unchanged | Channels, catalog and ID mapping, raw layer, watermark, period locks, outbox |
| Marts | `mart.order_economics` (with `money_pending`), `mart.pnl_monthly`, `mart.stock_on_hand`, `mart.stock_valuation`, `mart.daily_rollup` |

`demo_2.sql` runs the same scenario as `demo.sql`. Both produce the same FIFO costs, P&L, adjustments and lot valuation. These edge cases were also tested:
- Freight linked to a purchase recalculates that layer's cost.
- A link to the wrong entry type is rejected.
- A sale moved to another month moves between partitions and is recalculated.
- Re-sending an unchanged record does nothing.

### ERD

```mermaid
erDiagram
    MARKETPLACE ||--o{ MARKETPLACE_ACCOUNT : "has shops"
    MARKETPLACE_ACCOUNT ||--o{ PRODUCT_LISTING : lists
    PRODUCT |o--o{ PRODUCT_LISTING : "sold as"
    PRODUCT_LISTING ||--|{ LISTING_IDENTIFIER : "known by"
    ENTRY_TYPE ||--o{ LEDGER_ENTRY : "gives meaning"
    MARKETPLACE_ACCOUNT |o--o{ LEDGER_ENTRY : shop
    PRODUCT |o--o{ LEDGER_ENTRY : product
    PRODUCT_LISTING |o--o{ LEDGER_ENTRY : listing
    SUPPLIER |o--o{ LEDGER_ENTRY : purchases
    LEDGER_ENTRY |o..o{ LEDGER_ENTRY : "related (return to sale, freight to purchase)"
    LEDGER_KEY ||..|| LEDGER_ENTRY : "natural key"
    LEDGER_ENTRY ||..o{ FIFO_ALLOCATION : "costed (sale, return)"
    LEDGER_ENTRY |o..o{ FIFO_ALLOCATION : "cost layer (purchase)"
    MARKETPLACE_ACCOUNT ||--o{ ORDER_STATUS : "ops, optional"
    MARKETPLACE_ACCOUNT ||--o{ SYNC_STATE : syncs
    SYNC_RUN ||--o{ API_RECORD : fetched

    LEDGER_ENTRY {
        bigint id PK
        timestamptz occurred_at PK "partition key"
        text entry_type FK
        int marketplace_account_id FK
        bigint product_id FK
        int qty "signed, NULL if not counted"
        numeric amount "signed, NULL if money comes later"
        date accounting_period
        text order_ref "posting_number / srid"
        bigint related_entry_id
        text source
        text external_id
        int source_version
        jsonb attributes
    }
    ENTRY_TYPE {
        text code PK
        text pnl_line
        boolean affects_stock
        text fifo_role "layer, outflow, return, none"
        text qty_rule
        text amount_rule
        text related_type
        boolean needs_product
        text owner
    }
    LEDGER_KEY {
        text source PK
        int account_key PK
        text external_id PK
        text entry_type PK
        bigint entry_id
    }
    FIFO_ALLOCATION {
        bigint entry_id
        bigint lot_entry_id "NULL = shortage"
        int qty "negative for returns"
        numeric unit_cost
    }
```

### How receipts, products, sales and money link together

```mermaid
flowchart LR
    PUR["purchase entry<br/>+10, -1000"] --> CL["core.cost_layer<br/>unit cost 100"]
    FRT["freight_in entry"] -- "related_entry_id" --> PUR
    CL --> PRD["product<br/>MUG-001"]
    ID1["listing_identifier<br/>Ozon offer_id"] --> L1["listing in Shop_1"]
    ID2["listing_identifier<br/>WB nmID"] --> L2["listing in Shop_2"]
    L1 & L2 --> PRD
    SALE["sale entry, -4<br/>order_ref 0001-OZ"] --> L1
    SALE --> FA["fifo_allocation<br/>4 x layer 1 @ 100"]
    FA --> CL
    MON["revenue, commission,<br/>logistics entries<br/>order_ref 0001-OZ"] -.-|same order_ref| SALE
    FA -- "post_cogs()" --> COGS["cogs entry"]
```

### Example entries for a WB order

The purchase and the aggregate COGS posting provide context. Neither row carries the order reference.

| entry_type | qty | amount | order_ref | related_entry_id | source |
|---|---|---|---|---|---|
| purchase | +10 | −1 200.00 | | | manual |
| sale | −7 | | srid-WB-1 | | wb_api (sales feed) |
| revenue | | +3 120.00 | srid-WB-1 | | wb_api (realization report) |
| mp_commission | | −624.00 | srid-WB-1 | | wb_api |
| mp_logistics | | −400.00 | srid-WB-1 | | wb_api |
| return | +2 | | srid-WB-1 | → sale | wb_api |
| refund | | −780.00 | srid-WB-1 | | wb_api |
| cogs | | −500.00 | | | system_fifo |

`entry_type` rejects a `sale` row that carries an amount and a money row that carries a quantity. That enforces the rule from section 5: quantity from the operational feed, money from the financial report.

### Advantages

1. **One fact table and write path.** External data enters the ledger through `core.upsert_entry`. The mart groups matching entries by shop, order and product.
2. **New event types without migrations.** A new fee or stock adjustment that fits existing rules takes one `INSERT` into `entry_type`.
3. **Simple aggregation.** P&L, stock and money by shop or product are each one `GROUP BY` filtered by type flags. The long format (one row per type) is what BI tools prefer.
4. **One mechanism for retroactive edits.** Stock changes use a shared upsert and FIFO queue. Period locks currently apply to COGS postings.
5. **Analytics-friendly at scale.** Append-mostly, one schema, partitioned by month. It's easy to copy into a column-store database such as ClickHouse, to archive by detaching old months, and to index once for every type.
6. **Cash and accruals in one place.** Revenue estimates, actuals, COGS postings and payouts are all entries, so reconciling against payouts is a filter, not a join.

### Disadvantages and mitigations

| # | Disadvantage | Impact | Mitigation (in `schema_2.sql` unless noted) |
|---|---|---|---|
| 1 | **A type dictionary defines what each row means** | Ad-hoc queries go wrong: summing `qty` across non-stock types, counting estimates with actuals, sign mistakes | `entry_type` flags (`affects_stock`, `pnl_line`, `fifo_role`). Dashboards and analysts query only `mart.*`, with no direct grant on `core.ledger_entry`. Regression tests on mart totals |
| 2 | **Weaker per-type integrity** (nullable columns, `jsonb` attributes) | Bad rows from a connector bug can get in silently | `trg_validate_entry`: quantity presence and sign, amount presence, required product and type of a supplied related entry. Frequently filtered attributes are promoted to columns through additive migrations |
| 3 | **Two feeds describe the same sale** (WB sales feed + realization report) | Double counting | Quantity from the operational feed, money from the financial report, enforced by `qty_rule` / `amount_rule` |
| 4 | **Sale and money are matched on read** | "Sold, money pending" must be computed; per-order reports need a pivot | `mart.order_economics` groups by shop, order and product and exposes `money_pending`. The normalizer fills `order_ref` and `product_id` on order-level money rows. `revenue_estimate` entries (and their reversals) support provisional reporting. When using estimates, check for the arrival of actual revenue separately |
| 5 | **No order lifecycle** (ordered → cancelled / in transit / bought out) | Buyout rate, cancellations and stock in transit aren't in the ledger | `ops.order_status`: current status per order, outside the accounting core, fed from the raw orders stream |
| 6 | **Partitioning breaks global uniqueness and foreign keys into the ledger** | Idempotency by natural key, and FKs from `related_entry_id` and `fifo_allocation`, can't be enforced by the table itself | `core.ledger_key` + `core.upsert_entry()` as the only write path for external data. Related links are checked by the trigger. Allocations are cleaned up by FIFO recalculation instead of cascading deletes |
| 7 | **One large, busy table** | Index bloat, VACUUM pressure, long index builds | Monthly partitions (`ensure_ledger_partitions`, run ahead by a scheduled job), autovacuum tuned per partition, indexes built per partition with `CONCURRENTLY`, closed years detached and archived, heavy analytics in a column-store database |
| 8 | **Dashboards over the raw ledger are slow** | Hundreds of millions of rows scanned per chart | `mart.daily_rollup` (day × shop × product × type), refreshed concurrently after each sync or FIFO run. At scale, refresh recent days incrementally or move the rollup to ClickHouse |
| 9 | **Entry types multiply and drift in meaning** | Two codes for one thing, or one code meaning different things over time | `owner` column, changes through reviewed migrations, codes never repurposed (only added or deprecated), mart tests that fail on unknown types |
| 10 | **In-place correction vs. append-only** | Updates complicate copying to a column-store database; appending reversals adds rows | The core updates in place with `source_version`, and distinct payloads stay in `raw.api_record`. The column-store copy keeps the latest version per id (e.g. ClickHouse ReplacingMergeTree). COGS corrections for closed months use delta entries |
| 11 | **Unmatched listings block stock rows** (`needs_product`) | A sale of a not-yet-matched listing can't be written yet | The raw record keeps `normalize_error` and appears in an "unmatched listings" queue. Matching the listing re-runs normalization of its pending records |
| 12 | **Cost layers are computed, not stored** (`core.cost_layer` view) | FIFO reads are slightly heavier than from a dedicated table | Recalculation runs per product, so the work stays small. If profiling shows a hotspot, cache layer costs in a small trigger-maintained table |

### Scale estimate

As an illustration: 100 shops × 1,000 orders/day × ~8 entries per order is about 800k entries/day, or roughly 300M/year. Option A stores the same facts spread over several tables, so the total volume is similar. Option B concentrates it in one table, which is why partitioning, the daily rollup and a column-store copy are part of its design.

---

## 9. Rationale for the technical choices

| Decision | Why | Trade-off |
|---|---|---|
| **PostgreSQL** | ACID for money, `numeric` for exact amounts, JSONB for raw payloads, partitioning, mature tooling | Heavy analytics on large volumes may later move to ClickHouse, fed from the outbox or marts |
| **Raw / core / mart layers** | Raw payloads can be replayed after a mapping fix. The core stays clean and idempotent. Marts can change freely | More storage, reduced by hash deduplication and monthly partitions |
| **Immutable, hashed raw records** | Stored payloads can be normalized again without spending API calls | — |
| **Natural-key upserts** | Receiving the same data under a stable key avoids duplicate writes | Natural keys must be chosen carefully per stream |
| **FIFO as derived data + watermark** | Retroactive edits are normal for marketplaces. Rebuilding from the earliest change is simple and deterministic, and cheap because it covers one product from one date | Work grows with history after the watermark; a snapshot of layer balances per locked month can cap it |
| **Per-product advisory lock + queue** | Parallel FIFO workers never conflict, and different products run concurrently | — |
| **Period locks with delta postings** | Reported COGS stays stable, and adjustments remain traceable | Analysts must know adjustments exist (they're tagged `for_period`) |
| **Listing layer between product and marketplace** | Different IDs, multipacks and unmatched items are handled without polluting the product catalog | One extra join |
| **One place for all money (A: `fin_transaction`, B: `ledger_entry`)** | Marketplace reports, manual expenses and COGS give one P&L at any level: shop, product, order | Not full double-entry bookkeeping. A general-ledger module can post journal entries from events if needed |
| **Modular monolith first** | Fast to build and transactional across modules, with no distributed-systems overhead at this size | Module boundaries need discipline so modules can be split out later |
| **Typed tables (A) vs single ledger (B)** | See section 1 for the comparison and section 8 for B's trade-offs | — |

---

## 10. Running the examples

Requires PostgreSQL 14+ (tested on 16). Run the commands from this folder with `createdb` and `psql` on your path. Each option needs its own empty database. Pick either command or run both with distinct database names.

```bash
createdb inv_a && psql -v ON_ERROR_STOP=1 -d inv_a -f schema.sql   && psql -v ON_ERROR_STOP=1 -d inv_a -f demo.sql     # Option A
createdb inv_b && psql -v ON_ERROR_STOP=1 -d inv_b -f schema_2.sql && psql -v ON_ERROR_STOP=1 -d inv_b -f demo_2.sql   # Option B
```
