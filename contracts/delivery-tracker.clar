;; Delivery Tracker Contract
;; Manages delivery lifecycle states and event logging for last-mile orders

;; Constants and Errors
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-OWNER-ONLY (err u100))
(define-constant ERR-NOT-FOUND (err u101))
(define-constant ERR-UNAUTHORIZED (err u102))
(define-constant ERR-INVALID-STATE (err u103))
(define-constant ERR-ALREADY-EXISTS (err u104))

;; Delivery States
(define-constant STATE-CREATED u0)
(define-constant STATE-ASSIGNED u1)
(define-constant STATE-PICKED-UP u2)
(define-constant STATE-IN-TRANSIT u3)
(define-constant STATE-OUT-FOR-DELIVERY u4)
(define-constant STATE-DELIVERED u5)
(define-constant STATE-CONFIRMED u6)
(define-constant STATE-DISPUTED u7)
(define-constant STATE-CANCELLED u8)

;; Data Vars
(define-data-var next-shipment-id uint u1)

;; Maps
(define-map shipments
  { shipment-id: uint }
  {
    customer: principal,
    merchant: principal,
    provider: (optional principal),
    state: uint,
    created-at: uint,
    updated-at: uint,
    pickup-location: (string-ascii 200),
    dropoff-location: (string-ascii 200),
    order-notes: (optional (string-ascii 500))
  }
)

(define-map shipment-events
  { event-id: uint }
  {
    shipment-id: uint,
    actor: principal,
    state: uint,
    note: (optional (string-ascii 200)),
    at: uint
  }
)

(define-data-var next-event-id uint u1)

(define-map provider-stats
  { provider: principal }
  {
    total: uint,
    delivered: uint,
    cancelled: uint,
    last-updated: uint
  }
)

;; Private helpers
(define-private (log-event (shipment-id uint) (state uint) (note (optional (string-ascii 200))))
  (let (
    (eid (var-get next-event-id))
  )
    (map-set shipment-events
      { event-id: eid }
      {
        shipment-id: shipment-id,
        actor: tx-sender,
        state: state,
        note: note,
        at: stacks-block-height
      }
    )
    (var-set next-event-id (+ eid u1))
    eid
  )
)

(define-private (update-provider (provider principal) (final-state uint))
  (let (
    (cur (default-to { total: u0, delivered: u0, cancelled: u0, last-updated: stacks-block-height }
                      (map-get? provider-stats { provider: provider })))
    (new-total (+ (get total cur) u1))
    (new-delivered (if (is-eq final-state STATE-CONFIRMED)
                       (+ (get delivered cur) u1)
                       (get delivered cur)))
    (new-cancelled (if (is-eq final-state STATE-CANCELLED)
                       (+ (get cancelled cur) u1)
                       (get cancelled cur)))
  )
    (map-set provider-stats { provider: provider }
      (merge cur {
        total: new-total,
        delivered: new-delivered,
        cancelled: new-cancelled,
        last-updated: stacks-block-height
      })
    )
  )
)

(define-private (is-actor (user principal) (shipment {
  customer: principal,
  merchant: principal,
  provider: (optional principal),
  state: uint,
  created-at: uint,
  updated-at: uint,
  pickup-location: (string-ascii 200),
  dropoff-location: (string-ascii 200),
  order-notes: (optional (string-ascii 500))
}))
  (or
    (is-eq user (get merchant shipment))
    (is-eq user (get customer shipment))
    (match (get provider shipment)
      p (is-eq user p)
      false
    )
  )
)

;; Public
;; Create new shipment tracking record
(define-public (create-shipment
  (merchant principal)
  (pickup (string-ascii 200))
  (dropoff (string-ascii 200))
  (note (optional (string-ascii 500)))
)
  (let (
    (sid (var-get next-shipment-id))
  )
    (map-set shipments { shipment-id: sid }
      {
        customer: tx-sender,
        merchant: merchant,
        provider: none,
        state: STATE-CREATED,
        created-at: stacks-block-height,
        updated-at: stacks-block-height,
        pickup-location: pickup,
        dropoff-location: dropoff,
        order-notes: note
      }
    )
    (var-set next-shipment-id (+ sid u1))
    (log-event sid STATE-CREATED none)
    (ok sid)
  )
)

;; Assign provider (merchant only)
(define-public (assign-provider (shipment-id uint) (provider principal))
  (let (
    (s (unwrap! (map-get? shipments { shipment-id: shipment-id }) ERR-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get merchant s)) ERR-UNAUTHORIZED)
    (asserts! (is-eq (get state s) STATE-CREATED) ERR-INVALID-STATE)
    (map-set shipments { shipment-id: shipment-id }
      (merge s { provider: (some provider), state: STATE-ASSIGNED, updated-at: stacks-block-height })
    )
    (log-event shipment-id STATE-ASSIGNED none)
    (ok true)
  )
)

;; Status transitions (provider only where applicable)
(define-public (mark-picked-up (shipment-id uint) (note (optional (string-ascii 200))))
  (let ((s (unwrap! (map-get? shipments { shipment-id: shipment-id }) ERR-NOT-FOUND)))
    (asserts! (is-eq (some tx-sender) (get provider s)) ERR-UNAUTHORIZED)
    (asserts! (is-eq (get state s) STATE-ASSIGNED) ERR-INVALID-STATE)
    (map-set shipments { shipment-id: shipment-id }
      (merge s { state: STATE-PICKED-UP, updated-at: stacks-block-height })
    )
    (log-event shipment-id STATE-PICKED-UP note)
    (ok true)
  )
)

(define-public (mark-in-transit (shipment-id uint) (note (optional (string-ascii 200))))
  (let ((s (unwrap! (map-get? shipments { shipment-id: shipment-id }) ERR-NOT-FOUND)))
    (asserts! (is-eq (some tx-sender) (get provider s)) ERR-UNAUTHORIZED)
    (asserts! (is-eq (get state s) STATE-PICKED-UP) ERR-INVALID-STATE)
    (map-set shipments { shipment-id: shipment-id }
      (merge s { state: STATE-IN-TRANSIT, updated-at: stacks-block-height })
    )
    (log-event shipment-id STATE-IN-TRANSIT note)
    (ok true)
  )
)

(define-public (mark-out-for-delivery (shipment-id uint) (note (optional (string-ascii 200))))
  (let ((s (unwrap! (map-get? shipments { shipment-id: shipment-id }) ERR-NOT-FOUND)))
    (asserts! (is-eq (some tx-sender) (get provider s)) ERR-UNAUTHORIZED)
    (asserts! (is-eq (get state s) STATE-IN-TRANSIT) ERR-INVALID-STATE)
    (map-set shipments { shipment-id: shipment-id }
      (merge s { state: STATE-OUT-FOR-DELIVERY, updated-at: stacks-block-height })
    )
    (log-event shipment-id STATE-OUT-FOR-DELIVERY note)
    (ok true)
  )
)

(define-public (mark-delivered (shipment-id uint) (note (optional (string-ascii 200))))
  (let ((s (unwrap! (map-get? shipments { shipment-id: shipment-id }) ERR-NOT-FOUND)))
    (asserts! (is-eq (some tx-sender) (get provider s)) ERR-UNAUTHORIZED)
    (asserts! (is-eq (get state s) STATE-OUT-FOR-DELIVERY) ERR-INVALID-STATE)
    (map-set shipments { shipment-id: shipment-id }
      (merge s { state: STATE-DELIVERED, updated-at: stacks-block-height })
    )
    (log-event shipment-id STATE-DELIVERED note)
    (ok true)
  )
)

;; Customer confirmation or dispute
(define-public (confirm-delivery (shipment-id uint) (note (optional (string-ascii 200))))
  (let ((s (unwrap! (map-get? shipments { shipment-id: shipment-id }) ERR-NOT-FOUND)))
    (asserts! (is-eq tx-sender (get customer s)) ERR-UNAUTHORIZED)
    (asserts! (is-eq (get state s) STATE-DELIVERED) ERR-INVALID-STATE)
    (map-set shipments { shipment-id: shipment-id }
      (merge s { state: STATE-CONFIRMED, updated-at: stacks-block-height })
    )
    (match (get provider s)
      p (update-provider p STATE-CONFIRMED)
      true
    )
    (log-event shipment-id STATE-CONFIRMED note)
    (ok true)
  )
)

(define-public (raise-dispute (shipment-id uint) (reason (string-ascii 200)))
  (let ((s (unwrap! (map-get? shipments { shipment-id: shipment-id }) ERR-NOT-FOUND)))
    (asserts! (or (is-eq tx-sender (get customer s)) (is-eq tx-sender (get merchant s))) ERR-UNAUTHORIZED)
    (asserts! (or (is-eq (get state s) STATE-DELIVERED) (is-eq (get state s) STATE-OUT-FOR-DELIVERY)) ERR-INVALID-STATE)
    (map-set shipments { shipment-id: shipment-id }
      (merge s { state: STATE-DISPUTED, updated-at: stacks-block-height })
    )
    (log-event shipment-id STATE-DISPUTED (some reason))
    (ok true)
  )
)

(define-public (cancel-shipment (shipment-id uint) (note (optional (string-ascii 200))))
  (let ((s (unwrap! (map-get? shipments { shipment-id: shipment-id }) ERR-NOT-FOUND)))
    (asserts! (is-actor tx-sender s) ERR-UNAUTHORIZED)
    (asserts! (or (is-eq (get state s) STATE-CREATED) (is-eq (get state s) STATE-ASSIGNED)) ERR-INVALID-STATE)
    (map-set shipments { shipment-id: shipment-id }
      (merge s { state: STATE-CANCELLED, updated-at: stacks-block-height })
    )
    (match (get provider s)
      p (update-provider p STATE-CANCELLED)
      true
    )
    (log-event shipment-id STATE-CANCELLED note)
    (ok true)
  )
)

;; Read-only
(define-read-only (get-shipment (shipment-id uint)) (map-get? shipments { shipment-id: shipment-id }))
(define-read-only (get-next-shipment-id) (var-get next-shipment-id))
(define-read-only (get-provider-stats (provider principal)) (map-get? provider-stats { provider: provider }))
(define-read-only (get-event (event-id uint)) (map-get? shipment-events { event-id: event-id }))
(define-read-only (get-next-event-id) (var-get next-event-id))

