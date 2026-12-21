### Emacs mode spec: -*- mode: R; -*-
### extract.R
### Maintains sharadar.extract_daily (R port of the original bash script;
### the SQL is in sql/extract/).  One row per security (permaticker) and
### trading date, with split-adjusted and as-traded prices, the split
### factor k, dividends on their ex-dates, daily valuation fields, universe
### fields and delisting flags.  See schemas/derived/extract_daily.sql.
###
### Modes:
###   full         Build extract_daily_new from scratch, check it, then swap it
###                in with one atomic RENAME (the old table stays in place
###                until then).
###   incremental  (default) Rebuild only what changed since the last run:
###                - every (permaticker, date) whose stocks or daily row has a
###                  newer lastupdated, or that has a dividend in actions dated
###                  in the last LOOKBACK days;
###                - all rows of a permaticker whose ticker mapping or tickers
###                  fields changed, or that has a split, ticker change or
###                  delisting action dated in the last LOOKBACK days, or that
###                  is quarantined (auto) in sharadar.avoid.
###                Runs in one transaction; a failed check rolls it back.
###   check        Only run the checks against extract_daily.
###
### Checks, quarantine into sharadar.avoid and auto-clear: see
### sql/extract/checks.sql and sql/extract/sync_avoid.sql.  The behaviour
### is the same as the original bash script (0.1.18).
###
### Settings: the command line options of bin/update-sharadar-extract,
### each defaulting from the environment variable the bash script reads
### (MYSQL_DB, K_TOL, CHECK_DAYS, ...).  When the daily runs the extract
### (in-process), they come from the environment.

## The numeric settings: cfg field, option, environment variable, default.
extract.knobs <- data.frame(
    field   = c("k.tol", "check.days", "lookback", "unmapped.max.pct",
                "split.unsnapped.max.pct",
                "split.quarantine.max", "chunk.tickers"),
    option  = c("--k-tol", "--check-days", "--lookback", "--unmapped-max-pct",
                "--split-unsnapped-max-pct",
                "--split-quarantine-max", "--chunk-tickers"),
    var     = c("K_TOL", "CHECK_DAYS", "LOOKBACK", "UNMAPPED_MAX_PCT",
                "SPLIT_UNSNAPPED_MAX_PCT",
                "SPLIT_QUARANTINE_MAX", "CHUNK_TICKERS"),
    default = c("0.02", "30", "10", "1", "5", "20", "1000"),
    stringsAsFactors = FALSE)

## The settings for MODE, from OPT (docopt's list; see
## bin/update-sharadar-extract), or from the environment for options not
## given.  Numbers stay strings (they go into SQL); see extract.bad.knob.
extract.config <- function(
    opt  = list(),
    mode = "incremental")
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(opt),

            is_string(mode)
        )
    }

    cfg <- list(
        mode               = mode,
        db                 = option.value(opt, "--db", "MYSQL_DB", "sharadar"),
        split.check.ignore = option.value(opt = opt, key = "--split-check-ignore",
                                          var = "SPLIT_CHECK_IGNORE",
                                          default = ""),
        summary.file       = option.value(opt, "--summary", "EXTRACT_SUMMARY", ""),
        schema             = file.path(sharadar.root, "schemas", "derived",
                                       "extract_daily.sql"),
        avoid.schema       = file.path(sharadar.root, "schemas", "derived", "avoid.sql"))

    for (i in seq_len(nrow(extract.knobs))) {
        cfg[[extract.knobs$field[i]]] <- option.value(
            opt     = opt,
            key     = extract.knobs$option[i],
            var     = extract.knobs$var[i],
            default = extract.knobs$default[i])
    }

    return(cfg)
}

## NULL if the numeric settings are fine, else "--option (VARIABLE)" for
## the first bad one.
extract.bad.knob <- function(cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg)
        )
    }

    for (i in seq_len(nrow(extract.knobs))) {
        if (! grepl("^[0-9]+(\\.[0-9]+)?$", cfg[[extract.knobs$field[i]]])) {
            return(sprintf("%s (%s)", extract.knobs$option[i], extract.knobs$var[i]))
        }
    }
    return(NULL)
}

### --- SQL pieces ------------------------------------------------------------

## SPLIT_CHECK_IGNORE as a quoted SQL list ('A:2026-01-02','B:...'), or "".
ignore.list.sql <- function(ignore)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(ignore)
        )
    }

    words <- strsplit(trimws(ignore), "[[:space:],]+")[[1]]
    words <- words[nzchar(words)]
    if (length(words) == 0) {
        return("")
    }
    return(paste0("'", words, "'", collapse = ","))
}

## k: the split ratios when they agree with closeunadj/close, else the raw ratio.
k.sql <- function(k.tol)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(k.tol)
        )
    }

    ksplit <- "COALESCE(sp.k, 1)"
    kraw <- "(s.closeunadj / NULLIF(s.close, 0))"
    snapped <- sprintf("(%s IS NULL OR ABS(%s / %s - 1) <= %s)", kraw, kraw, ksplit,
                       k.tol)
    return(list(K = sprintf("IF(%s, %s, %s)", snapped, ksplit, kraw), SNAPPED = snapped))
}

select.rows.sql <- function(
    cfg, from, where,
    extra = "")
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(from),

            is_string(where),

            is_string(extra)
        )
    }

    k <- k.sql(cfg$k.tol)
    return(sql.file("extract/select_rows", list(
        K = k$K, SNAPPED = k$SNAPPED,
        LASTDAY = "(m.isdelisted = 'Y' AND s.date = m.lastpricedate)",
        DELIST_ACTIONS = params$delist.actions,
        EXTRA = extra, FROM = from, WHERE = where)))
}

## A (date, permaticker) collision keeps the newest stocks row, then the
## row under the current ticker.  lastupdated is assigned last because the
## condition reads its old value.
on.dup.sql <- function(table)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(table)
        )
    }

    t <- sprintf("`%s`", table)
    win <- sprintf(paste0("(VALUES(`lastupdated`) > %s.`lastupdated` OR ",
                          "(VALUES(`lastupdated`) <=> ",
                          "%s.`lastupdated` AND VALUES(`ticker`) = ",
                          "VALUES(`curticker`)))"),
                   t, t)
    sets <- sprintf("%s.`%s` = IF(%s, VALUES(`%s`), %s.`%s`)",
                    t, params$on.dup.cols, win, params$on.dup.cols, t, params$on.dup.cols)
    sets <- c(sets, sprintf(paste0("%s.`lastupdated` = IF(%s, VALUES(`lastupdated`), ",
                                   "%s.`lastupdated`)"),
                            t, win, t))
    return(paste0("ON DUPLICATE KEY UPDATE ", paste(sets, collapse = ", ")))
}

checks.sql <- function(cfg, table)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(table)
        )
    }

    ignore <- ""
    il <- ignore.list.sql(cfg$split.check.ignore)
    if (nzchar(il)) {
        ignore <- sprintf(paste0("AND CONCAT(e.ticker, ':', sd.date) NOT IN (%s) AND ",
                                 "CONCAT(e.curticker, ':', sd.date) NOT IN (%s)"),
                          il, il)
    }
    return(sql.file("extract/checks", list(
        TABLE = table, IGNORE = ignore, CHECK_DAYS = cfg$check.days,
        SPLIT_UNSNAPPED_MAX_PCT = cfg$split.unsnapped.max.pct,
        SPLIT_QUARANTINE_MAX = cfg$split.quarantine.max,
        UNMAPPED_MAX_PCT = cfg$unmapped.max.pct)))
}

sync.avoid.sql <- function(cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg)
        )
    }

    ignore.avoid <- ""
    il <- ignore.list.sql(cfg$split.check.ignore)
    if (nzchar(il)) {
        ignore.avoid <- sprintf("AND CONCAT(a.ticker, ':', a.event_date) NOT IN (%s)", il)
    }
    return(sql.file("extract/sync_avoid", list(IGNORE_AVOID = ignore.avoid)))
}

### --- summary for update-sharadar-daily ------------------------------------------

## The machine-readable check summary of the extract SQL output, as
## "key=value" lines (the bash EXTRACT_SUMMARY file format).
extract.summary.lines <- function(out, status)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(out)
        )
    }

    res <- sprintf("status=%s", status)
    for (line in out) {
        if (grepl("check map overlaps:", line, fixed = TRUE)) {
            res <- c(res, paste0("overlaps=", sub("^.*: ", "", line)))
        } else if (grepl("check splits without re-sent history:", line, fixed = TRUE)) {
            res <- c(res, paste0("split_problems=", sub("^.*: ", "", line)))
        } else if (grepl(paste0("check coverage on ([0-9-]+): ([0-9]+) stocks rows, ",
                                "([0-9]+) extract rows, ([0-9]+) without"),
                         line)) {
            m <- regmatches(line,
                            regexec(paste0("check coverage on ([0-9-]+): ([0-9]+) ",
                                           "stocks rows, ",
                                           "([0-9]+) extract rows, ([0-9]+) without"),
                                    line))[[1]]
            res <- c(res, paste0("maxdate=", m[2]), paste0("coverage_stocks=", m[3]),
                     paste0("coverage_extract=", m[4]),
                     paste0("coverage_unmapped=", m[5]))
        } else if (grepl("shortfall: ([0-9]+) mapped", line)) {
            m <- regmatches(line, regexec("shortfall: ([0-9]+) mapped", line))[[1]]
            res <- c(res, paste0("coverage_shortfall=", m[2]))
        } else if (grepl(params$split.line.re, line)) {
            m <- regmatches(line, regexec(params$split.line.re, line))[[1]]
            res <- c(res, paste0("split=", paste(m[2:9], collapse = "|")))
        } else if (grepl("warning: ([0-9]+) rows.*\\(kept raw\\): (.*)", line)) {
            m <- regmatches(line,
                            regexec("warning: ([0-9]+) rows.*\\(kept raw\\): (.*)",
                                    line))[[1]]
            res <- c(res, paste0("warning_unsnapped=", m[2]),
                     paste0("warning_tickers=", m[3]))
        } else if (grepl("rebuilding", line, fixed = TRUE)) {
            res <- c(res, paste0("rebuild=", sub("^.*?rebuilding ", "", line,
                                                perl = TRUE)))
        }
    }
    return(res)
}


### --- run ------------------------------------------------------------------------

## A displayed SQL output line, at most 80 characters with its two-space
## indent: drop the trailing " +N more", list at most 6 tickers after a
## "... (kept raw): " or "unmapped: ", and cut anything still too long.
display.line <- function(line)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(line)
        )
    }

    line <- sub(" [+][0-9]+ more$", "", line)
    line <- sub(" rows in the last ([0-9]+) days with k matching no split [(]kept raw[)]",
                " rows in \\1d match no split", line)
    line <- sub(" earlier rows unadjusted [(]([0-9]+) in the last 30 days[)] ",
                " unadj (\\1 recent) ", line)
    line <- sub(" split (.+) on ([0-9-]+): ([0-9]+) of ([0-9]+) unadj ",
                " split \\2: \\3/\\4 unadj ", line)
    m <- regexpr("([(]kept raw[)]: |match no split: |  unmapped: )", line)
    if (m > 0) {
        head <- substr(line, 1, m + attr(m, "match.length") - 1)
        items <- strsplit(trimws(substr(line, m + attr(m, "match.length"), nchar(line))),
                          "[[:space:]]+")[[1]]
        if (length(items) > 0 && nzchar(items[1])) {
            line <- paste0(head, cap.list(items))
        }
    }
    return(short.text(line, 78))
}

## Print the SQL output (indented, as the bash did with sed 's/^/  /'),
## shortened for the log; the summary is built from the full output.
## record the summary, and return rc.
extract.finish <- function(cfg, res, rc, env)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is.list(res),

            is_scalar(rc),

            is.environment(env)
        )
    }

    if (length(res$out) > 0) {
        writeLines(paste0("  ", vapply(res$out, display.line, "")))
    }
    lines <- extract.summary.lines(res$out, if (rc == 0) "ok" else "failed")
    env$summary <- lines
    if (nzchar(cfg$summary.file)) {
        writeLines(lines, cfg$summary.file)
    }
    return(rc)
}

## Run a schema file (CREATE TABLE IF NOT EXISTS ...); stop on error.
run.schema <- function(cfg, path)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(path)
        )
    }

    txt <- paste(readLines(path, warn = FALSE), collapse = "\n")
    res <- sql.session(cfg$db, txt, params$sql.mode)
    if (! res$ok) {
        writeLines(res$out)
        stop(sprintf("%s failed", basename(path)), call. = FALSE)
    }
    return(invisible())
}

## Run SQL in its own session; stop (like set -e) on error.
run.sql <- function(cfg, sql)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(sql)
        )
    }

    res <- sql.session(cfg$db, sql, params$sql.mode)
    if (! res$ok) {
        writeLines(res$out)
        stop("SQL failed", call. = FALSE)
    }
    return(res$out)
}

## The extract with settings CFG (see extract.config).  Returns the exit
## status: 0 on success, 1 on failure, 2 on bad usage (mode or setting).
## ENV, if given, receives $summary, the check summary lines, for the
## daily mail.  cfg$summary.file, if not "", gets them too.
run.extract <- function(
    cfg,
    env = new.env())
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(cfg$mode),

            is.environment(env)
        )
    }

    if (! cfg$mode %in% c("full", "incremental", "check")) {
        writeLines("usage: update-sharadar-extract [options] [full|incremental|check]")
        return(2L)
    }
    bad <- extract.bad.knob(cfg)
    if (! is.null(bad)) {
        logr_error("%s must be a number", bad)
        return(2L)
    }
    env$summary <- NULL
    status <- tryCatch(
        expr  = extract.run.mode(cfg, env),
        error = function(e) {
            logr_error("%s", conditionMessage(e))
            return(1L)
        })
    return(status)
}

extract.run.mode <- function(cfg, env)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is.environment(env)
        )
    }

    ## Make sure the derived tables exist.
    run.schema(cfg, cfg$schema)
    run.schema(cfg, cfg$avoid.schema)

    start <- Sys.time()
    fail.if.bad <- sql.file("extract/fail_if_bad")
    state <- sql.file("extract/state", list(MODE = cfg$mode))

    if (cfg$mode == "check") {
        res <- sql.session(cfg$db, sql.file("extract/check", list(
            PREPARE = sql.file("extract/prepare"),
            CHECKS = checks.sql(cfg, "extract_daily"),
            FAIL_IF_BAD = fail.if.bad)), params$sql.mode)
        return(extract.finish(cfg, res, if (res$ok) 0L else 1L, env))
    }

    if (cfg$mode == "full") {
        rc <- extract.full(cfg, env, fail.if.bad, state)
        if (rc != 0) {
            return(rc)
        }
    } else {
        have <- run.sql(cfg,
                        paste("SELECT COUNT(*) FROM extract_state",
                              "WHERE name = 'stocks_lastupdated';"))
        if (! identical(have, "1")) {
            logr_error(paste0("no previous extract run recorded; ",
                              "run 'update-sharadar-extract full' first"))
            return(1L)
        }
        sql <- sql.file("extract/incremental", list(
            WATERMARKS = sql.file("extract/watermarks"),
            PREPARE = sql.file("extract/prepare"),
            LOOKBACK = cfg$lookback,
            REBUILD_ACTIONS = params$rebuild.actions,
            COLS = params$extract.cols,
            SELECT_DIRTYPERM = select.rows.sql(cfg, "FROM extract_dirtyperm p
JOIN extract_tickermap_new m ON m.permaticker = p.permaticker
JOIN stocks s ON s.ticker = m.ticker AND s.date BETWEEN m.d0 AND m.d1", ""),
            SELECT_DIRTY = select.rows.sql(cfg, "FROM extract_dirty k
JOIN extract_tickermap_new m
  ON m.permaticker = k.permaticker AND k.date BETWEEN m.d0 AND m.d1
JOIN stocks s ON s.ticker = m.ticker AND s.date = k.date", ""),
            ON_DUP = on.dup.sql("extract_daily"),
            CHECKS = checks.sql(cfg, "extract_daily"),
            FAIL_IF_BAD = fail.if.bad,
            SYNC_AVOID = sync.avoid.sql(cfg),
            STATE = state))
        res <- sql.session(cfg$db, sql, params$sql.mode)
        if (! res$ok) {
            extract.finish(cfg, res, 1L, env)
            logr_error("incremental update failed and was rolled back; %s",
                       "extract_daily unchanged")
            return(1L)
        }
        extract.finish(cfg, res, 0L, env)
    }

    logr_info("done in %ds", as.integer(difftime(Sys.time(), start, units = "secs")))
    return(0L)
}

## The CREATE TABLE statements for full mode, from the schema file (so a
## schema change is picked up by the next full rebuild): list(ddl, stage,
## addkeys).  Mirrors the perl/sed in the bash script.
full.ddl <- function(schema.text)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(schema.text)
        )
    }

    ddl.re <- "(?s)CREATE TABLE IF NOT EXISTS `extract_daily` \\(.*?\\) ENGINE=[^;]*;"
    m <- regmatches(schema.text, regexpr(ddl.re, schema.text, perl = TRUE))
    if (length(m) == 0) {
        return(NULL)
    }
    ddl <- sub("CREATE TABLE IF NOT EXISTS `extract_daily`",
               "CREATE TABLE `extract_daily_new`",
               m, fixed = TRUE)
    lines <- strsplit(ddl, "\n", fixed = TRUE)[[1]]
    key.re <- "^[[:space:]]*(KEY .*\\)),?[[:space:]]*$"
    addkeys <- paste(sub(key.re, "ADD \\1", grep(key.re, lines, value = TRUE)),
                     collapse = ",")
    ddl <- paste(grep("^[[:space:]]*KEY ", lines, value = TRUE, invert = TRUE),
                 collapse = "\n")
    ddl <- sub(",(\\s*\n\\))", "\\1", ddl, perl = TRUE)
    stage <- sub("CREATE TABLE `extract_daily_new`",
                 "CREATE TABLE `extract_daily_stage`", ddl,
                 fixed = TRUE)
    stage <- sub("PRIMARY KEY (`date`, `permaticker`)",
                 paste0("`yr` SMALLINT NOT NULL,\n  PRIMARY KEY (`yr`, `ticker`, ",
                        "`date`, `permaticker`)"),
                 stage, fixed = TRUE)
    return(list(ddl = ddl, stage = stage, addkeys = addkeys))
}

extract.full <- function(cfg, env, fail.if.bad, state)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is.environment(env),

            is_string(fail.if.bad),

            is_string(state)
        )
    }

    logr_info("full rebuild of extract_daily into extract_daily_new")
    ## Three passes along indexes; see the bash script for why.
    d <- full.ddl(paste(readLines(cfg$schema, warn = FALSE), collapse = "\n"))
    if (is.null(d)) {
        logr_error("could not find extract_daily in %s", cfg$schema)
        return(1L)
    }
    if (! grepl("`yr`", d$stage, fixed = TRUE)) {
        logr_error("unexpected primary key in %s", cfg$schema)
        return(1L)
    }
    ## Watermarks as of the start: rows updated during the build are picked
    ## up by the next incremental run.
    wm <- run.sql(cfg, paste(sql.file("extract/watermarks"),
                             "SELECT @new_stocks_lu, @new_daily_lu, @new_actions_date;",
                             sep = "\n"))
    wm <- strsplit(wm[1], "\t", fixed = TRUE)[[1]]
    run.sql(cfg, paste("DROP TABLE IF EXISTS extract_daily_new, extract_daily_stage;",
                       d$ddl, d$stage, sql.file("extract/prepare"), sep = "\n"))
    ## Pass 1: chunks of tickers.
    bounds <- run.sql(cfg, sprintf("
    SELECT ticker FROM (
      SELECT ticker, ROW_NUMBER() OVER (ORDER BY ticker) AS rn
      FROM (SELECT DISTINCT ticker FROM extract_tickermap_new) t) x
    WHERE MOD(rn - 1, %s) = 0 ORDER BY ticker;", cfg$chunk.tickers))
    n <- length(bounds)
    for (i in seq_len(n)) {
        lo <- bounds[i]
        cond <- if (i < n) {
            sprintf("m.ticker >= '%s' AND m.ticker < '%s'", lo, bounds[i + 1])
        } else {
            sprintf("m.ticker >= '%s'", lo)
        }
        from <- paste("FROM extract_tickermap_new m JOIN stocks s",
                      "ON s.ticker = m.ticker AND s.date BETWEEN m.d0 AND m.d1")
        run.sql(cfg, paste0(sprintf("INSERT INTO extract_daily_stage (%s, `yr`)\n",
                                    params$extract.cols),
                            select.rows.sql(cfg, from,
                                            paste("WHERE", cond), ", YEAR(s.date)"), ";"))
    }

    ## Pass 2: one year at a time, in primary key order.
    yy <- strsplit(run.sql(cfg, "SELECT MIN(yr), MAX(yr) FROM extract_daily_stage;")[1],
                   "\t",
                   fixed = TRUE)[[1]]
    if (yy[1] != "NULL") {
        for (y in seq(as.integer(yy[1]), as.integer(yy[2]))) {
            run.sql(cfg, sprintf("SET SESSION max_length_for_sort_data = 8192,
SESSION sort_buffer_size = 64 * 1024 * 1024;
INSERT INTO extract_daily_new (%s)
SELECT %s FROM extract_daily_stage WHERE yr = %d
ORDER BY `date`, `permaticker`, `ticker`
%s;", params$extract.cols, params$extract.cols, y, on.dup.sql("extract_daily_new")))
        }
    }
    run.sql(cfg, "DROP TABLE extract_daily_stage;")
    ## Pass 3: secondary indexes.
    if (nzchar(d$addkeys)) {
        run.sql(cfg, sprintf("ALTER TABLE extract_daily_new %s;", d$addkeys))
    }

    res <- sql.session(cfg$db, sql.file("extract/full_swap", list(
        WM_STOCKS = wm[1], WM_DAILY = wm[2], WM_ACTIONS = wm[3],
        CHECKS = checks.sql(cfg, "extract_daily_new"),
        FAIL_IF_BAD = fail.if.bad,
        SYNC_AVOID = sync.avoid.sql(cfg),
        STATE = state)), params$sql.mode)
    if (! res$ok) {
        extract.finish(cfg, res, 1L, env)
        logr_error("checks failed; extract_daily_new kept, extract_daily unchanged")
        return(1L)
    }
    extract.finish(cfg, res, 0L, env)
    return(0L)
}
