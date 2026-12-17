"""
PLE anomaly-detection simulation: 1 week, 5-minute samples, Isolation Forest.
Everything here is SIMULATED, but the injected events copy the tests run on WIN10 (PleLab).
Run:  python ple_anomaly_sim.py      ->  ple_anomaly.html
"""
import numpy as np, pandas as pd, html, json
from sklearn.ensemble import IsolationForest
from sklearn.preprocessing import RobustScaler

rng = np.random.default_rng(42)
START = pd.Timestamp("2026-12-14 00:00")           # Monday
N = 7 * 24 * 12                                     # 5-minute samples
t = pd.date_range(START, periods=N, freq="5min")
POOL_NORMAL = 6144.0                                # MB buffer pool

# ---- injected events: (name, start, n_samples, is_real_problem, what the test showed) ----
EV = [
 ("Full scan of Posts",        "2026-12-14 10:20", 1, True,  "PLE 17387 -> 0, 541 MB read"),
 ("Index rebuild CommentsCopy","2026-12-15 02:00", 2, True,  "PLE -> 0, 1 GB per 2 s, lazy writes spike"),
 ("Backup (control)",          "2026-12-15 23:00", 3, False, "no effect on buffer pool: NOT an anomaly"),
 ("CHECKDB",                   "2026-12-16 03:00", 3, True,  "745 MB grant, PLE -> 0"),
 ("DROPCLEANBUFFERS",          "2026-12-16 14:00", 2, True,  "pool 4552 -> 36 MB, PLE did NOT fall"),
 ("Max server memory lowered", "2026-12-17 11:00", 6, True,  "target 6144 -> 4096 MB, no query involved"),
 ("SELECT INTO (bulk load)",   "2026-12-17 16:00", 2, True,  "PLE -> 0 with 0 MB read"),
 ("12 concurrent sessions",    "2026-12-18 09:30", 3, True,  "6 sessions read 1150 MB together"),
 ("Big memory grant",          "2026-12-18 15:00", 4, True,  "1096 MB grant, PLE unchanged"),
 ("Stats update (control)",    "2026-12-19 12:00", 1, False, "pool not full: no PLE effect"),
 ("Full scan again",           "2026-12-20 21:15", 1, True,  "PLE -> 0 again"),
]

ple = np.zeros(N); pool = np.full(N, POOL_NORMAL); mb_read = np.zeros(N)
lazy = np.zeros(N); grants = np.zeros(N); label = np.full(N, -1)   # -1 = normal
ev_idx = {pd.Timestamp(s): i for i, (_, s, *_r) in enumerate(EV)}
cur = 3000.0
steps = {}
for i, (nm, s, n, real, _) in enumerate(EV):
    k = int((pd.Timestamp(s) - START) / pd.Timedelta("5min"))
    for j in range(n): steps[k + j] = (i, j, n)

for k in range(N):
    hour = t[k].hour; business = 8 <= hour < 18 and t[k].dayofweek < 5
    pool_k = POOL_NORMAL; read = 0.0; lz = 0.0; gr = 0.0
    cur += 300 * rng.uniform(0.85, 1.1)                         # PLE grows ~1 s per second
    if business and rng.random() < 0.35:                        # normal workload: small/medium reads
        frac = rng.uniform(0.05, 0.35); cur *= (1 - frac); read = frac * 400 + rng.uniform(0, 40)
    else:
        read = rng.uniform(0, 15)
    lz = rng.uniform(0, 8) + (rng.uniform(5, 25) if business else 0)
    gr = rng.uniform(0, 60) if business else rng.uniform(0, 20)
    cur = min(cur, 20000)
    if k in steps:
        i, j, n = steps[k]; nm = EV[i][0]; label[k] = i
        if nm.startswith("Full scan"):        cur = rng.uniform(0, 3); read = 3000; lz = 300
        elif nm.startswith("Index rebuild"):  cur = rng.uniform(0, 5); read = 1000 + rng.uniform(0, 400); lz = 4000
        elif nm.startswith("Backup"):         read = rng.uniform(0, 15)                # control, nothing changes
        elif nm == "CHECKDB":                 cur = rng.uniform(0, 8); read = 1600; lz = 400; gr = 745
        elif nm == "DROPCLEANBUFFERS":        pool_k = 40 + 3000 * j; read = 200 + 1500 * j      # PLE keeps climbing!
        elif nm.startswith("Max server"):     pool_k = 4096; cur = cur * 0.3 if j == 0 else cur; lz = 60 if j == 0 else lz
        elif nm.startswith("SELECT INTO"):    cur = rng.uniform(0, 5); read = 0; lz = 1500
        elif nm.startswith("12 concurrent"):  cur = rng.uniform(0, 5); read = 1150 / n * 2.2; lz = 100
        elif nm == "Big memory grant":        gr = 1096                                    # PLE not affected
        elif nm.startswith("Stats update"):   read = 300
    elif k > 0 and label[k - 1] >= 0 and EV[label[k - 1]][0] == "DROPCLEANBUFFERS":
        pool_k = 4500
    ple[k] = cur; pool[k] = pool_k; mb_read[k] = read; lazy[k] = lz; grants[k] = gr
    if EV[label[k]][0].startswith("Max server") if label[k] >= 0 else False: pass

df = pd.DataFrame(dict(t=t, ple=ple, pool=pool, mb_read=mb_read, lazy=lazy, grants=grants, label=label))
# ---- features (what a DBA could really collect every sample) ----
df["log_ple"]    = np.log1p(df.ple)
df["ple_ratio"]  = np.log1p(df.ple) - np.log1p(df.ple.shift(1).fillna(df.ple.iloc[0]))
df["pool_chg"]   = (df.pool / df.pool.rolling(12, min_periods=1).median() - 1)
df["log_read"]   = np.log1p(df.mb_read)
df["log_lazy"]   = np.log1p(df.lazy)
df["log_grant"]  = np.log1p(df.grants)
F = ["log_ple", "ple_ratio", "pool_chg", "log_read", "log_grant"]
X = RobustScaler().fit_transform(df[F])
iso = IsolationForest(n_estimators=300, contamination=0.012, random_state=7).fit(X)
df["score"] = -iso.score_samples(X)                # higher = more abnormal
df["iso"] = iso.predict(X) == -1
df["thr"] = df.ple < (POOL_NORMAL / 1024 / 4 * 300)   # classic rule: PLE < 450

# ---- evaluation ----
rows = []
for i, (nm, s, n, real, note) in enumerate(EV):
    m = (df.label == i) | ((df.label.shift(1) == i) | (df.label.shift(2) == i) | (df.label.shift(3) == i) | (df.label.shift(4) == i))
    rows.append(dict(i=i + 1, name=nm, when=s, real=real, note=note,
                     iso=bool(df[m].iso.any()), thr=bool(df[m].thr.any())))
ev = pd.DataFrame(rows)
near = pd.Series(df.label >= 0)
for _ in range(4): near = near | near.shift(1, fill_value=False)      # recovery period after a test still belongs to it
fp_iso = int((df.iso & ~near).sum()); fp_thr = int((df.thr & ~near).sum())
print(ev[["i", "name", "real", "iso", "thr"]].to_string(index=False))
print(f"false positives outside events: IsolationForest={fp_iso}  PLE<450 rule={fp_thr}")

# ---- HTML (inline SVG, no external libs) ----
W, PAD_L, PAD_R = 1180, 62, 20
def panel(y0, h, series, ylab, ymax=None, log=False, mark=None, thr=None, name=""):
    ys = np.asarray(series, float)
    ymax = ymax or float(ys.max()) * 1.05
    f = (lambda v: np.log1p(v)) if log else (lambda v: v)
    top = f(ymax)
    X_ = lambda k: PAD_L + k * (W - PAD_L - PAD_R) / (N - 1)
    Y_ = lambda v: y0 + h - (f(max(v, 0)) / top) * h
    o = [f'<g><text x="{PAD_L}" y="{y0-8}" class="pt">{name}</text>']
    for gv in ([0, 10, 100, 1000, 10000] if log else np.linspace(0, ymax, 5)):
        if gv > ymax: continue
        yy = Y_(gv); o.append(f'<line x1="{PAD_L}" x2="{W-PAD_R}" y1="{yy:.1f}" y2="{yy:.1f}" class="gr"/>'
                              f'<text x="{PAD_L-6}" y="{yy+4:.1f}" class="ax" text-anchor="end">{(f"{gv:.2f}" if ymax < 20 else str(int(gv)))}</text>')
    for d in range(7):                                    # day grid + labels
        xx = X_(d * 288); o.append(f'<line x1="{xx:.1f}" x2="{xx:.1f}" y1="{y0}" y2="{y0+h}" class="gr"/>')
        if y0 > 100: o.append(f'<text x="{xx+(W-PAD_L-PAD_R)/14:.1f}" y="{y0+h+16}" class="ax" text-anchor="middle">{(START+pd.Timedelta(days=d)):%a %d %b}</text>')
    for i, (nm, s, n, real, _) in enumerate(EV):          # event bands
        k = int((pd.Timestamp(s) - START) / pd.Timedelta("5min"))
        o.append(f'<rect x="{X_(k)-3:.1f}" y="{y0}" width="{max(X_(k+n)-X_(k)+6,7):.1f}" height="{h}" class="{"evr" if real else "evc"}"><title>#{i+1} {html.escape(nm)}</title></rect>')
        if name.startswith("1"): o.append(f'<text x="{X_(k):.1f}" y="{y0-8}" class="ev" text-anchor="middle">{i+1}</text>' if False else '')
    pts = " ".join(f"{X_(k):.1f},{Y_(v):.1f}" for k, v in enumerate(ys))
    o.append(f'<polyline points="{pts}" class="ln"/>')
    if thr is not None:
        yy = Y_(thr); o.append(f'<line x1="{PAD_L}" x2="{W-PAD_R}" y1="{yy:.1f}" y2="{yy:.1f}" class="thr"/><text x="{PAD_L+6}" y="{yy-5:.1f}" class="ax" text-anchor="start">classic rule: PLE &lt; {int(thr)}</text>')
    if mark is not None:
        for k in np.where(mark)[0]:
            tip = f"{df.t[k]:%a %H:%M}  PLE {df.ple[k]:.0f}  pool {df.pool[k]:.0f} MB  read {df.mb_read[k]:.0f} MB  grant {df.grants[k]:.0f} MB  score {df.score[k]:.2f}"
            if label[k] >= 0: tip += f"  [test: {EV[label[k]][0]}]"
            o.append(f'<circle cx="{X_(k):.1f}" cy="{Y_(ys[k]):.1f}" r="5" class="an"><title>{html.escape(tip)}</title></circle>')
    o.append(f'<text x="14" y="{y0+h/2}" class="ax" transform="rotate(-90 14 {y0+h/2})" text-anchor="middle">{ylab}</text></g>')
    return "\n".join(o)

svg = [f'<svg viewBox="0 0 {W} 640" width="100%" role="img" aria-label="Simulated PLE for one week with Isolation Forest anomalies">',
       panel(40, 190, df.ple, "PLE (seconds, log scale)", ymax=21000, log=True, mark=df.iso.values, thr=450, name="1  Page Life Expectancy - red dots = Isolation Forest anomaly"),
       panel(290, 120, df.pool, "buffer pool (MB)", ymax=6600, mark=(df.iso & (df.pool < 5000)).values, name="2  Buffer pool size - drops here have NO query behind them"),
       panel(470, 120, df.score, "anomaly score", ymax=float(df.score.max()) * 1.05,
             mark=df.iso.values, name="3  Isolation Forest score (higher = more abnormal)"),
       "</svg>"]
tbl = "".join(
    f"<tr><td>{r.i}</td><td>{html.escape(r.name)}</td><td>{pd.Timestamp(r.when):%a %H:%M}</td>"
    f"<td>{html.escape(r.note)}</td>"
    f"<td class='{'ok' if (r.iso==r.real) else 'bad'}'>{'flagged' if r.iso else 'not flagged'}</td>"
    f"<td class='{'ok' if (r.thr==r.real) else 'bad'}'>{'flagged' if r.thr else 'not flagged'}</td></tr>"
    for r in ev.itertuples())
tp_i = int(((ev.iso) & (ev.real)).sum()); tp_t = int(((ev.thr) & (ev.real)).sum()); tr = int(ev.real.sum())
page = f"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>PLE anomaly detection (simulation)</title>
<style>
:root{{--ink:#1f2328;--mut:#59636e;--grid:#e3e6ea;--line:#3b6fd4;--bad:#c2410c;--band:#fde8e0;--ctl:#e6f0e6;--bg:#fff}}
@media(prefers-color-scheme:dark){{:root{{--ink:#e6e9ee;--mut:#9aa4b2;--grid:#2c333b;--line:#7aa2f7;--bad:#ff8a5c;--band:#3a2a24;--ctl:#243428;--bg:#14181d}}}}
body{{font:15px/1.5 system-ui,sans-serif;color:var(--ink);background:var(--bg);max-width:1240px;margin:24px auto;padding:0 16px}}
h1{{font-size:22px;margin:0 0 4px}} .sub{{color:var(--mut);margin:0 0 16px}}
.sim{{display:inline-block;background:var(--band);color:var(--bad);padding:2px 10px;border-radius:12px;font-size:13px;font-weight:600}}
.gr{{stroke:var(--grid);stroke-width:1}} .ax{{fill:var(--mut);font-size:11px}} .pt{{fill:var(--ink);font-size:13px;font-weight:600}}
.ln{{fill:none;stroke:var(--line);stroke-width:1.6;stroke-linejoin:round}} .thr{{stroke:var(--mut);stroke-dasharray:5 4}}
.an{{fill:var(--bad);stroke:var(--bg);stroke-width:2}} .an:hover{{r:8}}
.evr{{fill:var(--band);opacity:.7}} .evc{{fill:var(--ctl);opacity:.9}}
table{{border-collapse:collapse;width:100%;margin-top:10px;font-size:14px}} th,td{{text-align:left;padding:6px 8px;border-bottom:1px solid var(--grid)}}
th{{color:var(--mut);font-weight:600}} .ok{{color:#1a7f37;font-weight:600}} .bad{{color:var(--bad);font-weight:600}}
.kpi{{display:flex;gap:24px;flex-wrap:wrap;margin:12px 0}} .kpi div{{border:1px solid var(--grid);border-radius:8px;padding:8px 14px}} .kpi b{{font-size:22px;display:block}}
.leg span{{display:inline-block;margin-right:18px;color:var(--mut);font-size:13px}} .sw{{display:inline-block;width:12px;height:12px;vertical-align:-1px;margin-right:5px;border-radius:2px}}
</style></head><body>
<h1>PLE anomaly detection over one week</h1>
<p class="sub"><span class="sim">SIMULATED DATA</span> &nbsp;5-minute samples; events copy the tests run on WIN10 / PleLab. Model: scikit-learn IsolationForest (300 trees) on 5 features.</p>
<div class="kpi">
 <div><b>{tp_i} / {tr}</b>real problems caught by Isolation Forest</div>
 <div><b>{tp_t} / {tr}</b>caught by the classic "PLE &lt; 450" rule</div>
 <div><b>{fp_iso}</b>false alarms, Isolation Forest</div>
 <div><b>{fp_thr}</b>false alarms, PLE &lt; 450 rule</div>
</div>
<p class="leg"><span><i class="sw" style="background:var(--line)"></i>PLE / series</span><span><i class="sw" style="background:var(--bad);border-radius:50%"></i>flagged anomaly (hover for details)</span>
<span><i class="sw" style="background:var(--band)"></i>injected real problem</span><span><i class="sw" style="background:var(--ctl)"></i>injected harmless control</span></p>
{''.join(svg)}
<h2 style="font-size:17px">The injected tests and who caught them</h2>
<table><tr><th>#</th><th>Test</th><th>When</th><th>What the real test showed</th><th>Isolation Forest</th><th>PLE &lt; 450 rule</th></tr>{tbl}</table>
<p class="sub">Green = the right call (flagged a real problem, or ignored a harmless control). Orange = wrong call.
Features: log PLE, PLE change, pool size vs. its 1-hour median, MB read, memory grant. Simulated, so the numbers show the method, not your server.</p>
</body></html>"""
open("ple_anomaly.html", "w", encoding="utf-8").write(page)
print("wrote ple_anomaly.html")


