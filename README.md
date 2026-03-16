# OraclePulse

OraclePulse is a Clarity smart contract deployed on the Stacks blockchain that benchmarks oracle provider performance across three dimensions: data-feed accuracy, latency consistency, and uptime. It maintains a persistent registry of oracle providers and price feeds, scores each provider on a per-feed basis, and exposes a rich set of read-only queries so integrators and analysts can compare provider reliability without writing off-chain tooling.

---

## Table of Contents

- [Features](#features)
- [Scoring Model](#scoring-model)
- [Data Structures](#data-structures)
- [Contract Functions](#contract-functions)
  - [Administrative](#administrative-functions)
  - [Oracle Reporting](#oracle-reporting)
  - [Score Refresh](#score-refresh)
  - [Read-Only Queries](#read-only-queries)
- [Error Codes](#error-codes)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Usage Examples](#usage-examples)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Features

- **Provider registry** - The contract owner registers and manages oracle provider principals, each identified by a display name and an active/inactive status.
- **Feed registry** - Named price feeds (e.g. `BTC-USD`, `STX-USD`) are defined with decimal precision and an authoritative reference price that only the contract owner can update.
- **Accuracy benchmarking** - Every submitted price report is compared against the current reference price. Deviation is measured in basis points and bucketed into four tiers: excellent, good, fair, and poor.
- **Latency benchmarking** - Providers self-report the number of blocks of lag in their observation. Running averages are tracked and scored against defined thresholds.
- **Uptime tracking** - The contract computes the ratio of actual reports to expected reporting slots across the provider's active window and expresses it as a 0-100 uptime score.
- **Weighted composite score** - A single 0-100 composite score is derived from uptime (40%), accuracy (35%), and latency (25%) component scores and stored on the provider record for instant lookup.
- **Duplicate-report guard** - A provider cannot submit more than one price report per block per feed.
- **Provider comparison** - A single read-only call identifies the leading provider between any two principals on a given feed.
- **Live score snapshots** - Callers can compute an up-to-date score snapshot for any provider/feed pair without mutating state.
- **Human-readable grades** - Separate read-only functions return string grade labels (`"excellent"`, `"good"`, `"fair"`, `"poor"`, `"no-data"`) for accuracy and latency.

---

## Scoring Model

### Accuracy (35% of composite)

Deviation is expressed in basis points (1 bp = 0.01%) relative to the reference price.

| Grade     | Deviation threshold | Component score |
|-----------|---------------------|-----------------|
| Excellent | <= 50 bp (0.50%)    | 100             |
| Good      | <= 150 bp (1.50%)   | 80              |
| Fair      | <= 500 bp (5.00%)   | 50              |
| Poor      | > 500 bp            | 20              |

### Latency (25% of composite)

Latency is measured in blocks from the observation to the report submission.

| Grade     | Average lag    | Component score |
|-----------|----------------|-----------------|
| Excellent | <= 1 block     | 100             |
| Good      | <= 3 blocks    | 80              |
| Fair      | <= 10 blocks   | 50              |
| Poor      | > 10 blocks    | 20              |

### Uptime (40% of composite)

Uptime score = `(actual reports / expected slots) * 100`, capped at 100. Expected slots are calculated as the inclusive span from the provider's first report block to the current block.

### Composite score

```
composite = (uptime * 40 + accuracy * 35 + latency * 25) / 100
```

---

## Data Structures

### `providers` map

Keyed by `{ provider: principal }`.

| Field            | Type            | Description                                      |
|------------------|-----------------|--------------------------------------------------|
| `registered-at`  | `uint`          | Block height at registration                     |
| `display-name`   | `string-ascii 64` | Human-readable provider name                   |
| `is-active`      | `bool`          | Whether the provider may submit reports          |
| `total-reports`  | `uint`          | Lifetime report count across all feeds           |
| `total-feeds`    | `uint`          | Number of feeds this provider covers             |
| `composite-score`| `uint`          | Latest weighted composite score (0-100)          |
| `last-updated`   | `uint`          | Block height of last score refresh               |

### `feeds` map

Keyed by `{ feed-id: (string-ascii 32) }`.

| Field             | Type               | Description                                |
|-------------------|--------------------|--------------------------------------------|
| `description`     | `string-ascii 128` | Full feed description                      |
| `decimals`        | `uint`             | Price decimal places (max 18)              |
| `created-at`      | `uint`             | Block height at creation                   |
| `is-active`       | `bool`             | Whether the feed accepts new reports       |
| `reference-price` | `uint`             | Latest authoritative price                 |
| `ref-updated-at`  | `uint`             | Block height when reference was last set   |

### `provider-feed-stats` map

Keyed by `{ provider: principal, feed-id: (string-ascii 32) }`. Contains all running totals for uptime, accuracy, and latency tracking, plus the three derived component scores and composite score.

### `provider-feed-last-report` map

Keyed by `{ provider: principal, feed-id: (string-ascii 32) }`. Stores the most recently submitted price and block height for duplicate-report enforcement.

### `reference-submissions` map

Keyed by `{ feed-id: (string-ascii 32), block-height: uint }`. Historical log of every authoritative reference price push by the contract owner.

---

## Contract Functions

### Administrative Functions

---

#### `register-provider`

Registers a new oracle provider principal.

**Access:** Contract owner only.

| Parameter      | Type               | Description                        |
|----------------|--------------------|------------------------------------|
| `provider`     | `principal`        | The provider's Stacks address      |
| `display-name` | `string-ascii 64`  | Human-readable name (non-empty)    |

**Returns:** `(ok principal)` on success.

**Errors:** `ERR-NOT-OWNER`, `ERR-PROVIDER-EXISTS`, `ERR-INVALID-PARAMS`

---

#### `deactivate-provider`

Marks an existing provider as inactive, preventing them from submitting new reports.

**Access:** Contract owner only.

| Parameter  | Type        | Description               |
|------------|-------------|---------------------------|
| `provider` | `principal` | Target provider's address |

**Returns:** `(ok true)` on success.

**Errors:** `ERR-NOT-OWNER`, `ERR-PROVIDER-NOT-FOUND`

---

#### `reactivate-provider`

Restores an inactive provider to active status.

**Access:** Contract owner only.

| Parameter  | Type        | Description               |
|------------|-------------|---------------------------|
| `provider` | `principal` | Target provider's address |

**Returns:** `(ok true)` on success.

**Errors:** `ERR-NOT-OWNER`, `ERR-PROVIDER-NOT-FOUND`

---

#### `register-feed`

Defines a new price feed in the registry.

**Access:** Contract owner only.

| Parameter     | Type               | Description                              |
|---------------|--------------------|------------------------------------------|
| `feed-id`     | `string-ascii 32`  | Unique identifier (e.g. `"BTC-USD"`)     |
| `description` | `string-ascii 128` | Full description of the feed             |
| `decimals`    | `uint`             | Number of decimal places in the price (max 18) |

**Returns:** `(ok feed-id)` on success.

**Errors:** `ERR-NOT-OWNER`, `ERR-FEED-EXISTS`, `ERR-INVALID-FEED-ID`, `ERR-INVALID-PARAMS`

---

#### `deactivate-feed`

Marks a feed as inactive so it no longer accepts new price reports.

**Access:** Contract owner only.

| Parameter | Type              | Description      |
|-----------|-------------------|------------------|
| `feed-id` | `string-ascii 32` | Target feed ID   |

**Returns:** `(ok true)` on success.

**Errors:** `ERR-NOT-OWNER`, `ERR-FEED-NOT-FOUND`

---

#### `push-reference-price`

Sets the authoritative reference price for a feed at the current block height. This price is used to compute deviation for all subsequent provider reports until the next reference push.

**Access:** Contract owner only.

| Parameter         | Type              | Description                   |
|-------------------|-------------------|-------------------------------|
| `feed-id`         | `string-ascii 32` | Target feed ID                |
| `reference-price` | `uint`            | Authoritative price (> 0)     |

**Returns:** `(ok reference-price)` on success.

**Errors:** `ERR-NOT-OWNER`, `ERR-FEED-NOT-FOUND`, `ERR-INVALID-PRICE`

---

### Oracle Reporting

---

#### `submit-price-report`

Submits a price observation for a given feed. The caller must be a registered, active provider. One report per provider per feed per block is enforced. The function computes new accuracy, latency, and uptime statistics and writes an updated composite score to both the `provider-feed-stats` map and the global `providers` record.

**Access:** Any registered, active provider (`tx-sender`).

| Parameter        | Type              | Description                                                     |
|------------------|-------------------|-----------------------------------------------------------------|
| `feed-id`        | `string-ascii 32` | The feed being reported on                                      |
| `reported-price` | `uint`            | The observed price (> 0, expressed in the feed's decimal units) |
| `latency-blocks` | `uint`            | Self-reported number of blocks of lag for this observation      |

**Returns:** `(ok { provider, feed-id, reported-price, deviation-bp, latency-blocks, uptime-score, accuracy-score, latency-score, composite-score })` on success.

**Errors:** `ERR-PROVIDER-NOT-FOUND`, `ERR-FEED-NOT-FOUND`, `ERR-PROVIDER-INACTIVE`, `ERR-INVALID-FEED-ID`, `ERR-INVALID-PRICE`, `ERR-ALREADY-REPORTED`

---

### Score Refresh

---

#### `refresh-provider-score`

Forces a recalculation of a provider's composite score from the stored statistics for a given feed and updates the provider record. Useful after a bulk reference-price correction.

**Access:** Contract owner only.

| Parameter  | Type              | Description               |
|------------|-------------------|---------------------------|
| `provider` | `principal`       | Target provider's address |
| `feed-id`  | `string-ascii 32` | Feed to recompute from    |

**Returns:** `(ok composite-score)` on success.

**Errors:** `ERR-NOT-OWNER`, `ERR-PROVIDER-NOT-FOUND`, `ERR-FEED-NOT-FOUND`

---

### Read-Only Queries

---

#### `get-provider`

Returns the full provider record for a given principal, or `none` if not found.

| Parameter  | Type        |
|------------|-------------|
| `provider` | `principal` |

**Returns:** `(optional { registered-at, display-name, is-active, total-reports, total-feeds, composite-score, last-updated })`

---

#### `get-feed`

Returns the full feed definition for a given feed ID, or `none` if not found.

| Parameter | Type              |
|-----------|-------------------|
| `feed-id` | `string-ascii 32` |

**Returns:** `(optional { description, decimals, created-at, is-active, reference-price, ref-updated-at })`

---

#### `get-provider-feed-stats`

Returns all raw benchmark statistics for a provider on a specific feed.

| Parameter  | Type              |
|------------|-------------------|
| `provider` | `principal`       |
| `feed-id`  | `string-ascii 32` |

**Returns:** `(optional { ... })` containing all uptime, accuracy, latency counters and derived scores.

---

#### `get-last-report`

Returns the most recent price report submitted by a provider for a feed.

| Parameter  | Type              |
|------------|-------------------|
| `provider` | `principal`       |
| `feed-id`  | `string-ascii 32` |

**Returns:** `(optional { reported-price, reported-at })`

---

#### `get-reference-at`

Returns the authoritative reference price that was pushed at a specific block height for a given feed.

| Parameter         | Type              |
|-------------------|-------------------|
| `feed-id`         | `string-ascii 32` |
| `at-block-height` | `uint`            |

**Returns:** `(optional { price })`

---

#### `get-provider-count`

Returns the total number of registered providers.

**Returns:** `uint`

---

#### `get-feed-count`

Returns the total number of registered feeds.

**Returns:** `uint`

---

#### `get-provider-by-index`

Returns the principal of the provider registered at a given index.

| Parameter | Type   |
|-----------|--------|
| `idx`     | `uint` |

**Returns:** `(optional principal)`

---

#### `get-feed-by-index`

Returns the feed ID string registered at a given index.

| Parameter | Type   |
|-----------|--------|
| `idx`     | `uint` |

**Returns:** `(optional (string-ascii 32))`

---

#### `compute-score-snapshot`

Computes a live score snapshot for a provider/feed pair using current stored statistics without writing any state. Returns average deviation in basis points, average latency in blocks, all three component scores, and the composite score.

| Parameter  | Type              |
|------------|-------------------|
| `provider` | `principal`       |
| `feed-id`  | `string-ascii 32` |

**Returns:** `(optional { uptime-score, accuracy-score, latency-score, composite-score, avg-deviation-bp, avg-latency-blocks, total-reports })`

---

#### `compare-providers`

Compares two providers on the same feed and identifies the leader by composite score.

| Parameter    | Type              |
|--------------|-------------------|
| `provider-a` | `principal`       |
| `provider-b` | `principal`       |
| `feed-id`    | `string-ascii 32` |

**Returns:** `{ provider-a, provider-b, feed-id, score-a, score-b, leader, score-difference }`

---

#### `get-uptime-pct`

Returns the uptime percentage (0-100) for a provider on a feed. Returns `u0` if no stats are found.

| Parameter  | Type              |
|------------|-------------------|
| `provider` | `principal`       |
| `feed-id`  | `string-ascii 32` |

**Returns:** `uint`

---

#### `get-accuracy-grade`

Returns a human-readable accuracy grade string for a provider on a feed.

| Parameter  | Type              |
|------------|-------------------|
| `provider` | `principal`       |
| `feed-id`  | `string-ascii 32` |

**Returns:** `"excellent"` | `"good"` | `"fair"` | `"poor"` | `"no-data"`

---

#### `get-latency-grade`

Returns a human-readable latency grade string for a provider on a feed.

| Parameter  | Type              |
|------------|-------------------|
| `provider` | `principal`       |
| `feed-id`  | `string-ascii 32` |

**Returns:** `"excellent"` | `"good"` | `"fair"` | `"poor"` | `"no-data"`

---

#### `get-benchmark-report`

Returns a single aggregated object combining provider profile, feed metadata, benchmark scores, and the last reported price. Designed as a one-call summary for dashboards.

| Parameter  | Type              |
|------------|-------------------|
| `provider` | `principal`       |
| `feed-id`  | `string-ascii 32` |

**Returns:** `{ provider, feed-id, provider-found, feed-found, stats-found, display-name, is-active, composite-score, uptime-score, accuracy-score, latency-score, actual-reports, last-report-block, last-price }`

---

## Error Codes

| Constant                 | Code  | Description                                                      |
|--------------------------|-------|------------------------------------------------------------------|
| `ERR-NOT-OWNER`          | u100  | Caller is not the contract owner                                 |
| `ERR-PROVIDER-NOT-FOUND` | u101  | No provider registered for the given principal                   |
| `ERR-PROVIDER-EXISTS`    | u102  | A provider is already registered for the given principal         |
| `ERR-PROVIDER-INACTIVE`  | u103  | Provider is currently deactivated                                |
| `ERR-NOT-PROVIDER`       | u104  | Caller is not a registered provider (reserved for future use)    |
| `ERR-INVALID-PRICE`      | u105  | Submitted price is zero or otherwise invalid                     |
| `ERR-INVALID-FEED-ID`    | u106  | Feed ID is empty or the feed is inactive                         |
| `ERR-FEED-NOT-FOUND`     | u107  | No feed registered for the given feed ID                         |
| `ERR-FEED-EXISTS`        | u108  | A feed with the given ID is already registered                   |
| `ERR-INVALID-DEVIATION`  | u109  | Reserved for future deviation validation logic                   |
| `ERR-ALREADY-REPORTED`   | u110  | Provider has already submitted a report for this feed this block |
| `ERR-WINDOW-TOO-SMALL`   | u111  | Reporting window is below the minimum threshold                  |
| `ERR-UNAUTHORIZED`       | u112  | General authorization failure                                    |
| `ERR-INVALID-PARAMS`     | u113  | One or more parameters failed validation                         |

---

## Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for the Clarinet JS SDK and test tooling)
- A Stacks wallet with STX for mainnet or testnet deployment

---

## Installation

1. **Install Clarinet**

   On macOS via Homebrew:

   ```bash
   brew install clarinet
   ```

   On Linux or Windows (via Cargo):

   ```bash
   cargo install clarinet
   ```

   Verify the installation:

   ```bash
   clarinet --version
   ```

2. **Clone the repository**

   ```bash
   git clone https://github.com/your-org/oracle-pulse.git
   cd oracle-pulse
   ```

3. **Verify the project structure**

   ```
   oracle-pulse/
   +-- contracts/
   |   +-- oracle-pulse.clar
   +-- tests/
   |   +-- oracle-pulse.test.ts
   +-- Clarinet.toml
   +-- package.json
   +-- README.md
   ```

4. **Install Node dependencies** (required for the Clarinet SDK test runner)

   ```bash
   npm install
   ```

---

## Running Tests

Launch the Clarinet console to experiment interactively:

```bash
clarinet console
```

Run the full automated test suite:

```bash
npm test
```

Or run tests with Clarinet's built-in runner directly:

```bash
clarinet test
```

To run a single test file:

```bash
clarinet test tests/oracle-pulse.test.ts
```

---

## Deployment

### Testnet

1. **Configure your deployer account**

   Add your testnet private key to `~/.stacks-cli/config.json` or export it as an environment variable as required by your deployment tooling.

2. **Check the Clarinet.toml**

   Confirm that `oracle-pulse` is listed under `[contracts]` and that the deployer matches your intended testnet address.

3. **Deploy with Clarinet**

   ```bash
   clarinet deployments apply --testnet
   ```

   Clarinet will broadcast the contract deployment transaction and display the resulting transaction ID.

4. **Verify on the explorer**

   Open [explorer.hiro.so](https://explorer.hiro.so/?chain=testnet) and search for your transaction ID or contract address to confirm successful deployment.

### Mainnet

1. **Audit the contract** before deploying to mainnet. Review all owner-gated functions and confirm the deployer address is a secure, controlled wallet.

2. **Deploy with Clarinet**

   ```bash
   clarinet deployments apply --mainnet
   ```

3. **Record the contract address**

   The deployed contract address will follow the format:

   ```
   <deployer-address>.oracle-pulse
   ```

   Store this address in your application configuration and documentation.

4. **Initialize the contract**

   After deployment, call the administrative functions in order:

   a. Register feeds:
   ```
   (contract-call? '<deployer>.oracle-pulse register-feed "BTC-USD" "Bitcoin to US Dollar" u8)
   (contract-call? '<deployer>.oracle-pulse register-feed "STX-USD" "Stacks to US Dollar" u6)
   ```

   b. Push initial reference prices:
   ```
   (contract-call? '<deployer>.oracle-pulse push-reference-price "BTC-USD" u6500000000000)
   ```

   c. Register oracle providers:
   ```
   (contract-call? '<deployer>.oracle-pulse register-provider 'SP1PROVIDER... "Acme Oracle")
   ```

---

## Usage Examples

All examples use `clarinet console` syntax. Replace `<deployer>` with the actual contract address.

**Submit a price report**

```clarity
(contract-call? '<deployer>.oracle-pulse submit-price-report "BTC-USD" u6498000000000 u1)
```

**Get a benchmark report for a provider**

```clarity
(contract-call? '<deployer>.oracle-pulse get-benchmark-report 'SP1PROVIDER... "BTC-USD")
```

**Compare two providers**

```clarity
(contract-call? '<deployer>.oracle-pulse compare-providers 'SP1PROVIDER... 'SP2PROVIDER... "BTC-USD")
```

**Get a live score snapshot**

```clarity
(contract-call? '<deployer>.oracle-pulse compute-score-snapshot 'SP1PROVIDER... "BTC-USD")
```

**Get human-readable grades**

```clarity
(contract-call? '<deployer>.oracle-pulse get-accuracy-grade 'SP1PROVIDER... "BTC-USD")
(contract-call? '<deployer>.oracle-pulse get-latency-grade  'SP1PROVIDER... "BTC-USD")
```

**Refresh a provider's composite score after a reference update**

```clarity
(contract-call? '<deployer>.oracle-pulse refresh-provider-score 'SP1PROVIDER... "BTC-USD")
```

---

## Security Considerations

- **Owner key security** - `CONTRACT-OWNER` is set to `tx-sender` at deployment time and cannot be changed. Secure the deployer private key carefully; it controls all administrative functions including reference price updates, provider registration, and feed management.
- **Self-reported latency** - The `latency-blocks` value in `submit-price-report` is provided by the oracle provider and is not independently verified on-chain. Treat latency scores as a soft signal rather than a strict enforcement mechanism.
- **Reference price dependency** - If no reference price has been pushed for a feed (`reference-price` is `u0`), accuracy deviation cannot be computed. Providers will not be penalized for accuracy in this state, but their accuracy score defaults to 100. Ensure reference prices are kept current.
- **Single-block dedup only** - The duplicate-report guard prevents more than one submission per provider per feed per block. It does not limit overall submission rate across blocks.
- **No price bounds validation** - The contract does not validate that a submitted price falls within a reasonable range relative to the reference price. Extremely large outlier values will be recorded and will degrade accuracy scores naturally over time rather than being rejected outright.
- **Maximum feeds per provider** - The constant `MAX-FEEDS-PER-PROVIDER` is defined as `u20` but is not currently enforced at the contract level. This is reserved for a future update.

---

## License

MIT License. See `LICENSE` for full terms.