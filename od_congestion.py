#!/usr/bin/env python3
"""
Two-scenario O-D travel time matrix and congestion indices with the Google Routes API.

For a set of vertices inside a bounding box, the script queries every ordered
pair (i -> j, i != j) twice: once at a congested ("peak") departure time and
once at a free-flow departure time. It then computes, for each pair and for
each origin vertex:

    delay  D   = T_peak - T_free                 (minutes)
    TTI        = T_peak / T_free                 (Travel Time Index)
    CI         = TTI - 1                         (relative delay)
    log index  = sqrt(2) * ln(T_peak / T_free)   (log-ratio index)

Per origin it reports both the mean of the pair ratios and the ratio of
summed times (sum T_peak / sum T_free), since they can differ.

API: Routes API, computeRouteMatrix (replaces the legacy Distance Matrix API).
     https://developers.google.com/maps/documentation/routes/compute_route_matrix

Usage examples
--------------
# Try it without an API key (synthetic travel times, same outputs):
python od_congestion.py --bbox 6.08 49.58 6.18 49.64 --grid 4 2 --simulate

# Real run: 8 vertices on a 4 x 2 grid, Luxembourg time, next Thursday
export GOOGLE_MAPS_API_KEY="your-key"
python od_congestion.py --bbox 6.08 49.58 6.18 49.64 --grid 4 2 \
    --peak 2026-12-17T08:30 --free 2026-12-17T03:30 --tz Europe/Luxembourg

# Random vertices instead of a grid, or your own points from a CSV (id,lon,lat):
python od_congestion.py --bbox 6.08 49.58 6.18 49.64 --random 8 --seed 1 ...
python od_congestion.py --points my_points.csv ...

Only the Python standard library is required. matplotlib is optional (--plot).
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import os
import random
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

ROUTES_URL = "https://routes.googleapis.com/distanceMatrix/v2:computeRouteMatrix"
FIELD_MASK = "originIndex,destinationIndex,status,condition,distanceMeters,duration,staticDuration"
# Element limits per request (origins x destinations), from the Routes API docs.
LIMIT_OPTIMAL = 100   # routingPreference = TRAFFIC_AWARE_OPTIMAL
LIMIT_DEFAULT = 625   # any other routing preference


# --------------------------------------------------------------------------
# Vertices
# --------------------------------------------------------------------------
@dataclass
class Vertex:
    vid: int
    lon: float
    lat: float


def grid_vertices(west, south, east, north, nx, ny):
    """Centroids of an nx x ny grid of equal cells covering the bounding box."""
    out, k = [], 1
    for r in range(ny):            # rows from north to south
        for c in range(nx):        # columns from west to east
            lon = west + (c + 0.5) * (east - west) / nx
            lat = north - (r + 0.5) * (north - south) / ny
            out.append(Vertex(k, round(lon, 6), round(lat, 6)))
            k += 1
    return out


def random_vertices(west, south, east, north, n, seed):
    rng = random.Random(seed)
    return [Vertex(k + 1, round(rng.uniform(west, east), 6), round(rng.uniform(south, north), 6))
            for k in range(n)]


def csv_vertices(path):
    out = []
    with open(path, newline="", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            out.append(Vertex(int(row["id"]), float(row["lon"]), float(row["lat"])))
    return out


# --------------------------------------------------------------------------
# Time handling
# --------------------------------------------------------------------------
def to_rfc3339_utc(local_str, tz_name):
    """'2026-12-17T08:30' in tz_name -> '2026-12-17T07:30:00Z'."""
    local = datetime.fromisoformat(local_str)
    if local.tzinfo is None:
        local = local.replace(tzinfo=ZoneInfo(tz_name))
    utc = local.astimezone(timezone.utc)
    return utc, utc.strftime("%Y-%m-%dT%H:%M:%SZ")


def seconds(duration_str):
    """Routes API durations look like '754s'."""
    return float(duration_str.rstrip("s")) if duration_str else math.nan


# --------------------------------------------------------------------------
# Google Routes API
# --------------------------------------------------------------------------
def waypoint(v: Vertex):
    return {"waypoint": {"location": {"latLng": {"latitude": v.lat, "longitude": v.lon}}}}


def post_matrix(body, api_key, max_retries=5):
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        ROUTES_URL, data=data, method="POST",
        headers={"Content-Type": "application/json",
                 "X-Goog-Api-Key": api_key,
                 "X-Goog-FieldMask": FIELD_MASK})
    for attempt in range(max_retries):
        try:
            with urllib.request.urlopen(req, timeout=120) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            msg = e.read().decode("utf-8", "replace")
            if e.code in (429, 500, 502, 503, 504) and attempt < max_retries - 1:
                wait = 2 ** attempt
                print(f"  HTTP {e.code}, retrying in {wait}s", file=sys.stderr)
                time.sleep(wait)
                continue
            raise SystemExit(f"Routes API error {e.code}: {msg}")
        except urllib.error.URLError as e:
            if attempt < max_retries - 1:
                time.sleep(2 ** attempt)
                continue
            raise SystemExit(f"Network error: {e}")


def batches(n_orig, n_dest, limit):
    """Split an n_orig x n_dest matrix into blocks of at most `limit` elements."""
    d_size = min(n_dest, limit)
    o_size = max(1, limit // d_size)
    for o0 in range(0, n_orig, o_size):
        for d0 in range(0, n_dest, d_size):
            yield range(o0, min(o0 + o_size, n_orig)), range(d0, min(d0 + d_size, n_dest))


def query_scenario(vertices, departure_utc, args, api_key, raw_dir, label):
    """Return {(i, j): element} for one departure time."""
    limit = LIMIT_OPTIMAL if args.routing == "TRAFFIC_AWARE_OPTIMAL" else LIMIT_DEFAULT
    result, b = {}, 0
    for o_rng, d_rng in batches(len(vertices), len(vertices), limit):
        body = {
            "origins": [waypoint(vertices[i]) for i in o_rng],
            "destinations": [waypoint(vertices[j]) for j in d_rng],
            "travelMode": "DRIVE",
            "routingPreference": args.routing,
            "departureTime": departure_utc,
        }
        if args.routing == "TRAFFIC_AWARE_OPTIMAL":
            body["trafficModel"] = args.traffic_model
        elements = post_matrix(body, api_key)
        (raw_dir / f"{label}_batch{b:03d}.json").write_text(json.dumps(elements, indent=1))
        for el in elements:
            i = o_rng[el.get("originIndex", 0)]
            j = d_rng[el.get("destinationIndex", 0)]
            result[(i, j)] = el
        b += 1
        time.sleep(args.pause)
    return result


# --------------------------------------------------------------------------
# Synthetic times for testing without a key (NOT Google output)
# --------------------------------------------------------------------------
def km_between(a: Vertex, b: Vertex):
    kx = math.cos(math.radians((a.lat + b.lat) / 2)) * 111.32
    return math.hypot((a.lon - b.lon) * kx, (a.lat - b.lat) * 110.57)


def simulate_scenario(vertices, peak: bool):
    cx = sum(v.lon for v in vertices) / len(vertices)
    cy = sum(v.lat for v in vertices) / len(vertices)
    centre = Vertex(0, cx, cy)
    out = {}
    for i, a in enumerate(vertices):
        for j, b in enumerate(vertices):
            if i == j:
                continue
            road_km = km_between(a, b) * 1.35
            moving_s = road_km / 40 * 3600
            mid = Vertex(0, (a.lon + b.lon) / 2, (a.lat + b.lat) / 2)
            f = 1.2 + 0.9 * math.exp(-km_between(mid, centre) / 1.6) if peak else 1.0
            out[(i, j)] = {"condition": "ROUTE_EXISTS",
                           "distanceMeters": round(road_km * 1000),
                           "duration": f"{90 + moving_s * f:.0f}s",
                           "staticDuration": f"{90 + moving_s * 1.1:.0f}s"}
    return out


# --------------------------------------------------------------------------
# Indices
# --------------------------------------------------------------------------
def ok(el):
    return el is not None and el.get("condition") == "ROUTE_EXISTS" and "duration" in el


def compute(vertices, peak, free):
    n = len(vertices)
    pairs = []
    for i in range(n):
        for j in range(n):
            if i == j:
                continue
            ep, ef = peak.get((i, j)), free.get((i, j))
            row = {"origin": vertices[i].vid, "destination": vertices[j].vid,
                   "valid": ok(ep) and ok(ef)}
            if row["valid"]:
                tp = seconds(ep["duration"]) / 60
                tf = seconds(ef["duration"]) / 60
                tti = tp / tf if tf > 0 else math.nan
                row.update({
                    "distance_km": round(ef.get("distanceMeters", 0) / 1000, 3),
                    "t_peak_min": round(tp, 2),
                    "t_free_min": round(tf, 2),
                    "t_static_min": round(seconds(ef.get("staticDuration")) / 60, 2),
                    "delay_min": round(tp - tf, 2),
                    "tti": round(tti, 4),
                    "ci": round(tti - 1, 4),
                    "log_index": round(math.sqrt(2) * math.log(tti), 4),
                })
            pairs.append(row)

    cells = []
    for v in vertices:
        rows = [p for p in pairs if p["origin"] == v.vid and p["valid"]]
        if not rows:
            cells.append({"id": v.vid, "lon": v.lon, "lat": v.lat, "n_valid": 0})
            continue
        sp = sum(r["t_peak_min"] for r in rows)
        sf = sum(r["t_free_min"] for r in rows)
        cells.append({
            "id": v.vid, "lon": v.lon, "lat": v.lat, "n_valid": len(rows),
            "mean_tti": round(sum(r["tti"] for r in rows) / len(rows), 4),
            "tti_from_totals": round(sp / sf, 4),
            "mean_delay_min": round(sum(r["delay_min"] for r in rows) / len(rows), 2),
            "mean_t_free_min": round(sf / len(rows), 2),
            "mean_t_peak_min": round(sp / len(rows), 2),
        })
    return pairs, cells


# --------------------------------------------------------------------------
# Output
# --------------------------------------------------------------------------
def write_csv(path, rows):
    keys = []
    for r in rows:
        for k in r:
            if k not in keys:
                keys.append(k)
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=keys)
        w.writeheader()
        w.writerows(rows)


def write_matrix(path, vertices, pairs, key):
    lookup = {(p["origin"], p["destination"]): p.get(key, "") for p in pairs}
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["origin\\destination"] + [v.vid for v in vertices])
        for a in vertices:
            w.writerow([a.vid] + ["" if a.vid == b.vid else lookup.get((a.vid, b.vid), "")
                                  for b in vertices])


def plot(out_dir, vertices, cells, bbox):
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        print("matplotlib not installed; skipping --plot", file=sys.stderr)
        return
    west, south, east, north = bbox
    fig, ax = plt.subplots(figsize=(6, 5))
    ax.plot([west, east, east, west, west], [south, south, north, north, south],
            ls="--", lw=0.8, color="grey")
    vals = [c.get("mean_tti", float("nan")) for c in cells]
    sc = ax.scatter([c["lon"] for c in cells], [c["lat"] for c in cells],
                    c=vals, cmap="Blues", s=260, edgecolors="black", linewidths=0.5)
    for c in cells:
        ax.annotate(str(c["id"]), (c["lon"], c["lat"]), ha="center", va="center", fontsize=9)
    fig.colorbar(sc, ax=ax, label="Mean TTI (peak / free flow)")
    ax.set_xlabel("Longitude")
    ax.set_ylabel("Latitude")
    ax.set_aspect(1 / math.cos(math.radians((south + north) / 2)))
    ax.set_title("Mean travel time index by origin vertex")
    fig.tight_layout()
    fig.savefig(out_dir / "map_mean_tti.png", dpi=200)
    plt.close(fig)


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------
def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--bbox", nargs=4, type=float, metavar=("WEST", "SOUTH", "EAST", "NORTH"))
    g = p.add_mutually_exclusive_group()
    g.add_argument("--grid", nargs=2, type=int, metavar=("NX", "NY"), help="grid of NX x NY cell centroids")
    g.add_argument("--random", type=int, metavar="N", help="N random points in the bbox")
    g.add_argument("--points", help="CSV with columns id,lon,lat")
    p.add_argument("--seed", type=int, default=42)
    p.add_argument("--peak", default="2026-12-17T08:30", help="local peak departure, ISO format")
    p.add_argument("--free", default="2026-12-17T03:30", help="local free-flow departure, ISO format")
    p.add_argument("--tz", default="Europe/Luxembourg", help="IANA time zone of --peak/--free")
    p.add_argument("--routing", default="TRAFFIC_AWARE_OPTIMAL",
                   choices=["TRAFFIC_AWARE_OPTIMAL", "TRAFFIC_AWARE"])
    p.add_argument("--traffic-model", default="BEST_GUESS",
                   choices=["BEST_GUESS", "PESSIMISTIC", "OPTIMISTIC"])
    p.add_argument("--pause", type=float, default=0.2, help="seconds between requests")
    p.add_argument("--out", default="od_output", help="output folder")
    p.add_argument("--simulate", action="store_true", help="synthetic times, no API calls")
    p.add_argument("--dry-run", action="store_true", help="list vertices and request counts only")
    p.add_argument("--yes", action="store_true", help="skip the confirmation prompt")
    p.add_argument("--plot", action="store_true", help="save a PNG map (needs matplotlib)")
    args = p.parse_args()

    # Vertices
    if args.points:
        vertices = csv_vertices(args.points)
        bbox = args.bbox or (min(v.lon for v in vertices), min(v.lat for v in vertices),
                             max(v.lon for v in vertices), max(v.lat for v in vertices))
    else:
        if not args.bbox:
            p.error("--bbox is required unless --points is given")
        bbox = args.bbox
        west, south, east, north = bbox
        if not (west < east and south < north):
            p.error("bbox must be WEST SOUTH EAST NORTH with west < east and south < north")
        if args.random:
            vertices = random_vertices(*bbox, args.random, args.seed)
        else:
            nx, ny = args.grid or (4, 2)
            vertices = grid_vertices(*bbox, nx, ny)

    n = len(vertices)
    if n < 2:
        p.error("need at least two vertices")
    pairs_per_scenario = n * (n - 1)
    elements_requested = 2 * n * n   # full n x n blocks, diagonal included
    limit = LIMIT_OPTIMAL if args.routing == "TRAFFIC_AWARE_OPTIMAL" else LIMIT_DEFAULT
    n_requests = 2 * sum(1 for _ in batches(n, n, limit))

    # Departure times
    peak_dt, peak_utc = to_rfc3339_utc(args.peak, args.tz)
    free_dt, free_utc = to_rfc3339_utc(args.free, args.tz)
    now = datetime.now(timezone.utc)
    if not args.simulate and (peak_dt <= now or free_dt <= now):
        p.error("Routes API needs future departure times for traffic-aware driving; "
                f"got peak {peak_utc}, free {free_utc}, now {now:%Y-%m-%dT%H:%M:%SZ}")

    print(f"Vertices: {n}  |  pairs per scenario: {pairs_per_scenario}  |  "
          f"elements requested (2 scenarios, incl. diagonal): {elements_requested}  |  requests: {n_requests}")
    print(f"Peak: {args.peak} {args.tz} ({peak_utc})   Free flow: {args.free} {args.tz} ({free_utc})")
    print(f"Routing: {args.routing}" + (f", traffic model {args.traffic_model}"
                                        if args.routing == "TRAFFIC_AWARE_OPTIMAL" else ""))

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    raw = out / "raw"
    raw.mkdir(exist_ok=True)
    write_csv(out / "vertices.csv", [{"id": v.vid, "lon": v.lon, "lat": v.lat} for v in vertices])

    if args.dry_run:
        print(f"Dry run: wrote {out/'vertices.csv'}; no requests sent.")
        return

    # Query
    if args.simulate:
        print("SIMULATE: synthetic travel times, not Google output.")
        peak = simulate_scenario(vertices, peak=True)
        free = simulate_scenario(vertices, peak=False)
    else:
        api_key = os.environ.get("GOOGLE_MAPS_API_KEY")
        if not api_key:
            p.error("set the GOOGLE_MAPS_API_KEY environment variable (or use --simulate)")
        if not args.yes:
            if input("Send these billed requests? [y/N] ").strip().lower() != "y":
                print("Cancelled.")
                return
        queried_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        print("Querying peak scenario ...")
        peak = query_scenario(vertices, peak_utc, args, api_key, raw, "peak")
        print("Querying free-flow scenario ...")
        free = query_scenario(vertices, free_utc, args, api_key, raw, "free")

    # Indices and outputs
    pairs, cells = compute(vertices, peak, free)
    write_csv(out / "pairs.csv", pairs)
    write_csv(out / "cells.csv", cells)
    write_matrix(out / "matrix_tti.csv", vertices, pairs, "tti")
    write_matrix(out / "matrix_delay_min.csv", vertices, pairs, "delay_min")
    write_matrix(out / "matrix_t_peak_min.csv", vertices, pairs, "t_peak_min")
    write_matrix(out / "matrix_t_free_min.csv", vertices, pairs, "t_free_min")

    meta = {
        "api": "simulated" if args.simulate else "Google Routes API v2 computeRouteMatrix",
        "queried_at_utc": None if args.simulate else queried_at,
        "bbox_west_south_east_north": list(bbox),
        "n_vertices": n,
        "peak_local": args.peak, "free_local": args.free, "timezone": args.tz,
        "peak_utc": peak_utc, "free_utc": free_utc,
        "routing_preference": args.routing,
        "traffic_model": args.traffic_model if args.routing == "TRAFFIC_AWARE_OPTIMAL" else None,
        "travel_mode": "DRIVE",
        "valid_pairs": sum(p_["valid"] for p_ in pairs),
        "invalid_pairs": sum(not p_["valid"] for p_ in pairs),
    }
    (out / "run_metadata.json").write_text(json.dumps(meta, indent=2))
    if args.plot:
        plot(out, vertices, cells, bbox)

    # Console summary
    print(f"\nValid pairs: {meta['valid_pairs']} / {pairs_per_scenario}")
    print(f"{'vertex':>6} {'n':>3} {'mean TTI':>9} {'TTI totals':>11} {'mean delay':>11}")
    for c in cells:
        if c["n_valid"]:
            print(f"{c['id']:>6} {c['n_valid']:>3} {c['mean_tti']:>9.3f} "
                  f"{c['tti_from_totals']:>11.3f} {c['mean_delay_min']:>9.2f} min")
        else:
            print(f"{c['id']:>6}   0  (no valid routes)")
    print(f"\nOutputs written to {out.resolve()}")


if __name__ == "__main__":
    main()
