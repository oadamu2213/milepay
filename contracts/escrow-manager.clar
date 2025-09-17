;; Escrow Manager Contract
;; Handles secure payment escrow for last-mile delivery services

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-OWNER-ONLY (err u100))
(define-constant ERR-NOT-FOUND (err u101))
(define-constant ERR-UNAUTHORIZED (err u102))
(define-constant ERR-INVALID-STATE (err u103))
(define-constant ERR-INSUFFICIENT-FUNDS (err u104))
(define-constant ERR-ALREADY-EXISTS (err u105))
(define-constant ERR-TIMEOUT-NOT-REACHED (err u106))
(define-constant ERR-INVALID-AMOUNT (err u107))
(define-constant ERR-DISPUTE-ACTIVE (err u108))

;; Data Variables
(define-data-var next-order-id uint u1)
(define-data-var platform-fee-rate uint u250) ;; 2.5% in basis points (250/10000)
(define-data-var max-escrow-timeout uint u1440) ;; 10 days in blocks (assuming 10min blocks)
(define-data-var total-platform-fees uint u0)

;; Escrow States
(define-constant STATE-CREATED u0)
(define-constant STATE-FUNDED u1)
(define-constant STATE-IN-DELIVERY u2)
(define-constant STATE-DELIVERED u3)
(define-constant STATE-CONFIRMED u4)
(define-constant STATE-DISPUTED u5)
(define-constant STATE-RESOLVED u6)
(define-constant STATE-REFUNDED u7)
(define-constant STATE-RELEASED u8)

;; Data Maps
(define-map escrow-orders
    { order-id: uint }
    {
        customer: principal,
        merchant: principal,
        delivery-provider: (optional principal),
        amount: uint,
        platform-fee: uint,
        state: uint,
        created-at: uint,
        timeout-block: uint,
        delivery-address: (string-ascii 500),
        order-details: (string-ascii 1000),
        dispute-reason: (optional (string-ascii 500))
    }
)

(define-map user-balances
    { user: principal }
    { balance: uint }
)

(define-map provider-reputation
    { provider: principal }
    {
        total-deliveries: uint,
        successful-deliveries: uint,
        total-earnings: uint,
        reputation-score: uint, ;; 0-100 scale
        last-updated: uint
    }
)

(define-map dispute-records
    { order-id: uint }
    {
        disputed-by: principal,
        dispute-reason: (string-ascii 500),
        created-at: uint,
        resolved-at: (optional uint),
        resolution: (optional (string-ascii 500)),
        resolver: (optional principal)
    }
)

(define-map authorized-resolvers
    { resolver: principal }
    { authorized-at: uint }
)

;; Private Functions
(define-private (calculate-platform-fee (amount uint))
    (/ (* amount (var-get platform-fee-rate)) u10000)
)

(define-private (update-provider-reputation (provider principal) (successful bool))
    (let (
        (current-rep (default-to
            {
                total-deliveries: u0,
                successful-deliveries: u0,
                total-earnings: u0,
                reputation-score: u100,
                last-updated: stacks-block-height
            }
            (map-get? provider-reputation { provider: provider })
        ))
        (new-total (+ (get total-deliveries current-rep) u1))
        (new-successful (if successful
            (+ (get successful-deliveries current-rep) u1)
            (get successful-deliveries current-rep)
        ))
        (new-score (if (> new-total u0)
            (/ (* new-successful u100) new-total)
            u100
        ))
    )
    (map-set provider-reputation
        { provider: provider }
        (merge current-rep {
            total-deliveries: new-total,
            successful-deliveries: new-successful,
            reputation-score: new-score,
            last-updated: stacks-block-height
        })
    ))
)

(define-private (is-authorized-resolver (resolver principal))
    (or
        (is-eq resolver CONTRACT-OWNER)
        (is-some (map-get? authorized-resolvers { resolver: resolver }))
    )
)

;; Public Functions

;; Create a new escrow order
(define-public (create-order
    (merchant principal)
    (amount uint)
    (delivery-address (string-ascii 500))
    (order-details (string-ascii 1000))
    (timeout-blocks uint)
)
    (let (
        (order-id (var-get next-order-id))
        (platform-fee (calculate-platform-fee amount))
        (total-amount (+ amount platform-fee))
        (timeout-block (+ stacks-block-height timeout-blocks))
    )
        (asserts! (> amount u0) ERR-INVALID-AMOUNT)
        (asserts! (<= timeout-blocks (var-get max-escrow-timeout)) ERR-TIMEOUT-NOT-REACHED)
        (asserts! (is-none (map-get? escrow-orders { order-id: order-id })) ERR-ALREADY-EXISTS)
        
        ;; Transfer funds to contract (customer pays amount + platform fee)
        (try! (stx-transfer? total-amount tx-sender (as-contract tx-sender)))
        
        ;; Create escrow order
        (map-set escrow-orders
            { order-id: order-id }
            {
                customer: tx-sender,
                merchant: merchant,
                delivery-provider: none,
                amount: amount,
                platform-fee: platform-fee,
                state: STATE-FUNDED,
                created-at: stacks-block-height,
                timeout-block: timeout-block,
                delivery-address: delivery-address,
                order-details: order-details,
                dispute-reason: none
            }
        )
        
        (var-set next-order-id (+ order-id u1))
        (ok order-id)
    )
)

;; Assign delivery provider to order
(define-public (assign-delivery-provider (order-id uint) (provider principal))
    (let (
        (order (unwrap! (map-get? escrow-orders { order-id: order-id }) ERR-NOT-FOUND))
    )
        (asserts! (is-eq tx-sender (get merchant order)) ERR-UNAUTHORIZED)
        (asserts! (is-eq (get state order) STATE-FUNDED) ERR-INVALID-STATE)
        
        (map-set escrow-orders
            { order-id: order-id }
            (merge order {
                delivery-provider: (some provider),
                state: STATE-IN-DELIVERY
            })
        )
        (ok true)
    )
)

;; Mark order as delivered (called by delivery provider)
(define-public (mark-delivered (order-id uint))
    (let (
        (order (unwrap! (map-get? escrow-orders { order-id: order-id }) ERR-NOT-FOUND))
    )
        (asserts! (is-eq (some tx-sender) (get delivery-provider order)) ERR-UNAUTHORIZED)
        (asserts! (is-eq (get state order) STATE-IN-DELIVERY) ERR-INVALID-STATE)
        
        (map-set escrow-orders
            { order-id: order-id }
            (merge order { state: STATE-DELIVERED })
        )
        (ok true)
    )
)

;; Customer confirms delivery and releases payment
(define-public (confirm-delivery (order-id uint))
    (let (
        (order (unwrap! (map-get? escrow-orders { order-id: order-id }) ERR-NOT-FOUND))
        (provider (unwrap! (get delivery-provider order) ERR-NOT-FOUND))
    )
        (asserts! (is-eq tx-sender (get customer order)) ERR-UNAUTHORIZED)
        (asserts! (is-eq (get state order) STATE-DELIVERED) ERR-INVALID-STATE)
        
        ;; Release payment to delivery provider
        (try! (as-contract (stx-transfer? (get amount order) tx-sender provider)))
        
        ;; Update platform fees
        (var-set total-platform-fees (+ (var-get total-platform-fees) (get platform-fee order)))
        
        ;; Update provider reputation
        (update-provider-reputation provider true)
        
        ;; Update provider earnings
        (match (map-get? provider-reputation { provider: provider })
            current-rep (map-set provider-reputation
                { provider: provider }
                (merge current-rep {
                    total-earnings: (+ (get total-earnings current-rep) (get amount order))
                })
            )
            true
        )
        
        ;; Update order state
        (map-set escrow-orders
            { order-id: order-id }
            (merge order { state: STATE-RELEASED })
        )
        (ok true)
    )
)

;; Request refund for undelivered order
(define-public (request-refund (order-id uint))
    (let (
        (order (unwrap! (map-get? escrow-orders { order-id: order-id }) ERR-NOT-FOUND))
    )
        (asserts! (is-eq tx-sender (get customer order)) ERR-UNAUTHORIZED)
        (asserts! (or
            (is-eq (get state order) STATE-FUNDED)
            (and
                (>= stacks-block-height (get timeout-block order))
                (not (is-eq (get state order) STATE-RELEASED))
            )
        ) ERR-INVALID-STATE)
        
        ;; Return funds to customer (minus platform fee if already processed)
        (let (
            (refund-amount (if (is-eq (get state order) STATE-FUNDED)
                (+ (get amount order) (get platform-fee order))
                (get amount order)
            ))
        )
            (try! (as-contract (stx-transfer? refund-amount tx-sender (get customer order))))
        )
        
        ;; Update provider reputation if applicable
        (match (get delivery-provider order)
            provider (update-provider-reputation provider false)
            true
        )
        
        ;; Update order state
        (map-set escrow-orders
            { order-id: order-id }
            (merge order { state: STATE-REFUNDED })
        )
        (ok true)
    )
)

;; Create dispute for order
(define-public (create-dispute (order-id uint) (reason (string-ascii 500)))
    (let (
        (order (unwrap! (map-get? escrow-orders { order-id: order-id }) ERR-NOT-FOUND))
    )
        (asserts! (or
            (is-eq tx-sender (get customer order))
            (is-eq (some tx-sender) (get delivery-provider order))
        ) ERR-UNAUTHORIZED)
        (asserts! (or
            (is-eq (get state order) STATE-DELIVERED)
            (is-eq (get state order) STATE-IN-DELIVERY)
        ) ERR-INVALID-STATE)
        
        ;; Create dispute record
        (map-set dispute-records
            { order-id: order-id }
            {
                disputed-by: tx-sender,
                dispute-reason: reason,
                created-at: stacks-block-height,
                resolved-at: none,
                resolution: none,
                resolver: none
            }
        )
        
        ;; Update order state
        (map-set escrow-orders
            { order-id: order-id }
            (merge order {
                state: STATE-DISPUTED,
                dispute-reason: (some reason)
            })
        )
        (ok true)
    )
)

;; Resolve dispute (authorized resolvers only)
(define-public (resolve-dispute
    (order-id uint)
    (resolution (string-ascii 500))
    (refund-to-customer bool)
)
    (let (
        (order (unwrap! (map-get? escrow-orders { order-id: order-id }) ERR-NOT-FOUND))
        (dispute (unwrap! (map-get? dispute-records { order-id: order-id }) ERR-NOT-FOUND))
    )
        (asserts! (is-authorized-resolver tx-sender) ERR-UNAUTHORIZED)
        (asserts! (is-eq (get state order) STATE-DISPUTED) ERR-INVALID-STATE)
        
        ;; Process resolution
        (if refund-to-customer
            ;; Refund to customer
            (try! (as-contract (stx-transfer? (get amount order) tx-sender (get customer order))))
            ;; Pay delivery provider
            (let ((provider (unwrap! (get delivery-provider order) ERR-NOT-FOUND)))
                (try! (as-contract (stx-transfer? (get amount order) tx-sender provider)))
            )
        )
        
        ;; Update platform fees
        (var-set total-platform-fees (+ (var-get total-platform-fees) (get platform-fee order)))
        
        ;; Update dispute record
        (map-set dispute-records
            { order-id: order-id }
            (merge dispute {
                resolved-at: (some stacks-block-height),
                resolution: (some resolution),
                resolver: (some tx-sender)
            })
        )
        
        ;; Update order state
        (map-set escrow-orders
            { order-id: order-id }
            (merge order { state: STATE-RESOLVED })
        )
        (ok true)
    )
)

;; Owner functions
(define-public (authorize-resolver (resolver principal))
    (begin
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-OWNER-ONLY)
        (map-set authorized-resolvers
            { resolver: resolver }
            { authorized-at: stacks-block-height }
        )
        (ok true)
    )
)

(define-public (update-platform-fee-rate (new-rate uint))
    (begin
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-OWNER-ONLY)
        (asserts! (<= new-rate u1000) ERR-INVALID-AMOUNT) ;; Max 10%
        (var-set platform-fee-rate new-rate)
        (ok true)
    )
)

(define-public (withdraw-platform-fees (amount uint))
    (begin
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-OWNER-ONLY)
        (asserts! (<= amount (var-get total-platform-fees)) ERR-INSUFFICIENT-FUNDS)
        (try! (as-contract (stx-transfer? amount tx-sender CONTRACT-OWNER)))
        (var-set total-platform-fees (- (var-get total-platform-fees) amount))
        (ok true)
    )
)

;; Read-only functions
(define-read-only (get-order (order-id uint))
    (map-get? escrow-orders { order-id: order-id })
)

(define-read-only (get-provider-reputation (provider principal))
    (map-get? provider-reputation { provider: provider })
)

(define-read-only (get-dispute (order-id uint))
    (map-get? dispute-records { order-id: order-id })
)

(define-read-only (get-platform-fee-rate)
    (var-get platform-fee-rate)
)

(define-read-only (get-total-platform-fees)
    (var-get total-platform-fees)
)

(define-read-only (get-next-order-id)
    (var-get next-order-id)
)

(define-read-only (calculate-total-cost (amount uint))
    (+ amount (calculate-platform-fee amount))
)

