;; title: slot-allocation-manager
;; version: 1.0.0
;; summary: Manages airport slot allocation, trading, and real-time swaps
;; description: Issues seasonal slot allocations with use-it-or-lose-it rules,
;;              enables slot trading between airlines, handles real-time swaps for delays,
;;              and manages pricing based on demand

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-invalid-price (err u104))
(define-constant err-slot-used (err u105))
(define-constant err-insufficient-payment (err u106))
(define-constant err-not-for-sale (err u107))
(define-constant err-invalid-status (err u108))
(define-constant err-swap-not-approved (err u109))

(define-constant slot-status-active u1)
(define-constant slot-status-used u2)
(define-constant slot-status-forfeited u3)
(define-constant slot-status-for-sale u4)

;; data vars
(define-data-var slot-id-nonce uint u0)
(define-data-var base-price uint u1000000) ;; Base price in micro-STX
(define-data-var peak-multiplier uint u200) ;; 200% = 2x for peak hours
(define-data-var usage-threshold uint u80) ;; 80% usage required to retain slot

;; data maps
(define-map slots
  { slot-id: uint }
  {
    owner: principal,
    runway: (string-ascii 10),
    slot-time: uint,
    duration: uint,
    status: uint,
    price: uint,
    season: (string-ascii 20),
    usage-count: uint,
    created-at: uint
  }
)

(define-map slot-listings
  { slot-id: uint }
  {
    seller: principal,
    asking-price: uint,
    listed-at: uint
  }
)

(define-map swap-requests
  { request-id: uint }
  {
    requester: principal,
    requester-slot: uint,
    target-slot: uint,
    target-owner: principal,
    approved: bool,
    created-at: uint
  }
)

(define-map airline-stats
  { airline: principal }
  {
    total-slots: uint,
    active-slots: uint,
    compliance-score: uint
  }
)

(define-data-var swap-id-nonce uint u0)

;; private functions
(define-private (is-slot-owner (slot-id uint) (user principal))
  (match (map-get? slots { slot-id: slot-id })
    slot (is-eq (get owner slot) user)
    false
  )
)

(define-private (calculate-dynamic-price (base uint) (is-peak bool))
  (if is-peak
    (/ (* base (var-get peak-multiplier)) u100)
    base
  )
)

(define-private (update-airline-stats (airline principal) (delta-total int) (delta-active int))
  (let
    (
      (current-stats (default-to 
        { total-slots: u0, active-slots: u0, compliance-score: u100 }
        (map-get? airline-stats { airline: airline })
      ))
    )
    (map-set airline-stats
      { airline: airline }
      {
        total-slots: (if (>= delta-total 0)
          (+ (get total-slots current-stats) (to-uint delta-total))
          (- (get total-slots current-stats) (to-uint (* delta-total -1)))
        ),
        active-slots: (if (>= delta-active 0)
          (+ (get active-slots current-stats) (to-uint delta-active))
          (- (get active-slots current-stats) (to-uint (* delta-active -1)))
        ),
        compliance-score: (get compliance-score current-stats)
      }
    )
    (ok true)
  )
)

;; public functions
(define-public (allocate-slot (runway (string-ascii 10)) (slot-time uint) (duration uint) (season (string-ascii 20)) (is-peak bool))
  (let
    (
      (new-slot-id (+ (var-get slot-id-nonce) u1))
      (calculated-price (calculate-dynamic-price (var-get base-price) is-peak))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set slots
      { slot-id: new-slot-id }
      {
        owner: tx-sender,
        runway: runway,
        slot-time: slot-time,
        duration: duration,
        status: slot-status-active,
        price: calculated-price,
        season: season,
        usage-count: u0,
        created-at: stacks-block-height
      }
    )
    (var-set slot-id-nonce new-slot-id)
    (unwrap! (update-airline-stats tx-sender 1 1) err-owner-only)
    (ok new-slot-id)
  )
)

(define-public (assign-slot-to-airline (slot-id uint) (airline principal))
  (let
    (
      (slot (unwrap! (map-get? slots { slot-id: slot-id }) err-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set slots
      { slot-id: slot-id }
      (merge slot { owner: airline })
    )
    (unwrap! (update-airline-stats airline 1 1) err-owner-only)
    (ok true)
  )
)

(define-public (use-slot (slot-id uint))
  (let
    (
      (slot (unwrap! (map-get? slots { slot-id: slot-id }) err-not-found))
    )
    (asserts! (is-slot-owner slot-id tx-sender) err-unauthorized)
    (asserts! (is-eq (get status slot) slot-status-active) err-invalid-status)
    (map-set slots
      { slot-id: slot-id }
      (merge slot { 
        status: slot-status-used,
        usage-count: (+ (get usage-count slot) u1)
      })
    )
    (ok true)
  )
)

(define-public (list-slot-for-sale (slot-id uint) (asking-price uint))
  (let
    (
      (slot (unwrap! (map-get? slots { slot-id: slot-id }) err-not-found))
    )
    (asserts! (is-slot-owner slot-id tx-sender) err-unauthorized)
    (asserts! (> asking-price u0) err-invalid-price)
    (asserts! (is-eq (get status slot) slot-status-active) err-invalid-status)
    (map-set slot-listings
      { slot-id: slot-id }
      {
        seller: tx-sender,
        asking-price: asking-price,
        listed-at: stacks-block-height
      }
    )
    (map-set slots
      { slot-id: slot-id }
      (merge slot { status: slot-status-for-sale })
    )
    (ok true)
  )
)

(define-public (purchase-slot (slot-id uint))
  (let
    (
      (slot (unwrap! (map-get? slots { slot-id: slot-id }) err-not-found))
      (listing (unwrap! (map-get? slot-listings { slot-id: slot-id }) err-not-for-sale))
      (seller (get seller listing))
      (price (get asking-price listing))
    )
    (asserts! (is-eq (get status slot) slot-status-for-sale) err-not-for-sale)
    (try! (stx-transfer? price tx-sender seller))
    (map-delete slot-listings { slot-id: slot-id })
    (map-set slots
      { slot-id: slot-id }
      (merge slot { 
        owner: tx-sender,
        status: slot-status-active
      })
    )
    (unwrap! (update-airline-stats seller -1 -1) err-unauthorized)
    (unwrap! (update-airline-stats tx-sender 1 1) err-unauthorized)
    (ok true)
  )
)

(define-public (cancel-listing (slot-id uint))
  (let
    (
      (slot (unwrap! (map-get? slots { slot-id: slot-id }) err-not-found))
      (listing (unwrap! (map-get? slot-listings { slot-id: slot-id }) err-not-found))
    )
    (asserts! (is-eq (get seller listing) tx-sender) err-unauthorized)
    (map-delete slot-listings { slot-id: slot-id })
    (map-set slots
      { slot-id: slot-id }
      (merge slot { status: slot-status-active })
    )
    (ok true)
  )
)

(define-public (request-slot-swap (my-slot-id uint) (target-slot-id uint))
  (let
    (
      (my-slot (unwrap! (map-get? slots { slot-id: my-slot-id }) err-not-found))
      (target-slot (unwrap! (map-get? slots { slot-id: target-slot-id }) err-not-found))
      (new-swap-id (+ (var-get swap-id-nonce) u1))
    )
    (asserts! (is-slot-owner my-slot-id tx-sender) err-unauthorized)
    (map-set swap-requests
      { request-id: new-swap-id }
      {
        requester: tx-sender,
        requester-slot: my-slot-id,
        target-slot: target-slot-id,
        target-owner: (get owner target-slot),
        approved: false,
        created-at: stacks-block-height
      }
    )
    (var-set swap-id-nonce new-swap-id)
    (ok new-swap-id)
  )
)

(define-public (approve-swap (request-id uint))
  (let
    (
      (swap-request (unwrap! (map-get? swap-requests { request-id: request-id }) err-not-found))
      (requester-slot (unwrap! (map-get? slots { slot-id: (get requester-slot swap-request) }) err-not-found))
      (target-slot (unwrap! (map-get? slots { slot-id: (get target-slot swap-request) }) err-not-found))
    )
    (asserts! (is-eq tx-sender (get target-owner swap-request)) err-unauthorized)
    (map-set slots
      { slot-id: (get requester-slot swap-request) }
      (merge requester-slot { owner: tx-sender })
    )
    (map-set slots
      { slot-id: (get target-slot swap-request) }
      (merge target-slot { owner: (get requester swap-request) })
    )
    (map-set swap-requests
      { request-id: request-id }
      (merge swap-request { approved: true })
    )
    (ok true)
  )
)

(define-public (forfeit-slot (slot-id uint))
  (let
    (
      (slot (unwrap! (map-get? slots { slot-id: slot-id }) err-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set slots
      { slot-id: slot-id }
      (merge slot { status: slot-status-forfeited })
    )
    (unwrap! (update-airline-stats (get owner slot) 0 -1) err-owner-only)
    (ok true)
  )
)

(define-public (update-base-price (new-price uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set base-price new-price)
    (ok true)
  )
)

(define-public (update-peak-multiplier (new-multiplier uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set peak-multiplier new-multiplier)
    (ok true)
  )
)

;; read only functions
(define-read-only (get-slot-details (slot-id uint))
  (ok (map-get? slots { slot-id: slot-id }))
)

(define-read-only (get-slot-listing (slot-id uint))
  (ok (map-get? slot-listings { slot-id: slot-id }))
)

(define-read-only (get-swap-request (request-id uint))
  (ok (map-get? swap-requests { request-id: request-id }))
)

(define-read-only (get-airline-statistics (airline principal))
  (ok (map-get? airline-stats { airline: airline }))
)

(define-read-only (get-current-base-price)
  (ok (var-get base-price))
)

(define-read-only (get-peak-price)
  (ok (calculate-dynamic-price (var-get base-price) true))
)

(define-read-only (is-owner (slot-id uint) (user principal))
  (ok (is-slot-owner slot-id user))
)

(define-read-only (get-total-slots)
  (ok (var-get slot-id-nonce))
)

