;; VelocityPay - Advanced Real-Time Payment Distribution System
;; A smart contract for high-velocity automated payments and instant value distribution on Stacks

;; Constants
(define-constant system-controller tx-sender)
(define-constant err-controller-only (err u600))
(define-constant err-pipeline-missing (err u601))
(define-constant err-wallet-insufficient (err u602))
(define-constant err-parameter-invalid (err u603))
(define-constant err-pipeline-disabled (err u604))
(define-constant err-permission-denied (err u605))

;; Data Variables
(define-data-var transaction-fee-points uint u300) ;; 3% transaction fee
(define-data-var minimum-pipeline-size uint u1000) ;; Minimum 1000 micro-STX per pipeline

;; Data Maps
(define-map velocity-pipelines
    { pipeline-id: uint }
    {
        initiator: principal,
        recipient: principal,
        velocity-rate: uint,
        locked-funds: uint,
        launch-block: uint,
        expiry-block: uint,
        disbursed-amount: uint,
        pipeline-active: bool
    }
)

(define-map wallet-reserves
    { wallet-address: principal }
    { reserve-amount: uint }
)

(define-map pipeline-tracker
    { tracker-id: bool }
    { current-pipeline-count: uint }
)

;; Initialize pipeline tracker
(map-set pipeline-tracker { tracker-id: true } { current-pipeline-count: u0 })

;; Read-only functions

(define-read-only (get-pipeline-data (pipeline-id uint))
    (map-get? velocity-pipelines { pipeline-id: pipeline-id })
)

(define-read-only (get-wallet-reserve (wallet-address principal))
    (default-to u0 (get reserve-amount (map-get? wallet-reserves { wallet-address: wallet-address })))
)

(define-read-only (get-transaction-fee-points)
    (var-get transaction-fee-points)
)

(define-read-only (get-minimum-pipeline-size)
    (var-get minimum-pipeline-size)
)

(define-read-only (calculate-pending-disbursement (pipeline-id uint))
    (match (map-get? velocity-pipelines { pipeline-id: pipeline-id })
        pipeline-data
        (let
            (
                (present-block stacks-block-height)
                (launch-block (get launch-block pipeline-data))
                (expiry-block (get expiry-block pipeline-data))
                (velocity-rate (get velocity-rate pipeline-data))
                (disbursed-amount (get disbursed-amount pipeline-data))
                (pipeline-active (get pipeline-active pipeline-data))
            )
            (if (and pipeline-active (>= present-block launch-block))
                (let
                    (
                        (processed-blocks (if (>= present-block expiry-block)
                                         (- expiry-block launch-block)
                                         (- present-block launch-block)))
                        (earned-total (* processed-blocks velocity-rate))
                    )
                    (if (>= earned-total disbursed-amount)
                        (ok (- earned-total disbursed-amount))
                        (ok u0)
                    )
                )
                (ok u0)
            )
        )
        (err err-pipeline-missing)
    )
)

;; Public functions

(define-public (load-wallet (amount uint))
    (let
        (
            (current-reserve (get-wallet-reserve tx-sender))
        )
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        (map-set wallet-reserves 
            { wallet-address: tx-sender } 
            { reserve-amount: (+ current-reserve amount) }
        )
        (ok true)
    )
)

(define-public (unload-wallet (amount uint))
    (let
        (
            (current-reserve (get-wallet-reserve tx-sender))
        )
        (asserts! (>= current-reserve amount) err-wallet-insufficient)
        (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
        (map-set wallet-reserves 
            { wallet-address: tx-sender } 
            { reserve-amount: (- current-reserve amount) }
        )
        (ok true)
    )
)

(define-public (launch-pipeline (recipient principal) (velocity-rate uint) (execution-duration uint))
    (let
        (
            (pipeline-id (+ (default-to u0 (get current-pipeline-count (map-get? pipeline-tracker { tracker-id: true }))) u1))
            (locked-funds (* velocity-rate execution-duration))
            (initiator-reserve (get-wallet-reserve tx-sender))
        )
        ;; Validate parameters
        (asserts! (>= locked-funds (var-get minimum-pipeline-size)) err-parameter-invalid)
        (asserts! (> velocity-rate u0) err-parameter-invalid)
        (asserts! (> execution-duration u0) err-parameter-invalid)
        (asserts! (>= initiator-reserve locked-funds) err-wallet-insufficient)
        
        ;; Lock funds from initiator reserve
        (map-set wallet-reserves 
            { wallet-address: tx-sender } 
            { reserve-amount: (- initiator-reserve locked-funds) }
        )
        
        ;; Establish velocity pipeline
        (map-set velocity-pipelines
            { pipeline-id: pipeline-id }
            {
                initiator: tx-sender,
                recipient: recipient,
                velocity-rate: velocity-rate,
                locked-funds: locked-funds,
                launch-block: stacks-block-height,
                expiry-block: (+ stacks-block-height execution-duration),
                disbursed-amount: u0,
                pipeline-active: true
            }
        )
        
        ;; Increment pipeline counter
        (map-set pipeline-tracker { tracker-id: true } { current-pipeline-count: pipeline-id })
        
        (ok pipeline-id)
    )
)

(define-public (withdraw-disbursement (pipeline-id uint))
    (match (map-get? velocity-pipelines { pipeline-id: pipeline-id })
        pipeline-data
        (let
            (
                (recipient (get recipient pipeline-data))
                (pending-result (calculate-pending-disbursement pipeline-id))
            )
            (asserts! (is-eq tx-sender recipient) err-permission-denied)
            (asserts! (get pipeline-active pipeline-data) err-pipeline-disabled)
            
            (match pending-result
                pending-amount
                (if (> pending-amount u0)
                    (let
                        (
                            (transaction-fee (/ (* pending-amount (var-get transaction-fee-points)) u10000))
                            (final-disbursement (- pending-amount transaction-fee))
                            (current-disbursed (get disbursed-amount pipeline-data))
                        )
                        ;; Transfer to recipient
                        (try! (as-contract (stx-transfer? final-disbursement tx-sender recipient)))
                        
                        ;; Transfer transaction fee to controller
                        (try! (as-contract (stx-transfer? transaction-fee tx-sender system-controller)))
                        
                        ;; Update pipeline disbursed amount
                        (map-set velocity-pipelines
                            { pipeline-id: pipeline-id }
                            (merge pipeline-data { disbursed-amount: (+ current-disbursed pending-amount) })
                        )
                        
                        (ok final-disbursement)
                    )
                    (ok u0)
                )
                error-code
                error-code
            )
        )
        err-pipeline-missing
    )
)

(define-public (terminate-pipeline (pipeline-id uint))
    (match (map-get? velocity-pipelines { pipeline-id: pipeline-id })
        pipeline-data
        (let
            (
                (initiator (get initiator pipeline-data))
                (recipient (get recipient pipeline-data))
                (locked-funds (get locked-funds pipeline-data))
                (disbursed-amount (get disbursed-amount pipeline-data))
            )
            (asserts! (or (is-eq tx-sender initiator) (is-eq tx-sender recipient)) err-permission-denied)
            (asserts! (get pipeline-active pipeline-data) err-pipeline-disabled)
            
            ;; First, process any pending disbursement for recipient
            (match (calculate-pending-disbursement pipeline-id)
                pending-amount
                (if (> pending-amount u0)
                    (let
                        (
                            (transaction-fee (/ (* pending-amount (var-get transaction-fee-points)) u10000))
                            (final-disbursement (- pending-amount transaction-fee))
                        )
                        (try! (as-contract (stx-transfer? final-disbursement tx-sender recipient)))
                        (try! (as-contract (stx-transfer? transaction-fee tx-sender system-controller)))
                        (map-set velocity-pipelines
                            { pipeline-id: pipeline-id }
                            (merge pipeline-data { disbursed-amount: (+ disbursed-amount pending-amount) })
                        )
                        true
                    )
                    true
                )
                error-code
                false
            )
            
            ;; Return undisbursed funds to initiator
            (let
                (
                    (final-disbursed (get disbursed-amount (unwrap-panic (map-get? velocity-pipelines { pipeline-id: pipeline-id }))))
                    (remaining-funds (- locked-funds final-disbursed))
                    (initiator-reserve (get-wallet-reserve initiator))
                )
                (if (> remaining-funds u0)
                    (map-set wallet-reserves 
                        { wallet-address: initiator } 
                        { reserve-amount: (+ initiator-reserve remaining-funds) }
                    )
                    true
                )
            )
            
            ;; Deactivate pipeline
            (map-set velocity-pipelines
                { pipeline-id: pipeline-id }
                (merge pipeline-data { pipeline-active: false })
            )
            
            (ok true)
        )
        err-pipeline-missing
    )
)

;; Controller functions

(define-public (adjust-transaction-fee (new-fee-points uint))
    (begin
        (asserts! (is-eq tx-sender system-controller) err-controller-only)
        (asserts! (<= new-fee-points u2000) err-parameter-invalid) ;; Max 20% fee
        (var-set transaction-fee-points new-fee-points)
        (ok true)
    )
)

(define-public (adjust-minimum-pipeline-size (new-minimum uint))
    (begin
        (asserts! (is-eq tx-sender system-controller) err-controller-only)
        (var-set minimum-pipeline-size new-minimum)
        (ok true)
    )
)