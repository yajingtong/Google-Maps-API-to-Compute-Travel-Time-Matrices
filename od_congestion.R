# =============================================================================
# Two-scenario O-D travel time matrix and congestion indices
# with the Google Routes API (computeRouteMatrix), in R.
#
# For a set of vertices inside a bounding box, every ordered pair (i -> j,
# i != j) is queried twice: once at a congested ("peak") departure time and
# once at a free-flow departure time. For each pair and each origin vertex:
#
#   delay      D   = T_peak - T_free                 (minutes)
#   TTI            = T_peak / T_free                 (Travel Time Index)
#   CI             = TTI - 1                         (relative delay)
#   log index      = sqrt(2) * ln(T_peak / T_free)   (log-ratio index)
#
# Per origin it reports both the mean of the pair ratios and the ratio of
# summed times (sum T_peak / sum T_free), since they can differ.
#
# API: Routes API v2, computeRouteMatrix (replaces the legacy Distance Matrix API)
#      https://developers.google.com/maps/documentation/routes/compute_route_matrix
#
# Packages: httr2 and jsonlite (required for real runs), ggplot2 (optional map).
#   install.packages(c("httr2", "jsonlite", "ggplot2"))
#
# How to run
#   1. Edit the CONFIG block below.
#   2. To try it without an API key, keep simulate = TRUE (synthetic times).
#   3. For a real run, set simulate = FALSE and your key in the environment:
#        Sys.setenv(GOOGLE_MAPS_API_KEY = "your-key")   # or in ~/.Renviron
#   4. source("od_congestion.R")   or   Rscript od_congestion.R
# =============================================================================

# ----------------------------- CONFIG ----------------------------------------
config <- list(
  bbox          = c(west = 6.08, south = 49.58, east = 6.18, north = 49.64),
  vertex_mode   = "grid",          # "grid", "random" or "csv"
  grid          = c(nx = 4, ny = 2),   # used when vertex_mode = "grid" (8 vertices)
  n_random      = 8,               # used when vertex_mode = "random"
  seed          = 42,
  points_csv    = NULL,            # used when vertex_mode = "csv": columns id, lon, lat

  peak_local    = "2026-12-17 08:30",   # local departure times, must be in the future
  free_local    = "2026-12-17 03:30",
  tz            = "Europe/Luxembourg",

  routing       = "TRAFFIC_AWARE_OPTIMAL",  # or "TRAFFIC_AWARE"
  traffic_model = "BEST_GUESS",              # BEST_GUESS, PESSIMISTIC, OPTIMISTIC (OPTIMAL only)
  pause_s       = 0.2,             # pause between requests

  out_dir       = "od_output",
  simulate      = TRUE,            # TRUE = synthetic times, no API calls
  dry_run       = FALSE,           # TRUE = write vertices and counts only
  ask_confirm   = TRUE,            # ask before sending billed requests
  plot          = TRUE             # save a PNG map (needs ggplot2)
)
# -----------------------------------------------------------------------------

ROUTES_URL    <- "https://routes.googleapis.com/distanceMatrix/v2:computeRouteMatrix"
FIELD_MASK    <- "originIndex,destinationIndex,status,condition,distanceMeters,duration,staticDuration"
LIMIT_OPTIMAL <- 100   # elements per request with TRAFFIC_AWARE_OPTIMAL
LIMIT_DEFAULT <- 625   # elements per request otherwise


# ----------------------------- Vertices --------------------------------------
grid_vertices <- function(bbox, nx, ny) {
  cols <- (seq_len(nx) - 0.5) / nx
  rows <- (seq_len(ny) - 0.5) / ny
  g <- expand.grid(c = cols, r = rows)            # columns vary fastest: west to east
  data.frame(
    id  = seq_len(nrow(g)),
    lon = round(bbox[["west"]]  + g$c * (bbox[["east"]]  - bbox[["west"]]),  6),
    lat = round(bbox[["north"]] - g$r * (bbox[["north"]] - bbox[["south"]]), 6)  # north to south
  )
}

random_vertices <- function(bbox, n, seed) {
  set.seed(seed)
  data.frame(
    id  = seq_len(n),
    lon = round(runif(n, bbox[["west"]],  bbox[["east"]]),  6),
    lat = round(runif(n, bbox[["south"]], bbox[["north"]]), 6)
  )
}

make_vertices <- function(cfg) {
  switch(cfg$vertex_mode,
    grid   = grid_vertices(cfg$bbox, cfg$grid[["nx"]], cfg$grid[["ny"]]),
    random = random_vertices(cfg$bbox, cfg$n_random, cfg$seed),
    csv    = {
      v <- utils::read.csv(cfg$points_csv)
      stopifnot(all(c("id", "lon", "lat") %in% names(v)))
      v[, c("id", "lon", "lat")]
    },
    stop("vertex_mode must be 'grid', 'random' or 'csv'")
  )
}


# ----------------------------- Time handling ---------------------------------
to_utc <- function(local_str, tz) {
  t <- as.POSIXct(local_str, tz = tz, format = "%Y-%m-%d %H:%M")
  if (is.na(t)) stop("Could not parse time '", local_str, "'; use 'YYYY-MM-DD HH:MM'")
  list(time = t, rfc3339 = format(t, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
}

dur_seconds <- function(x) {
  # Routes API durations look like "754s"
  if (is.null(x) || length(x) == 0 || is.na(x)) return(NA_real_)
  as.numeric(sub("s$", "", x))
}


# ----------------------------- Google Routes API -----------------------------
waypoint <- function(lon, lat) {
  list(waypoint = list(location = list(latLng = list(latitude = lat, longitude = lon))))
}

# Split an n_orig x n_dest matrix into blocks of at most `limit` elements.
make_batches <- function(n_orig, n_dest, limit) {
  d_size <- min(n_dest, limit)
  o_size <- max(1, limit %/% d_size)
  out <- list()
  for (o0 in seq(1, n_orig, by = o_size)) {
    for (d0 in seq(1, n_dest, by = d_size)) {
      out[[length(out) + 1]] <- list(
        o = o0:min(o0 + o_size - 1, n_orig),
        d = d0:min(d0 + d_size - 1, n_dest)
      )
    }
  }
  out
}

post_matrix <- function(body, api_key) {
  req <- httr2::request(ROUTES_URL) |>
    httr2::req_headers(
      "Content-Type"     = "application/json",
      "X-Goog-Api-Key"   = api_key,
      "X-Goog-FieldMask" = FIELD_MASK
    ) |>
    httr2::req_body_json(body, auto_unbox = TRUE, digits = NA) |>
    httr2::req_retry(max_tries = 5,
                     is_transient = function(resp) httr2::resp_status(resp) %in% c(429, 500, 502, 503, 504)) |>
    httr2::req_timeout(120) |>
    httr2::req_error(body = function(resp) httr2::resp_body_string(resp))
  resp <- httr2::req_perform(req)
  list(
    parsed = httr2::resp_body_json(resp, simplifyVector = FALSE),
    text   = httr2::resp_body_string(resp)
  )
}

query_scenario <- function(v, departure_rfc3339, cfg, api_key, raw_dir, label) {
  limit   <- if (cfg$routing == "TRAFFIC_AWARE_OPTIMAL") LIMIT_OPTIMAL else LIMIT_DEFAULT
  batches <- make_batches(nrow(v), nrow(v), limit)
  rows    <- list()
  for (b in seq_along(batches)) {
    o <- batches[[b]]$o
    d <- batches[[b]]$d
    body <- list(
      origins           = lapply(o, function(i) waypoint(v$lon[i], v$lat[i])),
      destinations      = lapply(d, function(j) waypoint(v$lon[j], v$lat[j])),
      travelMode        = "DRIVE",
      routingPreference = cfg$routing,
      departureTime     = departure_rfc3339
    )
    if (cfg$routing == "TRAFFIC_AWARE_OPTIMAL") body$trafficModel <- cfg$traffic_model

    res <- post_matrix(body, api_key)
    writeLines(res$text, file.path(raw_dir, sprintf("%s_batch%03d.json", label, b)))

    for (el in res$parsed) {
      oi <- if (is.null(el$originIndex)) 0 else el$originIndex          # 0-based in the API
      di <- if (is.null(el$destinationIndex)) 0 else el$destinationIndex
      rows[[length(rows) + 1]] <- data.frame(
        i         = o[oi + 1],
        j         = d[di + 1],
        condition = if (is.null(el$condition)) NA_character_ else el$condition,
        distance_m = if (is.null(el$distanceMeters)) NA_real_ else el$distanceMeters,
        duration_s = dur_seconds(el$duration),
        static_s   = dur_seconds(el$staticDuration)
      )
    }
    Sys.sleep(cfg$pause_s)
  }
  do.call(rbind, rows)
}


# ----------------------------- Synthetic times (NOT Google output) -----------
km_between <- function(lon1, lat1, lon2, lat2) {
  kx <- cos(((lat1 + lat2) / 2) * pi / 180) * 111.32
  sqrt(((lon1 - lon2) * kx)^2 + ((lat1 - lat2) * 110.57)^2)
}

simulate_scenario <- function(v, peak) {
  cx <- mean(v$lon); cy <- mean(v$lat)
  pairs <- expand.grid(i = seq_len(nrow(v)), j = seq_len(nrow(v)))
  pairs <- pairs[pairs$i != pairs$j, ]
  road_km  <- km_between(v$lon[pairs$i], v$lat[pairs$i], v$lon[pairs$j], v$lat[pairs$j]) * 1.35
  moving_s <- road_km / 40 * 3600
  mid_d    <- km_between((v$lon[pairs$i] + v$lon[pairs$j]) / 2,
                         (v$lat[pairs$i] + v$lat[pairs$j]) / 2, cx, cy)
  f <- if (peak) 1.2 + 0.9 * exp(-mid_d / 1.6) else 1
  data.frame(
    i = pairs$i, j = pairs$j,
    condition  = "ROUTE_EXISTS",
    distance_m = round(road_km * 1000),
    duration_s = round(90 + moving_s * f),
    static_s   = round(90 + moving_s * 1.1)
  )
}


# ----------------------------- Indices ---------------------------------------
compute_indices <- function(v, peak, free) {
  peak <- peak[peak$i != peak$j, ]
  free <- free[free$i != free$j, ]
  m <- merge(peak, free, by = c("i", "j"), suffixes = c("_peak", "_free"), all = TRUE)
  m$valid <- !is.na(m$condition_peak) & m$condition_peak == "ROUTE_EXISTS" &
             !is.na(m$condition_free) & m$condition_free == "ROUTE_EXISTS" &
             !is.na(m$duration_s_peak) & !is.na(m$duration_s_free) & m$duration_s_free > 0

  pairs <- data.frame(
    origin       = v$id[m$i],
    destination  = v$id[m$j],
    valid        = m$valid,
    distance_km  = round(m$distance_m_free / 1000, 3),
    t_peak_min   = round(m$duration_s_peak / 60, 2),
    t_free_min   = round(m$duration_s_free / 60, 2),
    t_static_min = round(m$static_s_free / 60, 2)
  )
  pairs$delay_min <- round(pairs$t_peak_min - pairs$t_free_min, 2)
  pairs$tti       <- round(pairs$t_peak_min / pairs$t_free_min, 4)
  pairs$ci        <- round(pairs$tti - 1, 4)
  pairs$log_index <- round(sqrt(2) * log(pairs$t_peak_min / pairs$t_free_min), 4)
  idx_cols <- c("distance_km", "t_peak_min", "t_free_min", "t_static_min",
                "delay_min", "tti", "ci", "log_index")
  pairs[!pairs$valid, idx_cols] <- NA
  pairs <- pairs[order(pairs$origin, pairs$destination), ]
  rownames(pairs) <- NULL

  cells <- do.call(rbind, lapply(seq_len(nrow(v)), function(k) {
    r <- pairs[pairs$origin == v$id[k] & pairs$valid, ]
    if (nrow(r) == 0) {
      return(data.frame(id = v$id[k], lon = v$lon[k], lat = v$lat[k], n_valid = 0,
                        mean_tti = NA, tti_from_totals = NA, mean_delay_min = NA,
                        mean_t_free_min = NA, mean_t_peak_min = NA))
    }
    data.frame(
      id = v$id[k], lon = v$lon[k], lat = v$lat[k], n_valid = nrow(r),
      mean_tti        = round(mean(r$tti), 4),
      tti_from_totals = round(sum(r$t_peak_min) / sum(r$t_free_min), 4),
      mean_delay_min  = round(mean(r$delay_min), 2),
      mean_t_free_min = round(mean(r$t_free_min), 2),
      mean_t_peak_min = round(mean(r$t_peak_min), 2)
    )
  }))
  list(pairs = pairs, cells = cells)
}

pair_matrix <- function(v, pairs, column) {
  mat <- matrix(NA_real_, nrow(v), nrow(v), dimnames = list(v$id, v$id))
  for (k in seq_len(nrow(pairs))) {
    mat[as.character(pairs$origin[k]), as.character(pairs$destination[k])] <- pairs[[column]][k]
  }
  mat
}


# ----------------------------- Plot ------------------------------------------
plot_cells <- function(cells, bbox, path) {
  if (!requireNamespace("ggplot2", quietly = TRUE)) {
    message("ggplot2 not installed; skipping the map")
    return(invisible(NULL))
  }
  box <- data.frame(lon = bbox[c("west", "east", "east", "west", "west")],
                    lat = bbox[c("south", "south", "north", "north", "south")])
  p <- ggplot2::ggplot(cells, ggplot2::aes(lon, lat)) +
    ggplot2::geom_path(data = box, linetype = "dashed", colour = "grey50", linewidth = 0.4) +
    ggplot2::geom_point(ggplot2::aes(fill = mean_tti), shape = 21, size = 10,
                        colour = "black", stroke = 0.3) +
    ggplot2::geom_text(ggplot2::aes(label = id,
                                    colour = mean_tti > stats::median(mean_tti, na.rm = TRUE)),
                       size = 3.2, show.legend = FALSE) +
    ggplot2::scale_colour_manual(values = c(`FALSE` = "black", `TRUE` = "white"), na.value = "black") +
    ggplot2::scale_fill_distiller(palette = "Blues", direction = 1,
                                  name = "Mean TTI\n(peak / free flow)") +
    ggplot2::coord_fixed(ratio = 1 / cos(mean(bbox[c("south", "north")]) * pi / 180)) +
    ggplot2::labs(x = "Longitude", y = "Latitude",
                  title = "Mean travel time index by origin vertex") +
    ggplot2::theme_minimal(base_size = 11)
  ggplot2::ggsave(path, p, width = 6, height = 5, dpi = 200, bg = "white")
}


# ----------------------------- Main ------------------------------------------
run_od_congestion <- function(cfg) {
  b <- cfg$bbox
  if (!(b[["west"]] < b[["east"]] && b[["south"]] < b[["north"]]))
    stop("bbox must satisfy west < east and south < north")

  v <- make_vertices(cfg)
  n <- nrow(v)
  if (n < 2) stop("need at least two vertices")

  limit      <- if (cfg$routing == "TRAFFIC_AWARE_OPTIMAL") LIMIT_OPTIMAL else LIMIT_DEFAULT
  n_requests <- 2 * length(make_batches(n, n, limit))
  peak <- to_utc(cfg$peak_local, cfg$tz)
  free <- to_utc(cfg$free_local, cfg$tz)

  if (!cfg$simulate && !cfg$dry_run) {
    now <- Sys.time()
    if (peak$time <= now || free$time <= now)
      stop("The Routes API needs future departure times for traffic-aware driving: got peak ",
           peak$rfc3339, " and free ", free$rfc3339)
  }

  cat(sprintf("Vertices: %d | pairs per scenario: %d | elements requested (2 scenarios, incl. diagonal): %d | requests: %d\n",
              n, n * (n - 1), 2 * n * n, n_requests))
  cat(sprintf("Peak: %s %s (%s)   Free flow: %s %s (%s)\n",
              cfg$peak_local, cfg$tz, peak$rfc3339, cfg$free_local, cfg$tz, free$rfc3339))
  cat(paste0("Routing: ", cfg$routing,
             if (cfg$routing == "TRAFFIC_AWARE_OPTIMAL") paste0(", traffic model ", cfg$traffic_model) else ""),
      "\n")

  out <- cfg$out_dir
  raw <- file.path(out, "raw")
  dir.create(raw, recursive = TRUE, showWarnings = FALSE)
  utils::write.csv(v, file.path(out, "vertices.csv"), row.names = FALSE)

  if (cfg$dry_run) {
    cat("Dry run: wrote", file.path(out, "vertices.csv"), "- no requests sent.\n")
    return(invisible(list(vertices = v)))
  }

  queried_at <- NA
  if (cfg$simulate) {
    cat("SIMULATE: synthetic travel times, not Google output.\n")
    res_peak <- simulate_scenario(v, peak = TRUE)
    res_free <- simulate_scenario(v, peak = FALSE)
  } else {
    for (p in c("httr2", "jsonlite"))
      if (!requireNamespace(p, quietly = TRUE)) stop("Install the '", p, "' package first")
    api_key <- Sys.getenv("GOOGLE_MAPS_API_KEY")
    if (!nzchar(api_key)) stop("Set GOOGLE_MAPS_API_KEY (or use simulate = TRUE)")
    if (cfg$ask_confirm && interactive()) {
      ans <- readline("Send these billed requests? [y/N] ")
      if (tolower(trimws(ans)) != "y") { cat("Cancelled.\n"); return(invisible(NULL)) }
    } else if (cfg$ask_confirm && !interactive()) {
      stop("Non-interactive session: set ask_confirm = FALSE to send billed requests")
    }
    queried_at <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
    cat("Querying peak scenario ...\n")
    res_peak <- query_scenario(v, peak$rfc3339, cfg, api_key, raw, "peak")
    cat("Querying free-flow scenario ...\n")
    res_free <- query_scenario(v, free$rfc3339, cfg, api_key, raw, "free")
  }

  r <- compute_indices(v, res_peak, res_free)
  utils::write.csv(r$pairs, file.path(out, "pairs.csv"), row.names = FALSE, na = "")
  utils::write.csv(r$cells, file.path(out, "cells.csv"), row.names = FALSE, na = "")
  for (col in c("tti", "delay_min", "t_peak_min", "t_free_min")) {
    utils::write.csv(pair_matrix(v, r$pairs, col),
                     file.path(out, paste0("matrix_", col, ".csv")), na = "")
  }

  meta <- list(
    api = if (cfg$simulate) "simulated" else "Google Routes API v2 computeRouteMatrix",
    queried_at_utc = queried_at,
    bbox_west_south_east_north = unname(as.list(cfg$bbox)),
    n_vertices = n,
    peak_local = cfg$peak_local, free_local = cfg$free_local, timezone = cfg$tz,
    peak_utc = peak$rfc3339, free_utc = free$rfc3339,
    routing_preference = cfg$routing,
    traffic_model = if (cfg$routing == "TRAFFIC_AWARE_OPTIMAL") cfg$traffic_model else NA,
    travel_mode = "DRIVE",
    valid_pairs = sum(r$pairs$valid), invalid_pairs = sum(!r$pairs$valid)
  )
  if (requireNamespace("jsonlite", quietly = TRUE)) {
    writeLines(jsonlite::toJSON(meta, auto_unbox = TRUE, pretty = TRUE, na = "null"),
               file.path(out, "run_metadata.json"))
  } else {
    dput(meta, file.path(out, "run_metadata.txt"))
  }
  if (cfg$plot) plot_cells(r$cells, cfg$bbox, file.path(out, "map_mean_tti.png"))

  cat(sprintf("\nValid pairs: %d / %d\n", sum(r$pairs$valid), n * (n - 1)))
  print(r$cells[, c("id", "n_valid", "mean_tti", "tti_from_totals", "mean_delay_min")],
        row.names = FALSE)
  cat("\nOutputs written to", normalizePath(out), "\n")
  invisible(c(r, list(vertices = v, metadata = meta)))
}

# Run when sourced or called with Rscript
result <- run_od_congestion(config)
