;; OraclePulse
;; Benchmarks data-feed accuracy, latency consistency, and uptime
;; across oracle provider addresses on the Stacks blockchain.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-PROVIDER-NOT-FOUND    (err u101))
(define-constant ERR-PROVIDER-EXISTS       (err u102))
(define-constant ERR-PROVIDER-INACTIVE     (err u103))
(define-constant ERR-NOT-PROVIDER          (err u104))
(define-constant ERR-INVALID-PRICE         (err u105))
(define-constant ERR-INVALID-FEED-ID       (err u106))
(define-constant ERR-FEED-NOT-FOUND        (err u107))
(define-constant ERR-FEED-EXISTS           (err u108))
(define-constant ERR-INVALID-DEVIATION     (err u109))
(define-constant ERR-ALREADY-REPORTED      (err u110))
(define-constant ERR-WINDOW-TOO-SMALL      (err u111))
(define-constant ERR-UNAUTHORIZED          (err u112))
(define-constant ERR-INVALID-PARAMS        (err u113))

;; Scoring thresholds (basis points, 1 bp = 0.01%)
;; Accuracy: deviation from reference price in basis points
(define-constant ACCURACY-EXCELLENT  u50)   ;; <= 0.50% deviation
(define-constant ACCURACY-GOOD       u150)  ;; <= 1.50% deviation
(define-constant ACCURACY-FAIR       u500)  ;; <= 5.00% deviation
;; anything above ACCURACY-FAIR is "poor"

;; Latency thresholds (in blocks)
(define-constant LATENCY-EXCELLENT   u1)    ;; <= 1 block lag
(define-constant LATENCY-GOOD        u3)    ;; <= 3 blocks lag
(define-constant LATENCY-FAIR        u10)   ;; <= 10 blocks lag

;; Uptime score weights (out of 100)
(define-constant UPTIME-WEIGHT       u40)
(define-constant ACCURACY-WEIGHT     u35)
(define-constant LATENCY-WEIGHT      u25)

;; Maximum feeds per provider
(define-constant MAX-FEEDS-PER-PROVIDER u20)

;; Minimum reporting window for stats (in blocks)
(define-constant MIN-WINDOW u10)

;; Precision multiplier for ratio calculations (4 decimal places)
(define-constant PRECISION u10000)

;; ---------------------------------------------------------------------------
;; Data structures
;; ---------------------------------------------------------------------------

;; Registry of oracle providers
(define-map providers
  { provider: principal }
  {
    registered-at:    uint,   ;; block height when registered
    display-name:     (string-ascii 64),
    is-active:        bool,
    total-reports:    uint,   ;; lifetime report count
    total-feeds:      uint,   ;; number of feeds this provider covers
    composite-score:  uint,   ;; 0-100 overall benchmark score
    last-updated:     uint    ;; block height of last score refresh
  }
)

;; List of registered provider principals (tracked via counter + index map)
(define-data-var provider-count uint u0)
(define-map provider-index uint principal)

;; Feed definitions (e.g. "BTC-USD", "STX-USD")
(define-map feeds
  { feed-id: (string-ascii 32) }
  {
    description:      (string-ascii 128),
    decimals:         uint,    ;; price decimal places
    created-at:       uint,
    is-active:        bool,
    reference-price:  uint,    ;; latest authoritative reference price
    ref-updated-at:   uint     ;; block height when reference was last set
  }
)

(define-data-var feed-count uint u0)
(define-map feed-index uint (string-ascii 32))

;; Per-provider per-feed statistics
(define-map provider-feed-stats
  { provider: principal, feed-id: (string-ascii 32) }
  {
    ;; Uptime tracking
    first-report-block:   uint,
    last-report-block:    uint,
    expected-reports:     uint,  ;; slots in [first-report-block, last-report-block]
    actual-reports:       uint,

    ;; Accuracy tracking
    total-deviation-bp:   uint,  ;; cumulative absolute deviation in basis points
    reports-with-dev:     uint,  ;; reports where deviation was measurable
    excellent-count:      uint,
    good-count:           uint,
    fair-count:           uint,
    poor-count:           uint,

    ;; Latency tracking
    total-latency-blocks: uint,  ;; sum of (report-block - reference-block) per report
    latency-report-count: uint,
    excellent-latency:    uint,
    good-latency:         uint,
    fair-latency:         uint,
    poor-latency:         uint,

    ;; Derived scores (0-100 each)
    uptime-score:         uint,
    accuracy-score:       uint,
    latency-score:        uint,
    composite-score:      uint
  }
)

;; Latest reported price per provider per feed (dedup guard)
(define-map provider-feed-last-report
  { provider: principal, feed-id: (string-ascii 32) }
  {
    reported-price:  uint,
    reported-at:     uint   ;; block height
  }
)

;; Authoritative reference submissions (for accuracy benchmarking)
;; Only the contract owner can push reference prices.
(define-map reference-submissions
  { feed-id: (string-ascii 32), block-height: uint }
  { price: uint }
)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

(define-private (abs-diff (a uint) (b uint))
  (if (>= a b) (- a b) (- b a))
)

;; Calculate deviation in basis points: |reported - reference| / reference * 10000
(define-private (calc-deviation-bp (reported uint) (reference uint))
  (if (is-eq reference u0)
    u0
    (/ (* (abs-diff reported reference) PRECISION) reference)
  )
)

;; Map deviation to accuracy score (0-100)
(define-private (deviation-to-accuracy-score (deviation-bp uint))
  (if (<= deviation-bp ACCURACY-EXCELLENT)
    u100
    (if (<= deviation-bp ACCURACY-GOOD)
      u80
      (if (<= deviation-bp ACCURACY-FAIR)
        u50
        u20
      )
    )
  )
)

;; Map average latency (blocks) to latency score (0-100)
(define-private (latency-to-score (avg-latency-blocks uint))
  (if (<= avg-latency-blocks LATENCY-EXCELLENT)
    u100
    (if (<= avg-latency-blocks LATENCY-GOOD)
      u80
      (if (<= avg-latency-blocks LATENCY-FAIR)
        u50
        u20
      )
    )
  )
)

;; Calculate uptime score as percentage (0-100)
(define-private (calc-uptime-score (actual uint) (expected uint))
  (if (is-eq expected u0)
    u0
    (let ((pct (/ (* actual u100) expected)))
      (if (> pct u100) u100 pct)
    )
  )
)

;; Weighted composite score from three component scores
(define-private (calc-composite (uptime uint) (accuracy uint) (latency uint))
  (/
    (+
      (* uptime  UPTIME-WEIGHT)
      (* accuracy ACCURACY-WEIGHT)
      (* latency  LATENCY-WEIGHT)
    )
    u100
  )
)

;; Check if caller is contract owner
(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

;; ---------------------------------------------------------------------------
;; Administrative functions
;; ---------------------------------------------------------------------------

;; Register a new oracle provider
(define-public (register-provider
    (provider    principal)
    (display-name (string-ascii 64)))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (is-none (map-get? providers { provider: provider })) ERR-PROVIDER-EXISTS)
    (asserts! (> (len display-name) u0) ERR-INVALID-PARAMS)
    (let ((idx (var-get provider-count)))
      (map-set providers
        { provider: provider }
        {
          registered-at:   stacks-block-height,
          display-name:    display-name,
          is-active:       true,
          total-reports:   u0,
          total-feeds:     u0,
          composite-score: u0,
          last-updated:    stacks-block-height
        }
      )
      (map-set provider-index idx provider)
      (var-set provider-count (+ idx u1))
      (ok provider)
    )
  )
)

;; Deactivate an oracle provider
(define-public (deactivate-provider (provider principal))
  (let ((entry (unwrap! (map-get? providers { provider: provider }) ERR-PROVIDER-NOT-FOUND)))
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set providers
      { provider: provider }
      (merge entry { is-active: false })
    )
    (ok true)
  )
)

;; Reactivate an oracle provider
(define-public (reactivate-provider (provider principal))
  (let ((entry (unwrap! (map-get? providers { provider: provider }) ERR-PROVIDER-NOT-FOUND)))
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set providers
      { provider: provider }
      (merge entry { is-active: true })
    )
    (ok true)
  )
)

;; Register a new price feed
(define-public (register-feed
    (feed-id     (string-ascii 32))
    (description (string-ascii 128))
    (decimals    uint))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (is-none (map-get? feeds { feed-id: feed-id })) ERR-FEED-EXISTS)
    (asserts! (> (len feed-id) u0) ERR-INVALID-FEED-ID)
    (asserts! (<= decimals u18) ERR-INVALID-PARAMS)
    (let ((idx (var-get feed-count)))
      (map-set feeds
        { feed-id: feed-id }
        {
          description:     description,
          decimals:        decimals,
          created-at:      stacks-block-height,
          is-active:       true,
          reference-price: u0,
          ref-updated-at:  u0
        }
      )
      (map-set feed-index idx feed-id)
      (var-set feed-count (+ idx u1))
      (ok feed-id)
    )
  )
)

;; Deactivate a feed
(define-public (deactivate-feed (feed-id (string-ascii 32)))
  (let ((entry (unwrap! (map-get? feeds { feed-id: feed-id }) ERR-FEED-NOT-FOUND)))
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set feeds
      { feed-id: feed-id }
      (merge entry { is-active: false })
    )
    (ok true)
  )
)

;; Push an authoritative reference price for accuracy benchmarking.
;; Only the contract owner may call this.
(define-public (push-reference-price
    (feed-id         (string-ascii 32))
    (reference-price uint))
  (let ((feed (unwrap! (map-get? feeds { feed-id: feed-id }) ERR-FEED-NOT-FOUND)))
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (> reference-price u0) ERR-INVALID-PRICE)
    (map-set reference-submissions
      { feed-id: feed-id, block-height: stacks-block-height }
      { price: reference-price }
    )
    (map-set feeds
      { feed-id: feed-id }
      (merge feed
        {
          reference-price: reference-price,
          ref-updated-at:  stacks-block-height
        }
      )
    )
    (ok reference-price)
  )
)

;; ---------------------------------------------------------------------------
;; Oracle reporting
;; ---------------------------------------------------------------------------

;; Submit a price report for a given feed.
;; Any registered active provider calls this to log their observation.
;; latency-blocks = self-reported number of blocks of lag for this observation.
(define-public (submit-price-report
    (feed-id        (string-ascii 32))
    (reported-price uint)
    (latency-blocks uint))
  (let (
    (provider (unwrap! (map-get? providers { provider: tx-sender }) ERR-PROVIDER-NOT-FOUND))
    (feed     (unwrap! (map-get? feeds { feed-id: feed-id })        ERR-FEED-NOT-FOUND))
  )
    (asserts! (get is-active provider) ERR-PROVIDER-INACTIVE)
    (asserts! (get is-active feed)     ERR-INVALID-FEED-ID)
    (asserts! (> reported-price u0)    ERR-INVALID-PRICE)

    ;; Prevent duplicate reports at the same block height
    (match (map-get? provider-feed-last-report { provider: tx-sender, feed-id: feed-id })
      last-rep
        (asserts!
          (not (is-eq (get reported-at last-rep) stacks-block-height))
          ERR-ALREADY-REPORTED
        )
      true
    )

    (let (
      (ref-price  (get reference-price feed))
      (has-ref    (> ref-price u0))
      (deviation  (if has-ref
                    (calc-deviation-bp reported-price ref-price)
                    u0
                  ))

      ;; Fetch or default-initialise per-provider-feed stats
      (stats (default-to
        {
          first-report-block:   stacks-block-height,
          last-report-block:    stacks-block-height,
          expected-reports:     u1,
          actual-reports:       u0,
          total-deviation-bp:   u0,
          reports-with-dev:     u0,
          excellent-count:      u0,
          good-count:           u0,
          fair-count:           u0,
          poor-count:           u0,
          total-latency-blocks: u0,
          latency-report-count: u0,
          excellent-latency:    u0,
          good-latency:         u0,
          fair-latency:         u0,
          poor-latency:         u0,
          uptime-score:         u0,
          accuracy-score:       u0,
          latency-score:        u0,
          composite-score:      u0
        }
        (map-get? provider-feed-stats { provider: tx-sender, feed-id: feed-id })
      ))

      ;; --- Accuracy buckets ---
      (new-excellent-count
        (if (and has-ref (<= deviation ACCURACY-EXCELLENT))
          (+ (get excellent-count stats) u1)
          (get excellent-count stats)
        )
      )
      (new-good-count
        (if (and has-ref (and (> deviation ACCURACY-EXCELLENT) (<= deviation ACCURACY-GOOD)))
          (+ (get good-count stats) u1)
          (get good-count stats)
        )
      )
      (new-fair-count
        (if (and has-ref (and (> deviation ACCURACY-GOOD) (<= deviation ACCURACY-FAIR)))
          (+ (get fair-count stats) u1)
          (get fair-count stats)
        )
      )
      (new-poor-count
        (if (and has-ref (> deviation ACCURACY-FAIR))
          (+ (get poor-count stats) u1)
          (get poor-count stats)
        )
      )

      ;; --- Latency buckets ---
      (new-exc-lat
        (if (<= latency-blocks LATENCY-EXCELLENT)
          (+ (get excellent-latency stats) u1)
          (get excellent-latency stats)
        )
      )
      (new-good-lat
        (if (and (> latency-blocks LATENCY-EXCELLENT) (<= latency-blocks LATENCY-GOOD))
          (+ (get good-latency stats) u1)
          (get good-latency stats)
        )
      )
      (new-fair-lat
        (if (and (> latency-blocks LATENCY-GOOD) (<= latency-blocks LATENCY-FAIR))
          (+ (get fair-latency stats) u1)
          (get fair-latency stats)
        )
      )
      (new-poor-lat
        (if (> latency-blocks LATENCY-FAIR)
          (+ (get poor-latency stats) u1)
          (get poor-latency stats)
        )
      )

      ;; --- Accumulate running totals ---
      (new-actual    (+ (get actual-reports stats) u1))
      (new-total-dev (+ (get total-deviation-bp stats) (if has-ref deviation u0)))
      (new-dev-cnt   (+ (get reports-with-dev stats)   (if has-ref u1 u0)))
      (new-total-lat (+ (get total-latency-blocks stats) latency-blocks))
      (new-lat-cnt   (+ (get latency-report-count stats) u1))

      ;; Uptime: expected slots = span from first report to now (inclusive)
      (first-block  (get first-report-block stats))
      (span         (+ (- stacks-block-height first-block) u1))
      (new-expected (if (> span u0) span u1))

      ;; --- Derived scores ---
      (avg-dev     (if (> new-dev-cnt u0) (/ new-total-dev new-dev-cnt) u0))
      (avg-latency (if (> new-lat-cnt u0) (/ new-total-lat new-lat-cnt) u0))
      (u-score     (calc-uptime-score new-actual new-expected))
      (a-score     (deviation-to-accuracy-score avg-dev))
      (l-score     (latency-to-score avg-latency))
      (c-score     (calc-composite u-score a-score l-score))

      (updated-stats {
        first-report-block:   first-block,
        last-report-block:    stacks-block-height,
        expected-reports:     new-expected,
        actual-reports:       new-actual,
        total-deviation-bp:   new-total-dev,
        reports-with-dev:     new-dev-cnt,
        excellent-count:      new-excellent-count,
        good-count:           new-good-count,
        fair-count:           new-fair-count,
        poor-count:           new-poor-count,
        total-latency-blocks: new-total-lat,
        latency-report-count: new-lat-cnt,
        excellent-latency:    new-exc-lat,
        good-latency:         new-good-lat,
        fair-latency:         new-fair-lat,
        poor-latency:         new-poor-lat,
        uptime-score:         u-score,
        accuracy-score:       a-score,
        latency-score:        l-score,
        composite-score:      c-score
      })
    )
      ;; Persist feed-level stats
      (map-set provider-feed-stats
        { provider: tx-sender, feed-id: feed-id }
        updated-stats
      )

      ;; Record last report for dedup
      (map-set provider-feed-last-report
        { provider: tx-sender, feed-id: feed-id }
        { reported-price: reported-price, reported-at: stacks-block-height }
      )

      ;; Refresh global provider row with the latest composite score
      (map-set providers
        { provider: tx-sender }
        (merge provider
          {
            total-reports:   (+ (get total-reports provider) u1),
            composite-score: c-score,
            last-updated:    stacks-block-height
          }
        )
      )

      (ok {
        provider:        tx-sender,
        feed-id:         feed-id,
        reported-price:  reported-price,
        deviation-bp:    deviation,
        latency-blocks:  latency-blocks,
        uptime-score:    u-score,
        accuracy-score:  a-score,
        latency-score:   l-score,
        composite-score: c-score
      })
    )
  )
)

;; ---------------------------------------------------------------------------
;; Score refresh (owner can force-refresh a provider's composite score)
;; ---------------------------------------------------------------------------

;; Manually refresh a provider's composite score from a specific feed's stats.
;; Useful after a bulk correction or reference-price update.
(define-public (refresh-provider-score
    (provider principal)
    (feed-id  (string-ascii 32)))
  (let (
    (pentry (unwrap! (map-get? providers { provider: provider }) ERR-PROVIDER-NOT-FOUND))
    (stats  (unwrap!
              (map-get? provider-feed-stats { provider: provider, feed-id: feed-id })
              ERR-FEED-NOT-FOUND))
  )
    (asserts! (is-owner) ERR-NOT-OWNER)
    (let ((c-score (calc-composite
                     (get uptime-score   stats)
                     (get accuracy-score stats)
                     (get latency-score  stats))))
      (map-set providers
        { provider: provider }
        (merge pentry
          {
            composite-score: c-score,
            last-updated:    stacks-block-height
          }
        )
      )
      (ok c-score)
    )
  )
)

;; ---------------------------------------------------------------------------
;; Read-only queries
;; ---------------------------------------------------------------------------

;; Get provider profile
(define-read-only (get-provider (provider principal))
  (map-get? providers { provider: provider })
)

;; Get feed definition
(define-read-only (get-feed (feed-id (string-ascii 32)))
  (map-get? feeds { feed-id: feed-id })
)

;; Get per-provider per-feed benchmark stats
(define-read-only (get-provider-feed-stats
    (provider principal)
    (feed-id  (string-ascii 32)))
  (map-get? provider-feed-stats { provider: provider, feed-id: feed-id })
)

;; Get the latest price report from a provider for a feed
(define-read-only (get-last-report
    (provider principal)
    (feed-id  (string-ascii 32)))
  (map-get? provider-feed-last-report { provider: provider, feed-id: feed-id })
)

;; Get reference price stored for a specific block height
(define-read-only (get-reference-at
    (feed-id           (string-ascii 32))
    (at-block-height   uint))
  (map-get? reference-submissions { feed-id: feed-id, block-height: at-block-height })
)

;; Get total number of registered providers
(define-read-only (get-provider-count)
  (var-get provider-count)
)

;; Get total number of registered feeds
(define-read-only (get-feed-count)
  (var-get feed-count)
)

;; Get provider principal by registration index
(define-read-only (get-provider-by-index (idx uint))
  (map-get? provider-index idx)
)

;; Get feed-id string by registration index
(define-read-only (get-feed-by-index (idx uint))
  (map-get? feed-index idx)
)

;; Compute a live score snapshot for a provider+feed without mutating state
(define-read-only (compute-score-snapshot
    (provider principal)
    (feed-id  (string-ascii 32)))
  (match (map-get? provider-feed-stats { provider: provider, feed-id: feed-id })
    stats
      (let (
        (avg-dev
          (if (> (get reports-with-dev stats) u0)
            (/ (get total-deviation-bp stats) (get reports-with-dev stats))
            u0
          )
        )
        (avg-lat
          (if (> (get latency-report-count stats) u0)
            (/ (get total-latency-blocks stats) (get latency-report-count stats))
            u0
          )
        )
        (u-score (calc-uptime-score
                   (get actual-reports   stats)
                   (get expected-reports stats)))
        (a-score (deviation-to-accuracy-score avg-dev))
        (l-score (latency-to-score avg-lat))
      )
        (some {
          uptime-score:       u-score,
          accuracy-score:     a-score,
          latency-score:      l-score,
          composite-score:    (calc-composite u-score a-score l-score),
          avg-deviation-bp:   avg-dev,
          avg-latency-blocks: avg-lat,
          total-reports:      (get actual-reports stats)
        })
      )
    none
  )
)

;; Compare two providers on the same feed.
;; Returns scores for both and identifies which provider is leading.
(define-read-only (compare-providers
    (provider-a principal)
    (provider-b principal)
    (feed-id    (string-ascii 32)))
  (let (
    (score-a (match (map-get? provider-feed-stats { provider: provider-a, feed-id: feed-id })
               stats (get composite-score stats)
               u0))
    (score-b (match (map-get? provider-feed-stats { provider: provider-b, feed-id: feed-id })
               stats (get composite-score stats)
               u0))
  )
    {
      provider-a:       provider-a,
      provider-b:       provider-b,
      feed-id:          feed-id,
      score-a:          score-a,
      score-b:          score-b,
      leader:           (if (>= score-a score-b) provider-a provider-b),
      score-difference: (abs-diff score-a score-b)
    }
  )
)

;; Get uptime percentage (0-100) for a provider on a feed
(define-read-only (get-uptime-pct
    (provider principal)
    (feed-id  (string-ascii 32)))
  (match (map-get? provider-feed-stats { provider: provider, feed-id: feed-id })
    stats
      (calc-uptime-score
        (get actual-reports   stats)
        (get expected-reports stats))
    u0
  )
)

;; Get accuracy grade string for a provider on a feed.
;; Returns one of: "excellent" / "good" / "fair" / "poor" / "no-data"
(define-read-only (get-accuracy-grade
    (provider principal)
    (feed-id  (string-ascii 32)))
  (match (map-get? provider-feed-stats { provider: provider, feed-id: feed-id })
    stats
      (let ((avg-dev
               (if (> (get reports-with-dev stats) u0)
                 (/ (get total-deviation-bp stats) (get reports-with-dev stats))
                 u0)))
        (if (<= avg-dev ACCURACY-EXCELLENT)
          "excellent"
          (if (<= avg-dev ACCURACY-GOOD)
            "good"
            (if (<= avg-dev ACCURACY-FAIR)
              "fair"
              "poor"
            )
          )
        )
      )
    "no-data"
  )
)

;; Get latency grade string for a provider on a feed.
;; Returns one of: "excellent" / "good" / "fair" / "poor" / "no-data"
(define-read-only (get-latency-grade
    (provider principal)
    (feed-id  (string-ascii 32)))
  (match (map-get? provider-feed-stats { provider: provider, feed-id: feed-id })
    stats
      (let ((avg-lat
               (if (> (get latency-report-count stats) u0)
                 (/ (get total-latency-blocks stats) (get latency-report-count stats))
                 u0)))
        (if (<= avg-lat LATENCY-EXCELLENT)
          "excellent"
          (if (<= avg-lat LATENCY-GOOD)
            "good"
            (if (<= avg-lat LATENCY-FAIR)
              "fair"
              "poor"
            )
          )
        )
      )
    "no-data"
  )
)

;; Get a full benchmark report for a provider across a single feed.
;; Aggregates provider info, feed info, and the latest benchmarks in one call.
(define-read-only (get-benchmark-report
    (provider principal)
    (feed-id  (string-ascii 32)))
  (let (
    (pentry (map-get? providers             { provider: provider }))
    (feed   (map-get? feeds                 { feed-id: feed-id }))
    (stats  (map-get? provider-feed-stats   { provider: provider, feed-id: feed-id }))
    (last   (map-get? provider-feed-last-report { provider: provider, feed-id: feed-id }))
  )
    {
      provider:          provider,
      feed-id:           feed-id,
      provider-found:    (is-some pentry),
      feed-found:        (is-some feed),
      stats-found:       (is-some stats),
      display-name:      (match pentry p (get display-name p) "unknown"),
      is-active:         (match pentry p (get is-active p) false),
      composite-score:   (match stats s (get composite-score s) u0),
      uptime-score:      (match stats s (get uptime-score s)    u0),
      accuracy-score:    (match stats s (get accuracy-score s)  u0),
      latency-score:     (match stats s (get latency-score s)   u0),
      actual-reports:    (match stats s (get actual-reports s)  u0),
      last-report-block: (match last  l (get reported-at l)     u0),
      last-price:        (match last  l (get reported-price l)  u0)
    }
  )
)
