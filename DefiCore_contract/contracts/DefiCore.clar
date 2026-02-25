;; DefiCore.clar
;; Core AMM providing generalized Bitcoin DeFi liquidity primitives on Stacks.
;; The foundational bridge layer for BTC-native on-chain finance.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-POOL-NOT-FOUND        (err u101))
(define-constant ERR-POOL-ALREADY-EXISTS   (err u102))
(define-constant ERR-ZERO-AMOUNT           (err u103))
(define-constant ERR-INSUFFICIENT-BALANCE  (err u104))
(define-constant ERR-SLIPPAGE-TOO-HIGH     (err u105))
(define-constant ERR-INSUFFICIENT-LIQUIDITY (err u106))
(define-constant ERR-DEADLINE-PASSED       (err u107))
(define-constant ERR-INVALID-PAIR          (err u108))
(define-constant ERR-SAME-TOKEN            (err u109))
(define-constant ERR-MIN-LIQUIDITY        (err u110))
(define-constant ERR-CONTRACT-PAUSED       (err u111))
(define-constant ERR-INVALID-FEE           (err u112))
(define-constant ERR-OVERFLOW              (err u113))
(define-constant ERR-FLASH-LOAN-ACTIVE     (err u114))
(define-constant ERR-FLASH-LOAN-NOT-REPAID (err u115))
(define-constant ERR-INVALID-TOKEN         (err u116))

;; Minimum liquidity permanently locked on first deposit (prevents inflation attacks)
(define-constant MIN-LIQUIDITY u1000)

;; Fee basis points (30 = 0.30%)
(define-constant DEFAULT-SWAP-FEE-BPS u30)

;; Protocol fee share of swap fee (1/6 of swap fee goes to protocol)
(define-constant PROTOCOL-FEE-DENOMINATOR u6)

;; Basis point divisor
(define-constant BPS-DENOMINATOR u10000)

;; Precision multiplier for price calculations
(define-constant PRECISION u1000000)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var contract-paused bool false)
(define-data-var next-pool-id uint u0)
(define-data-var protocol-fee-enabled bool false)
(define-data-var protocol-fee-recipient principal CONTRACT-OWNER)
(define-data-var total-protocol-fees-stx uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Pool metadata keyed by pool-id
(define-map pools
  { pool-id: uint }
  {
    token-x: principal,          ;; SIP-010 token A
    token-y: principal,          ;; SIP-010 token B
    reserve-x: uint,             ;; current reserve of token X
    reserve-y: uint,             ;; current reserve of token Y
    total-lp-supply: uint,       ;; total LP tokens outstanding
    swap-fee-bps: uint,          ;; swap fee in basis points
    protocol-fee-bps: uint,      ;; protocol fee portion in basis points
    cumulative-volume-x: uint,   ;; lifetime volume in token X units
    cumulative-volume-y: uint,   ;; lifetime volume in token Y units
    last-block: uint,            ;; block of last interaction
    active: bool                 ;; whether pool accepts trades
  }
)

;; Reverse lookup: token pair -> pool-id
(define-map pair-to-pool-id
  { token-x: principal, token-y: principal }
  { pool-id: uint }
)

;; LP token balances: pool-id + owner -> lp-amount
(define-map lp-balances
  { pool-id: uint, owner: principal }
  { amount: uint }
)

;; Per-pool protocol fee accruals (in token-x and token-y)
(define-map protocol-fee-accruals
  { pool-id: uint }
  { fee-x: uint, fee-y: uint }
)

;; Price accumulators for TWAP (time-weighted average price)
;; Stores sum of (price * blocks-elapsed) for each pool
(define-map price-accumulators
  { pool-id: uint }
  {
    price-x-cumulative: uint,   ;; cumulative price of X in terms of Y
    price-y-cumulative: uint,   ;; cumulative price of Y in terms of X
    last-block: uint
  }
)

;; User position tracking
(define-map user-positions
  { owner: principal, pool-id: uint }
  {
    lp-deposited: uint,
    initial-reserve-x: uint,
    initial-reserve-y: uint,
    deposit-block: uint
  }
)

;; Flash loan state guard (pool-id -> in-use flag)
(define-map flash-loan-guard
  { pool-id: uint }
  { active: bool }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

;; Assert contract is not paused
(define-private (assert-not-paused)
  (if (var-get contract-paused)
    ERR-CONTRACT-PAUSED
    (ok true)
  )
)

;; Assert caller is contract owner
(define-private (assert-owner)
  (if (is-eq tx-sender CONTRACT-OWNER)
    (ok true)
    ERR-NOT-AUTHORIZED
  )
)

;; Integer square root (Babylonian method, iterative approximation)
(define-private (sqrt-uint (n uint))
  (if (is-eq n u0)
    u0
    (let (
      (x0 n)
      (x1 (/ (+ n u1) u2))
    )
      ;; Unroll several iterations (Clarity lacks while loops)
      (let ((a (if (< x1 x0) x1 x0)))
        (let ((b (/ (+ a (/ n a)) u2)))
          (let ((c (if (< b a) b a)))
            (let ((d (/ (+ c (/ n c)) u2)))
              (let ((e (if (< d c) d c)))
                (let ((f (/ (+ e (/ n e)) u2)))
                  (let ((g (if (< f e) f e)))
                    (let ((h (/ (+ g (/ n g)) u2)))
                      (if (< h g) h g)
                    )
                  )
                )
              )
            )
          )
        )
      )
    )
  )
)

;; Minimum of two uints
(define-private (min-uint (a uint) (b uint))
  (if (<= a b) a b)
)

;; Compute output amount for a constant-product swap (x * y = k)
;; dx_in: input amount (after fee), reserve-in, reserve-out
(define-private (get-amount-out
    (amount-in uint)
    (reserve-in uint)
    (reserve-out uint)
    (fee-bps uint)
  )
  (let (
    ;; Deduct swap fee from input
    (amount-in-with-fee (/ (* amount-in (- BPS-DENOMINATOR fee-bps)) BPS-DENOMINATOR))
    (numerator (* amount-in-with-fee reserve-out))
    (denominator (+ reserve-in amount-in-with-fee))
  )
    (if (or (is-eq reserve-in u0) (is-eq reserve-out u0) (is-eq denominator u0))
      u0
      (/ numerator denominator)
    )
  )
)

;; Compute input amount needed for desired output
(define-private (get-amount-in
    (amount-out uint)
    (reserve-in uint)
    (reserve-out uint)
    (fee-bps uint)
  )
  (let (
    (numerator (* reserve-in amount-out BPS-DENOMINATOR))
    (denominator (* (- reserve-out amount-out) (- BPS-DENOMINATOR fee-bps)))
  )
    (if (or (is-eq denominator u0) (>= amount-out reserve-out))
      u0
      (+ (/ numerator denominator) u1)
    )
  )
)

;; Update TWAP price accumulators
(define-private (update-price-accumulators (pool-id uint) (reserve-x uint) (reserve-y uint))
  (let (
    (acc (default-to
      { price-x-cumulative: u0, price-y-cumulative: u0, last-block: stacks-block-height }
      (map-get? price-accumulators { pool-id: pool-id })
    ))
    (elapsed (- stacks-block-height (get last-block acc)))
  )
    (if (> elapsed u0)
      (let (
        (price-x (if (is-eq reserve-y u0) u0 (/ (* reserve-x PRECISION) reserve-y)))
        (price-y (if (is-eq reserve-x u0) u0 (/ (* reserve-y PRECISION) reserve-x)))
      )
        (map-set price-accumulators
          { pool-id: pool-id }
          {
            price-x-cumulative: (+ (get price-x-cumulative acc) (* price-x elapsed)),
            price-y-cumulative: (+ (get price-y-cumulative acc) (* price-y elapsed)),
            last-block: stacks-block-height
          }
        )
      )
      true
    )
  )
)

;; Read pool or return error
(define-private (get-pool-or-err (pool-id uint))
  (match (map-get? pools { pool-id: pool-id })
    pool (ok pool)
    ERR-POOL-NOT-FOUND
  )
)

;; Read LP balance for caller
(define-private (get-lp-balance (pool-id uint) (owner principal))
  (default-to u0
    (get amount (map-get? lp-balances { pool-id: pool-id, owner: owner }))
  )
)

;; Mint LP tokens to recipient
(define-private (mint-lp (pool-id uint) (recipient principal) (amount uint))
  (let ((current (get-lp-balance pool-id recipient)))
    (map-set lp-balances
      { pool-id: pool-id, owner: recipient }
      { amount: (+ current amount) }
    )
  )
)

;; Burn LP tokens from holder
(define-private (burn-lp (pool-id uint) (holder principal) (amount uint))
  (let ((current (get-lp-balance pool-id holder)))
    (if (< current amount)
      false
      (begin
        (map-set lp-balances
          { pool-id: pool-id, owner: holder }
          { amount: (- current amount) }
        )
        true
      )
    )
  )
)

;; ============================================================
;; POOL MANAGEMENT
;; ============================================================

;; Create a new liquidity pool for a token pair.
;; token-x and token-y must be distinct SIP-010 fungible token contracts.
;; The caller must provide both tokens in canonical order (token-x < token-y
;; by convention to avoid duplicate pools).
(define-public (create-pool
    (token-x principal)
    (token-y principal)
    (initial-x uint)
    (initial-y uint)
    (swap-fee-bps uint)
  )
  (begin
    (try! (assert-not-paused))
    ;; Validate tokens are not the same
    (asserts! (not (is-eq token-x token-y)) ERR-SAME-TOKEN)
    ;; Validate fee range (0 - 100 bps = 0% - 1%)
    (asserts! (<= swap-fee-bps u100) ERR-INVALID-FEE)
    ;; Validate initial amounts
    (asserts! (> initial-x u0) ERR-ZERO-AMOUNT)
    (asserts! (> initial-y u0) ERR-ZERO-AMOUNT)
    ;; Ensure pool does not already exist for this pair
    (asserts!
      (is-none (map-get? pair-to-pool-id { token-x: token-x, token-y: token-y }))
      ERR-POOL-ALREADY-EXISTS
    )
    (asserts!
      (is-none (map-get? pair-to-pool-id { token-x: token-y, token-y: token-x }))
      ERR-POOL-ALREADY-EXISTS
    )

    (let (
      (pool-id (var-get next-pool-id))
      ;; Geometric mean of initial deposits as initial LP supply
      (lp-supply (sqrt-uint (* initial-x initial-y)))
    )
      (asserts! (> lp-supply MIN-LIQUIDITY) ERR-MIN-LIQUIDITY)

      ;; Permanently lock MIN-LIQUIDITY by crediting to the contract itself
      (let ((caller-lp (- lp-supply MIN-LIQUIDITY)))
        ;; Store pool state
        (map-set pools
          { pool-id: pool-id }
          {
            token-x: token-x,
            token-y: token-y,
            reserve-x: initial-x,
            reserve-y: initial-y,
            total-lp-supply: lp-supply,
            swap-fee-bps: swap-fee-bps,
            protocol-fee-bps: (if (var-get protocol-fee-enabled)
              (/ swap-fee-bps PROTOCOL-FEE-DENOMINATOR)
              u0
            ),
            cumulative-volume-x: u0,
            cumulative-volume-y: u0,
            last-block: stacks-block-height,
            active: true
          }
        )
        ;; Register pair lookup (both orderings)
        (map-set pair-to-pool-id { token-x: token-x, token-y: token-y } { pool-id: pool-id })
        (map-set pair-to-pool-id { token-x: token-y, token-y: token-x } { pool-id: pool-id })

        ;; Initialize price accumulators
        (map-set price-accumulators
          { pool-id: pool-id }
          {
            price-x-cumulative: u0,
            price-y-cumulative: u0,
            last-block: stacks-block-height
          }
        )

        ;; Initialize protocol fee accruals
        (map-set protocol-fee-accruals { pool-id: pool-id } { fee-x: u0, fee-y: u0 })

        ;; Mint locked LP to contract address
        (mint-lp pool-id (as-contract tx-sender) MIN-LIQUIDITY)
        ;; Mint remaining LP to creator
        (mint-lp pool-id tx-sender caller-lp)

        ;; Track user position
        (map-set user-positions
          { owner: tx-sender, pool-id: pool-id }
          {
            lp-deposited: caller-lp,
            initial-reserve-x: initial-x,
            initial-reserve-y: initial-y,
            deposit-block: stacks-block-height
          }
        )

        ;; Advance pool-id counter
        (var-set next-pool-id (+ pool-id u1))

        (ok pool-id)
      )
    )
  )
)

;; ============================================================
;; LIQUIDITY PROVISION
;; ============================================================

;; Add liquidity to an existing pool.
;; Caller specifies desired amounts; contract enforces the current ratio.
;; Returns LP tokens minted to tx-sender.
(define-public (add-liquidity
    (pool-id uint)
    (amount-x-desired uint)
    (amount-y-desired uint)
    (amount-x-min uint)
    (amount-y-min uint)
    (deadline uint)
  )
  (begin
    (try! (assert-not-paused))
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> amount-x-desired u0) ERR-ZERO-AMOUNT)
    (asserts! (> amount-y-desired u0) ERR-ZERO-AMOUNT)

    (let ((pool (try! (get-pool-or-err pool-id))))
      (asserts! (get active pool) ERR-POOL-NOT-FOUND)

      (let (
        (reserve-x (get reserve-x pool))
        (reserve-y (get reserve-y pool))
        (total-lp  (get total-lp-supply pool))
      )
        ;; Calculate optimal amounts maintaining current ratio
        (let (
          (amount-x-optimal
            (if (is-eq reserve-x u0)
              amount-x-desired
              (/ (* amount-y-desired reserve-x) reserve-y)
            )
          )
          (amount-y-optimal
            (if (is-eq reserve-y u0)
              amount-y-desired
              (/ (* amount-x-desired reserve-y) reserve-x)
            )
          )
        )
          (let (
            (actual-x (min-uint amount-x-desired amount-x-optimal))
            (actual-y (min-uint amount-y-desired amount-y-optimal))
          )
            (asserts! (>= actual-x amount-x-min) ERR-SLIPPAGE-TOO-HIGH)
            (asserts! (>= actual-y amount-y-min) ERR-SLIPPAGE-TOO-HIGH)

            ;; Compute LP tokens to mint (proportional to smaller share)
            (let (
              (lp-from-x (if (is-eq reserve-x u0) u0 (/ (* actual-x total-lp) reserve-x)))
              (lp-from-y (if (is-eq reserve-y u0) u0 (/ (* actual-y total-lp) reserve-y)))
              (lp-minted (if (is-eq total-lp u0)
                (sqrt-uint (* actual-x actual-y))
                (min-uint lp-from-x lp-from-y)
              ))
            )
              (asserts! (> lp-minted u0) ERR-INSUFFICIENT-LIQUIDITY)

              ;; Update price accumulators before reserve change
              (update-price-accumulators pool-id reserve-x reserve-y)

              ;; Update pool reserves
              (map-set pools
                { pool-id: pool-id }
                (merge pool {
                  reserve-x: (+ reserve-x actual-x),
                  reserve-y: (+ reserve-y actual-y),
                  total-lp-supply: (+ total-lp lp-minted),
                  last-block: stacks-block-height
                })
              )

              ;; Mint LP tokens
              (mint-lp pool-id tx-sender lp-minted)

              ;; Update user position
              (let ((pos (default-to
                { lp-deposited: u0, initial-reserve-x: u0, initial-reserve-y: u0, deposit-block: stacks-block-height }
                (map-get? user-positions { owner: tx-sender, pool-id: pool-id })
              )))
                (map-set user-positions
                  { owner: tx-sender, pool-id: pool-id }
                  {
                    lp-deposited: (+ (get lp-deposited pos) lp-minted),
                    initial-reserve-x: (+ reserve-x actual-x),
                    initial-reserve-y: (+ reserve-y actual-y),
                    deposit-block: stacks-block-height
                  }
                )
              )

              (ok { lp-minted: lp-minted, amount-x: actual-x, amount-y: actual-y })
            )
          )
        )
      )
    )
  )
)

;; Remove liquidity from a pool.
;; Burns LP tokens and returns proportional share of reserves.
(define-public (remove-liquidity
    (pool-id uint)
    (lp-amount uint)
    (amount-x-min uint)
    (amount-y-min uint)
    (deadline uint)
  )
  (begin
    (try! (assert-not-paused))
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> lp-amount u0) ERR-ZERO-AMOUNT)

    (let (
      (pool (try! (get-pool-or-err pool-id)))
      (caller-lp (get-lp-balance pool-id tx-sender))
    )
      (asserts! (>= caller-lp lp-amount) ERR-INSUFFICIENT-BALANCE)
      (asserts! (get active pool) ERR-POOL-NOT-FOUND)

      (let (
        (reserve-x (get reserve-x pool))
        (reserve-y (get reserve-y pool))
        (total-lp  (get total-lp-supply pool))
        ;; Proportional amounts to return
        (out-x (/ (* lp-amount reserve-x) total-lp))
        (out-y (/ (* lp-amount reserve-y) total-lp))
      )
        (asserts! (>= out-x amount-x-min) ERR-SLIPPAGE-TOO-HIGH)
        (asserts! (>= out-y amount-y-min) ERR-SLIPPAGE-TOO-HIGH)
        (asserts! (> out-x u0) ERR-INSUFFICIENT-LIQUIDITY)
        (asserts! (> out-y u0) ERR-INSUFFICIENT-LIQUIDITY)

        ;; Update price accumulators
        (update-price-accumulators pool-id reserve-x reserve-y)

        ;; Burn LP tokens
        (asserts! (burn-lp pool-id tx-sender lp-amount) ERR-INSUFFICIENT-BALANCE)

        ;; Update pool reserves
        (map-set pools
          { pool-id: pool-id }
          (merge pool {
            reserve-x: (- reserve-x out-x),
            reserve-y: (- reserve-y out-y),
            total-lp-supply: (- total-lp lp-amount),
            last-block: stacks-block-height
          })
        )

        (ok { amount-x: out-x, amount-y: out-y, lp-burned: lp-amount })
      )
    )
  )
)

;; ============================================================
;; SWAPS
;; ============================================================

;; Swap exact tokens in for tokens out (token-x -> token-y direction).
;; amount-y-min protects against front-running (slippage guard).
(define-public (swap-exact-x-for-y
    (pool-id uint)
    (amount-x-in uint)
    (amount-y-min uint)
    (deadline uint)
  )
  (begin
    (try! (assert-not-paused))
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> amount-x-in u0) ERR-ZERO-AMOUNT)

    (let ((pool (try! (get-pool-or-err pool-id))))
      (asserts! (get active pool) ERR-POOL-NOT-FOUND)

      (let (
        (reserve-x (get reserve-x pool))
        (reserve-y (get reserve-y pool))
        (fee-bps   (get swap-fee-bps pool))
      )
        (asserts! (> reserve-y u0) ERR-INSUFFICIENT-LIQUIDITY)

        (let (
          (amount-y-out (get-amount-out amount-x-in reserve-x reserve-y fee-bps))
          (fee-x (/ (* amount-x-in fee-bps) BPS-DENOMINATOR))
          (protocol-fee-x
            (if (var-get protocol-fee-enabled)
              (/ fee-x PROTOCOL-FEE-DENOMINATOR)
              u0
            )
          )
        )
          (asserts! (>= amount-y-out amount-y-min) ERR-SLIPPAGE-TOO-HIGH)
          (asserts! (> amount-y-out u0) ERR-INSUFFICIENT-LIQUIDITY)
          (asserts! (< amount-y-out reserve-y) ERR-INSUFFICIENT-LIQUIDITY)

          ;; Update price accumulators before reserve change
          (update-price-accumulators pool-id reserve-x reserve-y)

          ;; Accrue protocol fee
          (if (> protocol-fee-x u0)
            (let ((accruals (default-to { fee-x: u0, fee-y: u0 }
              (map-get? protocol-fee-accruals { pool-id: pool-id }))))
              (map-set protocol-fee-accruals
                { pool-id: pool-id }
                { fee-x: (+ (get fee-x accruals) protocol-fee-x), fee-y: (get fee-y accruals) }
              )
            )
            false
          )

          ;; Update reserves (fee stays in pool, increasing LP value)
          (map-set pools
            { pool-id: pool-id }
            (merge pool {
              reserve-x: (+ reserve-x amount-x-in),
              reserve-y: (- reserve-y amount-y-out),
              cumulative-volume-x: (+ (get cumulative-volume-x pool) amount-x-in),
              last-block: stacks-block-height
            })
          )

          (ok { amount-y-out: amount-y-out, fee-x: fee-x })
        )
      )
    )
  )
)

;; Swap exact tokens in for tokens out (token-y -> token-x direction).
(define-public (swap-exact-y-for-x
    (pool-id uint)
    (amount-y-in uint)
    (amount-x-min uint)
    (deadline uint)
  )
  (begin
    (try! (assert-not-paused))
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> amount-y-in u0) ERR-ZERO-AMOUNT)

    (let ((pool (try! (get-pool-or-err pool-id))))
      (asserts! (get active pool) ERR-POOL-NOT-FOUND)

      (let (
        (reserve-x (get reserve-x pool))
        (reserve-y (get reserve-y pool))
        (fee-bps   (get swap-fee-bps pool))
      )
        (asserts! (> reserve-x u0) ERR-INSUFFICIENT-LIQUIDITY)

        (let (
          (amount-x-out (get-amount-out amount-y-in reserve-y reserve-x fee-bps))
          (fee-y (/ (* amount-y-in fee-bps) BPS-DENOMINATOR))
          (protocol-fee-y
            (if (var-get protocol-fee-enabled)
              (/ fee-y PROTOCOL-FEE-DENOMINATOR)
              u0
            )
          )
        )
          (asserts! (>= amount-x-out amount-x-min) ERR-SLIPPAGE-TOO-HIGH)
          (asserts! (> amount-x-out u0) ERR-INSUFFICIENT-LIQUIDITY)
          (asserts! (< amount-x-out reserve-x) ERR-INSUFFICIENT-LIQUIDITY)

          ;; Update price accumulators
          (update-price-accumulators pool-id reserve-x reserve-y)

          ;; Accrue protocol fee
          (if (> protocol-fee-y u0)
            (let ((accruals (default-to { fee-x: u0, fee-y: u0 }
              (map-get? protocol-fee-accruals { pool-id: pool-id }))))
              (map-set protocol-fee-accruals
                { pool-id: pool-id }
                { fee-x: (get fee-x accruals), fee-y: (+ (get fee-y accruals) protocol-fee-y) }
              )
            )
            false
          )

          ;; Update reserves
          (map-set pools
            { pool-id: pool-id }
            (merge pool {
              reserve-x: (- reserve-x amount-x-out),
              reserve-y: (+ reserve-y amount-y-in),
              cumulative-volume-y: (+ (get cumulative-volume-y pool) amount-y-in),
              last-block: stacks-block-height
            })
          )

          (ok { amount-x-out: amount-x-out, fee-y: fee-y })
        )
      )
    )
  )
)

;; Swap with exact output amount (caller specifies desired output, not input).
;; direction: true = X->Y, false = Y->X
(define-public (swap-for-exact-out
    (pool-id uint)
    (amount-out uint)
    (amount-in-max uint)
    (direction bool)
    (deadline uint)
  )
  (begin
    (try! (assert-not-paused))
    (asserts! (<= stacks-block-height deadline) ERR-DEADLINE-PASSED)
    (asserts! (> amount-out u0) ERR-ZERO-AMOUNT)

    (let ((pool (try! (get-pool-or-err pool-id))))
      (asserts! (get active pool) ERR-POOL-NOT-FOUND)

      (let (
        (reserve-x (get reserve-x pool))
        (reserve-y (get reserve-y pool))
        (fee-bps   (get swap-fee-bps pool))
        (reserve-in  (if direction reserve-x reserve-y))
        (reserve-out (if direction reserve-y reserve-x))
      )
        (asserts! (< amount-out reserve-out) ERR-INSUFFICIENT-LIQUIDITY)

        (let ((amount-in (get-amount-in amount-out reserve-in reserve-out fee-bps)))
          (asserts! (> amount-in u0) ERR-INSUFFICIENT-LIQUIDITY)
          (asserts! (<= amount-in amount-in-max) ERR-SLIPPAGE-TOO-HIGH)

          ;; Update price accumulators
          (update-price-accumulators pool-id reserve-x reserve-y)

          ;; Update reserves based on direction
          (map-set pools
            { pool-id: pool-id }
            (merge pool {
              reserve-x: (if direction
                (+ reserve-x amount-in)
                (- reserve-x amount-out)
              ),
              reserve-y: (if direction
                (- reserve-y amount-out)
                (+ reserve-y amount-in)
              ),
              cumulative-volume-x: (if direction
                (+ (get cumulative-volume-x pool) amount-in)
                (+ (get cumulative-volume-x pool) amount-out)
              ),
              cumulative-volume-y: (if direction
                (+ (get cumulative-volume-y pool) amount-out)
                (+ (get cumulative-volume-y pool) amount-in)
              ),
              last-block: stacks-block-height
            })
          )

          (ok { amount-in: amount-in, amount-out: amount-out })
        )
      )
    )
  )
)

;; ============================================================
;; FLASH LOANS
;; ============================================================

;; Execute a flash loan from a pool.
;; Borrows amount-x tokens and amount-y tokens, expecting them returned
;; plus a fee within the same transaction (enforced by state guard).
;; The callback pattern here uses a post-execution reserve check.
(define-public (flash-loan
    (pool-id uint)
    (borrow-x uint)
    (borrow-y uint)
    (repay-x uint)
    (repay-y uint)
  )
  (begin
    (try! (assert-not-paused))

    ;; Ensure no re-entrancy on this pool
    (asserts!
      (not (default-to false (get active (map-get? flash-loan-guard { pool-id: pool-id }))))
      ERR-FLASH-LOAN-ACTIVE
    )

    (let ((pool (try! (get-pool-or-err pool-id))))
      (asserts! (get active pool) ERR-POOL-NOT-FOUND)
      (asserts! (or (> borrow-x u0) (> borrow-y u0)) ERR-ZERO-AMOUNT)
      (asserts! (<= borrow-x (get reserve-x pool)) ERR-INSUFFICIENT-LIQUIDITY)
      (asserts! (<= borrow-y (get reserve-y pool)) ERR-INSUFFICIENT-LIQUIDITY)

      ;; Flash loan fee: 0.09% (9 bps)
      (let (
        (flash-fee-bps u9)
        (fee-x (/ (* borrow-x flash-fee-bps) BPS-DENOMINATOR))
        (fee-y (/ (* borrow-y flash-fee-bps) BPS-DENOMINATOR))
        (min-repay-x (+ borrow-x fee-x))
        (min-repay-y (+ borrow-y fee-y))
      )
        ;; Validate repayment covers principal + fee
        (asserts! (>= repay-x min-repay-x) ERR-FLASH-LOAN-NOT-REPAID)
        (asserts! (>= repay-y min-repay-y) ERR-FLASH-LOAN-NOT-REPAID)

        ;; Set flash loan guard
        (map-set flash-loan-guard { pool-id: pool-id } { active: true })

        ;; Update reserves (borrow reduces, repayment restores + fee)
        (let (
          (new-reserve-x (- (+ (get reserve-x pool) repay-x) borrow-x))
          (new-reserve-y (- (+ (get reserve-y pool) repay-y) borrow-y))
        )
          ;; Validate k constant is maintained or improved
          (asserts!
            (>=
              (* new-reserve-x new-reserve-y)
              (* (get reserve-x pool) (get reserve-y pool))
            )
            ERR-FLASH-LOAN-NOT-REPAID
          )

          (map-set pools
            { pool-id: pool-id }
            (merge pool {
              reserve-x: new-reserve-x,
              reserve-y: new-reserve-y,
              last-block: stacks-block-height
            })
          )

          ;; Clear flash loan guard
          (map-set flash-loan-guard { pool-id: pool-id } { active: false })

          (ok { fee-x: fee-x, fee-y: fee-y, new-reserve-x: new-reserve-x, new-reserve-y: new-reserve-y })
        )
      )
    )
  )
)

;; ============================================================
;; LP TOKEN TRANSFER
;; ============================================================

;; Transfer LP tokens between principals.
(define-public (transfer-lp
    (pool-id uint)
    (amount uint)
    (recipient principal)
  )
  (begin
    (asserts! (> amount u0) ERR-ZERO-AMOUNT)
    (asserts! (not (is-eq tx-sender recipient)) ERR-INVALID-TOKEN)
    (let ((sender-bal (get-lp-balance pool-id tx-sender)))
      (asserts! (>= sender-bal amount) ERR-INSUFFICIENT-BALANCE)
      ;; Deduct from sender
      (asserts! (burn-lp pool-id tx-sender amount) ERR-INSUFFICIENT-BALANCE)
      ;; Credit recipient
      (mint-lp pool-id recipient amount)
      (ok true)
    )
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

;; Pause or unpause the contract.
(define-public (set-paused (paused bool))
  (begin
    (try! (assert-owner))
    (var-set contract-paused paused)
    (ok paused)
  )
)

;; Enable or disable protocol fee collection.
(define-public (set-protocol-fee-enabled (enabled bool))
  (begin
    (try! (assert-owner))
    (var-set protocol-fee-enabled enabled)
    (ok enabled)
  )
)

;; Update the protocol fee recipient address.
(define-public (set-protocol-fee-recipient (recipient principal))
  (begin
    (try! (assert-owner))
    (var-set protocol-fee-recipient recipient)
    (ok recipient)
  )
)

;; Deactivate a pool (prevents new swaps; LP can still withdraw).
(define-public (deactivate-pool (pool-id uint))
  (begin
    (try! (assert-owner))
    (let ((pool (try! (get-pool-or-err pool-id))))
      (map-set pools { pool-id: pool-id } (merge pool { active: false }))
      (ok true)
    )
  )
)

;; Reactivate a previously deactivated pool.
(define-public (reactivate-pool (pool-id uint))
  (begin
    (try! (assert-owner))
    (let ((pool (try! (get-pool-or-err pool-id))))
      (map-set pools { pool-id: pool-id } (merge pool { active: true }))
      (ok true)
    )
  )
)

;; Update swap fee for a pool (owner only).
(define-public (update-pool-fee (pool-id uint) (new-fee-bps uint))
  (begin
    (try! (assert-owner))
    (asserts! (<= new-fee-bps u100) ERR-INVALID-FEE)
    (let ((pool (try! (get-pool-or-err pool-id))))
      (map-set pools
        { pool-id: pool-id }
        (merge pool {
          swap-fee-bps: new-fee-bps,
          protocol-fee-bps: (if (var-get protocol-fee-enabled)
            (/ new-fee-bps PROTOCOL-FEE-DENOMINATOR)
            u0
          )
        })
      )
      (ok true)
    )
  )
)

;; Collect accrued protocol fees from a pool (owner or fee recipient only).
(define-public (collect-protocol-fees (pool-id uint))
  (begin
    (asserts!
      (or (is-eq tx-sender CONTRACT-OWNER) (is-eq tx-sender (var-get protocol-fee-recipient)))
      ERR-NOT-AUTHORIZED
    )
    (let ((accruals (default-to { fee-x: u0, fee-y: u0 }
      (map-get? protocol-fee-accruals { pool-id: pool-id }))))
      ;; Reset accruals
      (map-set protocol-fee-accruals { pool-id: pool-id } { fee-x: u0, fee-y: u0 })
      (ok { collected-fee-x: (get fee-x accruals), collected-fee-y: (get fee-y accruals) })
    )
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

;; Get full pool state.
(define-read-only (get-pool (pool-id uint))
  (map-get? pools { pool-id: pool-id })
)

;; Get pool ID for a token pair.
(define-read-only (get-pool-id-for-pair (token-x principal) (token-y principal))
  (match (map-get? pair-to-pool-id { token-x: token-x, token-y: token-y })
    result (some (get pool-id result))
    (match (map-get? pair-to-pool-id { token-x: token-y, token-y: token-x })
      result2 (some (get pool-id result2))
      none
    )
  )
)

;; Get LP token balance for an account.
(define-read-only (get-lp-token-balance (pool-id uint) (owner principal))
  (get-lp-balance pool-id owner)
)

;; Get the current spot price of token-x in terms of token-y (scaled by PRECISION).
(define-read-only (get-spot-price-x-in-y (pool-id uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (let (
      (rx (get reserve-x pool))
      (ry (get reserve-y pool))
    )
      (if (or (is-eq rx u0) (is-eq ry u0))
        u0
        (/ (* ry PRECISION) rx)
      )
    )
    u0
  )
)

;; Get the current spot price of token-y in terms of token-x (scaled by PRECISION).
(define-read-only (get-spot-price-y-in-x (pool-id uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (let (
      (rx (get reserve-x pool))
      (ry (get reserve-y pool))
    )
      (if (or (is-eq rx u0) (is-eq ry u0))
        u0
        (/ (* rx PRECISION) ry)
      )
    )
    u0
  )
)

;; Quote: given amount-in of token-x, how much token-y out (inclusive of fee)?
(define-read-only (quote-swap-x-for-y (pool-id uint) (amount-x-in uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (get-amount-out amount-x-in (get reserve-x pool) (get reserve-y pool) (get swap-fee-bps pool))
    u0
  )
)

;; Quote: given amount-in of token-y, how much token-x out (inclusive of fee)?
(define-read-only (quote-swap-y-for-x (pool-id uint) (amount-y-in uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (get-amount-out amount-y-in (get reserve-y pool) (get reserve-x pool) (get swap-fee-bps pool))
    u0
  )
)

;; Quote: given desired amount-out of token-y, how much token-x in required?
(define-read-only (quote-exact-y-out (pool-id uint) (amount-y-out uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (get-amount-in amount-y-out (get reserve-x pool) (get reserve-y pool) (get swap-fee-bps pool))
    u0
  )
)

;; Quote: given desired amount-out of token-x, how much token-y in required?
(define-read-only (quote-exact-x-out (pool-id uint) (amount-x-out uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (get-amount-in amount-x-out (get reserve-y pool) (get reserve-x pool) (get swap-fee-bps pool))
    u0
  )
)

;; Get price accumulators for TWAP calculation.
(define-read-only (get-price-accumulators (pool-id uint))
  (map-get? price-accumulators { pool-id: pool-id })
)

;; Get user position data.
(define-read-only (get-user-position (owner principal) (pool-id uint))
  (map-get? user-positions { owner: owner, pool-id: pool-id })
)

;; Get protocol fee accruals for a pool.
(define-read-only (get-protocol-fee-accruals (pool-id uint))
  (default-to { fee-x: u0, fee-y: u0 }
    (map-get? protocol-fee-accruals { pool-id: pool-id })
  )
)

;; Get total number of pools created.
(define-read-only (get-pool-count)
  (var-get next-pool-id)
)

;; Get contract pause state.
(define-read-only (is-paused)
  (var-get contract-paused)
)

;; Get protocol fee enabled state.
(define-read-only (is-protocol-fee-enabled)
  (var-get protocol-fee-enabled)
)

;; Get protocol fee recipient.
(define-read-only (get-protocol-fee-recipient)
  (var-get protocol-fee-recipient)
)

;; Estimate LP tokens that would be received for a given deposit.
(define-read-only (estimate-lp-tokens (pool-id uint) (amount-x uint) (amount-y uint))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (let (
      (rx (get reserve-x pool))
      (ry (get reserve-y pool))
      (total-lp (get total-lp-supply pool))
    )
      (if (is-eq total-lp u0)
        (sqrt-uint (* amount-x amount-y))
        (min-uint
          (/ (* amount-x total-lp) rx)
          (/ (* amount-y total-lp) ry)
        )
      )
    )
    u0
  )
)

;; Get pool invariant k = reserve-x * reserve-y.
(define-read-only (get-invariant (pool-id uint))
  (match (map-get? pools { pool-id: pool-id })
    pool (* (get reserve-x pool) (get reserve-y pool))
    u0
  )
)

;; Get price impact percentage (in basis points) for a given swap.
;; direction: true = X->Y, false = Y->X
(define-read-only (get-price-impact-bps (pool-id uint) (amount-in uint) (direction bool))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (let (
      (rx (get reserve-x pool))
      (ry (get reserve-y pool))
      (fee-bps (get swap-fee-bps pool))
      (reserve-in  (if direction rx ry))
      (reserve-out (if direction ry rx))
      (amount-out (get-amount-out amount-in reserve-in reserve-out fee-bps))
      (spot-before (if (is-eq reserve-in u0) u0 (/ (* reserve-out PRECISION) reserve-in)))
      (spot-after
        (if (is-eq (+ reserve-in amount-in) u0)
          u0
          (/ (* (- reserve-out amount-out) PRECISION) (+ reserve-in amount-in))
        )
      )
    )
      (if (or (is-eq spot-before u0) (>= spot-after spot-before))
        u0
        (/ (* (- spot-before spot-after) BPS-DENOMINATOR) spot-before)
      )
    )
    u0
  )
)
