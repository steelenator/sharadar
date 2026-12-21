### Emacs mode spec: -*- mode: R; -*-
### daily.R
### Incremental daily update of Sharadar tables, then of the extract table.
### R port of the original bash script (0.1.18); the behaviour, the
### settings (now also command line options), the log messages (now with
### robr logr's prefix) and the status mail are the same.
### See that script's header for the full story; in short:
###
### Tables with lastupdated: pull every row updated since local
###   MAX(lastupdated) minus one day.  stocks and daily are pulled one
###   year-long window of trade dates at a time, newest first, back to the
###   oldest local date (the API answers a lastupdated query only within one
###   year before `to`); tickers in one pass.
### Tables without lastupdated: rows dated in a short lookback window.
### Requests are paginated (limit/skip) until a short page.
### For every split received, the ticker's whole actions, stocks and daily
###   histories are pulled again and upserted, and so are those of tickers
###   quarantined in avoid for an unadjusted split.
### Each table is loaded into a temporary staging table in strict mode, then
###   upserted in one transaction; a warning aborts that table.
### Fails loudly (exit 1 and mail) on any error, on MAX_PAGES full pages,
###   or when MAX(stocks.date) is more than STALE_DAYS old.  Unadjusted-split
###   failures are quarantined into sharadar.avoid by the extract.  Mail goes
###   out on failure, a stale extract, an avoid newly open AVOID_MAX_DAYS
###   (once per stale episode, remembered in AVOID_STALE_STATE), or an
###   unexpected avoid event (recurrence, vanished name, AVOID_SURGE_MAX new
###   quarantines).  Quiet otherwise unless MAIL_ON_SUCCESS=1.
###
### LOAD DATA LOCAL INFILE runs through RMariaDB, as
###   dbExecute("LOAD DATA LOCAL INFILE ..."), on a connection opened with
###   client.flag = CLIENT_LOCAL_FILES.  (readr is only needed for
###   dbWriteTable(load_data_local_infile = TRUE).)  RMariaDB reports 0
###   affected rows for the load, so the staged count comes from COUNT(*)
###   on the staging table, as in the bash SQL.  The upsert's ROW_COUNT()
###   survives to "SET @affected = ROW_COUNT()" only inside a transaction
###   opened with dbBegin(): RMariaDB commits after each statement
###   otherwise, which resets it.  sql.session() maps the script's
###   START TRANSACTION to dbBegin().  A failed statement is reported as
###   the mysql client reports it (sql/daily/upsert.sql is laid out like
###   the bash heredoc, so the "at line N" numbers agree).
###
### Settings: the command line options of bin/update-sharadar-daily, each
### defaulting from the environment variable the bash script reads
### (MYSQL_DB, TABLES, MAIL_TO, ...), so the cron line works unchanged.
### daily.config() turns them into the list `cfg` passed around below.

## The settings, from OPT (docopt's list; see bin/update-sharadar-daily),
## or from the environment for options not given.  Stops on a bad number.
daily.config <- function(
    opt = list())
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(opt)
        )
    }

    home <- Sys.getenv("HOME")
    user <- env.value("USER", "")
    if (! nzchar(user)) {
        user <- system2("id", "-un", stdout = TRUE)
    }

    ## A whole-number setting: option KEY, else environment variable VAR.
    number <- function(key, var, default)
    {
        value <- whole.number(
            value = option.value(opt = opt, key = key, var = var, default = default),
            name  = sprintf("%s (%s)", key, var))
        return(value)
    }

    cfg <- list(
        db                 = option.value(opt, "--db", "MYSQL_DB", "sharadar"),
        tables             = option.value(opt, "--tables", "TABLES", ""),
        lookback           = number("--lookback", "LOOKBACK", "7"),
        holdings.weekday   = option.value(opt, "--holdings-weekday", "HOLDINGS_WEEKDAY",
                                          "6"),
        holdings.lookback  = number("--holdings-lookback", "HOLDINGS_LOOKBACK", "45"),
        holdings.max.pages = number("--holdings-max-pages", "HOLDINGS_MAX_PAGES", "1000"),
        repull.chunk       = min(number("--repull-chunk", "REPULL_CHUNK", "30"),
                                 params$max.repull.chunk),
        key.file           = option.value(opt, "--key-file", "KEY_FILE",
                                          file.path(home, ".sharadar")),
        page.limit         = number("--page-limit", "PAGE_LIMIT", "10000"),
        max.pages          = number("--max-pages", "MAX_PAGES", "500"),
        stale.days         = number("--stale-days", "STALE_DAYS", "4"),
        mail.to            = option.value(opt, "--mail-to", "MAIL_TO", user),
        is.mail.on.success = isTRUE(opt[["--mail-on-success"]]) ||
                             env.value("MAIL_ON_SUCCESS", "0") == "1",
        mail.log.lines     = number("--mail-log-lines", "MAIL_LOG_LINES", "0"),
        mail.cmd           = option.value(opt, "--mail-cmd", "MAIL_CMD", "mail"),
        avoid.max.days     = number("--avoid-max-days", "AVOID_MAX_DAYS", "7"),
        avoid.surge.max    = number("--avoid-surge-max", "AVOID_SURGE_MAX", "5"),
        avoid.stale.state  = option.value(opt, "--avoid-stale-state", "AVOID_STALE_STATE",
                                          file.path(home, "log", "avoid_stale_mailed")),
        is.extract         = ! isTRUE(opt[["--no-extract"]]) &&
                             env.value("RUN_EXTRACT", "1") == "1",
        curl               = option.value(opt, "--curl", "CURL", "curl"))

    return(cfg)
}

## Run state (the bash script's globals).
new.daily.state <- function()
{
    st <- new.env(parent = emptyenv())
    st$errors <- character()
    st$failed.tables <- character()
    st$selected <- character()
    st$split.tickers <- character()
    st$table.stats <- list()          # list(table, fetched, staged, affected)
    st$pull.label <- ""              # table and start date for the one-line table summary
    st$pages <- 0
    st$windows <- NA_integer_
    st$verbose <- TRUE   # FALSE during re-pulls: tally instead of logging every ticker
    st$quiet.n <- 0
    st$quiet.changed <- 0
    st$quiet.affected <- 0
    st$fetched <- 0
    st$staged <- 0
    st$affected <- 0
    st$page.rows <- 0
    st$extract.summary <- NULL
    st$tmpdir <- NULL
    st$run.log <- NULL                # text connection copying stdout (run.log.start)
    st$start <- epoch.secs()
    st$start.stamp <- daily.start.stamp(Sys.time())
    st$avoid <- NULL                  # see assess_avoid
    st$avoid.stale.new <- ""
    st$verdict <- ""
    st$extract.max <- ""
    st$stocks.max <- ""
    st$prev.trading.day <- ""
    st$extract.note <- ""
    return(st)
}

epoch.secs <- function()
{
    return(floor(as.numeric(Sys.time())))
}

## date '+%a %-d %b %Y, %H:%M %Z', e.g. "Wed 9 Dec 2026, 06:15 EST"
daily.start.stamp <- function(t)
{
    if (getOption("warn") > 0) {
        stopifnot(
            inherits(t, "POSIXct")
        )
    }

    return(sprintf("%s %d %s", format(t, "%a"), as.integer(format(t, "%d")),
                   format(t, "%b %Y, %H:%M %Z")))
}

daily.fail <- function(st, msg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is_string(msg)
        )
    }

    st$errors <- c(st$errors, msg)
    return(logr_error("%s", short.text(msg, 80)))
}

is.wanted <- function(st, table)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is_string(table)
        )
    }

    return(table %in% st$selected)
}

### --- pure helpers (tests/test-daily.R) -----------------------------------------

## Lines of a downloaded page, newline-normalized (the API omits the final
## newline).  Byte-for-byte, so \r and odd bytes pass through as in bash.
page.lines <- function(path)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(path)
        )
    }

    sz <- file.size(path)
    if (is.na(sz) || sz == 0) {
        return(character())
    }
    txt <- readChar(path, sz, useBytes = TRUE)
    return(strsplit(txt, "\n", fixed = TRUE)[[1]])
}

## Field COL (1-based) of each comma-separated line, like cut -d, -fCOL
## (a line without a comma is returned whole, as cut does).
csv.field <- function(lines, col)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(lines),

            is_positive_int(col)
        )
    }

    return(vapply(lines, function(ln) {
        if (! grepl(",", ln, fixed = TRUE)) {
            return(ln)
        }
        f <- strsplit(paste0(ln, ",\001"), ",", fixed = TRUE)[[1]]
        f <- f[-length(f)]
        if (col <= length(f)) {
            return(f[col])
        }
        return("")
    }, character(1), USE.NAMES = FALSE))
}

## sort -u in the C locale (cron's), whatever R's locale is.
radix.sort.unique <- function(x)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(x)
        )
    }

    x <- unique(x)
    return(x[order(x, method = "radix")])
}

## One year before D, plus one day: date -d "D -1 year +1 day".
api.window.from <- function(d)
{
    lt <- as.POSIXlt(as.Date(d))
    lt$year <- lt$year - 1
    return(as.Date(format(as.Date(lt))) + 1)
}

## The quarter end on or before D (YYYY-MM-DD string).
quarter.end.on.or.before <- function(d)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_date(d) || is_string(d)
        )
    }

    d <- as.Date(d)
    y <- as.integer(format(d, "%Y"))
    m <- as.integer(format(d, "%m"))
    month.end <- function(y, m)
    {
        nm <- if (m == 12) as.Date(sprintf("%04d-01-01", y + 1)) else
                  as.Date(sprintf("%04d-%02d-01", y, m + 1))
        return(nm - 1)
    }
    qm <- m %/% 3 * 3
    if (qm > 0) {
        qe <- month.end(y, qm)
        if (qe <= d) {
            return(format(qe))
        }
    }
    qm <- (m - 1) %/% 3 * 3
    if (qm == 0) {
        return(sprintf("%d-12-31", y - 1))
    }
    return(format(month.end(y, qm)))
}

## Tickers with a split or adrratiosplit in actions CSV data lines
## (awk -F, '$2 == "split" || $2 == "adrratiosplit" { print $3 }' | sort -u).
tickers.with.splits <- function(data.lines)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(data.lines)
        )
    }

    if (length(data.lines) == 0) {
        return(character())
    }
    act <- csv.field(data.lines, 2)
    split.lines <- data.lines[act %in% c("split", "adrratiosplit")]
    return(radix.sort.unique(csv.field(split.lines, 3)))
}

## "a=1 b=2 " from tickers CSV data lines, as cut -f1 | sort | uniq -c.
ticker.labels <- function(data.lines)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(data.lines)
        )
    }

    lab <- csv.field(data.lines, 1)
    u <- radix.sort.unique(lab)
    return(paste0(vapply(u, function(l) sprintf("%s=%d ", l, sum(lab == l)),
                         character(1)),
                  collapse = ""))
}

unknown.ticker.labels <- function(data.lines)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(data.lines)
        )
    }

    u <- radix.sort.unique(csv.field(data.lines, 1))
    return(u[! u %in% c("SEP", "SF1", "SF2", "SF3B", "SFP", params$table.names)])
}

## Chunks of N tickers, comma joined (xargs -n N | tr ' ' ',').
ticker.chunks <- function(tickers, n)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(tickers),

            is_positive_int(n)
        )
    }

    if (length(tickers) == 0) {
        return(character())
    }
    idx <- ceiling(seq_along(tickers) / n)
    return(unname(vapply(split(tickers, idx), paste, character(1), collapse = ",")))
}

## "a, b" from a vector, first occurrence order
## (awk '!seen[$0]++' | paste -sd, | sed 's/,/, /g').
join.unique <- function(x)
{
    return(paste(unique(x), collapse = ", "))
}

### --- stale-escalation state ----------------------------------------------------

## Stale avoid tickers (", "-separated string) as a sorted unique vector.
stale.ticker.set <- function(stale.tickers)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(stale.tickers)
        )
    }

    x <- trimws(strsplit(stale.tickers, ",", fixed = TRUE)[[1]])
    return(radix.sort.unique(x[nzchar(x)]))
}

## Stale tickers already escalated by a successful mail (the state file).
mailed.stale.set <- function(path)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(path)
        )
    }

    if (! file.exists(path)) {
        return(character())
    }
    x <- readLines(path, warn = FALSE)
    return(radix.sort.unique(x[grepl("[^[:space:]]", x)]))
}

## ", "-joined stale tickers not yet escalated.
newly.stale <- function(current, mailed)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(current),

            is.character(mailed)
        )
    }

    return(paste(current[! current %in% mailed], collapse = ", "))
}

## The state to keep after this run: the current stale set if a status
## mail went out, else only the mailed tickers that are still stale (so a
## failed escalation mail is retried next run).
next.stale.state <- function(current, mailed, mailed.ok)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(current),

            is.character(mailed),

            is_switch(mailed.ok)
        )
    }

    if (mailed.ok) {
        return(current)
    }
    return(current[current %in% mailed])
}

## Rewrite AVOID_STALE_STATE (atomically) if it changes.
save.avoid.stale.state <- function(
    st, cfg,
    mailed.ok = FALSE)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            is_switch(mailed.ok)
        )
    }

    path <- cfg$avoid.stale.state
    current <- stale.ticker.set(st$avoid$stale.tickers %||% "")
    mailed <- mailed.stale.set(path)
    keep <- next.stale.state(current, mailed, mailed.ok)
    if (identical(keep, mailed)) {
        return(invisible())
    }
    dir <- dirname(path)
    ok <- dir.exists(dir) || isTRUE(suppressWarnings(dir.create(dir, recursive = TRUE)))
    tmp <- if (ok) tempfile(".avoid_stale_mailed.", tmpdir = dir) else NA
    if (ok) {
        ok <- tryCatch({
            writeLines(keep, tmp)   # an empty set writes an empty file
            file.rename(tmp, path)
        }, error = function(e) FALSE, warning = function(w) FALSE)
    }
    if (! isTRUE(ok)) {
        if (! is.na(tmp)) {
            unlink(tmp)
        }
        logr_warn("cannot write avoid stale state %s", path)
    }
    return(invisible())
}

find.newly.stale.avoids <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    st$avoid.stale.new <- newly.stale(stale.ticker.set(st$avoid$stale.tickers %||% ""),
                                      mailed.stale.set(cfg$avoid.stale.state))
    return(invisible())
}

### --- downloading ------------------------------------------------------------

## One request into PAGE, newline-terminated.  Writes the header to CSV if
## CSV is empty, else checks it.  Sets st$page.rows.  FALSE on failure.
fetch.page <- function(st, cfg, table, query, page, csv)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            is_string(table),

            is_string(query),

            is_string(page),

            is_string(csv)
        )
    }

    st$page.rows <- 0
    ## The URL holds the API key: never log it.
    url <- sprintf("%s/%s?api_key=%s&format=csv&%s&limit=%d",
                   params$base.url, table, st$api.key, query, cfg$page.limit)
    unlink(page)
    out <- suppressWarnings(system2(cfg$curl,
                                    shQuote(c("-fsS", "--retry", "3",
                                              "--retry-delay", "5",
                                              "-o", page, url)),
                                    stdout = TRUE, stderr = TRUE))
    status <- attr(out, "status") %||% 0L
    writeLines(gsub("api_key=[^&]*&", "", out))
    if (status != 0) {
        daily.fail(st, sprintf("%s: download failed (%s)", table,
                               sub("api_key=[^&]*&", "", query)))
        return(FALSE)
    }
    lines <- page.lines(page)
    if (length(lines) == 0) {
        st$page.lines <- character()
        return(TRUE)
    }
    header <- lines[1]
    if (is.na(file.size(csv)) || file.size(csv) == 0) {
        con <- file(csv, "wb")
        writeLines(header, con, useBytes = TRUE)
        close(con)
    } else if (! identical(header, page.lines.head(csv))) {
        daily.fail(st, sprintf("%s: page has a different header", table))
        return(FALSE)
    }
    st$page.lines <- lines
    st$page.rows <- length(lines) - 1
    return(TRUE)
}

page.lines.head <- function(csv)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(csv)
        )
    }

    con <- file(csv, "rb")
    on.exit(close(con))
    return(readLines(con, n = 1, warn = FALSE))
}

append.lines <- function(csv, lines)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(csv),

            is.character(lines)
        )
    }

    if (length(lines) == 0) {
        return(invisible())
    }
    con <- file(csv, "ab")
    on.exit(close(con))
    return(writeLines(lines, con, useBytes = TRUE))
}

## Every page of TABLE?QUERY (limit/skip) into CSV.  Sets st$fetched.
fetch.pages <- function(st, cfg, table, query, csv, max.pages)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            is_string(table),

            is_string(query),

            is_string(csv),

            is_scalar(max.pages)
        )
    }

    page <- file.path(st$tmpdir, paste0(table, ".page"))
    skip <- 0
    pages <- 0
    total <- 0
    st$fetched <- 0
    file.create(csv)
    repeat {
        if (! fetch.page(st, cfg, table, sprintf("%s&skip=%d", query, skip), page, csv)) {
            return(FALSE)
        }
        pages <- pages + 1
        if (st$page.rows > 0) {
            append.lines(csv, st$page.lines[-1])
        }
        total <- total + st$page.rows
        if (st$page.rows < cfg$page.limit) {
            break
        }
        if (pages >= max.pages) {
            daily.fail(st, sprintf(paste0("%s: page %d of %d was still full (%d rows); ",
                                          "data beyond it was not fetched"),
                             table, pages, max.pages, st$page.rows))
            return(FALSE)
        }
        skip <- skip + cfg$page.limit
    }
    st$pages <- pages
    st$windows <- NA_integer_
    st$fetched <- total
    return(TRUE)
}

## Like fetch_pages for a date-keyed table, in one-year windows of trade
## dates from today back to FLOOR, newest first.  A full page ends the
## request at its oldest date D: rows dated D are dropped and the next
## request asks for to=D.  Fails if one date alone fills a page.
fetch.windowed <- function(st, cfg, table, query, csv, floor, max.pages)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            is_string(table),

            is_string(query),

            is_string(csv),

            is_scalar(max.pages)
        )
    }

    page <- file.path(st$tmpdir, paste0(table, ".page"))
    pages <- 0
    total <- 0
    windows <- 0
    col <- NULL
    st$fetched <- 0
    file.create(csv)
    to <- format(Sys.Date())
    while (! (to < floor)) {
        from <- format(api.window.from(to))
        windows <- windows + 1
        wto <- to
        repeat {
            if (pages >= max.pages) {
                daily.fail(st, sprintf(paste0("%s: %d pages fetched before reaching %s; ",
                                              "data beyond them was not fetched"),
                                 table, max.pages, floor))
                return(FALSE)
            }
            page.query <- sprintf("%s&from=%s&to=%s&sort=date.desc", query, from, wto)
            if (! fetch.page(st, cfg, table, page.query, page, csv)) {
                return(FALSE)
            }
            pages <- pages + 1
            if (st$page.rows < cfg$page.limit) {
                if (st$page.rows > 0) {
                    append.lines(csv, st$page.lines[-1])
                }
                total <- total + st$page.rows
                break
            }

            lines <- st$page.lines
            if (is.null(col)) {
                col <- match("date", strsplit(lines[1], ",", fixed = TRUE)[[1]])
                if (is.na(col)) {
                    daily.fail(st, sprintf("%s: no date column", table))
                    return(FALSE)
                }
            }
            dmax <- csv.field(lines[2], col)
            dmin <- csv.field(lines[length(lines)], col)
            if (dmin == dmax) {
                daily.fail(st, sprintf(paste0("%s: %d rows dated %s fill a whole page; ",
                                              "cannot page by date"),
                                       table, st$page.rows, dmin))
                return(FALSE)
            }
            data <- lines[-1]
            keep <- data[csv.field(data, col) > dmin]
            append.lines(csv, keep)
            total <- total + length(keep)
            wto <- dmin
        }
        to <- format(as.Date(from) - 1)
    }
    st$pages <- pages
    st$windows <- windows
    st$fetched <- total
    return(TRUE)
}

### --- loading ----------------------------------------------------------------

table.columns <- function(cfg, table)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(table)
        )
    }

    return(db.value(cfg$db, sql.file("daily/table_columns", list(TABLE = table))))
}

## CSV header must equal the table's column list.
check.columns <- function(cfg, table, csv)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(table),

            is_string(csv)
        )
    }

    header <- tolower(gsub("\r", "", page.lines.head(csv), fixed = TRUE))
    dbcols <- tryCatch(table.columns(cfg, table), error = function(e) {
        writeLines(sprintf("ERROR: %s", db.error.text(e)))
        return("")
    })
    if (dbcols == "NULL") {
        dbcols <- ""
    }
    dbcols <- tolower(dbcols)
    if (! nzchar(dbcols)) {
        logr_info("  %s: table does not exist in %s", table, cfg$db)
        return(FALSE)
    }
    if (! identical(header, dbcols)) {
        logr_info("  %s: CSV columns do not match table", table)
        logr_info("    csv: %s", short.text(header, 73))
        logr_info("    db:  %s", short.text(dbcols, 73))
        return(FALSE)
    }
    return(TRUE)
}

## Strict load into a temporary copy of TABLE, then one-transaction upsert
## (sql/daily/upsert.sql, through RMariaDB, reporting errors as the mysql
## client does).  Sets st$staged and
## st$affected.
upsert.csv <- function(st, cfg, table, csv)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            is_string(table),

            is_string(csv)
        )
    }

    st$staged <- 0
    ## As in bash, a failed lookup shows its error and the load then fails.
    q <- function(name)
    {
        return(tryCatch(db.value(cfg$db, sql.file(name, list(TABLE = table))),
                        error = function(e) {
                            writeLines(sprintf("ERROR: %s", db.error.text(e)))
                            return("")
                        }))
    }
    clause <- q("daily/load_columns_clause")
    code.sql <- gsub("\n", " ", params$table.code.sql, fixed = TRUE)
    clause <- gsub("@@TABLE_CODE_SQL@@", code.sql,
                   clause, fixed = TRUE)
    updates <- q("daily/upsert_updates")
    script <- sql.file("daily/upsert",
                       list(SQL_MODE = params$sql.mode, TABLE = table,
                            CSV = csv,
                                            CLAUSE = clause, UPDATES = updates))
    res <- sql.session(cfg$db, script, client.errors = TRUE)
    if (! res$ok) {
        daily.fail(st, paste0(sprintf("%s: load failed, table unchanged:\n", table),
                        paste0("      ", res$out, collapse = "\n")))
        return(FALSE)
    }
    last <- strsplit(trimws(res$out[length(res$out)]), "[[:space:]]+")[[1]]
    staged <- last[1]
    affected <- if (length(last) >= 2) last[2] else "0"
    ## ROW_COUNT() for an upsert: 1 per new row, 2 per changed row, 0 per unchanged row.
    st$staged <- as.numeric(staged)
    st$affected <- as.numeric(affected)
    return(TRUE)
}

## update_table TABLE QUERY [MAX_PAGES] [CSV-NAME] [FLOOR]
## With FLOOR, fetches with fetch_windowed (QUERY without from/to/sort).
pull.table <- function(
    st, cfg, table, query,
    max.pages = cfg$max.pages,
    name      = table,
    floor     = "")
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            is_string(table),

            is_string(query),

            is_scalar(max.pages),

            is_string(name),

            is_string(floor)
        )
    }
    csv <- file.path(st$tmpdir, paste0(name, ".csv"))
    ok <- if (nzchar(floor)) {
        fetch.windowed(st, cfg, table, query, csv, floor, max.pages)
    } else {
        fetch.pages(st, cfg, table, query, csv, max.pages)
    }
    if (! ok) {
        st$failed.tables <- c(st$failed.tables, table)
        return(invisible())
    }
    if (! st$verbose) {
        st$quiet.n <- st$quiet.n + 1
    }
    if (st$fetched == 0) {
        if (st$verbose) {
            logr_info("%s: no changes", st$pull.label)
            st$table.stats[[length(st$table.stats) + 1]] <-
                list(table = table, fetched = 0,
                                                                 staged = 0, affected = 0)
        }
        return(invisible())
    }

    if (! check.columns(cfg, table, csv)) {
        daily.fail(st, sprintf("%s: CSV columns do not match table", table))
        st$failed.tables <- c(st$failed.tables, table)
        return(invisible())
    }
    if (! upsert.csv(st, cfg, table, csv)) {
        st$failed.tables <- c(st$failed.tables, table)
        return(invisible())
    }
    if (! st$verbose) {
        if (st$affected != 0) {
            st$quiet.changed <- st$quiet.changed + 1
            st$quiet.affected <- st$quiet.affected + st$affected
        }
    } else {
        st$table.stats[[length(st$table.stats) + 1]] <-
            list(table = table, fetched = st$fetched,
                 staged = st$staged, affected = st$affected)
        windows <- if (is.na(st$windows)) "" else sprintf(", %d windows", st$windows)
        logr_info("%s: %s rows, %d pages%s, upsert %s",
                  st$pull.label, st$fetched, st$pages, windows, st$affected)
    }
    if (st$staged < st$fetched) {
        logr_info("  note: %d rows repeated a key",
                  st$fetched - st$staged)
    }
    if (table == "tickers") {
        data <- page.lines(csv)[-1]
        logr_info("  tickers labels: %s", short.text(trimws(ticker.labels(data)), 64))
        unknown <- unknown.ticker.labels(data)
        if (length(unknown) > 0) {
            daily.fail(st, sprintf(paste0("tickers: unknown table label(s) %s; ",
                                          "extend SHARADAR_TABLE_CODE_SQL"),
                             paste(unknown, collapse = " ")))
        }
    }
    return(invisible())
}

## Re-fetch the full actions history of every ticker with a split in this
## run's actions download.
repull.split.actions <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    csv <- file.path(st$tmpdir, "actions.csv")
    if (is.na(file.size(csv)) || file.size(csv) == 0) {
        return(invisible())
    }
    tickers <- tickers.with.splits(page.lines(csv)[-1])
    st$split.tickers <- tickers
    if (length(tickers) == 0) {
        return(invisible())
    }
    logr_info("  actions re-pull, %d split tickers: %s", length(tickers),
              cap.list(tickers))
    st$verbose <- FALSE
    st$quiet.n <- 0; st$quiet.changed <- 0; st$quiet.affected <- 0
    chunks <- ticker.chunks(tickers, cfg$repull.chunk)
    for (i in seq_along(chunks)) {
        query <- sprintf("ticker=%s&from=%s&to=%s&sort=date.asc", chunks[i],
                         params$from.all,
                         params$to.all)
        pull.table(st, cfg, "actions", query,
                     cfg$max.pages, sprintf("actions_repull_%d", i))
    }
    logr_info("    %d of %d chunks changed, upsert %d",
                    st$quiet.changed, st$quiet.n, st$quiet.affected)
    st$verbose <- TRUE
    return(invisible())
}

## Re-fetch the whole stocks and daily history of every split ticker plus
## any ticker quarantined in avoid for an unadjusted_split, one ticker per
## request.
repull.split.prices <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    ## A failed lookup is shown (not hidden) and the re-pull goes on without it.
    avoid.tickers <- tryCatch(
        db.query(cfg$db, sql.file("daily/split_avoid_tickers"))[[1]],
                              error = function(e) {
                                  writeLines(sprintf("ERROR: %s", db.error.text(e)))
                                  return(character())
                              })
    all <- c(st$split.tickers, as.character(avoid.tickers))
    all <- radix.sort.unique(all[grepl("[^[:space:]]", all)])
    if (length(all) == 0) {
        return(invisible())
    }
    for (table in c("stocks", "daily")) {
        if (! is.wanted(st, table)) {
            next
        }
        logr_info("  %s re-pull, %d split/quarantined tickers", table, length(all))
        st$verbose <- FALSE
        st$quiet.n <- 0; st$quiet.changed <- 0; st$quiet.affected <- 0
        for (t in all) {
            query <- sprintf("ticker=%s&from=%s&to=%s&sort=date.desc", t, params$from.all,
                             params$to.all)
            pull.table(st, cfg, table, query,
                         cfg$max.pages, sprintf("%s_repull_%s", table, t))
        }
        logr_info("    %d of %d tickers changed, upsert %d",
                        st$quiet.changed, st$quiet.n, st$quiet.affected)
        st$verbose <- TRUE
    }
    return(invisible())
}

## A scalar from the database, or the error text (like $(mysql ... 2>&1)).
db.value.or.error <- function(cfg, sql)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(sql)
        )
    }

    return(tryCatch(db.value(cfg$db, sql), error = function(e) db.error.text(e)))
}

is.iso.date <- function(x)
{
    return(grepl("^[0-9]{4}-[0-9]{2}-[0-9]{2}$", x))
}

## Tables with lastupdated: rows updated since local MAX(lastupdated) minus
## one day.  stocks and daily go one year-long window at a time, back to
## the oldest local date.
pull.lastupdated.tables <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    for (table in params$tables.with.lastupdated) {
        if (! is.wanted(st, table)) {
            next
        }
        since <- db.value.or.error(
            cfg,
            sprintf("SELECT DATE_SUB(MAX(lastupdated), INTERVAL 1 DAY) FROM `%s`;",
                    table))
        if (! is.iso.date(since)) {
            daily.fail(st, sprintf(
                "%s: no MAX(lastupdated) (%s); load the bulk file first",
                                   table, since))
            st$failed.tables <- c(st$failed.tables, table)
            next
        }
        st$pull.label <- sprintf("  %s since %s", table, since)
        if (table == "tickers") {
            ## tickers has no trade-date window; from/to would filter lastpricedate.
            pull.table(st, cfg, table,
                       sprintf("lastupdated.gte=%s&sort=permaticker.asc", since))
        } else if (table %in% c("stocks", "daily")) {
            floor <- db.value.or.error(cfg, sprintf("SELECT MIN(date) FROM `%s`;", table))
            if (! is.iso.date(floor)) {
                daily.fail(st, sprintf("%s: no MIN(date) (%s)", table, floor))
                st$failed.tables <- c(st$failed.tables, table)
                next
            }
            pull.table(st, cfg, table, sprintf("lastupdated.gte=%s", since),
                       cfg$max.pages,
                       table,
                       floor)
        } else {
            pull.table(st, cfg, table,
                       sprintf("lastupdated.gte=%s&from=%s&to=%s&sort=date.desc", since,
                               params$from.all, params$to.all))
        }
    }
    return(invisible())
}

## Tables without lastupdated: rows dated in a short lookback window.
pull.lookback.tables <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    for (table in params$tables.without.lastupdated) {
        if (! is.wanted(st, table)) {
            next
        }
        if (startsWith(table, "holdings")) {
            if (cfg$holdings.weekday != "any" &&
                format(Sys.Date(), "%u") != cfg$holdings.weekday) {
                logr_info("  %s: skipped (pulled on weekday %s only)", table,
                          cfg$holdings.weekday)
                next
            }
            from <- quarter.end.on.or.before(Sys.Date() - cfg$holdings.lookback)
            st$pull.label <- sprintf("  %s since %s", table, from)
            pull.table(st, cfg, table,
                       sprintf("from=%s&to=%s&sort=date.asc", from,
                               params$to.all),
                       cfg$holdings.max.pages)
        } else {
            from <- format(Sys.Date() - cfg$lookback)
            st$pull.label <- sprintf("  %s since %s", table, from)
            pull.table(st, cfg, table,
                       sprintf("from=%s&to=%s&sort=date.asc", from,
                               params$to.all))
            if (table == "actions") {
                repull.split.actions(st, cfg)
                repull.split.prices(st, cfg)
            }
        }
    }
    return(invisible())
}

## Stale prices: the API answered but stocks did not move forward.
check.stocks.fresh <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    if (is.wanted(st, "stocks")) {
        age <- db.value.or.error(
            cfg, "SELECT DATEDIFF(CURDATE(), MAX(date)) FROM stocks;")
        if (! grepl("^[0-9]+$", age)) {
            daily.fail(st, sprintf("stocks: could not read MAX(date): %s", age))
        } else if (as.numeric(age) > cfg$stale.days) {
            daily.fail(st, sprintf("stocks: MAX(date) is %s days old (limit %d)", age,
                                   cfg$stale.days))
        } else {
            stocks.max <- tryCatch(db.value(cfg$db, "SELECT MAX(date) FROM stocks;"),
                                   error = function(e) "")
            logr_info("  stocks: MAX(date) %s is %s day(s) old",
                      if (nzchar(stocks.max)) stocks.max else "?", age)
        }
    }
    return(invisible())
}

## Update the extract, unless one of its input tables failed.
update.extract <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    if (cfg$is.extract) {
        blocked <- st$failed.tables[st$failed.tables %in% c("stocks", "daily", "tickers",
                                                            "actions")]
        if (length(blocked) > 0) {
            daily.fail(st, sprintf("extract not updated: input table(s) %s failed",
                                   paste(blocked, collapse = " ")))
        } else {
            env <- new.env()
            extract.cfg <- extract.config(opt = list("--db" = cfg$db),
                                          mode = "incremental")
            extract.cfg$summary.file <- ""
            rc <- run.extract(cfg = extract.cfg, env = env)
            st$extract.summary <- env$summary
            if (rc != 0) {
                daily.fail(st,
                           paste("extract: bin/update-sharadar-extract incremental",
                                 "failed",
                                 "(rolled back)"))
            }
        }
    }
    return(invisible())
}

## ANALYZE the selected tables.
analyze.tables <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    analyze <- character()
    for (t in c(params$tables.with.lastupdated, params$tables.without.lastupdated)) {
        if (is.wanted(st, t)) {
            analyze <- c(analyze, sprintf("`%s`", t))
        }
    }
    analyze.start <- epoch.secs()
    res <- sql.session(cfg$db, sprintf("ANALYZE TABLE %s;",
                                      paste(analyze, collapse = ", ")))
    out <- paste(res$out, collapse = "\n")
    if (! res$ok || grepl("(^|[^[:alnum:]_])error([^[:alnum:]_]|$)", out)) {
        daily.fail(st, sprintf("ANALYZE TABLE failed: %s", out))
    } else {
        logr_info("analyzed tables in %ds", epoch.secs() - analyze.start)
    }
    return(invisible())
}

## Pull every selected table, check that stocks is fresh, update the
## extract and ANALYZE the tables.
pull.tables <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    pull.lastupdated.tables(st, cfg)
    pull.lookback.tables(st, cfg)
    check.stocks.fresh(st, cfg)
    update.extract(st, cfg)
    analyze.tables(st, cfg)
    return(invisible())
}

### --- status mail ------------------------------------------------------------

## weekday ISO-date, e.g. Fri 2026-11-20
fmt.day <- function(d)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.null(d) || is_string(d)
        )
    }

    if (is.null(d) || ! nzchar(d) || d %in% c("?", "NULL")) {
        return("?")
    }
    x <- tryCatch(as.Date(d), error = function(e) NA)
    if (is.na(x)) {
        return(d)
    }
    return(format(x, "%a %Y-%m-%d"))
}

extract.summary.value <- function(st, k)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is_string(k)
        )
    }

    s <- st$extract.summary
    if (is.null(s)) {
        return("")
    }
    hit <- s[startsWith(s, paste0(k, "="))]
    if (length(hit) == 0) {
        return("")
    }
    return(sub("^[^=]*=", "", hit[1]))
}

## Classify avoid rows (all character; "-" for NULL, as the SQL prints).
## active: ticker reason event from age source note; cleared: ticker
## reason event from until; recur: ticker reason event from last_cleared;
## vanish: ticker perm reason from.
avoid.from.rows <- function(active, cleared, recur, vanish, max.days)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.data.frame(active),

            is.data.frame(cleared),

            is.data.frame(recur),

            is.data.frame(vanish),

            is_nonnegative_int(max.days)
        )
    }

    a <- list(active.count = 0, active.tickers = "", new.count = 0, new.auto.count = 0,
              new.auto.tickers = "",
              cleared.count = 0, stale.count = 0, stale.tickers = "", recur.count = 0,
              recur.tickers = "",
              vanish.count = 0, vanish.tickers = "", active.lines = character(),
              cleared.lines = character(),
              stale.lines = character(), recur.lines = character(),
              vanish.lines = character())
    dash <- function(x)
    {
        return(ifelse(x == "-", "", x))
    }
    active.list <- stale.list <- new.auto.list <- character()
    for (i in seq_len(nrow(active))) {
        r <- active[i, ]
        ev <- dash(r[[3]]); note <- dash(r[[7]])
        age <- as.numeric(r[[5]])
        a$active.count <- a$active.count + 1
        active.list <- c(active.list, r[[1]])
        tag <- ""
        if (age == 0) {
            a$new.count <- a$new.count + 1
            tag <- " [new]"
            if (r[[6]] == "auto") {
                a$new.auto.count <- a$new.auto.count + 1
                new.auto.list <- c(new.auto.list, r[[1]])
            }
        }
        line <- sprintf("  - %s (%s, %s, since %s, %sd%s)%s", r[[1]], r[[6]], r[[2]],
                        r[[4]],
                        r[[5]], tag,
                        if (nzchar(note)) paste0(": ", note) else "")
        a$active.lines <- c(a$active.lines, line)
        if (age >= max.days) {
            a$stale.count <- a$stale.count + 1
            stale.list <- c(stale.list, r[[1]])
            a$stale.lines <- c(a$stale.lines, line)
        }
    }
    a$active.tickers <- join.unique(active.list)
    a$stale.tickers <- join.unique(stale.list)
    a$new.auto.tickers <- join.unique(new.auto.list)

    for (i in seq_len(nrow(cleared))) {
        r <- cleared[i, ]
        ev <- dash(r[[3]])
        a$cleared.count <- a$cleared.count + 1
        a$cleared.lines <- c(a$cleared.lines,
                             sprintf("  - %s cleared (%s%s, avoided %s..%s)", r[[1]],
                                     r[[2]],
                                     if (nzchar(ev)) paste0(" ", ev) else "",
                                     r[[4]], r[[5]]))
    }

    recur.list <- character()
    for (i in seq_len(nrow(recur))) {
        r <- recur[i, ]
        ev <- dash(r[[3]])
        a$recur.count <- a$recur.count + 1
        recur.list <- c(recur.list, r[[1]])
        a$recur.lines <- c(a$recur.lines,
                           sprintf("  - %s (%s%s) cleared on %s, quarantined again today",
                                   r[[1]], r[[2]],
                                   if (nzchar(ev)) paste0(" ", ev) else "", r[[5]]))
    }
    a$recur.tickers <- join.unique(recur.list)

    vanish.list <- character()
    for (i in seq_len(nrow(vanish))) {
        r <- vanish[i, ]
        perm <- dash(r[[2]])
        a$vanish.count <- a$vanish.count + 1
        vanish.list <- c(vanish.list, r[[1]])
        a$vanish.lines <- c(a$vanish.lines,
                            sprintf(paste0("  - %s (%s%s) avoided since %s, ",
                                           "no stocks row on the latest date"),
                                    r[[1]], r[[3]],
                                    if (nzchar(perm)) paste0(", permaticker ", perm)
                                    else "",
                                    r[[4]]))
    }
    a$vanish.tickers <- join.unique(vanish.list)
    return(a)
}

## A query's rows as an all-character data frame ("NULL" for NULL); an
## error gives no rows (the bash hid these errors: 2>/dev/null || true).
avoid.rows <- function(cfg, name)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(name)
        )
    }

    df <- tryCatch(db.query(cfg$db, sql.file(name)), error = function(e) NULL)
    if (is.null(df) || nrow(df) == 0) {
        return(data.frame())
    }
    lines <- rows.as.lines(df)
    m <- do.call(rbind, strsplit(lines, "\t", fixed = TRUE))
    return(as.data.frame(m, stringsAsFactors = FALSE))
}

## Query sharadar.avoid once per run for active, new, stale, cleared-today,
## recurring and vanished entries.
assess.avoid <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    if (! is.null(st$avoid)) {
        return(invisible())
    }
    st$avoid <- avoid.from.rows(avoid.rows(cfg, "daily/avoid_active"),
                                avoid.rows(cfg, "daily/avoid_cleared"),
                                avoid.rows(cfg, "daily/avoid_recur"),
                                avoid.rows(cfg, "daily/avoid_vanish"),
                                cfg$avoid.max.days)
    return(invisible())
}

## The routine avoid summary for the run log ("" if there is nothing to say).
avoid.summary.line <- function(a, max.days)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(a),

            is_scalar(max.days)
        )
    }

    if (! (a$active.count > 0 || a$cleared.count > 0 || a$recur.count > 0 ||
           a$vanish.count > 0)) {
        return("")
    }
    extra <- ""
    if (a$stale.count > 0) {
        extra <- sprintf("%s; %d open >= %dd", extra, a$stale.count, max.days)
    }
    if (a$recur.count > 0) extra <- sprintf("%s; %d recurrence(s)", extra, a$recur.count)
    if (a$vanish.count > 0) {
        extra <- sprintf("%s; %d vanished from stocks", extra, a$vanish.count)
    }
    return(short.text(sprintf("  avoid: %d active (%s; %d new), %d cleared today%s",
            a$active.count,
            if (nzchar(a$active.tickers)) {
                tk <- strsplit(a$active.tickers, ", ")[[1]]
                if (length(tk) > 4) {
                    sprintf("%s ... +%d", paste(tk[1:4], collapse = ", "), length(tk) - 4)
                } else {
                    a$active.tickers
                }
            } else {
                "none"
            },
            a$new.count, a$cleared.count, extra)))
}

## TRUE if this successful run should mail an alert (not routine quarantines).
is.avoid.alert <- function(verdict, a, stale.new, surge.max)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(verdict),

            is.list(a),

            is_string(stale.new),

            is_scalar(surge.max)
        )
    }

    return(verdict != "OK" || nzchar(stale.new) || a$recur.count > 0 ||
               a$vanish.count > 0 ||
               a$new.auto.count >= surge.max)
}

## list(verdict, note): downstream jobs can run when extract_daily covers the
## previous trading day; being behind stocks is noted but is not ATTENTION.
extract.verdict <- function(extract.max, stocks.max, prev.day, n.errors)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(extract.max),

            is_string(stocks.max),

            is_string(prev.day),

            is_scalar(n.errors)
        )
    }

    if (! nzchar(extract.max)) {
        return(list(verdict = "ATTENTION",
                    note = "extract_daily is empty or unreadable."))
    }
    if (! nzchar(prev.day)) {
        return(list(verdict = "ATTENTION",
                    note = paste("could not read the previous trading day",
                                 "from calendar.holiday.")))
    }
    if (extract.max < prev.day) {
        return(list(verdict = "ATTENTION",
                    note = sprintf(paste0("extract_daily is through %s; ",
                                          "downstream jobs need the previous trading ",
                                          "day %s."),
                                   fmt.day(extract.max), fmt.day(prev.day))))
    }
    note <- sprintf("extract_daily is current through %s (previous trading day %s)",
                    fmt.day(extract.max), fmt.day(prev.day))
    if (nzchar(stocks.max) && extract.max < stocks.max) {
        note <- sprintf("%s, but behind stocks (%s)", note, fmt.day(stocks.max))
    }
    if (n.errors > 0) {
        note <- paste0(note, ". the incremental extract failed and was rolled back, ",
                       "so extract_daily is unchanged since its last build.")
    } else {
        note <- paste0(note, ".")
    }
    return(list(verdict = "OK", note = note))
}

prev.trading.day <- function(cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg)
        )
    }

    return(tryCatch(db.value(cfg$db, sql.file("daily/prev_trading_day")),
                    error = function(e) ""))
}

assess.extract <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    q <- function(sql)
    {
        return(tryCatch(db.value(cfg$db, sql), error = function(e) ""))
    }
    st$extract.max <- q("SELECT IFNULL(MAX(date),'') FROM extract_daily;")
    st$stocks.max <- q("SELECT IFNULL(MAX(date),'') FROM stocks;")
    st$prev.trading.day <- prev.trading.day(cfg)
    v <- extract.verdict(st$extract.max, st$stocks.max, st$prev.trading.day,
                         length(st$errors))
    st$verdict <- v$verdict
    st$extract.note <- v$note
    return(invisible())
}

late.bars.note <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    max <- st$stocks.max
    if (! nzchar(max)) {
        return(character())
    }
    n <- tryCatch(db.value(cfg$db, sql.file("daily/late_bars_count", list(MAX = max))),
                  error = function(e) "")
    if (! grepl("^[1-9][0-9]*$", n)) {
        return(character())
    }
    if (as.numeric(n) <= 40) {
        list <- tryCatch(
            db.value(cfg$db, sql.file("daily/late_bars_list", list(MAX = max))),
                         error = function(e) "")
        return(sprintf("  late %s bars not in extract: %s name(s): %s", max, n, list))
    }
    return(sprintf("  late %s bars not in extract: %s name(s)", max, n))
}

## Lines for splits dated after extract_daily; rows are "ticker date value".
new.splits.lines <- function(rows, extract.max, stocks.max)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(rows),

            is_string(extract.max),

            is_string(stocks.max)
        )
    }

    rows <- rows[nzchar(rows)]
    if (length(rows) == 0) {
        return(character())
    }
    f <- strsplit(trimws(rows), "[[:space:]]+")
    out <- sprintf("  new splits dated after extract_daily (%s):",
                   fmt.day(if (nzchar(extract.max)) extract.max else "?"))
    out <- c(out, vapply(f, function(x) sprintf("    %s  %s  %s", x[1], x[2], x[3]),
                        character(1)))
    if (nzchar(stocks.max) && any(vapply(f, function(x) x[2] > stocks.max, logical(1)))) {
        out <- c(out,
                 paste("    (no prices on those dates yet;",
                       "they will matter once stocks moves forward)"))
    }
    return(out)
}

new.splits.note <- function(st, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg)
        )
    }

    rows <- tryCatch(rows.as.lines(db.query(cfg$db, sql.file("daily/new_splits"))),
                     error = function(e) character())
    return(new.splits.lines(rows, st$extract.max, st$stocks.max))
}

## The status mail's body (lines).  kind is "failed" or "ok".
mail.body <- function(st, cfg, kind)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            kind %in% c("ok", "failed")
        )
    }

    elapsed <- epoch.secs() - st$start
    assess.extract(st, cfg)
    assess.avoid(st, cfg)
    a <- st$avoid
    b <- c(sprintf("Sharadar daily update \u2014 %s to %s (%ds)", st$start.stamp,
                   format(Sys.time(), "%H:%M %Z"), elapsed),
           sprintf("host: %s", Sys.info()[["nodename"]]),
           "",
           if (st$verdict == "OK") "downstream jobs: ok"
           else "downstream jobs: needs attention",
           st$extract.note,
           "")
    b <- c(b, mail.body.middle(st, cfg, kind, a))
    b <- c(b, "what changed")
    if (length(st$table.stats) == 0) {
        b <- c(b, "  (no table pulls recorded)")
    } else {
        for (r in st$table.stats) {
            b <- c(b, sprintf(paste0("  %-10s %s rows received, upsert row-count %s ",
                                     "(1 per new, 2 per changed)"),
                              paste0(r$table, ":"), format(r$fetched, scientific = FALSE),
                              format(r$affected, scientific = FALSE)))
        }
    }
    if (! is.null(st$extract.summary)) {
        warn <- extract.summary.value(st, "warning_unsnapped")
        wt <- extract.summary.value(st, "warning_tickers")
        if (nzchar(warn) && warn != "0") {
            b <- c(b, sprintf(
                "  warning: %s recent rows with k matching no split (kept raw): %s",
                              warn, wt))
        }
    }
    b <- c(b, new.splits.note(st, cfg), late.bars.note(st, cfg), "")
    b <- c(b, "---- full run log ----", "")
    log <- run.log.lines(st$run.log)
    if (cfg$mail.log.lines == 0) {
        b <- c(b, log)
    } else {
        b <- c(b, utils::tail(log, cfg$mail.log.lines))
    }
    return(b)
}

## The FAILURE / UNEXPECTED / ESCALATION / QUARANTINED sections.
mail.body.middle <- function(st, cfg, kind, a)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            kind %in% c("ok", "failed"),

            is.list(a)
        )
    }

    b <- character()
    if (kind == "failed") {
        b <- c(b, sprintf("failure: %d error(s)", length(st$errors)),
               paste0("  - ", st$errors),
               "")
        sp <- extract.summary.value(st, "split_problems")
        if (nzchar(sp) && sp != "0" && ! is.null(st$extract.summary)) {
            for (s in st$extract.summary[startsWith(st$extract.summary, "split=")]) {
                f <- strsplit(sub("^split=", "", s), "|", fixed = TRUE)[[1]]
                f <- c(f, rep("", 8 - length(f)))
                b <- c(b, sprintf(paste0("  - %s split %s on %s: %s of %s earlier rows ",
                                         "unadjusted (%s in the last 30 days) %s..%s"),
                                  f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8]))
            }
            b <- c(b, "")
        }
        b <- c(b, "what to do",
               if (st$verdict == "OK")
                   paste0("  extract_daily is still current, so downstream jobs can run.",
                          "  ",
                          "see the errors above.")
               else
                   paste0("  extract_daily is not current.  ",
                          "see the errors above before the next downstream run."),
               "")
    }

    if (a$recur.count > 0 || a$vanish.count > 0 ||
        a$new.auto.count >= cfg$avoid.surge.max) {
        b <- c(b, "unexpected")
        if (a$recur.count > 0) {
            b <- c(b, "  previously cleared sharadar.avoid entry/entries recurring:",
                   a$recur.lines)
        }
        if (a$vanish.count > 0) {
            b <- c(b, "  avoided name(s) have no stocks row on the latest date:",
                   a$vanish.lines)
        }
        if (a$new.auto.count >= cfg$avoid.surge.max) {
            b <- c(b, sprintf("  %d new auto quarantines today (threshold %d): %s",
                              a$new.auto.count, cfg$avoid.surge.max,
                              a$new.auto.tickers))
        }
        b <- c(b, "", "what to do",
               paste0("  active sharadar.avoid names are quarantined downstream.  ",
                      "review whether"),
               paste("  Sharadar re-broke a previously cleared split,",
                      "a name was delisted or dropped,"),
               "  or a burst of unadjusted splits needs a closer look.",
               "")
    }
    if (a$stale.count > 0) {
        b <- c(b, sprintf(
            "escalation: %d active sharadar.avoid entry/entries open >= %d days",
                          a$stale.count, cfg$avoid.max.days),
               a$stale.lines, "", "what to do",
               sprintf("  Sharadar has not re-sent clean adjusted history for %s.",
                       a$stale.tickers),
               "  they stay quarantined in sharadar.avoid until resolved.  check whether",
               "  Sharadar needs a support nudge, or if it is a benign rounding quirk,",
               paste("  mark the row source='ignore', until_date=CURDATE(),",
                      "resolved_at=NOW() in"),
               "  sharadar.avoid.",
               "")
    }
    if (a$active.count > 0 || a$cleared.count > 0) {
        b <- c(b, "quarantined (context; active names can be excluded downstream)",
               a$active.lines,
               a$cleared.lines, "")
    }
    return(b)
}

mail.subject <- function(kind, verdict, extract.max, a, stale.new, cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            kind %in% c("ok", "failed"),

            is_string(verdict),

            is_string(extract.max),

            is.list(a),

            is_string(stale.new),

            is.list(cfg)
        )
    }

    em <- if (nzchar(extract.max)) extract.max else "?"
    if (kind != "ok") {
        return(sprintf("Sharadar daily failed \u2014 downstream %s", tolower(verdict)))
    }
    if (verdict != "OK") {
        return(sprintf(
            "Sharadar extract stale \u2014 extract through %s \u2014 downstream %s", em,
                       tolower(verdict)))
    }
    if (a$recur.count > 0 || a$vanish.count > 0 ||
        a$new.auto.count >= cfg$avoid.surge.max) {
        unexp <- character()
        if (a$recur.count > 0) unexp <- c(unexp, paste("recurrence", a$recur.tickers))
        if (a$vanish.count > 0) unexp <- c(unexp, paste("vanished", a$vanish.tickers))
        if (a$new.auto.count >= cfg$avoid.surge.max) {
            unexp <- c(unexp, sprintf("%d new quarantines", a$new.auto.count))
        }
        return(sprintf(paste0("Sharadar avoid unexpected (%s) \u2014 extract through %s ",
                              "\u2014 downstream %s"),
                       paste(unexp, collapse = "; "), em, tolower(verdict)))
    }
    if (nzchar(stale.new)) {
        return(sprintf(paste0("Sharadar avoid escalation (%s >= %dd) \u2014 ",
                              "extract through %s ",
                              "\u2014 downstream %s"),
                       stale.new, cfg$avoid.max.days, em, tolower(verdict)))
    }
    return(sprintf("Sharadar daily ok \u2014 extract through %s \u2014 downstream %s", em,
                   tolower(verdict)))
}

send.status.mail <- function(st, cfg, kind)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.environment(st),

            is.list(cfg),

            kind %in% c("ok", "failed")
        )
    }

    assess.extract(st, cfg)
    assess.avoid(st, cfg)
    find.newly.stale.avoids(st, cfg)
    subject <- mail.subject(kind, st$verdict, st$extract.max, st$avoid,
                            st$avoid.stale.new, cfg)
    body <- mail.body(st, cfg, kind)
    ## The subject has an em dash: hand it to mail through files, so the
    ## command line stays ASCII (cron may run R in the C locale, where
    ## system2 cannot pass UTF-8 arguments).
    f <- tempfile(c("shr-subject-", "shr-to-", "shr-body-"))
    writeLines(enc2utf8(subject), f[1], useBytes = TRUE)
    writeLines(cfg$mail.to, f[2], useBytes = TRUE)
    writeLines(enc2utf8(body), f[3], useBytes = TRUE)
    script <- sprintf('%s -s "$(cat %s)" "$(cat %s)" < %s', cfg$mail.cmd, shQuote(f[1]),
                      shQuote(f[2]), shQuote(f[3]))
    out <- suppressWarnings(system2("/bin/sh", c("-c", shQuote(script)), stdout = TRUE,
                                    stderr = TRUE))
    unlink(f)
    writeLines(out)
    rc <- attr(out, "status") %||% 0L
    if (rc == 0) {
        save.avoid.stale.state(st, cfg, mailed.ok = TRUE)
    } else {
        logr_error("could not send mail to %s", cfg$mail.to)
        save.avoid.stale.state(st, cfg)
    }
    return(invisible())
}

### --- main -------------------------------------------------------------------

## The daily update with settings CFG (see daily.config).  Returns the exit
## status: 0 on success, 1 on failure (after mailing cfg$mail.to).
run.daily <- function(cfg)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(cfg),

            is_string(cfg$db),

            is_string(cfg$mail.to),

            is_switch(cfg$is.extract),

            is_switch(cfg$is.mail.on.success)
        )
    }

    invisible(Sys.setlocale("LC_TIME", "C"))
    invisible(Sys.setlocale("LC_COLLATE", "C"))
    st <- new.daily.state()

    selected <- selected.tables(cfg$tables)
    if (is.null(selected)) {
        daily.fail(st, sprintf("bad TABLES: %s", cfg$tables))
    } else {
        st$selected <- selected
    }

    ## --- load API key ---
    if (! file_test("-f", cfg$key.file)) {
        daily.fail(st, sprintf("%s not found", cfg$key.file))
    } else {
        st$api.key <- read.api.key(cfg$key.file)
        if (! nzchar(st$api.key)) {
            daily.fail(st, sprintf("no API key found in %s", cfg$key.file))
        }
    }

    st$tmpdir <- tempfile("sharadar-daily-")
    dir.create(st$tmpdir, mode = "0700")
    ## Keep a copy of this run's output so the status mail can include it.
    st$run.log <- run.log.start()
    on.exit({
        run.log.stop(st$run.log)
        unlink(st$tmpdir, recursive = TRUE)
    })
    st$start <- epoch.secs()
    st$start.stamp <- daily.start.stamp(Sys.time())

    if (length(st$errors) == 0) {
        tryCatch(
            expr  = pull.tables(st, cfg),
            error = function(e) {
                return(daily.fail(st, sprintf("unexpected R error: %s",
                                              conditionMessage(e))))
            })
    }

    if (length(st$errors) > 0) {
        send.status.mail(st, cfg, "failed")
        logr_info("failed in %ds\n", epoch.secs() - st$start)
        return(1L)
    }

    logr_info("done in %ds", epoch.secs() - st$start)
    assess.extract(st, cfg)
    assess.avoid(st, cfg)
    line <- avoid.summary.line(st$avoid, cfg$avoid.max.days)
    if (nzchar(line)) {
        logr_info(line)
    }
    find.newly.stale.avoids(st, cfg)

    if (cfg$is.mail.on.success ||
        is.avoid.alert(st$verdict, st$avoid, st$avoid.stale.new, cfg$avoid.surge.max)) {
        send.status.mail(st, cfg, "ok")
    } else {
        save.avoid.stale.state(st, cfg)
    }
    return(0L)
}
