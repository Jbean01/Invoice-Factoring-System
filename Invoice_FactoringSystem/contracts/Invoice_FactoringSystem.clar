;; Invoice Factoring System
;; A smart contract for invoice factoring with early payment discounts
;; Uses manual timestamp management instead of block-height

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-invalid-params (err u103))
(define-constant err-invoice-expired (err u104))
(define-constant err-invoice-paid (err u105))
(define-constant err-invoice-factored (err u106))
(define-constant err-insufficient-funds (err u107))
(define-constant err-invalid-status (err u108))
(define-constant err-not-factor (err u109))
(define-constant err-factor-exists (err u110))
(define-constant err-discount-too-high (err u111))

;; Invoice Status Constants
(define-constant STATUS-PENDING u1)
(define-constant STATUS-APPROVED u2)
(define-constant STATUS-FACTORED u3)
(define-constant STATUS-PAID u4)
(define-constant STATUS-DEFAULTED u5)
(define-constant STATUS-CANCELLED u6)

;; Data Variables
(define-data-var invoice-nonce uint u0)
(define-data-var platform-fee-bps uint u50) ;; 0.5% = 50 basis points
(define-data-var max-discount-rate uint u2000) ;; Max 20% discount
(define-data-var default-grace-period uint u604800) ;; 7 days in seconds

;; Maps

;; Factor (investor) registry
(define-map factors
  principal
  {
    is-active: bool,
    total-factored: uint,
    total-invested: uint,
    successful-invoices: uint,
    defaulted-invoices: uint,
    reputation-score: uint,
    registered-at: uint
  }
)

;; Invoice records
(define-map invoices
  uint ;; invoice-id
  {
    issuer: principal,
    debtor: principal,
    factor: (optional principal),
    amount: uint,
    discount-rate: uint,
    platform-fee: uint,
    issue-date: uint,
    due-date: uint,
    factored-date: uint,
    paid-date: uint,
    status: uint,
    description: (string-ascii 256),
    invoice-number: (string-ascii 64)
  }
)

;; Payment history for each invoice
(define-map invoice-payments
  { invoice-id: uint, payment-index: uint }
  {
    payer: principal,
    amount: uint,
    paid-at: uint,
    payment-type: (string-ascii 20)
  }
)

(define-map invoice-payment-count
  uint ;; invoice-id
  uint ;; count
)

;; User invoice tracking
(define-map issuer-invoices
  { issuer: principal, index: uint }
  uint ;; invoice-id
)

(define-map issuer-invoice-count
  principal
  uint
)

(define-map debtor-invoices
  { debtor: principal, index: uint }
  uint ;; invoice-id
)

(define-map debtor-invoice-count
  principal
  uint
)

(define-map factor-invoices
  { factor: principal, index: uint }
  uint ;; invoice-id
)

(define-map factor-invoice-count
  principal
  uint
)

;; Protocol statistics
(define-data-var total-invoices uint u0)
(define-data-var total-invoice-value uint u0)
(define-data-var total-factored-value uint u0)
(define-data-var total-paid-value uint u0)
(define-data-var total-fees-collected uint u0)
(define-data-var active-factors uint u0)

;; Private Helper Functions

(define-private (calculate-platform-fee (amount uint))
  (/ (* amount (var-get platform-fee-bps)) u10000)
)

(define-private (calculate-discount-amount (amount uint) (discount-rate uint))
  (/ (* amount discount-rate) u10000)
)

(define-private (calculate-factored-amount (amount uint) (discount-rate uint))
  (let (
    (discount (calculate-discount-amount amount discount-rate))
    (platform-fee (calculate-platform-fee amount))
  )
    (- (- amount discount) platform-fee)
  )
)

(define-private (get-count-or-default (counter (optional uint)))
  (default-to u0 counter)
)

(define-private (increment-issuer-count (issuer principal))
  (let ((current (default-to u0 (map-get? issuer-invoice-count issuer))))
    (map-set issuer-invoice-count issuer (+ current u1))
    current
  )
)

(define-private (increment-debtor-count (debtor principal))
  (let ((current (default-to u0 (map-get? debtor-invoice-count debtor))))
    (map-set debtor-invoice-count debtor (+ current u1))
    current
  )
)

(define-private (increment-factor-count (factor principal))
  (let ((current (default-to u0 (map-get? factor-invoice-count factor))))
    (map-set factor-invoice-count factor (+ current u1))
    current
  )
)

(define-private (increment-payment-count (invoice-id uint))
  (let ((current (default-to u0 (map-get? invoice-payment-count invoice-id))))
    (map-set invoice-payment-count invoice-id (+ current u1))
    current
  )
)

;; Public Functions - Factor Management

(define-public (register-as-factor (current-time uint))
  (begin
    (asserts! (is-none (map-get? factors tx-sender)) err-factor-exists)
    (map-set factors tx-sender {
      is-active: true,
      total-factored: u0,
      total-invested: u0,
      successful-invoices: u0,
      defaulted-invoices: u0,
      reputation-score: u100,
      registered-at: current-time
    })
    (var-set active-factors (+ (var-get active-factors) u1))
    (ok true)
  )
)

(define-public (deactivate-factor (factor principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (let ((factor-data (unwrap! (map-get? factors factor) err-not-found)))
      (map-set factors factor (merge factor-data { is-active: false }))
      (var-set active-factors (- (var-get active-factors) u1))
      (ok true)
    )
  )
)

(define-public (reactivate-factor (factor principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (let ((factor-data (unwrap! (map-get? factors factor) err-not-found)))
      (map-set factors factor (merge factor-data { is-active: true }))
      (var-set active-factors (+ (var-get active-factors) u1))
      (ok true)
    )
  )
)

;; Public Functions - Invoice Creation

(define-public (create-invoice
  (debtor principal)
  (amount uint)
  (discount-rate uint)
  (due-date uint)
  (current-time uint)
  (description (string-ascii 256))
  (invoice-number (string-ascii 64)))
  (let (
    (invoice-id (var-get invoice-nonce))
    (platform-fee (calculate-platform-fee amount))
    (issuer-index (increment-issuer-count tx-sender))
    (debtor-index (increment-debtor-count debtor))
  )
    ;; Validations
    (asserts! (> amount u0) err-invalid-params)
    (asserts! (> due-date current-time) err-invalid-params)
    (asserts! (<= discount-rate (var-get max-discount-rate)) err-discount-too-high)
    (asserts! (not (is-eq tx-sender debtor)) err-invalid-params)
    
    ;; Create invoice record
    (map-set invoices invoice-id {
      issuer: tx-sender,
      debtor: debtor,
      factor: none,
      amount: amount,
      discount-rate: discount-rate,
      platform-fee: platform-fee,
      issue-date: current-time,
      due-date: due-date,
      factored-date: u0,
      paid-date: u0,
      status: STATUS-PENDING,
      description: description,
      invoice-number: invoice-number
    })
    
    ;; Add to issuer's invoice list
    (map-set issuer-invoices 
      { issuer: tx-sender, index: issuer-index }
      invoice-id)
    
    ;; Add to debtor's invoice list
    (map-set debtor-invoices 
      { debtor: debtor, index: debtor-index }
      invoice-id)
    
    ;; Update stats
    (var-set invoice-nonce (+ invoice-id u1))
    (var-set total-invoices (+ (var-get total-invoices) u1))
    (var-set total-invoice-value (+ (var-get total-invoice-value) amount))
    
    (ok invoice-id)
  )
)

(define-public (approve-invoice (invoice-id uint))
  (let ((invoice (unwrap! (map-get? invoices invoice-id) err-not-found)))
    (asserts! (is-eq tx-sender (get debtor invoice)) err-unauthorized)
    (asserts! (is-eq (get status invoice) STATUS-PENDING) err-invalid-status)
    
    (map-set invoices invoice-id 
      (merge invoice { status: STATUS-APPROVED }))
    (ok true)
  )
)

;; Public Functions - Invoice Factoring

(define-public (factor-invoice (invoice-id uint) (current-time uint))
  (let (
    (invoice (unwrap! (map-get? invoices invoice-id) err-not-found))
    (factor-data (unwrap! (map-get? factors tx-sender) err-not-factor))
    (factored-amount (calculate-factored-amount 
                      (get amount invoice) 
                      (get discount-rate invoice)))
    (factor-index (increment-factor-count tx-sender))
  )
    ;; Validations
    (asserts! (get is-active factor-data) err-not-factor)
    (asserts! (is-eq (get status invoice) STATUS-APPROVED) err-invalid-status)
    (asserts! (< current-time (get due-date invoice)) err-invoice-expired)
    
    ;; Transfer funds to issuer
    (try! (stx-transfer? factored-amount tx-sender (get issuer invoice)))
    
    ;; Update invoice
    (map-set invoices invoice-id (merge invoice {
      factor: (some tx-sender),
      factored-date: current-time,
      status: STATUS-FACTORED
    }))
    
    ;; Add to factor's invoice list
    (map-set factor-invoices 
      { factor: tx-sender, index: factor-index }
      invoice-id)
    
    ;; Update factor stats
    (map-set factors tx-sender (merge factor-data {
      total-factored: (+ (get total-factored factor-data) u1),
      total-invested: (+ (get total-invested factor-data) factored-amount)
    }))
    
    ;; Update protocol stats
    (var-set total-factored-value 
      (+ (var-get total-factored-value) factored-amount))
    
    (ok factored-amount)
  )
)

;; Public Functions - Invoice Payment

(define-public (pay-invoice (invoice-id uint) (current-time uint))
  (let (
    (invoice (unwrap! (map-get? invoices invoice-id) err-not-found))
    (payment-index (increment-payment-count invoice-id))
    (amount (get amount invoice))
    (factor-address (unwrap! (get factor invoice) err-invalid-status))
    (factor-data (unwrap! (map-get? factors factor-address) err-not-found))
  )
    ;; Validations
    (asserts! (is-eq tx-sender (get debtor invoice)) err-unauthorized)
    (asserts! (is-eq (get status invoice) STATUS-FACTORED) err-invalid-status)
    
    ;; Transfer full amount to factor
    (try! (stx-transfer? amount tx-sender factor-address))
    
    ;; Transfer platform fee to contract
    (try! (stx-transfer? (get platform-fee invoice) tx-sender (as-contract tx-sender)))
    
    ;; Record payment
    (map-set invoice-payments
      { invoice-id: invoice-id, payment-index: payment-index }
      {
        payer: tx-sender,
        amount: amount,
        paid-at: current-time,
        payment-type: "full-payment"
      })
    
    ;; Update invoice status
    (map-set invoices invoice-id (merge invoice {
      status: STATUS-PAID,
      paid-date: current-time
    }))
    
    ;; Update factor stats
    (map-set factors factor-address (merge factor-data {
      successful-invoices: (+ (get successful-invoices factor-data) u1),
      reputation-score: (+ (get reputation-score factor-data) u10)
    }))
    
    ;; Update protocol stats
    (var-set total-paid-value (+ (var-get total-paid-value) amount))
    (var-set total-fees-collected 
      (+ (var-get total-fees-collected) (get platform-fee invoice)))
    
    (ok true)
  )
)

(define-public (mark-invoice-defaulted 
  (invoice-id uint) 
  (current-time uint))
  (let (
    (invoice (unwrap! (map-get? invoices invoice-id) err-not-found))
    (factor-address (unwrap! (get factor invoice) err-invalid-status))
    (factor-data (unwrap! (map-get? factors factor-address) err-not-found))
    (grace-period (var-get default-grace-period))
  )
    ;; Validations
    (asserts! (is-eq tx-sender factor-address) err-unauthorized)
    (asserts! (is-eq (get status invoice) STATUS-FACTORED) err-invalid-status)
    (asserts! (>= current-time (+ (get due-date invoice) grace-period)) 
              err-invalid-params)
    
    ;; Update invoice status
    (map-set invoices invoice-id (merge invoice {
      status: STATUS-DEFAULTED
    }))
    
    ;; Update factor stats (penalize reputation)
    (map-set factors factor-address (merge factor-data {
      defaulted-invoices: (+ (get defaulted-invoices factor-data) u1),
      reputation-score: (if (> (get reputation-score factor-data) u20)
                          (- (get reputation-score factor-data) u20)
                          u0)
    }))
    
    (ok true)
  )
)

;; Public Functions - Invoice Management

(define-public (cancel-invoice (invoice-id uint))
  (let ((invoice (unwrap! (map-get? invoices invoice-id) err-not-found)))
    (asserts! (is-eq tx-sender (get issuer invoice)) err-unauthorized)
    (asserts! (is-eq (get status invoice) STATUS-PENDING) err-invalid-status)
    
    (map-set invoices invoice-id 
      (merge invoice { status: STATUS-CANCELLED }))
    (ok true)
  )
)

;; Public Functions - Protocol Management

(define-public (set-platform-fee (new-fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee-bps u500) err-invalid-params) ;; Max 5%
    (var-set platform-fee-bps new-fee-bps)
    (ok true)
  )
)

(define-public (set-max-discount-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-rate u5000) err-invalid-params) ;; Max 50%
    (var-set max-discount-rate new-rate)
    (ok true)
  )
)

(define-public (set-grace-period (new-period uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set default-grace-period new-period)
    (ok true)
  )
)

(define-public (withdraw-fees (amount uint) (recipient principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (as-contract (stx-transfer? amount tx-sender recipient))
  )
)

;; Read-Only Functions

(define-read-only (get-invoice (invoice-id uint))
  (map-get? invoices invoice-id)
)

(define-read-only (get-invoice-payment 
  (invoice-id uint) 
  (payment-index uint))
  (map-get? invoice-payments 
    { invoice-id: invoice-id, payment-index: payment-index })
)

(define-read-only (get-factor-info (factor principal))
  (map-get? factors factor)
)

(define-read-only (is-factor-active (factor principal))
  (match (map-get? factors factor)
    factor-data (get is-active factor-data)
    false
  )
)

(define-read-only (get-issuer-invoice-by-index 
  (issuer principal) 
  (index uint))
  (map-get? issuer-invoices { issuer: issuer, index: index })
)

(define-read-only (get-debtor-invoice-by-index 
  (debtor principal) 
  (index uint))
  (map-get? debtor-invoices { debtor: debtor, index: index })
)

(define-read-only (get-factor-invoice-by-index 
  (factor principal) 
  (index uint))
  (map-get? factor-invoices { factor: factor, index: index })
)

(define-read-only (get-issuer-invoice-count (issuer principal))
  (default-to u0 (map-get? issuer-invoice-count issuer))
)

(define-read-only (get-debtor-invoice-count (debtor principal))
  (default-to u0 (map-get? debtor-invoice-count debtor))
)

(define-read-only (get-factor-invoice-count (factor principal))
  (default-to u0 (map-get? factor-invoice-count factor))
)

(define-read-only (get-protocol-stats)
  {
    total-invoices: (var-get total-invoices),
    total-invoice-value: (var-get total-invoice-value),
    total-factored-value: (var-get total-factored-value),
    total-paid-value: (var-get total-paid-value),
    total-fees-collected: (var-get total-fees-collected),
    active-factors: (var-get active-factors),
    platform-fee-bps: (var-get platform-fee-bps),
    max-discount-rate: (var-get max-discount-rate),
    next-invoice-id: (var-get invoice-nonce)
  }
)

(define-read-only (calculate-factoring-details (amount uint) (discount-rate uint))
  (let (
    (discount (calculate-discount-amount amount discount-rate))
    (platform-fee (calculate-platform-fee amount))
    (factored-amount (calculate-factored-amount amount discount-rate))
  )
    (ok {
      original-amount: amount,
      discount-amount: discount,
      platform-fee: platform-fee,
      issuer-receives: factored-amount,
      factor-pays: factored-amount,
      factor-receives-if-paid: amount,
      factor-profit: (- amount factored-amount)
    })
  )
)

(define-read-only (get-invoice-details (invoice-id uint))
  (match (map-get? invoices invoice-id)
    invoice
      (ok {
        invoice-info: invoice,
        payment-count: (default-to u0 
          (map-get? invoice-payment-count invoice-id)),
        is-overdue: false,
        factoring-details: (unwrap-panic 
          (calculate-factoring-details 
            (get amount invoice) 
            (get discount-rate invoice)))
      })
    err-not-found
  )
)

(define-read-only (get-factor-statistics (factor principal))
  (match (map-get? factors factor)
    factor-data
      (ok {
        factor-info: factor-data,
        success-rate: (if (> (get total-factored factor-data) u0)
                        (/ (* (get successful-invoices factor-data) u100)
                           (get total-factored factor-data))
                        u0),
        default-rate: (if (> (get total-factored factor-data) u0)
                        (/ (* (get defaulted-invoices factor-data) u100)
                           (get total-factored factor-data))
                        u0),
        average-investment: (if (> (get total-factored factor-data) u0)
                              (/ (get total-invested factor-data)
                                 (get total-factored factor-data))
                              u0)
      })
    err-not-found
  )
)