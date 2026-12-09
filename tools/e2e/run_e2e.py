#!/usr/bin/env python3
"""End-to-end drills: the real daemon binary against synthetic services.

Runs in OKX *simulated* mode (OKX_SIMULATED=1) with every endpoint pointed at a
local fake venue/model. No credentials, no network egress to a venue, no real
orders. Usage:  python3 tools/e2e/run_e2e.py [--bin zig-out/bin/alphabound] [scenario ...]
"""
import argparse
import json
import os
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request

sys.path.insert(0, os.path.dirname(__file__))
import fake_services as fs  # noqa: E402

VENUE_PORT = 18791
WEB_PORT = 18792
ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))

CONFIG = """
[app]
environment = "e2e"
instance_id = "e2e"
[exchange]
provider = "okx"
instrument = "BTC-USDT"
mode = "demo"
rest_url = "http://127.0.0.1:{vp}"
poll_interval_ms = 500
[risk]
max_drawdown = 0.10
valuation = "conservative_liquidation"
allow_runtime_override = false
taker_fee_rate = 0.001
slippage_rate = 0.0005
initial_capital = 100.0
[agent]
provider = "openai"
model = "fake-model"
base_url = "http://127.0.0.1:{vp}/v1"
decision_timeout_ms = 120000
decision_interval_ms = 3600000
decision_min_interval_ms = 120000
enabled = true
llm_reflection = false
[review]
short_interval_ms = 0
long_interval_ms = 0
[audit]
interval_ms = 0
[storage]
path = "{db}"
wal = true
[web]
bind = "127.0.0.1:{wp}"
"""


class Daemon:
    def __init__(self, binpath, workdir, name="daemon"):
        self.bin = binpath
        self.dir = workdir
        self.db = os.path.join(workdir, "trading.db")
        self.cfg = os.path.join(workdir, "e2e.toml")
        self.logpath = os.path.join(workdir, name + ".log")
        with open(self.cfg, "w") as f:
            f.write(CONFIG.format(vp=VENUE_PORT, wp=WEB_PORT, db=self.db))
        self.proc = None

    def env(self):
        e = dict(os.environ)
        e.update({
            "OKX_API_KEY": "e2e-key", "OKX_API_SECRET": "e2e-secret", "OKX_API_PASSPHRASE": "e2e-pass",
            "OKX_SIMULATED": "1",
            "LLM_API_KEY": "e2e-llm-key", "LLM_API_URL": "http://127.0.0.1:%d/v1" % VENUE_PORT,
            "LLM_MODEL": "fake-model",
        })
        e.pop("OKX_REAL_MONEY_OK", None)
        return e

    def start(self, tag="run"):
        self.log = open(self.logpath + "." + tag, "wb")
        self.proc = subprocess.Popen([self.bin, "--config", self.cfg], env=self.env(), stdout=self.log,
                                     stderr=subprocess.STDOUT, cwd=self.dir)
        return self

    def alive(self):
        return self.proc is not None and self.proc.poll() is None

    def kill9(self):
        if self.proc:
            self.proc.kill()
            self.proc.wait()

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()

    def control(self, *args):
        subprocess.run([self.bin, "--config", self.cfg, "--control", *args], env=self.env(), cwd=self.dir,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)

    def api(self, path):
        with urllib.request.urlopen("http://127.0.0.1:%d%s" % (WEB_PORT, path), timeout=3) as r:
            return json.loads(r.read())

    def events(self, etype=None):
        con = sqlite3.connect("file:%s?mode=ro" % self.db, uri=True, timeout=5)
        try:
            if etype:
                rows = con.execute("SELECT ts,type,payload_json FROM events WHERE type=? ORDER BY ts", (etype,)).fetchall()
            else:
                rows = con.execute("SELECT ts,type,payload_json FROM events ORDER BY ts").fetchall()
        finally:
            con.close()
        return rows

    def orders(self):
        con = sqlite3.connect("file:%s?mode=ro" % self.db, uri=True, timeout=5)
        try:
            return con.execute("SELECT client_order_id,side,qty,status FROM orders ORDER BY created_ts").fetchall()
        finally:
            con.close()


def ctl(endpoint, **body):
    req = urllib.request.Request("http://127.0.0.1:%d/_ctl/%s" % (VENUE_PORT, endpoint), data=json.dumps(body).encode(),
                                 method="POST")
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.loads(r.read())


def vstate():
    with urllib.request.urlopen("http://127.0.0.1:%d/_ctl/state" % VENUE_PORT, timeout=5) as r:
        return json.loads(r.read())


def wait_for(pred, timeout, what, interval=0.1):
    t0 = time.time()
    last = None
    while time.time() - t0 < timeout:
        try:
            last = pred()
            if last:
                return last
        except Exception as exc:  # noqa: BLE001
            last = exc
        time.sleep(interval)
    raise AssertionError("timeout (%.0fs) waiting for %s (last=%r)" % (timeout, what, last))


def web_ready(dm):
    return wait_for(lambda: dm.api("/api/v1/state").get("reconciled") is not None, 30, "daemon web api")


def evidence(name, msg):
    print("  [%s] %s" % (name, msg), flush=True)


# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------

def scenario_slow_model_risk_and_flatten(binpath, workdir):
    """P0-2 + P0-1: the model hangs for 40 s; the risk loop, CLI and a boundary
    flatten must all keep working, and the flatten must sell below the boundary."""
    ctl("reset")
    ctl("set", usdt="1000", btc="0.01", bid="100000", llm_delay_s=40, llm_action="HOLD")
    dm = Daemon(binpath, workdir, "slow").start()
    try:
        web_ready(dm)
        wait_for(lambda: vstate()["llm_active"] == 1, 20, "model call in flight")
        t0 = vstate()["ticker_gets"]
        time.sleep(5)
        dt = vstate()["ticker_gets"] - t0
        evidence("slow", "risk loop polled the market %d times in 5s while the model call hung" % dt)
        assert dt >= 6, "market polling stalled behind the model (%d polls)" % dt
        assert vstate()["llm_active"] == 1

        t1 = time.time()
        dm.control("pause")
        wait_for(lambda: dm.api("/api/v1/system").get("paused") is True, 5, "pause applied")
        evidence("slow", "pause command applied in %.1fs with the model still hanging" % (time.time() - t1))
        dm.control("resume")
        wait_for(lambda: dm.api("/api/v1/system").get("paused") is False, 5, "resume applied")

        # Crash the price through the drawdown boundary (HWM ~2000, equity -> ~1700).
        ctl("set", bid="70000")
        t2 = time.time()
        wait_for(lambda: dm.api("/api/v1/state").get("risk_mode") in ("FLATTENING", "HALTED"), 10, "flattening trigger")
        evidence("slow", "boundary breach detected in %.1fs: %s" % (time.time() - t2, dm.api("/api/v1/state").get("risk_mode")))
        wait_for(lambda: float(vstate()["btc"]) < 0.00001, 20, "position sold on the venue")
        st = vstate()
        evidence("slow", "venue after flatten: btc=%s sell_orders=%d buy_orders=%d model_still_hanging=%s" %
                 (st["btc"], st["sell_orders"], st["buy_orders"], st["llm_active"] == 1))
        assert st["sell_orders"] >= 1 and st["buy_orders"] == 0
        assert st["llm_active"] == 1, "model call finished early; drill is not proving anything"
        wait_for(lambda: dm.api("/api/v1/state").get("risk_mode") == "HALTED", 15, "HALTED after flatten completes")
        evidence("slow", "risk mode HALTED after the venue confirmed the position was gone")
    finally:
        dm.stop()


def scenario_lost_order_response(binpath, workdir):
    """P1-1/P1-2: the placement is accepted but the reply is lost; the daemon must
    query, not re-send, and end with exactly one order that is booked FILLED."""
    ctl("reset")
    ctl("set", usdt="1000", btc="0", bid="100000", llm_action="REBALANCE", llm_weight="0.5",
        llm_order_type="LIMIT_OR_MARKET", llm_delay_s=0)
    ctl("fault", method="POST", path="/trade/order", nth=1, action="drop_after_apply")
    dm = Daemon(binpath, workdir, "lost").start()
    try:
        web_ready(dm)
        wait_for(lambda: len(dm.orders()) >= 1 and dm.orders()[0][3] == "FILLED", 30, "order booked FILLED")
        time.sleep(2)
        st = vstate()
        evidence("lost", "venue saw %d placement call(s), %d order(s); ledger: %s" %
                 (st["post_order_calls"], len(st["orders"]), dm.orders()))
        assert st["post_order_calls"] == 1, "order was re-sent after a lost reply"
        assert len(st["orders"]) == 1
        wait_for(lambda: dm.api("/api/v1/state").get("unresolved_orders") is False, 15, "ambiguity cleared by verified fill")
    finally:
        dm.stop()


def scenario_restart_recovery(binpath, workdir):
    """P1-6: kill -9 while a limit order rests; the new process must cancel and
    verify it before trading, and place nothing new."""
    ctl("reset")
    ctl("set", usdt="1000", btc="0", bid="100000", llm_action="REBALANCE", llm_weight="0.5",
        llm_order_type="LIMIT_ONLY", llm_max_wait_ms=300000, fill_mode="none", llm_delay_s=0)
    dm = Daemon(binpath, workdir, "restart").start("a")
    try:
        web_ready(dm)
        wait_for(lambda: any(o["state"] == "live" for o in vstate()["orders"]), 30, "limit order resting on the venue")
        evidence("restart", "order resting: %s" % vstate()["orders"])
        dm.kill9()
        assert any(o["state"] == "live" for o in vstate()["orders"]), "order should survive the crash"
        ctl("set", llm_action="HOLD", fill_mode="full")
        posts_before = vstate()["post_order_calls"]
        dm2 = Daemon(binpath, workdir, "restart").start("b")
        try:
            web_ready(dm2)
            wait_for(lambda: all(o["state"] == "canceled" for o in vstate()["orders"]), 30, "orphan canceled by recovery")
            wait_for(lambda: dm2.api("/api/v1/state").get("unresolved_orders") is False, 30, "recovery completes")
            rec = [json.loads(p) for _, t, p in dm2.events("ORDER_RECOVERY")]
            evidence("restart", "ORDER_RECOVERY events: %s" % rec)
            assert rec and rec[-1].get("complete") is True
            time.sleep(2)
            assert vstate()["post_order_calls"] == posts_before, "new order placed during/after recovery"
            assert any(s == "CANCELED" for _, _, _, s in dm2.orders())
        finally:
            dm2.stop()
    finally:
        dm.stop()


def scenario_cancel_rejected_blocks_next_leg(binpath, workdir):
    """P1-3: partial fill, the cancel is rejected; no further leg may be sent and
    trading stays closed (unresolved) until recovery verifies the order."""
    ctl("reset")
    ctl("set", usdt="1000", btc="0", bid="100000", llm_action="REBALANCE", llm_weight="0.5",
        llm_order_type="LIMIT_ONLY", llm_max_wait_ms=1000, fill_mode="fraction", cancel_mode="reject", llm_delay_s=0)
    dm = Daemon(binpath, workdir, "cancelrej").start()
    try:
        web_ready(dm)
        wait_for(lambda: vstate()["post_cancel_calls"] >= 1, 40, "cancel attempts")
        time.sleep(3)
        st = vstate()
        evidence("cancelrej", "placements=%d cancels=%d orders=%s unresolved=%s" %
                 (st["post_order_calls"], st["post_cancel_calls"], st["orders"], dm.api("/api/v1/state").get("unresolved_orders")))
        assert st["post_order_calls"] == 1, "a second leg was sent behind an unconfirmed cancel"
        assert dm.api("/api/v1/state").get("unresolved_orders") is True
        ctl("set", cancel_mode="ok")
        wait_for(lambda: dm.api("/api/v1/state").get("unresolved_orders") is False, 45, "recovery cancels and verifies")
        wait_for(lambda: all(o["state"] in ("canceled", "filled") for o in vstate()["orders"]), 15, "venue clean")
    finally:
        dm.stop()


class _Keep:
    """Like TemporaryDirectory but leaves the files for post-mortem."""

    def __init__(self, base):
        os.makedirs(base, exist_ok=True)
        self.path = tempfile.mkdtemp(prefix="ab-e2e-", dir=base)

    def __enter__(self):
        return self.path

    def __exit__(self, *a):
        print("kept %s" % self.path)


def scenario_foreign_order_exit(binpath, workdir):
    """Review finding: an order the bot does not own (one even without a client id)
    keeps new risk closed but must never block the emergency exit; cancel-all
    clears it by order id and verifies the venue."""
    ctl("reset")
    ctl("set", usdt="1000", btc="0.01", bid="100000", llm_action="HOLD", llm_delay_s=0)
    ctl("inject", clOrdId="", side="buy", sz="0.0005", px="80000")
    ctl("inject", clOrdId="abforeign0000000000000000000001", side="buy", sz="0.0005", px="79000")
    dm = Daemon(binpath, workdir, "foreign").start()
    try:
        web_ready(dm)
        wait_for(lambda: any(json.loads(p).get("foreign") == 2 for _, _, p in dm.events("ORDER_RECOVERY")), 30,
                 "recovery sees both foreign orders")
        wait_for(lambda: dm.api("/api/v1/state").get("risk_mode") == "EXIT_ONLY", 10, "new risk closed (EXIT_ONLY)")
        st = dm.api("/api/v1/state")
        evidence("foreign", "state after recovery: unresolved_orders=%s mode=%s" % (st.get("unresolved_orders"), st.get("risk_mode")))
        assert st.get("unresolved_orders") is False
        # The exit trigger is the drawdown breach measured against the HWM set
        # at the pre-drop price. If the bid drops before the bot has priced the
        # initial book, the HWM is first set at the lower price and there is no
        # breach to trigger, so wait for that reference instead of racing it.
        wait_for(lambda: float(dm.api("/api/v1/state").get("high_watermark") or 0) > 1900, 25,
                 "initial HWM priced at the pre-drop bid")
        ctl("set", bid="70000")
        wait_for(lambda: float(vstate()["btc"]) < 0.00001, 20, "position sold despite foreign orders")
        wait_for(lambda: dm.api("/api/v1/state").get("risk_mode") == "HALTED", 15, "HALTED")
        evidence("foreign", "exit completed: sell_orders=%d" % vstate()["sell_orders"])
        dm.control("cancel-all")
        wait_for(lambda: all(o["state"] != "live" for o in vstate()["orders"]), 20, "cancel-all cleared the foreign orders")
        evidence("foreign", "cancel-all cleared: %s" % [(o["clOrdId"][:8], o["state"]) for o in vstate()["orders"]])
    finally:
        dm.stop()


def scenario_network_stalls(binpath, workdir):
    ctl("reset")
    ctl("set", usdt="1000", btc="0", llm_action="HOLD", llm_delay_s=0)
    dm = Daemon(binpath, workdir, "network-stall").start()
    try:
        web_ready(dm)
        wait_for(lambda: dm.api("/api/v1/state").get("risk_mode") == "NORMAL", 15, "normal before fault")
        ctl("fault", method="GET", path="/market/ticker", nth=0, action="stall", seconds=10)
        ctl("fault", method="GET", path="/account/balance", nth=0, action="stall", seconds=10)
        time.sleep(1)
        before = dm.api("/api/v1/state")["version"]
        dm.control("pause")
        wait_for(lambda: dm.api("/api/v1/system").get("paused") is True, 2, "pause while both feeds hang")
        time.sleep(1)
        assert dm.api("/api/v1/state")["version"] > before
        wait_for(lambda: dm.api("/api/v1/state").get("risk_mode") == "EXIT_ONLY", 15, "clock-driven stale-data gate")
        assert vstate()["post_order_calls"] == 0
        ctl("clear_faults")
        wait_for(lambda: dm.api("/api/v1/state").get("risk_mode") == "NORMAL", 35, "feeds recover after bounded timeouts")
        evidence("network-stall", "clock and pause remained responsive while ticker/account sockets hung")
    finally:
        dm.stop()


def scenario_accounting_quarantine(binpath, workdir):
    ctl("reset")
    ctl("set", usdt="1000", btc="0", llm_action="HOLD", llm_delay_s=0)
    dm = Daemon(binpath, workdir, "accounting").start()
    try:
        web_ready(dm)
        wait_for(lambda: dm.api("/api/v1/state").get("accounting_ok") is True and dm.api("/api/v1/state").get("risk_mode") == "NORMAL", 15, "accounting baseline")
        before = dm.api("/api/v1/state")
        ctl("set", usdt="850")  # no fill or independently verified transfer
        dm.control("reconcile")
        wait_for(lambda: dm.api("/api/v1/state").get("accounting_ok") is False, 15, "unexplained delta quarantined")
        dm.control("reconcile")
        time.sleep(1)
        after = dm.api("/api/v1/state")
        assert after["accounting_ok"] is False
        assert after["high_watermark"] == before["high_watermark"], "loss was rebased away"
        assert not dm.events("CAPITAL_FLOW_DETECTED"), "unproven transfer invented"
        assert vstate()["post_order_calls"] == 0
        evidence("accounting", "unexplained loss did not alter HWM; polling did not clear quarantine")
    finally:
        dm.stop()


def scenario_safety_latches_survive_restart(binpath, workdir):
    """Clean restart preserves pause; kill -9 cannot clear HALTED or implicitly
    resume autonomous work. Only an explicit operator resume unlocks it."""
    ctl("reset")
    ctl("set", usdt="1000", btc="0", llm_action="HOLD", llm_delay_s=0)
    processes = []
    try:
        first = Daemon(binpath, workdir, "safety").start("a")
        processes.append(first)
        web_ready(first)
        first.control("pause")
        wait_for(lambda: first.api("/api/v1/system").get("paused") is True, 10, "pause before restart")
        first.stop()
        second = Daemon(binpath, workdir, "safety").start("b")
        processes.append(second)
        web_ready(second)
        wait_for(lambda: second.api("/api/v1/system").get("paused") is True, 10, "durable pause")
        assert second.api("/api/v1/system")["pause"]["reason"] == "operator", "clean restart keeps an operator pause"
        assert not second.events("SAFETY_LATCH_PAUSED"), "a clean stop is not a crash latch"
        second.control("resume")
        wait_for(lambda: second.api("/api/v1/system").get("paused") is False, 10, "explicit resume")
        wait_for(lambda: second.api("/api/v1/system")["pause"] == {"reason": "none", "since_ms": 0}, 10,
                 "pause reason cleared on resume")
        second.control("flatten")
        wait_for(lambda: second.api("/api/v1/state").get("risk_mode") == "HALTED", 15, "halt latch")
        second.kill9()
        third = Daemon(binpath, workdir, "safety").start("c")
        processes.append(third)
        web_ready(third)
        wait_for(lambda: third.api("/api/v1/state").get("risk_mode") == "HALTED", 10, "durable halt")
        wait_for(lambda: third.api("/api/v1/system").get("paused") is True, 10, "unclean exit requires resume")
        # The latch is announced, not silent: journal event and system JSON.
        pause = third.api("/api/v1/system")["pause"]
        assert pause["reason"] == "crash_latch" and pause["since_ms"] > 0, pause
        latch = [json.loads(p) for _, _, p in third.events("SAFETY_LATCH_PAUSED")]
        assert len(latch) == 1 and latch[0]["reason"] == "unclean_exit" and latch[0]["previous_mode"] == "HALTED", latch
        assert vstate()["post_order_calls"] == 0
        third.control("resume")
        wait_for(lambda: third.api("/api/v1/state").get("risk_mode") == "NORMAL", 15, "operator reset after reconcile")
        # /system is a periodically refreshed cache; /state updates immediately.
        wait_for(lambda: third.api("/api/v1/system")["pause"]["reason"] == "none", 10, "latch cleared on resume")
        evidence("safety", "pause and HALTED survived restarts; crash latch announced; explicit resume restored normal operation")
    finally:
        for process in reversed(processes):
            process.stop()


def scenario_strategy_cycle(binpath, workdir):
    """Authenticated typed confirmation, durable receipt, weekly segmentation. Synthetic venue only."""
    import http.cookiejar
    from urllib.error import HTTPError
    ctl("reset")
    ctl("set", usdt="1000", btc="0", llm_action="HOLD", llm_delay_s=0)
    token = "synthetic-cycle-operator"
    origin = "http://localhost:%d" % WEB_PORT
    class CycleDaemon(Daemon):
        def env(self):
            return {**super().env(), "ALPHABOUND_API_TOKEN": token, "ALPHABOUND_WEBAUTHN_ORIGIN": origin}
    dm = CycleDaemon(binpath, workdir, "cycle")
    with open(dm.cfg) as f:
        text = f.read().replace("enabled = true", "enabled = false").replace("long_interval_ms = 0", "long_interval_ms = 604800000")
    with open(dm.cfg,"w") as f:
        f.write(text)
    browser = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    def request(path, data=None, headers=None, session=True):
        req = urllib.request.Request(origin+path, data=None if data is None else json.dumps(data).encode(),
                                     headers={"Content-Type":"application/json", "Origin":origin, **(headers or {})})
        try:
            with (browser.open(req,timeout=4) if session else urllib.request.urlopen(req,timeout=4)) as r:
                return r.status, json.load(r)
        except HTTPError as e:
            return e.code, json.loads(e.read())
    def login():
        return request("/api/v1/auth/login", {"token":token})[0] == 200
    def state():
        return request("/api/v1/state")[1]
    base="/api/v1/risk-cycle/"
    try:
        dm.start("before");wait_for(login,20,"synthetic dashboard login");wait_for(lambda:state().get("risk_mode")=="NORMAL",20,"ready")
        dm.stop()
        with sqlite3.connect(dm.db) as con:
            con.execute("UPDATE runtime_kv SET value='1050' WHERE key='risk_high_watermark'")
        dm.start("legacy")
        wait_for(lambda:state().get("risk_mode")=="NORMAL",20,"restore legacy peak")
        dm.control("pause");wait_for(lambda:request("/api/v1/system")[1].get("paused") is True,10,"operator pause")
        code,q=request(base+"preview"); assert code==200 and q['old_hwm']=='1050' and q['new_hwm']=='1000',q
        assert state()['strategy_cycle_id']==1 and request(base+"ledger")[1]==[]
        body={"quote":q['quote'],"quoted_ms":q['quoted_ms'],"confirmation":"确认"}
        assert request(base+"confirm",body,session=False)[0]==401
        assert request(base+"confirm",body,{"Origin":"https://invalid.example"})[0]==403
        assert request(base+"confirm",body,{"X-API-Token":token},session=False)[0]==403
        for phrase in ("", "yes", "确认 ", "确认执行"):
            assert request(base+"confirm",{**body,"confirmation":phrase})[0]==400
        assert request(base+"confirm",{**body,"quoted_ms":q['quoted_ms']-100000})[0]==409
        assert request(base+"confirm",{**body,"quote":"bad"})[0]==409
        assert request(base+"ledger")[1]==[]
        code,a=request(base+"confirm",body);assert code==202,a
        wait_for(lambda:request(base+"result?ticket=%d"%a['ticket'])[1].get('status')=='applied',10,'durable cycle receipt')
        assert request(base+"confirm",body)[0]==409
        st=state(); assert st['strategy_cycle_id']==2 and st['high_watermark']=='1000' and st['lifetime_high_watermark']=='1050' and st['drawdown']=='0',st
        ledger=request(base+"ledger")[1];assert len(ledger)==1 and ledger[0]['confirmation']=='确认' and ledger[0]['old_hwm']=='1050' and ledger[0]['new_hwm']=='1000' and ledger[0]['confirmed_ts']
        assert request('/api/v1/system')[1]['paused'] and vstate()['post_order_calls']==0
        dm.stop();dm.start("after");wait_for(lambda:state().get("risk_mode")=="NORMAL",20,"restart")
        assert state()['strategy_cycle_id']==2 and state()['high_watermark']=='1000' and request('/api/v1/system')[1]['paused']
        assert request(base+"series?id=2")[1]['points'][0]['cycle_hwm']=='1000'
        code,_=request('/api/v1/review/periodic',{'cycle':'long'});assert code==202,code
        rows=wait_for(lambda:request('/api/v1/review/periodic')[1],20,'weekly report')
        report=rows[0]['report']; assert report['strategy_cycle_id']==2 and [r['cycle_id'] for r in report['strategy_cycles']]==[1,2],report
        assert len(dm.events('STRATEGY_CYCLE_STARTED'))==1 and vstate()['post_order_calls']==0
        evidence('cycle','only the typed, current, logged-in confirmation changed the cycle; receipt, pause, separate weekly rows and restart verified')
    finally:
        dm.stop()


def scenario_deploy_handoff(binpath, workdir):
    """The installer's read-only probes never change the operator choice."""
    ctl("reset")
    dm = Daemon(binpath, workdir, "handoff")
    # Exercise control / shutdown only; no model requests or trades are needed.
    with open(dm.cfg) as f:
        text = f.read().replace("enabled = true", "enabled = false")
    with open(dm.cfg, "w") as f:
        f.write(text)

    def matches(phase):
        return subprocess.run([dm.bin, "--config", dm.cfg, "--control", "deploy-check-" + phase],
                              cwd=dm.dir, env=dm.env(), stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=5).returncode == 0

    try:
        assert not matches("clean") and not os.path.exists(dm.db)  # no implicit DB creation
        dm.start("initial")
        for paused in (False, True):
            web_ready(dm)
            if paused:
                dm.control("pause")
            wait_for(lambda: dm.api("/api/v1/system").get("paused") is paused, 10, "pre-deploy pause state")
            wait_for(lambda: matches("running"), 15, "durable NORMAL session")
            assert not matches("clean")
            dm.stop()
            assert matches("clean") and not matches("running")
            dm.start("paused" if paused else "unpaused")  # no pause or resume command on handoff
            web_ready(dm)
            wait_for(lambda: dm.api("/api/v1/system").get("paused") is paused, 10, "inherited pause state")
        assert not dm.events("ADMIN_RESUMED") and len(dm.events("ADMIN_PAUSED")) == 1
        assert vstate()["post_order_calls"] == 0
        evidence("deploy", "clean upgrades inherited both operator choices without sending resume")
    finally:
        dm.stop()


def scenario_slow_http_client(binpath, workdir):
    """An idle header or incomplete POST must not monopolize HTTP or survive
    the request deadline. Auth and cache rendering remain serialized safely."""
    ctl("reset")
    ctl("set", usdt="1000", btc="0", llm_action="HOLD", llm_delay_s=0)
    dm = Daemon(binpath, workdir, "slow-http").start()
    try:
        web_ready(dm)
        for partial_body in (False, True):
            with socket.create_connection(("127.0.0.1", WEB_PORT), timeout=3) as slow:
                if partial_body:
                    slow.sendall(b"POST /api/v1/review/chat HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1024\r\n\r\n{")
                time.sleep(0.1)
                started = time.monotonic()
                assert dm.api("/health/live")["status"] == "ok"
                assert time.monotonic() - started < 2, "health queued behind slow peer"
                slow.settimeout(7)
                try:
                    while slow.recv(1024):
                        pass
                except ConnectionResetError:
                    pass
                assert time.monotonic() - started < 7, "slow peer escaped deadline"
        assert dm.api("/health/live")["status"] == "ok"
        evidence("slow-http", "idle header and incomplete POST expired; concurrent health remained responsive")
    finally:
        dm.stop()


def scenario_http_hardening(binpath, workdir):
    """Each request below aborted the daemon through std.http assertions
    (2026-11 crash loop -> crash latch -> weeks without decisions). Every one
    must now get a response, close the connection, and leave the process up."""
    ctl("reset")
    ctl("set", usdt="1000", btc="0", llm_action="HOLD", llm_delay_s=0)
    dm = Daemon(binpath, workdir, "http-hardening").start()
    cases = [
        ("bodyless POST", b"POST /api/v1/review/chat HTTP/1.1\r\nHost: x\r\n\r\n", b"400"),
        ("Expect: 100-continue", b"POST /api/v1/review/chat HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n"
         b"Expect: 100-continue\r\n\r\n{}", b"100 Continue"),
        ("unknown Expect", b"POST /api/v1/review/chat HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n"
         b"Expect: foo\r\n\r\n{}", b"417"),
        ("declared body never sent", b"POST /api/v1/review/chat HTTP/1.1\r\nHost: x\r\nContent-Length: 999999\r\n\r\n{",
         b"413"),
        ("keep-alive GET", b"GET /health/live HTTP/1.1\r\nHost: x\r\nConnection: keep-alive\r\n\r\n", b"200"),
    ]
    try:
        web_ready(dm)
        for name, raw, expect in cases:
            with socket.create_connection(("127.0.0.1", WEB_PORT), timeout=5) as s:
                s.sendall(raw)
                data = b""
                while True:
                    chunk = s.recv(65536)
                    if not chunk:
                        break  # server closed: one request per connection
                    data += chunk
            time.sleep(0.2)
            assert dm.alive(), "daemon died on %s" % name
            assert expect in data.split(b"\r\n")[0], "%s: %r" % (name, data[:120])
            assert b"connection: close" in data.lower(), "%s: keep-alive advertised" % name
        assert dm.api("/health/live")["status"] == "ok"
        evidence("http-hardening", "bodyless/Expect/oversized POSTs answered and closed; daemon stayed up")
    finally:
        dm.stop()


SCENARIOS = {
    "network_stall": scenario_network_stalls,
    "accounting_quarantine": scenario_accounting_quarantine,
    "safety_restart": scenario_safety_latches_survive_restart,
    "deploy_handoff": scenario_deploy_handoff,
    "strategy_cycle": scenario_strategy_cycle,
    "slow_http": scenario_slow_http_client,
    "http_hardening": scenario_http_hardening,
    "foreign_order_exit": scenario_foreign_order_exit,
    "slow_model": scenario_slow_model_risk_and_flatten,
    "lost_response": scenario_lost_order_response,
    "restart_recovery": scenario_restart_recovery,
    "cancel_rejected": scenario_cancel_rejected_blocks_next_leg,
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=os.path.join(ROOT, "zig-out", "bin", "alphabound"))
    ap.add_argument("scenarios", nargs="*")
    args = ap.parse_args()
    names = args.scenarios or list(SCENARIOS)
    fs.serve(VENUE_PORT)
    failures = 0
    for name in names:
        keep = os.environ.get("E2E_KEEP")
        with (_Keep(keep) if keep else tempfile.TemporaryDirectory(prefix="ab-e2e-")) as wd:
            t0 = time.time()
            try:
                SCENARIOS[name](os.path.abspath(args.bin), wd)
                print("PASS %s (%.1fs)" % (name, time.time() - t0), flush=True)
            except Exception as exc:  # noqa: BLE001
                failures += 1
                print("FAIL %s: %s" % (name, exc), flush=True)
                for fn in sorted(os.listdir(wd)):
                    if fn.endswith(".log") or ".log." in fn:
                        print("--- tail of %s ---" % fn)
                        with open(os.path.join(wd, fn), errors="replace") as f:
                            print("".join(f.readlines()[-40:]))
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
