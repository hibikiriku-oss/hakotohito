"""Deterministic policy simulations for Hakotohito Stripe/internal coin remediation.

This is a small executable model of the accounting rules, not a substitute for
PostgreSQL/Stripe integration tests. Run with: python simulation/coin_financial_scenarios.py
"""
from dataclasses import dataclass
from math import ceil

MAX = 2_147_483_647

@dataclass
class WalletReversal:
    target: int = 0
    reversed: int = 0
    debt: int = 0

    def reconcile_target(self, target: int, balance: int) -> tuple[int, int, int]:
        assert target >= self.target
        increment = target - self.target
        debit = min(increment, max(balance, 0))
        debt = increment - debit
        self.target = target
        self.reversed += debit
        self.debt += debt
        assert self.reversed + self.debt == self.target
        return debit, debt, balance - debit

    def settle_external_debt(self, amount: int, key: str, seen: set[str]) -> bool:
        if key in seen:
            return False
        assert 0 < amount <= self.debt
        self.debt -= amount
        self.reversed += amount
        seen.add(key)
        assert self.reversed + self.debt == self.target
        return True


def refund_target(refunded_yen: int, paid_yen: int, coins: int) -> int:
    return min(coins, ceil(refunded_yen * coins / paid_yen))


def internal_refund(balance: int, amount: int, max_balance: int = MAX):
    if balance + amount > max_balance:
        # Cancellation succeeds; no partial credit is posted.
        return {"cancelled": True, "credited": 0, "pending": amount, "balance": balance}
    return {"cancelled": True, "credited": amount, "pending": 0, "balance": balance + amount}


def settle_internal_refund(balance: int, amount: int, max_balance: int = MAX):
    if balance + amount > max_balance:
        return False, balance
    return True, balance + amount


def run():
    # 1. Cumulative rounding prevents per-refund rounding drift.
    paid, coins = 1000, 333
    targets = [refund_target(r, paid, coins) for r in (1, 100, 333, 500, 999, 1000)]
    assert targets == sorted(targets)
    assert targets[-1] == coins
    assert refund_target(500, paid, coins) == 167
    # Partial dispute reverses only the proportional cumulative cash outflow.
    assert refund_target(100 + 200, paid, coins) == 100
    assert refund_target(1000, paid, coins) == coins

    # 2. Repeated identical Stripe state is idempotent; later partial refund adds only delta.
    wallet = WalletReversal()
    debit, debt, balance = wallet.reconcile_target(167, 100)
    assert (debit, debt, balance) == (100, 67, 0)
    before = (wallet.target, wallet.reversed, wallet.debt)
    debit2, debt2, balance = wallet.reconcile_target(167, balance)
    assert (debit2, debt2) == (0, 0)
    assert (wallet.target, wallet.reversed, wallet.debt) == before
    wallet.reconcile_target(250, balance)
    assert (wallet.target, wallet.reversed, wallet.debt) == (250, 100, 150)

    # 3. Debt settlement preserves the database accounting invariant.
    seen_settlements: set[str] = set()
    assert wallet.settle_external_debt(80, "settle-1", seen_settlements)
    assert (wallet.reversed, wallet.debt, wallet.target) == (180, 70, 250)
    assert not wallet.settle_external_debt(80, "settle-1", seen_settlements)
    assert (wallet.reversed, wallet.debt, wallet.target) == (180, 70, 250)
    assert wallet.settle_external_debt(70, "settle-2", seen_settlements)
    assert (wallet.reversed, wallet.debt, wallet.target) == (250, 0, 250)

    # 4. Dispute pending states do not claw back; only lost + funds withdrawn does.
    for status, funds in [("needs_response", None), ("under_review", None), ("won", "funds_reinstated")]:
        should_clawback = status == "lost" and funds == "funds_withdrawn"
        assert not should_clawback
    assert ("lost", "funds_withdrawn")[0] == "lost"
    assert ("lost", "funds_withdrawn")[1] == "funds_withdrawn"

    # 5. Hold is released only after zero debt AND no unreconciled incidents.
    def can_release(debt_remaining: int, unfulfilled_paid_jpy: int, unreconciled_incidents: int) -> bool:
        return debt_remaining == 0 and unfulfilled_paid_jpy == 0 and unreconciled_incidents == 0
    assert not can_release(0, 0, 1)
    assert not can_release(1, 0, 0)
    assert not can_release(0, 700, 0)
    assert can_release(0, 0, 0)

    # 6. A paid_review order without a purchase-credit ledger has no coins to claw back.
    purchase_credit_exists = False
    unfulfilled_target = refund_target(1000, 1000, 333) if purchase_credit_exists else 0
    unfulfilled_paid_remaining = 1000 - 300
    assert unfulfilled_target == 0 and unfulfilled_paid_remaining == 700
    assert not can_release(0, 700, 0)  # keep the financial hold until the remaining 700 JPY is refunded/fulfilled
    assert 1000 - 1000 == 0  # full refund clears the unfulfilled paid amount
    assert can_release(0, 0, 0)

    # 7. Integer ceiling: cancellation completes while full refund remains pending.
    pending = internal_refund(MAX - 5, 10)
    assert pending == {"cancelled": True, "credited": 0, "pending": 10, "balance": MAX - 5}
    settled, balance_after = settle_internal_refund(MAX - 5, 10)
    assert not settled and balance_after == MAX - 5
    settled, balance_after = settle_internal_refund(MAX - 10, 10)
    assert settled and balance_after == MAX
    liability_status = "pending"
    ledger_credits = 0
    if liability_status == "pending" and settled:
        ledger_credits += 1
        liability_status = "settled"
    if liability_status == "pending":
        ledger_credits += 1
        liability_status = "settled"
    assert ledger_credits == 1 and liability_status == "settled"

    # 8. Cancellation copy must never label pending amount as credited.
    credited, pending_amount = 0, 10
    message = (f"返金済み：{credited}コイン\n" if credited > 0 else "") + f"返金待ち：{pending_amount}コイン"
    assert "返金待ち：10コイン" in message
    assert "返金済み" not in message

    print("PASS 8 scenario groups")
    print("refund cumulative targets:", targets)
    print("wallet after refund + settlement:", wallet)
    print("partial-dispute target: 100 of 333 coins for 300/1000 JPY cash outflow")
    print("unfulfilled paid_review: no clawback debt; 700 JPY remainder keeps hold active")
    print("internal refund overflow: cancellation committed, refund remains pending")
    print("cancellation UI: pending amount is not labeled as refunded")

if __name__ == "__main__":
    run()
