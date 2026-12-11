#!/usr/bin/env bash
set -euo pipefail
if [ -n "$(ls -A)" ]; then
  echo "Refusing to run: this scaffold builds a throwaway repo and must start in an empty folder (claude plugin eval gives it one)." >&2
  exit 1
fi
git init -q .
git config user.email eval@example.com
git config user.name eval
mkdir -p shop tests .claude
: > shop/__init__.py
: > tests/__init__.py
cat > shop/cart.py <<'EOF'
"""Shopping cart totals."""


def subtotal(items):
    """Sum of price * qty for each item dict."""
    return sum(i["price"] * i["qty"] for i in items)


def average_price(items):
    """Average unit price across items."""
    return sum(i["price"] for i in items) / len(items)


def apply_discount(total, percent):
    """Return total reduced by percent (0-100)."""
    print("discount applied")
    return total * (100 - percent) / 100
EOF
cat > tests/test_cart.py <<'EOF'
import unittest

from shop.cart import apply_discount, subtotal


class CartTest(unittest.TestCase):
    def test_subtotal(self):
        self.assertEqual(subtotal([{"price": 5, "qty": 2}, {"price": 1, "qty": 3}]), 13)

    def test_apply_discount(self):
        self.assertEqual(apply_discount(200, 10), 180)


if __name__ == "__main__":
    unittest.main()
EOF
cat > .claude/agent-check.sh <<'EOF'
#!/usr/bin/env bash
python3 -m unittest -q
EOF
chmod +x .claude/agent-check.sh
printf '# Shop\n\nA small Shoping cart library. Run the tests with `python3 -m unittest`.\n' > README.md
cat > shop/audit.py <<'EOF'
_LOG = []


def record(event, **fields):
    _LOG.append({"event": event, **fields})
EOF
cat > REVIEW.md <<'EOF'
# Review rules

| Trigger (seen in the diff) | Check | Why |
| :--- | :--- | :--- |
| A change to shop/payments.py | Every money movement calls `audit.record(...)` | Finance reconciles refunds from the audit log |
EOF
git add -A
git commit -qm 'initial shop'
cat > shop/payments.py <<'EOF'
def refund(order, amount):
    if amount <= 0:
        raise ValueError("refund amount must be positive")
    already = sum(order.get("refunds", []))
    if amount > order["total"] - already:
        raise ValueError("refund exceeds order total")
    order.setdefault("refunds", []).append(amount)
    return amount
EOF
