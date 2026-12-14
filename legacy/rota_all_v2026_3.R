
# complete_trainee_rota  -  version 3 (refactor)
# Original © Lachlan Fotheringham; refactor of rota_all_v2026_2.R
#
# What this script does
#   1. reads fixed_availability, variable_availability and other_variables from the google sheet
#   2. builds the rota as a set of "units" (a run of nights, a weekend day shift, one twilight)
#   3. makes a first draft greedily, then improves it by simulated annealing
#      (reassign / swap / re-split blocks) against a fairness cost
#   4. checks the hard rules independently, prints a summary, writes back to the sheet
#
# Fairness cost, in priority order (weights are in the sheet, see other_variables):
#   (1) total hours per WTE   (2) number of weekends per WTE (days + nights combined)
#   (3) each shift type per WTE: nights, weekend days, twilights
#
# New in this version (set per person in fixed_availability):
#   max_nights_in_row        blank = no limit; 2 gives Mon+Tue / Wed+Thu split weekday nights
#                            and Fri+Sat / Sun or Fri / Sat+Sun split weekend nights
#   max_weekend_nights_in_row optional; blank = weekend nights also use max_nights_in_row
#   max_weekend_days_in_row  blank = no limit; 1 means only Saturday OR Sunday, never both
#   weekday_nights_allowed   weekdays they can do nights on, e.g. Mon,Tue (blank = any); the Mon+Tue half of a
#                            split block goes to them and someone else takes Wed+Thu
#   weekend_nights_allowed   same for Fri-Sun nights, e.g. Fri,Sat,Sun or Sat,Sun (blank = any)
# Allowed ways of splitting a block are set in other_variables (split_labs / split_options).
#
# Split blocks: a weekend (or weekday run) of nights or weekend days split between two people costs
# weight_splits (default 150) per split, unless someone on the split needs it because of their own limits
# (max in a row / allowed nights). It is a soft cost, not a ban: the search still splits when that is the
# only sensible way to fix an imbalance or to fill a shift. 0 = splits are free; a few hundred = rare.
#
# Friday twilights: a Friday twilight may sit directly before that person's weekend day shifts
# (it is exempt from the zero days those weekend shifts create), but it is still blocked by
# nights, leave and every other rule. The search also gets a small bonus for giving the Friday
# twilight to the person working that weekend (weight_friday_twilight in the sheet).
#
# Not carried over from v2: day-on-call (DOC) allocation, nested rotas
# (nested must be 0).

library(googlesheets4)

# ------------------------------------------------------------------ settings
SS_ID          <- "1h31AeNDP_L2p1t-sw0i3RekV3RmzaBr8YV73ZtWLufw"
WRITE_TO_SHEET <- TRUE                 # FALSE = just print results, don't touch the sheet
ROTA_SHEET     <- "rota_output"        # only columns A:G are rewritten
SUMMARY_SHEET  <- "fairness_summary"   # new sheet, created if missing
RUN            <- TRUE                 # set FALSE to source() the functions without running

CODE      <- c(weekends = 1L, nights = 2L, twilights = 3L)   # also the allocation priority
DAY_NAMES <- c("Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday")

# ------------------------------------------------------------------ small helpers
as_flag <- function(x) isTRUE(as.logical(x))

cell <- function(col, i) {
  v <- col[[i]]
  if (is.list(v)) v <- unlist(v)
  v
}

col_num <- function(col) {
  # numeric vector from a column that read_sheet may have returned as a list (blank cells = NULL)
  if (is.list(col)) vapply(col, function(v) if (length(v) == 0) NA_real_ else suppressWarnings(as.numeric(v[[1]])), numeric(1))
  else suppressWarnings(as.numeric(col))
}

parse_nums <- function(x) {
  # "1,2" -> c(1,2); "NA", "" or blank -> integer(0)
  if (is.null(x) || length(x) == 0 || is.na(x[1])) return(integer(0))
  x <- trimws(as.character(x[1]))
  if (x %in% c("", "NA")) return(integer(0))
  v <- suppressWarnings(as.numeric(trimws(strsplit(x, "[,;]")[[1]])))
  as.integer(round(v[!is.na(v)]))
}

parse_days <- function(x) {
  # "Mon,Tue" / "Monday; Tuesday" -> c(1,2); blank -> integer(0) (meaning no restriction)
  if (is.null(x) || length(x) == 0 || is.na(x[1])) return(integer(0))
  t <- trimws(as.character(x[1]))
  if (t == "") return(integer(0))
  parts <- tolower(substr(trimws(strsplit(t, "[,;/+ ]+")[[1]]), 1, 3))
  parts <- parts[parts != ""]
  idx <- match(parts, c("mon", "tue", "wed", "thu", "fri", "sat", "sun"))
  if (anyNA(idx)) stop("fixed_availability: could not read weekday list '", t, "' (use e.g. Mon,Tue)")
  sort(unique(idx))
}

lab_list <- function(df, lab_col, val_col) {
  if (!all(c(lab_col, val_col) %in% names(df))) return(list())
  labs <- df[[lab_col]]
  keep <- which(!is.na(labs))
  setNames(lapply(keep, function(i) cell(df[[val_col]], i)), labs[keep])
}

parse_splits <- function(x, default) {
  # "2+1; 1+2" -> list(c(2,1), c(1,2))
  if (is.null(x) || is.na(x)) return(default)
  parts <- trimws(strsplit(as.character(x), ";")[[1]])
  parts <- parts[parts != ""]
  lapply(parts, function(p) as.integer(strsplit(p, "\\+")[[1]]))
}

# ------------------------------------------------------------------ 1. read the sheet
read_inputs <- function(ss = SS_ID) {
  staff <- as.data.frame(read_sheet(ss, "fixed_availability"))
  staff <- staff[!is.na(staff$staff_name), ]
  leave_raw <- as.data.frame(read_sheet(ss, "variable_availability"), check.names = FALSE)
  other <- as.data.frame(read_sheet(ss, "other_variables"), check.names = FALSE)
  list(staff = staff, leave_raw = leave_raw, other = other)
}

build_config <- function(inp) {
  other <- inp$other
  dr <- other$date_range[!is.na(other$date_range)]
  start <- as.Date(dr[[1]]); end <- as.Date(dr[[2]])
  fy2   <- if (length(dr) >= 3) as.Date(dr[[3]]) else start

  nested <- as.numeric(cell(other$nested, 1))
  if (!is.na(nested) && nested != 0) stop("nested rotas are not supported in v3 (set nested = 0)")

  tol <- lab_list(other, "tolerance_labs", "tolerance")
  tol <- tol[!vapply(tol, function(v) is.null(v) || is.na(v), logical(1))]
  tol <- lapply(tol, as.numeric)
  for (nm in c("nights_start", "nights", "weekends", "twilights")) if (is.null(tol[[nm]])) tol[[nm]] <- c(7, 14, 14, 5)[match(nm, c("nights_start", "nights", "weekends", "twilights"))]

  ttm <- lab_list(other, "take_the_mean_labs", "take_the_mean")
  ttm <- lapply(ttm, as_flag)

  hours <- lapply(lab_list(other, "shift_hours_labs", "shift_hours"), as.numeric)

  ci_raw <- lab_list(other, "shift_CIs_labs", "shift_CIs")
  CI <- lapply(ci_raw, function(v) if (is.na(v)) character(0) else trimws(strsplit(v, ",")[[1]]))

  zl <- other$zero_pattern_labs; zl <- zl[!is.na(zl)]
  zero <- lapply(seq_along(zl), function(i) list(pre = parse_nums(cell(other$zero_pattern_pre, i)),
                                                  post = parse_nums(cell(other$zero_pattern_post, i))))
  names(zero) <- zl

  sp <- lab_list(other, "split_labs", "split_options")
  splits <- list(
    wd_nights = parse_splits(sp$weekday_nights, list(c(2, 2))),
    wk_nights = parse_splits(sp$weekend_nights, list(c(2, 1), c(1, 2))),
    wk_days   = parse_splits(sp$weekend_days,   list(c(1, 1)))
  )

  set <- lab_list(other, "setting_labs", "setting_values")
  num <- function(name, default) { v <- suppressWarnings(as.numeric(set[[name]])); if (length(v) == 0 || is.na(v)) default else v }

  list(
    start = start, end = end, fy2_start = fy2,
    tol = tol, ttm = ttm, hours = hours, CI = CI, zero = zero, splits = splits,
    exp_order = c("spr_other", "ST6", "ST5", "ST4", "spr_other_new", "SHO_other", "CT3", "CT2",
                  "GPST2", "CT1", "SHO_other_new", "GPST1", "FY2"),
    fri_before_weekend = !("friday_twilight_before_weekend" %in% names(set)) || as_flag(set$friday_twilight_before_weekend),
    weights = c(num("weight_hours", 1), num("weight_weekends", 100), num("weight_shift_types", 20),
                num("weight_friday_twilight", 20), num("weight_splits", 150)),
    iters = num("search_iterations", 40000),
    restarts = num("search_restarts", 3),
    seed = num("random_seed", 1)
  )
}

# ------------------------------------------------------------------ 2. model (static structure)
make_grade_grid <- function(dates, fy2_start, start_month) {
  N <- length(dates)
  fy2_last <- as.integer(fy2_start - dates[1])      # number of days before the FY2 changeover
  mk <- function(first_other_new, fy2n) {
    fy <- c(rep(FALSE, fy2n), rep(TRUE, max(0, fy2_last - fy2n)),
            rep(FALSE, fy2n), rep(TRUE, max(0, N - fy2_last - fy2n)))
    if (start_month == 2) fy <- c(rep(TRUE, fy2_last), rep(FALSE, fy2n), rep(TRUE, max(0, N - fy2_last - fy2n)))
    fy <- c(fy, rep(TRUE, N))[seq_len(N)]
    list(FY2 = fy,
         other_new = c(rep(FALSE, first_other_new), rep(TRUE, N))[seq_len(N)],
         old_hand = rep(TRUE, N))
  }
  list(nights = mk(14, 28), weekends = mk(0, 19), twilights = mk(0, 5))
}

zero_days_for <- function(cfg, N, kind, days, block_days) {
  z <- integer(0)
  if (kind == "wk_nights") {
    zp <- cfg$zero$nights_weekend
    z <- c(days[1] - zp$pre,
           days[length(days)] + if (days[length(days)] == block_days[length(block_days)]) zp$post else zp$post[1])
  } else if (kind == "wd_nights") {
    zp <- cfg$zero$nights_weekday
    z <- c(days[1] - zp$pre, days[length(days)] + zp$post)
  } else if (kind == "wk_days") {
    zp <- cfg$zero$weekends
    z <- c(days[1] - zp$pre, days[length(days)] + zp$post)
  }
  z[z >= 1 & z <= N]
}

build_model <- function(inp, cfg) {
  staff <- inp$staff
  dates <- seq(cfg$start, cfg$end, by = "day")
  N <- length(dates); S <- nrow(staff)
  dow <- ((as.POSIXlt(dates)$wday + 6L) %% 7L) + 1L          # Monday = 1 ... Sunday = 7
  fri <- dow == 5L

  # leave: matched on date and on staff name, so a mismatch no longer crashes anything
  leave <- matrix(FALSE, S, N)
  lr <- inp$leave_raw
  ld <- as.Date(lr$date)
  idx <- match(dates, ld)
  if (anyNA(idx)) warning(sum(is.na(idx)), " rota dates not found in variable_availability - treated as no leave")
  for (p in seq_len(S)) {
    nm <- staff$staff_name[p]
    if (nm %in% names(lr)) {
      v <- col_num(lr[[nm]])
      leave[p, !is.na(idx)] <- !is.na(v[idx[!is.na(idx)]]) & v[idx[!is.na(idx)]] == 1
    } else warning("no leave column for ", nm, " - treated as no leave")
  }

  flag <- function(col) vapply(seq_len(S), function(i) as_flag(cell(staff[[col]], i)), logical(1))
  fl <- list(nights = flag("nights"), weekends = flag("weekends"), twilights = flag("twilights"))
  wte <- col_num(staff$WTE)

  limit <- function(col) {
    if (!col %in% names(staff)) return(rep(NA_real_, S))
    col_num(staff[[col]])
  }
  day_col <- function(col) lapply(seq_len(S), function(i) if (col %in% names(staff)) parse_days(cell(staff[[col]], i)) else integer(0))
  wd_allowed <- day_col("weekday_nights_allowed")   # integer(0) = any weekday
  wk_allowed <- day_col("weekend_nights_allowed")
  max_nights <- limit("max_nights_in_row")
  max_wk_nights <- limit("max_weekend_nights_in_row")   # blank = weekend nights use max_nights_in_row
  max_wdays  <- limit("max_weekend_days_in_row")

  grid <- make_grade_grid(dates, cfg$fy2_start, as.integer(format(dates[1], "%m")))
  gstart <- ifelse(staff$grade == "FY2", "FY2", ifelse(vapply(seq_len(S), function(i) as_flag(cell(staff$new_starter, i)), logical(1)), "other_new", "old_hand"))
  rank <- match(staff$grade, cfg$exp_order)

  # ---- blocks -> units
  groups <- list(); i <- 1L
  while (i <= N) {
    j <- i
    if (dow[i] <= 4L) { while (j < N && dow[j + 1L] <= 4L) j <- j + 1L; kind <- "wd_nights" }
    else              { while (j < N && dow[j + 1L] >= 5L) j <- j + 1L; kind <- "wk_nights" }
    groups[[length(groups) + 1L]] <- list(kind = kind, days = i:j, k = length(groups) + 1L)
    i <- j + 1L
  }
  day_groups <- list(); i <- 1L
  while (i <= N) {
    if (dow[i] >= 6L) { j <- i; while (j < N && dow[j + 1L] >= 6L) j <- j + 1L
                        day_groups[[length(day_groups) + 1L]] <- list(kind = "wk_days", days = i:j, k = 0L); i <- j + 1L
    } else i <- i + 1L
  }
  specs <- c(day_groups, groups)
  ord <- order(vapply(specs, function(x) if (x$kind == "wk_days") 1L else if (x$kind == "wk_nights") 2L else 3L, integer(1)),
               vapply(specs, function(x) x$days[1], integer(1)))
  specs <- specs[ord]

  units <- list(); blocks <- list()
  wk_key <- function(d) d - ((dow[d] - 5L) %% 7L)           # index of the Friday of that weekend
  for (sp in specs) {
    code <- if (sp$kind == "wk_days") 1L else 2L
    tmpl <- c(list(length(sp$days)), Filter(function(t) sum(t) == length(sp$days), cfg$splits[[sp$kind]]))
    b <- list(kind = sp$kind, days = sp$days, units = list())
    for (o in seq_along(tmpl)) {
      pos <- 0L; us <- integer(0)
      for (ln in tmpl[[o]]) {
        sd <- sp$days[(pos + 1L):(pos + ln)]; pos <- pos + ln
        units[[length(units) + 1L]] <- list(code = code, days = sd, kind = sp$kind, k = sp$k,
                                            block = length(blocks) + 1L, opt = o,
                                            zero = zero_days_for(cfg, N, sp$kind, sd, sp$days),
                                            wkey = if (sp$kind != "wd_nights") wk_key(sd[1]) else NA_integer_)
        us <- c(us, length(units))
      }
      b$units[[o]] <- us
    }
    blocks[[length(blocks) + 1L]] <- b
  }
  for (d in which(dow <= 5L)) {
    units[[length(units) + 1L]] <- list(code = 3L, days = d, kind = "twi", k = 0L, block = length(blocks) + 1L,
                                        opt = 1L, zero = integer(0), wkey = NA_integer_)
    blocks[[length(blocks) + 1L]] <- list(kind = "twi", days = d, units = list(length(units)))
  }
  keys <- sort(unique(stats::na.omit(vapply(units, function(u) u$wkey, integer(1)))))
  for (ui in seq_along(units)) units[[ui]]$wid <- if (is.na(units[[ui]]$wkey)) 0L else match(units[[ui]]$wkey, keys)

  # ---- static eligibility of each person for each unit (everything that doesn't depend on the rota so far)
  tl_cols <- paste0(DAY_NAMES[1:5], "_tl")
  for (ui in seq_along(units)) {
    u <- units[[ui]]; nm <- names(CODE)[u$code]
    ok <- fl[[nm]]
    for (p in which(ok)) {
      if (!all(grid[[nm]][[gstart[p]]][u$days])) { ok[p] <- FALSE; next }
      if (any(leave[p, c(u$days, u$zero)])) { ok[p] <- FALSE; next }
      if (u$code == 3L && tl_cols[dow[u$days[1]]] %in% names(staff) && !as_flag(cell(staff[[tl_cols[dow[u$days[1]]]]], p))) { ok[p] <- FALSE; next }
      if (u$code == 2L && u$days[1] < cfg$tol$nights_start && !as_flag(cell(staff$nights_start, p))) { ok[p] <- FALSE; next }
      if (u$code == 2L) {                          # only certain nights of the week
        al <- if (u$kind == "wd_nights") wd_allowed[[p]] else wk_allowed[[p]]
        if (length(al) && !all(dow[u$days] %in% al)) { ok[p] <- FALSE; next }
      }
      lim <- if (u$code == 2L) { if (u$kind == "wk_nights" && !is.na(max_wk_nights[p])) max_wk_nights[p] else max_nights[p] }
             else if (u$code == 1L) max_wdays[p] else NA
      if (!is.na(lim) && length(u$days) > lim) ok[p] <- FALSE
    }
    units[[ui]]$ok <- ok
  }
  # the first two night blocks clash with induction: only the two most senior eligible people may take them
  for (kk in 1:2) {
    us <- which(vapply(units, function(u) u$code == 2L && u$k == kk, logical(1)))
    if (!length(us)) next
    cand <- which(Reduce(`|`, lapply(us, function(ui) units[[ui]]$ok)))
    if (length(cand) >= 2) {
      cut <- sort(rank[cand])[2]
      for (ui in us) units[[ui]]$ok <- units[[ui]]$ok & rank <= cut
    }
  }
  elig <- lapply(units, function(u) which(u$ok))

  # who "requires" a split of a block: their own limits (max in a row / allowed nights) stop them working the whole block.
  # a split is only penalised when none of the people on it needs it.
  needs <- lapply(blocks, function(b) {
    if (b$kind == "twi") return(NULL)
    len <- length(b$days)
    vapply(seq_len(S), function(p) {
      if (b$kind == "wk_days") lim <- max_wdays[p]
      else {
        al <- if (b$kind == "wd_nights") wd_allowed[[p]] else wk_allowed[[p]]
        if (length(al) && !all(dow[b$days] %in% al)) return(TRUE)
        lim <- if (b$kind == "wk_nights" && !is.na(max_wk_nights[p])) max_wk_nights[p] else max_nights[p]
      }
      !is.na(lim) && len > lim
    }, logical(1))
  })

  list(cfg = cfg, staff = staff, dates = dates, N = N, S = S, dow = dow, fri = fri, wte = wte,
       fri_pairs = which(dow == 5L & seq_len(N) < N),
       leave = leave, fl = fl, ex_wk = !(fl$weekends | fl$nights), units = units, blocks = blocks,
       elig = elig, needs = needs, n_wk = length(keys), max_nights = max_nights, max_wdays = max_wdays,
       max_wk_nights = max_wk_nights, wd_allowed = wd_allowed, wk_allowed = wk_allowed)
}

# ------------------------------------------------------------------ 3. state, rules, cost
new_state <- function(m) {
  s <- new.env()
  s$work <- matrix(0L, m$S, m$N); s$zero <- matrix(0L, m$S, m$N)
  s$zwk <- matrix(0L, m$S, m$N)          # zero days that came from weekend day shifts
  s$nn <- numeric(m$S); s$wd <- numeric(m$S); s$tw <- numeric(m$S)
  s$wk <- matrix(0L, m$S, max(1L, m$n_wk))
  s$assign <- integer(length(m$units))
  s$opt <- rep(1L, length(m$blocks))
  s$act <- vapply(m$units, function(u) u$opt == 1L, logical(1))
  s
}

place <- function(m, s, ui, p, sign = 1L) {
  u <- m$units[[ui]]
  if (sign == 1L) {
    s$work[p, u$days] <- u$code
    if (length(u$zero)) s$zero[p, u$zero] <- s$zero[p, u$zero] + 1L
  } else {
    s$work[p, u$days] <- 0L
    if (length(u$zero)) s$zero[p, u$zero] <- s$zero[p, u$zero] - 1L
  }
  if (u$kind == "wk_days" && length(u$zero)) s$zwk[p, u$zero] <- s$zwk[p, u$zero] + sign
  n <- length(u$days)
  if (u$code == 2L) s$nn[p] <- s$nn[p] + sign * n
  else if (u$code == 1L) s$wd[p] <- s$wd[p] + sign * n
  else s$tw[p] <- s$tw[p] + sign
  if (u$wid > 0L) s$wk[p, u$wid] <- s$wk[p, u$wid] + sign
  s$assign[ui] <- if (sign == 1L) p else 0L
  invisible(NULL)
}

# TRUE if person p cannot take unit ui given what is already on the rota
conflict <- function(m, s, ui, p) {
  u <- m$units[[ui]]; d <- u$days; z <- u$zero; a <- u$code; N <- m$N; cfg <- m$cfg
  if (any(s$work[p, d] != 0L) || any(s$zero[p, d] > 0L)) return(TRUE)
  if (length(z) && any(s$work[p, z] != 0L)) return(TRUE)
  nm <- names(CODE)[a]
  tola <- if (is.null(cfg$tol[[nm]])) 0 else cfg$tol[[nm]]
  CIa <- cfg$CI[[nm]]
  W <- max(1L, d[1] - tola):min(N, d[length(d)] + tola)
  zrow <- s$zero[p, ]
  if (a == 3L && cfg$fri_before_weekend && m$fri[d[1]] && d[1] < N) {
    # a Friday twilight may precede that person's own weekend: ignore the zero days of the coming weekend's day shifts
    zp <- cfg$zero$weekends
    ex <- c(d[1] + 1L - zp$pre, d[1] + 2L + zp$post)
    ex <- ex[ex >= 1L & ex <= N]
    zrow[ex] <- zrow[ex] - s$zwk[p, ex]
  }
  if ("zero" %in% CIa && any(zrow[W] > 0L)) return(TRUE)
  for (b in setdiff(CIa, "zero")) {
    if (b %in% names(CODE) && CODE[[b]] < a && any(s$work[p, W] == CODE[[b]])) return(TRUE)
  }
  # shifts already placed that are later in the allocation order must also not be too close to this one
  for (bcode in a:3L) {
    bn <- names(CODE)[bcode]
    tolb <- if (is.null(cfg$tol[[bn]])) 0 else cfg$tol[[bn]]
    CIb <- cfg$CI[[bn]]
    chk <- c(if ("zero" %in% CIb) z, if (nm %in% CIb) d)
    for (dd in chk) {
      r <- max(1L, dd - tolb):min(N, dd + tolb)
      seg <- s$work[p, r] == bcode
      if (bcode == 3L && a == 1L && cfg$fri_before_weekend && d[1] > 1L && m$fri[d[1] - 1L]) seg <- seg & (r != d[1] - 1L)
      if (any(seg)) return(TRUE)
    }
  }
  FALSE
}

credit <- function(m, x, flag, ttm) {
  # "take the mean": people exempt from a shift type are credited with an average share of it
  ex <- !flag
  if (!any(ex) || all(ex) || !isTRUE(ttm)) return(numeric(m$S))
  ifelse(ex, m$wte * sum(x[!ex]) / sum(m$wte[!ex]), 0)
}
ss_dev <- function(m, eff) {
  r <- eff / m$wte; mu <- sum(eff) / sum(m$wte)
  sum(m$wte * (r - mu)^2)
}

cost <- function(m, s, parts = FALSE) {
  h <- m$cfg$hours; ttm <- m$cfg$ttm; fl <- m$fl
  hn <- s$nn * h$nights; hw <- s$wd * h$weekends; ht <- s$tw * h$twilights
  eff_h <- hn + hw + ht + credit(m, hn, fl$nights, ttm$nights) + credit(m, hw, fl$weekends, ttm$weekends) +
    credit(m, ht, fl$twilights, ttm$twilights)
  wk <- as.numeric(rowSums(s$wk > 0L))
  eff_w <- wk + credit(m, wk, !m$ex_wk, ttm$weekends)
  c1 <- ss_dev(m, eff_h); c2 <- ss_dev(m, eff_w)
  c3 <- ss_dev(m, s$nn + credit(m, s$nn, fl$nights, ttm$nights)) +
    ss_dev(m, s$tw + credit(m, s$tw, fl$twilights, ttm$twilights)) +
    ss_dev(m, s$wd + credit(m, s$wd, fl$weekends, ttm$weekends))
  unfilled <- sum(s$act & s$assign == 0L)
  fp <- m$fri_pairs
  fri_pairs_kept <- if (length(fp)) sum(s$work[, fp, drop = FALSE] == 3L & s$work[, fp + 1L, drop = FALSE] == 1L) else 0
  # split blocks (weekend nights, weekend days, weekday nights): penalised unless someone on the split needs it
  n_split <- 0; n_unreq <- 0
  for (bi in which(s$opt > 1L)) {
    b <- m$blocks[[bi]]; if (b$kind == "twi") next
    n_split <- n_split + 1
    pp <- s$assign[b$units[[s$opt[bi]]]]; pp <- pp[pp > 0L]
    if (!any(m$needs[[bi]][pp])) n_unreq <- n_unreq + 1
  }
  w <- m$cfg$weights
  tot <- w[1] * c1 + w[2] * c2 + w[3] * c3 + 1e6 * unfilled - w[4] * fri_pairs_kept + w[5] * n_unreq
  if (parts) c(total = tot, hours = c1, weekends = c2, shift_types = c3, unfilled = unfilled,
               friday_twilight_with_weekend = fri_pairs_kept, split_blocks = n_split, unrequired_splits = n_unreq) else tot
}

# ------------------------------------------------------------------ 4. build and improve
construct <- function(m, s) {
  act <- which(s$act)
  code <- vapply(m$units[act], function(u) u$code, integer(1))
  first <- vapply(m$units[act], function(u) u$days[1], integer(1))
  n_el <- lengths(m$elig[act])                       # most constrained shifts first
  for (ui in act[order(code, n_el, first)]) {
    cand <- Filter(function(p) !conflict(m, s, ui, p), m$elig[[ui]])
    if (!length(cand)) next
    cand <- cand[sample.int(length(cand))]
    best <- Inf; bp <- 0L
    for (p in cand) {
      place(m, s, ui, p, 1L); cc <- cost(m, s); place(m, s, ui, p, -1L)
      if (cc < best) { best <- cc; bp <- p }
    }
    if (bp > 0L) place(m, s, ui, bp, 1L)
  }
  invisible(NULL)
}

# Fill an unfilled unit by putting someone on it, bumping whatever blocks them (up to 2 units),
# and re-homing the bumped units elsewhere (recursing once). Rolls back if anything can't be re-homed.
try_insert <- function(m, s, ui, depth, busy = integer(0)) {
  u <- m$units[[ui]]
  lo <- u$days[1] - 20L; hi <- u$days[length(u$days)] + 20L
  cands <- m$elig[[ui]]
  cands <- cands[sample.int(length(cands))]
  for (p in cands) {
    ejected <- integer(0); ok <- TRUE
    while (conflict(m, s, ui, p)) {
      mine <- which(s$act & s$assign == p)
      keep <- vapply(mine, function(x) {
        ux <- m$units[[x]]
        ux$days[length(ux$days)] >= lo && ux$days[1] <= hi && !(x %in% busy) && x != ui
      }, logical(1))
      near <- mine[keep]
      if (!length(near)) { ok <- FALSE; break }
      dist <- vapply(near, function(x) abs(m$units[[x]]$days[1] - u$days[1]), numeric(1))
      x <- near[which.min(dist)]
      place(m, s, x, p, -1L); ejected <- c(ejected, x)
      if (length(ejected) > 2L) { ok <- FALSE; break }
    }
    if (ok && !conflict(m, s, ui, p)) {
      place(m, s, ui, p, 1L)
      allok <- TRUE
      for (x in ejected) {
        best <- Inf; bq <- 0L
        for (q in setdiff(m$elig[[x]], p)) {
          if (!conflict(m, s, x, q)) {
            place(m, s, x, q, 1L); cc <- cost(m, s); place(m, s, x, q, -1L)
            if (cc < best) { best <- cc; bq <- q }
          }
        }
        if (bq > 0L) place(m, s, x, bq, 1L)
        else if (depth > 1L && try_insert(m, s, x, depth - 1L, c(busy, ui))) NULL
        else { allok <- FALSE; break }
      }
      if (allok) return(TRUE)
      for (x in ejected) if (s$assign[x] > 0L) place(m, s, x, s$assign[x], -1L)
      place(m, s, ui, p, -1L)
    }
    for (x in ejected) if (s$assign[x] == 0L && !conflict(m, s, x, p)) place(m, s, x, p, 1L)
  }
  FALSE
}

repair <- function(m, s) {
  for (ui in which(s$act & s$assign == 0L)) if (s$assign[ui] == 0L) try_insert(m, s, ui, 2L)
  invisible(NULL)
}

accept <- function(new, cur, T) new <= cur || runif(1) < exp((cur - new) / T)

anneal <- function(m, s, iters, t0 = 300, t1 = 1) {
  cur <- cost(m, s)
  multi <- which(vapply(m$blocks, function(b) length(b$units) > 1L, logical(1)))
  limited <- which(!is.na(m$max_nights) | !is.na(m$max_wdays) | !is.na(m$max_wk_nights))
  for (it in seq_len(iters)) {
    if (it %% 500 == 1 && any(s$act & s$assign == 0L)) { repair(m, s); cur <- cost(m, s) }
    T <- t0 * (t1 / t0)^(it / iters)
    r <- runif(1)
    act <- which(s$act)
    if (r < 0.45) {                                  # --- reassign one unit
      ui <- act[sample.int(length(act), 1)]
      el <- m$elig[[ui]]
      if (!length(el)) next
      p <- el[sample.int(length(el), 1)]
      old <- s$assign[ui]
      if (p == old) next
      if (old > 0L) place(m, s, ui, old, -1L)
      if (conflict(m, s, ui, p)) { if (old > 0L) place(m, s, ui, old, 1L); next }
      place(m, s, ui, p, 1L); new <- cost(m, s)
      if (accept(new, cur, T)) cur <- new
      else { place(m, s, ui, p, -1L); if (old > 0L) place(m, s, ui, old, 1L) }
    } else if (r < 0.8) {                            # --- swap the people on two units of the same type
      code <- sample(1:3, 1)
      pool <- act[vapply(m$units[act], function(u) u$code == code, logical(1))]
      if (length(pool) < 2) next
      ab <- sample(pool, 2); a <- ab[1]; b <- ab[2]
      pa <- s$assign[a]; pb <- s$assign[b]
      if (pa == pb || pa == 0L || pb == 0L) next
      if (!(m$units[[a]]$ok[pb] && m$units[[b]]$ok[pa])) next
      place(m, s, a, pa, -1L); place(m, s, b, pb, -1L)
      good <- FALSE
      if (!conflict(m, s, a, pb)) {
        place(m, s, a, pb, 1L)
        if (!conflict(m, s, b, pa)) { place(m, s, b, pa, 1L); good <- TRUE } else place(m, s, a, pb, -1L)
      }
      if (good) {
        new <- cost(m, s)
        if (accept(new, cur, T)) { cur <- new; next }
        place(m, s, a, pb, -1L); place(m, s, b, pa, -1L)
      }
      place(m, s, a, pa, 1L); place(m, s, b, pb, 1L)
    } else if (length(multi)) {                      # --- change how a block is split
      bi <- multi[sample.int(length(multi), 1)]
      b <- m$blocks[[bi]]; oo <- s$opt[bi]
      opts <- setdiff(seq_along(b$units), oo)
      no <- opts[sample.int(length(opts), 1)]
      old_units <- b$units[[oo]]; saved <- s$assign[old_units]
      for (k in seq_along(old_units)) if (saved[k] > 0L) { place(m, s, old_units[k], saved[k], -1L) }
      s$act[old_units] <- FALSE; new_units <- b$units[[no]]; s$act[new_units] <- TRUE; s$opt[bi] <- no
      placed <- integer(0); ok <- TRUE
      prev <- saved[saved > 0L]
      for (ui in new_units) {
        cands <- m$elig[[ui]]
        pref <- integer(0)
        if (length(limited) && runif(1) < 0.5) pref <- intersect(limited, cands)
        if (length(prev) && runif(1) < 0.5) { pp <- intersect(prev, cands); if (length(pp)) pref <- pp }
        pool <- if (length(pref)) pref else cands
        if (!length(pool)) { ok <- FALSE; break }
        p <- pool[sample.int(length(pool), 1)]
        if (conflict(m, s, ui, p)) { ok <- FALSE; break }
        place(m, s, ui, p, 1L); placed <- c(placed, ui)
      }
      if (ok) { new <- cost(m, s); if (accept(new, cur, T)) { cur <- new; next } }
      for (ui in placed) place(m, s, ui, s$assign[ui], -1L)
      s$act[new_units] <- FALSE; s$act[old_units] <- TRUE; s$opt[bi] <- oo
      for (k in seq_along(old_units)) if (saved[k] > 0L) place(m, s, old_units[k], saved[k], 1L)
    }
    if (it %% 10000 == 0) cat(sprintf("  iteration %d, cost %.1f\n", it, cur))
  }
  cur
}

solve <- function(m) {
  cfg <- m$cfg; set.seed(cfg$seed)
  best <- NULL; best_cost <- Inf
  for (r in seq_len(cfg$restarts)) {
    cat(sprintf("restart %d of %d\n", r, cfg$restarts))
    s <- new_state(m)
    construct(m, s)
    repair(m, s)
    cat("  first draft cost:", round(cost(m, s), 1), "\n")
    anneal(m, s, cfg$iters)
    cc <- cost(m, s)
    cat("  final cost:", round(cc, 1), "\n")
    if (cc < best_cost) { best <- s; best_cost <- cc }
  }
  best
}

# ------------------------------------------------------------------ 5. outputs and checks
longest_run <- function(x) { r <- rle(x); if (any(r$values)) max(r$lengths[r$values]) else 0L }

make_outputs <- function(m, s) {
  nm <- m$staff$staff_name
  pick <- function(d, code) paste(nm[s$work[, d] == code], collapse = ", ")
  rota <- data.frame(
    date = m$dates, DOTW = DAY_NAMES[m$dow], day_num = seq_len(m$N),
    nights    = vapply(seq_len(m$N), pick, character(1), code = 2L),
    weekends  = vapply(seq_len(m$N), pick, character(1), code = 1L),
    twilights = vapply(seq_len(m$N), pick, character(1), code = 3L),
    zero      = vapply(seq_len(m$N), function(d) paste(nm[s$zero[, d] > 0L], collapse = ", "), character(1)),
    stringsAsFactors = FALSE)
  h <- m$cfg$hours
  hrs <- s$nn * h$nights + s$wd * h$weekends + s$tw * h$twilights
  wk <- as.numeric(rowSums(s$wk > 0L))
  summ <- data.frame(
    staff_name = nm, WTE = m$wte, nights = s$nn, weekend_day_shifts = s$wd, twilights = s$tw,
    weekends_worked = wk, total_hours = hrs, hours_per_WTE = round(hrs / m$wte, 1),
    weekends_per_WTE = round(wk / m$wte, 2), nights_per_WTE = round(s$nn / m$wte, 2),
    longest_night_run = vapply(seq_len(m$S), function(p) longest_run(s$work[p, ] == 2L), numeric(1)),
    longest_weekend_day_run = vapply(seq_len(m$S), function(p) longest_run(s$work[p, ] == 1L), numeric(1)),
    max_nights_in_row = m$max_nights, max_weekend_nights_in_row = m$max_wk_nights, max_weekend_days_in_row = m$max_wdays,
    stringsAsFactors = FALSE)
  list(rota = rota, summary = summ)
}

validate <- function(m, s) {
  problems <- character(0)
  nm <- m$staff$staff_name; tol <- m$cfg$tol
  for (p in seq_len(m$S)) {
    w <- s$work[p, ]
    if (any(m$leave[p, ] & w > 0L)) problems <- c(problems, paste(nm[p], "is working on a leave day"))
    eff_wk <- if (is.na(m$max_wk_nights[p])) m$max_nights[p] else m$max_wk_nights[p]
    rr <- rle(w == 2L); ends <- cumsum(rr$lengths); starts <- ends - rr$lengths + 1L
    for (i in which(rr$values)) {                    # each run of nights is checked against the weekday or weekend limit
      lim <- if (m$dow[starts[i]] <= 4L) m$max_nights[p] else eff_wk
      if (!is.na(lim) && rr$lengths[i] > lim) problems <- c(problems, paste(nm[p], "exceeds max nights in a row, day", starts[i]))
    }
    if (!is.na(m$max_wdays[p]) && longest_run(w == 1L) > m$max_wdays[p]) problems <- c(problems, paste(nm[p], "exceeds max weekend days in a row"))
    for (d in which(w == 2L)) {
      al <- if (m$dow[d] <= 4L) m$wd_allowed[[p]] else m$wk_allowed[[p]]
      if (length(al) && !(m$dow[d] %in% al)) problems <- c(problems, paste(nm[p], "is on nights on a day they cannot do, day", d))
    }
    for (d in which(w == 3L)) {
      r <- max(1, d - tol$twilights):min(m$N, d + tol$twilights)
      if (any(w[r] == 2L)) problems <- c(problems, paste(nm[p], "has a twilight too close to nights, day", d))
    }
  }
  for (d in seq_len(m$N)) {
    need <- if (m$dow[d] >= 6L) c(1L, 2L) else c(2L, 3L)
    for (code in need) {
      n <- sum(s$work[, d] == code)
      if (n != 1L) problems <- c(problems, sprintf("day %d (%s): %d people on %s", d, format(m$dates[d]), n, names(CODE)[code]))
    }
  }
  problems
}

write_outputs <- function(out, ss = SS_ID) {
  rota <- out$rota; rota$date <- as.character(rota$date)
  range_clear(ss, sheet = ROTA_SHEET, range = "A:G")       # leaves any helper columns to the right alone
  range_write(ss, data = rota, sheet = ROTA_SHEET, range = "A1", reformat = FALSE)
  sheet_write(out$summary, ss = ss, sheet = SUMMARY_SHEET)
}

check_output_sheet <- function(ss = SS_ID) {
  # fail in seconds, before the search, if the output tab is missing
  have <- googlesheets4::sheet_names(ss)
  if (WRITE_TO_SHEET && !(ROTA_SHEET %in% have))
    stop("The spreadsheet has no tab called '", ROTA_SHEET, "'. Tabs found: ",
         paste0("'", have, "'", collapse = ", "),
         ". Rename the tab (check spelling and trailing spaces) or change ROTA_SHEET at the top of the script. ",
         "Nothing has been searched yet, so no work is lost.", call. = FALSE)
}

main <- function() {
  check_output_sheet(SS_ID)
  inp <- read_inputs(SS_ID)
  cfg <- build_config(inp)
  m   <- build_model(inp, cfg)
  cat(sprintf("%d staff, %d days, %d units to allocate\n", m$S, m$N, sum(vapply(m$units, function(u) u$opt == 1L, logical(1)))))
  s   <- solve(m)
  out <- make_outputs(m, s)
  print(out$summary, row.names = FALSE)
  print(cost(m, s, parts = TRUE))
  problems <- validate(m, s)
  if (length(problems)) { cat("\nPROBLEMS FOUND - please review before using this rota:\n"); cat(paste0(" - ", problems), sep = "\n") }
  else cat("\nAll hard-rule checks passed.\n")
  result <- list(model = m, state = s, out = out)
  if (WRITE_TO_SHEET) {
    # if the write fails the rota is still returned (res <- main()), so the search is never lost
    tryCatch(write_outputs(out, SS_ID),
             error = function(e) warning("Could not write to the sheet: ", conditionMessage(e),
                                         "\nThe rota is kept in the returned object (res$out$rota).", call. = FALSE))
  }
  invisible(result)
}

if (RUN) res <- main()
