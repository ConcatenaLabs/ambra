#!/usr/bin/env python3
"""The app as the taker of a payment-lock swap, against SeqDEX's maker on real nodes.

The network, the maker, the completion service and the cases are the web wallet's
tooling/paylock_webwallet.py: a swap that ends one way in one wallet ends the same way in the
other. Only the taker differs: tool/paylock_regtest_taker.dart, the engine and the core the app
runs. One more case takes both wallets:
  across   sells in the app, and the web wallet opened from the same phrase finds the sale and is paid.

Cases (PAYLOCK_WEB_CASES, all by default); none needs another, so they can run at the same time with
their own --tmpdir and --portseed.

Run from anywhere:
  WEBWALLET=<sequentia-web-wallet> DART=<dart> PAYLOCK_TAKER=<the taker, or its kernel> \\
    AMBRA_CORE_LIB=<libambra_core.so built with --features test-chain> \\
    ... and the variables of paylock_webwallet.py ... \\
    python3 paylock_ambra.py --configfile <node>/test/config.ini --tmpdir <dir>
"""

import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.join(os.environ["WEBWALLET"], "tooling"))
import paylock_webwallet as web  # noqa: E402
from test_framework.util import assert_equal  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
if "PAYLOCK_WEB_CASES" not in os.environ:
    web.CASES.append("across")


class PayLockAmbra(web.PayLockWebWallet):
    fronts = None

    def set_test_params(self):
        super().set_test_params()

    def run_test(self):
        super().run_test()

    def taker_front(self):
        """The addresses the app is given: a new front once the relay is up."""
        relay = getattr(self, "relay_url", "")
        self.fronts = self.fronts or {}
        if relay not in self.fronts:
            p = subprocess.Popen([os.environ["NODE"], os.path.join(HERE, "paylock_regtest_front.mjs")], stdout=subprocess.PIPE, text=True,
                                 env=dict(os.environ, PLT=json.dumps(super().params())))
            self.procs.append(p)
            self.fronts[relay] = json.loads(p.stdout.readline())
        return self.fronts[relay]

    def taker_env(self, **kw):
        return dict(os.environ, PLT=json.dumps(dict(self.params(**kw), **self.taker_front())))

    def taker_app(self):
        return [os.environ["DART"], os.environ["PAYLOCK_TAKER"]]

    def web(self, name, **kw):
        log = open(os.path.join(self.options.tmpdir, name + ".log"), "w")
        p = subprocess.Popen(self.taker_app(), stdout=log, stderr=log, env=self.taker_env(**kw))
        p.log = log.name
        self.procs.append(p)
        return p

    def ask(self, cmd):
        out = subprocess.run(self.taker_app(), capture_output=True, text=True, env=self.taker_env(cmd=cmd), timeout=60)
        assert out.returncode == 0, (out.stdout + out.stderr)[-1500:]
        return json.loads(out.stdout.strip().split("\n")[-1])

    def case_across(self):
        s = self.lose()
        t = super().web("restored", cmd="restore")
        self.wait_said(t, "FOUND 1")
        self.wait_until(lambda: os.path.exists(self.store()), timeout=30)
        assert_equal(self.swap()["terms"], s["terms"])
        self.payment("maker")
        self.advance(1)
        self.wait_until(lambda: self.swap().get("collected"), timeout=90)
        self.advance(6)
        self.ended(t, "done")
        self.paid_for()


if __name__ == "__main__":
    PayLockAmbra().main()
