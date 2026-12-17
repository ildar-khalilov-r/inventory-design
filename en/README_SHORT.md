# Inventory accounting and financial analytics

[Full design](README.md) · [По-русски](../ru/README_SHORT.md) · [All versions](../README.md)

A seller buys the same product at different prices and sells it on Ozon and Wildberries. Both shops draw from one FIFO queue per internal SKU. The system tracks which purchases covered each sale and how later corrections affect cost and profit.

## Architecture

Start with a modular monolith and PostgreSQL. Separate marketplace formats, accounting records and reports so a change in one marketplace API stays inside its connector.

```mermaid
flowchart LR
    OZ["Ozon"] --> C["Marketplace connectors"]
    WB["Wildberries"] --> C
    C --> R[("raw<br/>API payloads")]
    R --> N["Match IDs and<br/>normalize records"]
    N --> F[("core<br/>Stock and money")]
    M["Purchases and expenses"] --> F
    F --> Q["FIFO allocations"]
    F --> V[("mart<br/>Reporting views")]
    Q --> V
    V --> D["Stock, profit and<br/>order economics"]
    F --> E["Outbox"] --> X["Additional modules"]
```

## From purchase to profit

1. **Identify the product.** A listing belongs to a seller account and maps external identifiers to an internal SKU. Two shops can sell the same mug under different IDs.
2. **Receive stock.** Each receipt creates a cost layer with a date, quantity and unit cost. Allocated inbound freight increases the cost of the layer.
3. **Record the sale.** The operational feed supplies units sold. FIFO consumes the oldest available layers first. A restocked return restores the original cost, starting with the last layer used by the sale.
4. **Match the money.** Financial reports supply revenue, fees and refunds. Match them by shop, order and product. For an order, subtract marketplace costs and net cost of goods sold (COGS) from revenue after refunds. Flag missing costs and pending settlements.

## When January changes in February

| Event | Result |
|---|---|
| Buy 10 mugs at ₽100 and 10 at ₽120. Sell 22 across both shops. Two come back into stock. | January closes with ₽2,200 in COGS. |
| A late receipt adds 5 mugs at ₽80 dated 3 January. WB corrects a sale from 8 to 7 units. | Rebuild allocations for this SKU from 3 January. Corrected COGS is ₽1,880. |
| January is closed. | Post a +₽320 adjustment in February. Six mugs remain, valued at ₽720. |

## Storage options

The proposal recommends **B** for an analytics-focused product. Its single journal relies on per-type validation, a controlled write path and reporting views. **A** gives order processing and returns explicit tables and foreign keys.

| Option | Data model | Files |
|---|---|---|
| A | Separate tables for receipts, sales, movements and money | [Schema](schema.sql) · [Demo](demo.sql) · [Output](demo_output.txt) |
| B | One journal for stock and financial entries, with separate FIFO allocations | [Schema](schema_2.sql) · [Demo](demo_2.sql) · [Output](demo_2_output.txt) |

## Integration and extensions

Each connector polls per shop and stream, handles pagination and rate limits, and rereads recent periods for corrections. The normalizer resolves identifiers and updates facts by source key. Reconciliation checks stock and payouts. New marketplaces add connectors. Forecasting or pricing modules can subscribe to events through the transactional outbox and maintain their own tables.

**Prototype limits.** Period locks currently protect COGS postings only. The raw archive misses reversions to a previous payload. A’s late receipt lacks a stock movement, and B can count a reclassified return twice. See the [full design](README.md) for details and run instructions.
