# Amazon Redshift Analytics Guide

![AWS](https://img.shields.io/badge/AWS-Redshift-FF9900?style=flat-square)
![Analytics](https://img.shields.io/badge/Analytics-OLAP%20%7C%20Data%20Warehouse-7B42BC?style=flat-square)
![Terraform](https://img.shields.io/badge/Terraform-1.9%2B-7B42BC?style=flat-square)
![SQL](https://img.shields.io/badge/SQL-PostgreSQL%20dialect-336791?style=flat-square)
![License](https://img.shields.io/badge/license-MIT-lightgrey?style=flat-square)

> A complete analytics warehouse on AWS — ask questions across billions of rows in seconds, without building the warehouse yourself.

## TL;DR

Your app's database is great at answering one question at a time — "what is in order #4821?" But the question your business actually asks is different: "which products sold best in every city last quarter, and how does that compare to last year?" That question scans millions of rows, joins five tables, and groups everything — and a normal database will crawl. **Amazon Redshift** is a warehouse built for exactly that kind of question: it stores data in columns instead of rows, splits the work across many machines at once, and answers analytical queries in seconds.

Think of it like a library versus a warehouse. A normal database is a small neighbourhood library: one librarian, books on shelves by title, perfect when one person asks for one book. Redshift is a giant distribution warehouse with hundreds of workers: when you ask "how many red boxes did we ship to every city in March?", every worker counts their own aisle at the same time and the answers are combined. The librarian cannot beat that — and that is the whole point.

```mermaid
flowchart LR
    S3["Raw data<br/>(S3 data lake)"] --> Load["Load<br/>(COPY · Spectrum)"]
    RDS["Operational DBs<br/>(RDS · Aurora)"] --> ZETL["Zero-ETL<br/>(near real-time)"]
    KDS["Streaming<br/>(Kinesis)"] --> Stream["Streaming ingestion<br/>(materialized views)"]
    Load --> RS["Redshift<br/>(columnar MPP warehouse)"]
    ZETL --> RS
    Stream --> RS
    RS --> BI["BI tools<br/>(QuickSight · Tableau · SQL)"]
```

**Contents:** [What Redshift is](#what-is-amazon-redshift) · [Architecture](#architecture) · [How each piece works](#how-each-piece-works) · [Serverless vs provisioned](#serverless-vs-provisioned) · [Redshift vs the alternatives](#redshift-vs-the-alternatives) · [Quick start](#quick-start) · [Cost control](#cost-control) · [Best practices](#best-practices) · [Troubleshooting](#troubleshooting)

## What Is Amazon Redshift?

**Amazon Redshift** is a fully managed cloud data warehouse. A **data warehouse** is a database optimised for analytics: reading huge amounts of data and summarising it, rather than recording one transaction at a time. "Fully managed" means AWS runs the servers, the patching, the backups, and the scaling — you work at the level of tables and SQL.

Two words explain almost everything about Redshift: **columnar** and **parallel**.

- **Columnar storage.** A normal database stores a whole row together: order id, customer, product, price, city — all in one place. That is perfect when you fetch one order. But an analytical query usually touches only two or three columns out of fifty ("sum of price, grouped by city"). Redshift stores each column separately, so a query reads only the columns it needs and skips the rest — like reading only the "price" column of a spreadsheet instead of the whole sheet.
- **Massively parallel processing (MPP).** A query is split into pieces and every compute node works on its own slice of the data at the same time. Ten nodes answer roughly ten times faster than one. This is the warehouse with hundreds of workers from the analogy above.

The everyday analogy: counting money. A normal database counts a pile of banknotes one by one, in order. Redshift splits the pile across ten people, each counts their share, and someone adds up the ten subtotals. Same answer, a tenth of the time — and the bigger the pile, the bigger the win.

### OLTP vs OLAP — the cashier and the accountant

| | OLTP (RDS, DynamoDB) | OLAP (Redshift) |
|---|---|---|
| **Who asks** | Your app, one user at a time | Analysts, dashboards, scheduled reports |
| **Typical question** | "Show order #4821" | "Total revenue per city per month for 2 years" |
| **Rows touched** | A few | Millions to billions |
| **Writes** | Constant, small, fast | Bulk loads, scheduled |
| **Analogy** | The cashier at the till | The accountant closing the quarter |

The most common beginner mistake is running analytical queries against the production app database. It works until it doesn't — one heavy report slows down the whole app. The fix is the classic pattern: keep the app database for transactions, copy the data into Redshift, and let the analysts ask their big questions there.

## Architecture

![Amazon Redshift analytics warehouse architecture](architecture.svg)

How the pieces fit:

1. **Analysts and BI tools** (QuickSight, Tableau, or any SQL client) connect to the Redshift endpoint over JDBC/ODBC and run SQL. They never touch the raw data directly.
2. **Data arrives from three directions:** bulk loads from **Amazon S3** (the data lake), near-real-time replication from **RDS/Aurora** via zero-ETL, and streaming rows from **Kinesis Data Streams**.
3. **Redshift Serverless** runs inside private subnets across two Availability Zones. The **workgroup** is the compute (measured in RPUs); the **namespace** holds the databases, schemas, and users. Data lives in **Redshift-managed storage**, separate from compute — so compute can scale without moving data.
4. **Redshift Spectrum** lets the same SQL query reach into S3 and read files that were never loaded — the lake and the warehouse answer as one.
5. **KMS** encrypts everything at rest; **Secrets Manager** holds the database credentials; **CloudWatch** collects query metrics, logs, and alarms.

## How Each Piece Works

### 1. Leader node and compute nodes — the foreman and the crew

A provisioned Redshift cluster has one **leader node** and one or more **compute nodes**. The leader node never stores your data: it parses the SQL, builds the execution plan, and hands slices of work to the compute nodes. The compute nodes store the data and do the actual scanning, filtering, and joining, then send their partial results back to the leader, which combines them and returns the answer.

Analogy: a building site. The leader node is the foreman with the blueprint — he never lifts a brick, he decides who does what. The compute nodes are the crew: each one works on their own section of the wall at the same time. Add more crew and the wall goes up faster — that is why adding nodes speeds up queries almost linearly.

- **RA3 node types** (current generation) separate compute from storage: `ra3.xlplus`, `ra3.4xlarge`, `ra3.16xlarge`. Data lives in Redshift-managed storage backed by S3, so you can scale compute up or down without rebalancing terabytes.
- **Redshift Serverless** hides the nodes entirely: you get a **workgroup** (compute, measured in RPUs) and a **namespace** (the databases). It scales compute up and down automatically as queries arrive.
- **AQUA (Advanced Query Accelerator)** is a hardware-accelerated cache layer on RA3 that speeds up scans and aggregations — think of it as a fast lane for the most common operations.

### 2. Distribution styles and sort keys — where the data sleeps

How Redshift spreads a table across compute nodes decides how fast joins run. This is the single most important performance topic in Redshift, and it is just a question of "which rows live on the same machine?"

Analogy: a chain of supermarkets. If every store stocks every product, any customer finds anything locally — but you pay to stock everything everywhere. If each store stocks only what its neighbourhood buys, you save space, but a customer who wants two products from different neighbourhoods has to travel. Distribution styles are the same trade-off:

- **KEY distribution:** rows are placed by the value of one column (e.g. `customer_id`). All rows for the same customer land on the same node. Joins on that key are fast because matching rows are already together — no network traffic. Use it for the large fact table's most-joined key.
- **ALL distribution:** the whole table is copied to every node. Perfect for small dimension tables (countries, product categories) — every node can join locally without asking anyone else.
- **EVEN distribution:** rows are dealt round-robin, evenly spread. Simple and balanced, but joins need data to travel between nodes.
- **AUTO (default):** Redshift watches your queries and picks the style for you. Start with AUTO; override it only when you know the join pattern better than the optimiser does.

**Sort keys** decide the order rows are stored in *within* each node. Redshift stores each column with a **zone map** — the minimum and maximum value in each block — so a query like `WHERE order_date >= '2026-01-01'` can skip entire blocks without reading them. A sort key on `order_date` makes date-range queries fly; a compound sort key lists columns in priority order; an interleaved sort key gives each column equal weight. AUTO sort handles most cases.

```sql
-- Distribution + sort key, declared at table creation
CREATE TABLE orders (
  order_id   BIGINT,
  customer_id BIGINT,
  order_date DATE,
  total      DECIMAL(10,2)
)
DISTSTYLE KEY
DISTKEY (customer_id)      -- joins on customer_id stay on one node
SORTKEY (order_date);      -- date-range queries skip whole blocks
```

### 3. Loading data — COPY, Spectrum, zero-ETL, streaming

Data gets into Redshift four ways, and each one fits a different rhythm:

- **COPY from S3** is the workhorse: bulk-load a whole file (or thousands of files in parallel, one per slice) with a single command. It is the fastest way to load, and the pattern every pipeline uses for nightly loads. Load into a staging table, then `INSERT INTO ... SELECT` into the real table.
- **Redshift Spectrum** queries S3 files directly through external tables — no loading at all. Great for cold data you query rarely ("last year's archived logs") and for keeping the warehouse small.
- **Zero-ETL integrations** replicate from Aurora, RDS, or DynamoDB into Redshift continuously, with seconds of lag and no pipeline code. The operational database stays the source of truth; Redshift always has a fresh copy for analytics.
- **Streaming ingestion** from Kinesis Data Streams or MSK lands rows through a materialized view that refreshes automatically. Use it when the dashboard must show what happened seconds ago, not last night.

```sql
-- The classic load: COPY from S3 into a staging table
COPY staging.orders
FROM 's3://redshift-analytics-data/raw/orders/'
IAM_ROLE 'arn:aws:iam::123456789012:role/redshift-analytics-role'
FORMAT AS PARQUET;

-- Query S3 directly, without loading: Spectrum external table
CREATE EXTERNAL TABLE spectrum.orders_archive (
  order_id BIGINT, order_date DATE, total DECIMAL(10,2)
)
STORED AS PARQUET
LOCATION 's3://redshift-analytics-data/archive/orders/';
```

### 4. Serverless vs provisioned — renting vs owning

| | Serverless | Provisioned (RA3) |
|---|---|---|
| **You manage** | Nothing — just a workgroup and a namespace | Cluster size, node type, maintenance windows |
| **Scaling** | Automatic, in seconds | Manual resize (or elastic resize) |
| **Billing** | Per RPU-hour, only while queries run | Per node-hour, 24/7 while the cluster exists |
| **Best for** | Variable, spiky, or unpredictable workloads; teams starting out | Steady, heavy, predictable workloads; fine-tuned performance |
| **Analogy** | A taxi — pay per ride, no car to maintain | Owning a van — cheaper per trip if you drive it all day |

**RPU (Redshift Processing Unit)** is the serverless unit of compute: 1 RPU ≈ the resources of one small slice of a cluster. The base capacity setting (8–512 RPU) is the floor; Redshift scales above it automatically when queries queue up. A demo workgroup at 32 RPU costs a few dollars per hour *while queries are running* — and nothing when idle, because serverless pauses billing when there is no work.

Rule of thumb: start serverless. Move to a provisioned RA3 cluster when your workload is steady enough that a reserved node costs less than the same RPUs — usually when the warehouse is busy most of the day.

### 5. Query performance — concurrency scaling, WLM, and caching

- **Concurrency scaling** spins up extra clusters when many queries arrive at once, so a dashboard refresh storm doesn't queue behind a nightly report. The first hour of concurrency scaling per day is free; after that it bills per second.
- **WLM (Workload Management)** is the queue system: short interactive queries get one queue, long ETL jobs get another, so one giant query can't starve everything else. Serverless manages this automatically; provisioned clusters let you tune the queues.
- **Result caching** returns identical repeat queries instantly without running them at all — dashboards that refresh the same query every five minutes barely touch compute.
- **Materialized views** pre-compute expensive aggregations and refresh incrementally. A daily revenue-by-city view that takes 40 seconds to compute can answer in 40 milliseconds from the materialized view.
- **Short query acceleration (SQA)** fast-tracks quick queries past long-running ones, so a `SELECT COUNT(*)` doesn't wait behind a three-minute ETL job.

### 6. Security and governance — who sees what

- **Encryption:** all data is encrypted at rest with **KMS** (or the AWS-managed key) and in transit with SSL. Redshift-managed storage is encrypted by default — there is nothing to switch on.
- **Network:** the workgroup lives in private subnets; BI tools reach it through the VPC or a VPN/Direct Connect. No public IP by default.
- **Access control:** database users and groups, or **IAM authentication** (temporary credentials, no passwords stored). Row-level security and dynamic data masking hide rows and columns per user — the same table can show a regional manager only their own region.
- **Data sharing:** share live data with other Redshift clusters or AWS accounts through **datashares** — no copies, no ETL, no stale exports. The consumer queries the producer's data as if it were local.
- **Audit:** database audit logs go to S3 or CloudWatch, and every API call is recorded in CloudTrail — the trail auditors ask for.

## Serverless vs Provisioned

| | Serverless | Provisioned |
|---|---|---|
| **Goal** | Zero administration | Maximum control |
| **Compute unit** | RPU (8–512 base) | RA3 nodes |
| **Scaling** | Automatic | Manual / scheduled |
| **When it runs** | Scales to zero when idle | Always on (pause/resume for dev) |
| **Cost driver** | RPU-hours while queries run | Node-hours, 24/7 |
| **Analogy** | A taxi | Owning a van |

The most common beginner mistake is provisioning a cluster for a workload that runs two hours a day. Do the maths first: if the warehouse is idle most of the time, serverless is cheaper *and* simpler.

## Redshift vs the Alternatives

| | Redshift | Athena | RDS PostgreSQL | EMR / Spark |
|---|---|---|---|---|
| **Built for** | Fast repeated analytics on structured data | Ad-hoc queries over S3 files | Transactions + small analytics | Big-data processing, ML prep |
| **Query speed** | Seconds on billions of rows | Seconds–minutes, scans full files | Slow on full-table scans | Minutes, batch-oriented |
| **You manage** | Almost nothing | Nothing | The database | The cluster |
| **Cost model** | RPU-hours / node-hours | Per TB scanned | Instance-hours | Instance-hours |
| **Use it when** | Dashboards, BI, daily reporting | Occasional one-off queries | Your app needs it | Transforming raw data at scale |

Rule of thumb: Athena for "let me check this file quickly"; Redshift for "the whole company asks this every day"; EMR/Spark for "transform the raw data before it reaches the warehouse". They are teammates, not rivals — most real architectures use all three.

## Quick Start

`main.tf` in this repo provisions a minimal, working Redshift Serverless setup: an S3 bucket for staging data, the IAM role Redshift uses to read it, a KMS key, a VPC with private subnets in two AZs, and a serverless namespace + workgroup.

```bash
terraform init
terraform apply   # review the plan: ~12 resources, no surprises
```

Then load data and ask your first question:

```bash
# 1. Upload a Parquet file to the staging bucket
aws s3 cp data/orders.parquet s3://<bucket>/raw/orders/

# 2. Connect (the workgroup endpoint is in the Terraform outputs)
psql "host=<workgroup-endpoint> port=5439 dbname=analytics user=admin" -c "
COPY staging.orders
FROM 's3://<bucket>/raw/orders/'
IAM_ROLE '<redshift-role-arn>' FORMAT AS PARQUET;"

# 3. Ask the question the business actually wants answered
psql "host=<workgroup-endpoint> port=5439 dbname=analytics user=admin" -c "
SELECT DATE_TRUNC('month', order_date) AS month,
       COUNT(*) AS orders,
       SUM(total) AS revenue
FROM staging.orders
GROUP BY 1 ORDER BY 1;"
```

> **Clean up when done:** `terraform destroy`. A serverless workgroup stops billing when idle, but the habit of destroying demo resources is what keeps the bill at zero — and a provisioned cluster, if you ever switch to one, charges 24/7 until deleted. See [Cost control](#cost-control).

## Cost Control

Analytics bills surprise people for three reasons, and all three are avoidable:

1. **Concurrency scaling left on autopilot.** The first hour per day is free; after that it bills per second. For a demo or a quiet warehouse, set the scaling limit low or off — a queue is cheaper than a surprise.
2. **Spectrum and Athena scanning everything.** A Spectrum query scans the files it touches, and you pay per TB scanned. Partition your S3 data by date (`year=2026/month=12/`) and use Parquet — columnar files mean a query that needs two columns reads two columns, not the whole file.
3. **Provisioned clusters never sleep.** An RA3 cluster charges every hour it exists, including 3 AM on a Sunday. Pause dev clusters when nobody is working, use reserved instances for production, and let serverless scale to zero for spiky workloads.

Practical habits: tag everything (`Project`, `Owner`, `Environment`), set a **CloudWatch billing alarm** at a threshold you actually notice, check **AWS Cost Explorer** filtered by the `Amazon Redshift` service once a week, and watch the `QueryRuntime` and `RPUConsumed` metrics — a query that suddenly gets slower is usually a query that suddenly got more expensive.

## Best Practices

- **Start serverless, justify provisioned.** Let the workload prove it needs a cluster before you pay for one 24/7.
- **Design distribution keys around your joins.** The fact table's most-joined key is a KEY distribution; small dimensions are ALL; everything else starts on AUTO.
- **Sort on the column you filter by most.** Usually a date. Zone maps do the rest.
- **Load with COPY, in bulk.** Never row-by-row INSERTs for analytics data — load files, then merge from staging.
- **Partition S3 data by date and use Parquet.** Spectrum queries and COPY loads both get cheaper and faster.
- **Use materialized views for repeated aggregations.** Dashboards should read a pre-computed view, not re-scan billions of rows every refresh.
- **Separate workloads with WLM queues (provisioned) or scaling limits (serverless).** Reports, dashboards, and ETL jobs should not fight over the same compute.
- **Encrypt with a customer-managed KMS key and keep the warehouse private.** No public access, IAM authentication where possible, audit logs on.
- **Share data with datashares, not exports.** One live copy beats ten stale CSVs emailed around the company.
- **Monitor query performance from day one.** `SVL_QLOG` and `STL_WLM_QUERY` tell you which queries are slow and why — check them before adding nodes.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Query is slow on a huge table | Wrong distribution style — joins shuffle data between nodes | Check `SVL_QUERY_SUMMARY` for high `bytes_broadcast`; set DISTKEY to the join column, small dimensions to ALL |
| Date-range query scans everything | No sort key on the date column | Add `SORTKEY (order_date)`; zone maps then skip whole blocks |
| `COPY` fails with `AccessDenied` | IAM role lacks S3 access, or the bucket/KMS policy blocks Redshift | Grant `s3:GetObject` on the prefix to the Redshift role; check the KMS key policy if the bucket is encrypted |
| `COPY` loads slowly | One giant file instead of many, or wrong format | Split into many files (~one per slice), use Parquet or gzip-compressed CSV |
| Queries queue during dashboard refresh | Concurrency limit reached | Enable concurrency scaling, or split WLM queues so short queries bypass long ETL jobs |
| Spectrum query is expensive | Unpartitioned data, or non-columnar format | Partition by date, convert to Parquet, and query only the columns you need |
| Serverless workgroup is slow to start | Base capacity too low for the first queries | Raise `base_capacity` (e.g. 32 → 64 RPU); the first query after idle pays a warm-up cost |
| `Serializable isolation violation` | Concurrent writes to the same table | Serialize writes (load via staging + single merge), or retry the transaction |
| Disk full on provisioned cluster | Redshift-managed storage exhausted, or vacuum needed | Check `STV_PARTITIONS`; run `VACUUM` after large deletes; enable auto-vacuum (on by default) |
| `terraform apply` fails on the workgroup | Subnets must span at least two AZs | Ensure the VPC has private subnets in two AZs and the security group allows port 5439 from your client |

## What This Repo Contains

| File | Purpose |
|---|---|
| `README.md` | This guide |
| `architecture.svg` | Reference architecture diagram (classic AWS style) |
| `main.tf` | Terraform: S3 staging bucket, KMS key, IAM role, VPC + private subnets, Redshift Serverless namespace + workgroup |

## Further Reading

- [Amazon Redshift Developer Guide](https://docs.aws.amazon.com/redshift/latest/dg/welcome.html)
- [Amazon Redshift Serverless](https://docs.aws.amazon.com/redshift/latest/mgmt/serverless-what-is.html)
- [Redshift Pricing](https://aws.amazon.com/redshift/pricing/) — check the RPU-hour rate for your region before leaving a workgroup busy
- [AWS Redshift Best Practices (whitepaper)](https://docs.aws.amazon.com/redshift/latest/dg/c-best-practices.html)
- [AWS Certified Data Engineer – Associate](https://aws.amazon.com/certification/certified-data-engineer-associate/) — the cert this warehouse maps to most directly
