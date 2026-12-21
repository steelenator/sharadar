### Emacs mode spec: -*- mode: R; -*-
### sharadar.R
### Shared helpers for the R port of the sharadar daily update
### (bin/update-sharadar-daily and bin/update-sharadar-extract).  The R
### twin of bin/sharadar_lib.sh, which the bulk, reload and schema scripts
### still use.  Source it (after lib/params.R), don't run it.
###
### Connection details come from ~/.my.cnf, as for the mysql client.
### RMariaDB reads the [client] group (and [rs-dbi]); the bash scripts'
### mysql client reads [client] (and [mysql]).
###
### Logging is robr's logr (logr_info, logr_warn, logr_error) on stdout:
### "YYYY-MM-DD HH:MM:SS LEVEL message", local time.  Raw output (curl,
### mail, mysql client style error reports) is written as is, without a
### time stamp, as the bash scripts do.

## sharadar.root, the root of the checkout, is set by the bin/ entry
## points (and tests) before they source this file.
if (! exists("sharadar.root")) {
    stop("set sharadar.root before sourcing lib/sharadar.R", call. = FALSE)
}

if (! exists("%||%", baseenv())) {
    `%||%` <- function(a, b)
    {
        if (is.null(a)) {
            return(b)
        }
        return(a)
    }
}

### --- settings --------------------------------------------------------------

## env.value("X", "d"): ${X:-d}.  An empty value counts as unset, as in
## bash.  Command line options default to these (see bin/).
env.value <- function(
    name,
    default = "")
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(name),

            is_string(default)
        )
    }

    value <- Sys.getenv(name, unset = "")
    if (! nzchar(value)) {
        value <- default
    }
    return(value)
}

## The value of option KEY in OPT (a docopt list) if it was given, else
## environment variable VAR, else DEFAULT.  The daily runs the extract
## in-process with no options, so its settings come from the environment.
option.value <- function(
    opt, key, var,
    default = "")
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(opt),

            is_string(key),

            is_string(var),

            is_string(default)
        )
    }
    value <- opt[[key]]
    if (is.null(value) || ! nzchar(value)) {
        value <- env.value(name = var, default = default)
    }
    return(as.character(value))
}

## VALUE as a number, checked like bash arithmetic on ${X:-d}.  NAME
## (option and variable) is for the error message.
whole.number <- function(value, name)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(value),

            is_string(name)
        )
    }

    if (! grepl("^-?[0-9]+$", value)) {
        stop(sprintf("%s must be a whole number (got '%s')", name, value), call. = FALSE)
    }
    return(as.numeric(value))
}

### --- run log ---------------------------------------------------------------
###
### The status mail carries this run's output.  The bash script tees into
### $tmpdir/run.log; here stdout, where logr and the raw output go, is
### copied into a text connection with sink(split = TRUE).

run.log.start <- function()
{
    con <- textConnection(NULL, open = "w")
    sink(file = con, split = TRUE)
    return(con)
}

run.log.lines <- function(con)
{
    if (is.null(con)) {
        return(character())
    }
    return(textConnectionValue(con))
}

run.log.stop <- function(con)
{
    if (! is.null(con)) {
        sink()
        close(con)
    }
    return(invisible())
}

## Shorten a log message to at most N characters, with "..." when cut.
short.text <- function(
    x,
    n = 80)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(x),

            is_scalar(n)
        )
    }

    x <- gsub("[\r\n]+", " ", x)
    if (nchar(x) > n) {
        x <- paste0(substr(x, 1, n - 3), "...")
    }
    return(x)
}

## Up to N items separated by spaces, then "..." and the number left out.
cap.list <- function(
    x,
    n = 6)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.character(x),

            is_scalar(n)
        )
    }

    if (length(x) <= n) {
        return(paste(x, collapse = " "))
    }
    return(sprintf("%s ... +%d", paste(x[seq_len(n)], collapse = " "), length(x) - n))
}

### --- tables --------------------------------------------------------------

## The tables named in TABLES, a space- or comma-separated list (all of
## params$default.tables if it is blank).  docopt splits option values at
## spaces, so --tables wants commas.  Logs every unknown name and
## returns NULL if there is one.
selected.tables <- function(tables)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(tables)
        )
    }

    if (nzchar(trimws(tables))) {
        selected <- strsplit(trimws(tables), "[[:space:],]+")[[1]]
    } else {
        selected <- params$default.tables
    }

    is.bad <- FALSE
    for (table in selected) {
        if (! table %in% params$all.tables) {
            logr_error("unknown table '%s' in TABLES (known: %s)",
                       table, paste(params$all.tables, collapse = " "))
            is.bad <- TRUE
        }
    }

    if (is.bad) {
        return(NULL)
    }
    return(selected)
}

### --- API key ---------------------------------------------------------------

## The first line of KEY_FILE that is not blank or a comment, with all
## whitespace removed (as the bash: grep -v comments/blank | head -1 |
## tr -d '[:space:]').  Returns "" if there is none.  Never log the key.
read.api.key <- function(key.file)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(key.file)
        )
    }

    lines <- readLines(key.file, warn = FALSE)
    lines <- lines[! grepl("^[[:space:]]*#", lines) & ! grepl("^[[:space:]]*$", lines)]
    if (length(lines) == 0) {
        return("")
    }
    return(gsub("[[:space:]]", "", lines[1]))
}

### --- SQL files -------------------------------------------------------------

## Text of sql/NAME.sql with every {{VAR}} replaced by vars[["VAR"]].
## Stops if a placeholder is left over.
sql.file <- function(
    name,
    vars = list())
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(name),

            is.list(vars)
        )
    }

    path <- file.path(sharadar.root, "sql", paste0(name, ".sql"))
    lines <- readLines(path, warn = FALSE)
    if (any(grepl("^[[:space:]]*--.*\\{\\{", lines))) {
        ## A placeholder in a comment would be filled too, and a multi-line
        ## value would turn the rest of the comment into SQL.
        stop(sprintf("%s: placeholder in a comment", path), call. = FALSE)
    }
    return(sql.fill(paste(lines, collapse = "\n"), vars, name))
}

sql.fill <- function(
    txt,
    vars = list(),
    what = "sql")
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(txt),

            is.list(vars),

            is_string(what)
        )
    }

    for (k in names(vars)) {
        txt <- gsub(paste0("{{", k, "}}"), as.character(vars[[k]]), txt, fixed = TRUE)
    }
    left <- regmatches(txt, gregexpr("\\{\\{[A-Z_]+\\}\\}", txt))[[1]]
    if (length(left) > 0) {
        stop(sprintf("%s: unfilled placeholder(s) %s", what,
                     paste(unique(left), collapse = " ")),
             call. = FALSE)
    }
    return(txt)
}

## Split a script into statements the way the mysql client does for these
## files: whole-line "--" comments are dropped, a statement ends at a line
## ending in the current delimiter, and "DELIMITER x" lines change it
## (for BEGIN NOT ATOMIC ... END// blocks).
## sql.split.lines() returns a data frame (stmt, line, echo): the
## statement's first line in the script, and the text the way the mysql
## client echoes a failed statement (leading blanks on the first line and
## trailing blanks dropped).
sql.split.lines <- function(txt)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(txt)
        )
    }

    lines <- strsplit(txt, "\n", fixed = TRUE)[[1]]
    delim <- ";"
    stmts <- character(); starts <- integer(); echos <- character()
    cur <- character()
    start <- NA_integer_
    blank <- function(x)
    {
        return(grepl("^[ \t\r]*$", x))
    }
    comment <- function(x)
    {
        return(grepl("^[ \t]*--([ \t]|$)", x) || grepl("^[ \t]*#", x))
    }
    directive <- function(x)
    {
        return(grepl("^[ \t]*DELIMITER[ \t]+", x, ignore.case = TRUE))
    }

    for (i in seq_along(lines)) {
        ln <- lines[i]
        if (is.na(start) && (blank(ln) || comment(ln) || directive(ln))) {
            if (directive(ln)) {
                delim <- sub("^[ \t]*DELIMITER[ \t]+([^ \t]+).*$", "\\1", ln,
                             ignore.case = TRUE)
            }
            next
        }
        if (is.na(start)) {
            start <- i
        }
        trimmed <- sub("[ \t\r]+$", "", ln)
        if (endsWith(trimmed, delim)) {
            cur <- c(cur, substr(trimmed, 1, nchar(trimmed) - nchar(delim)))
            stmt <- trimws(paste(cur, collapse = "\n"))
            if (nzchar(stmt)) {
                echo <- sub("^[ \t]+", "", paste(cur, collapse = "\n"))
                echo <- sub("[ \t\r\n]+$", "", echo)
                stmts <- c(stmts, stmt); starts <- c(starts, start)
                echos <- c(echos, echo)
            }
            cur <- character()
            start <- NA_integer_
        } else {
            cur <- c(cur, ln)
        }
    }
    stmt <- trimws(paste(cur, collapse = "\n"))
    if (nzchar(stmt)) {
        echo <- sub("[ \t\r\n]+$", "", sub("^[ \t]+", "", paste(cur, collapse = "\n")))
        stmts <- c(stmts, stmt); starts <- c(starts, start); echos <- c(echos, echo)
    }
    return(data.frame(stmt = stmts, line = starts, echo = echos,
                      stringsAsFactors = FALSE))
}

sql.split <- function(txt)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(txt)
        )
    }

    return(sql.split.lines(txt)$stmt)
}

## TRUE for statements that return a result set (SELECT/SHOW/ANALYZE that
## do not SELECT ... INTO @var).
sql.returns.rows <- function(stmt)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(stmt)
        )
    }

    first <- toupper(sub("^[[:space:](]*([A-Za-z]+).*$", "\\1", stmt))
    return(first %in% c("SELECT", "SHOW", "ANALYZE", "CHECK", "DESCRIBE", "EXPLAIN") &&
        ! grepl("\\bINTO[[:space:]]+@", stmt, ignore.case = TRUE))
}

## A binary string column (RMariaDB returns a blob: a list of raw vectors) as
## text, the way the mysql client prints it.  MariaDB 10.5 types
## CONCAT('text ', COUNT(*)) as a binary string, so without this such a line
## prints as "<raw>".  NULL elements are NULL values.
blob.as.text <- function(x)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.list(x)
        )
    }

    y <- vapply(x, function(r) {
        if (is.null(r)) {
            return(NA_character_)
        }
        s <- rawToChar(r[r != as.raw(0)])
        Encoding(s) <- "UTF-8"
        return(s)
    }, character(1))
    return(unname(y))
}

## A data frame as mysql -N -B prints it: one tab-separated line per row,
## NULL for NA, dates as YYYY-MM-DD.
rows.as.lines <- function(df)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is.null(df) || is.data.frame(df)
        )
    }

    if (is.null(df) || nrow(df) == 0 || ncol(df) == 0) {
        return(character())
    }
    cols <- lapply(df, function(x) {
        if (inherits(x, "blob") || is.list(x)) {
            x <- blob.as.text(x)
            y <- x
        } else if (inherits(x, "Date")) {
            y <- format(x, "%Y-%m-%d")
        } else if (inherits(x, "POSIXt")) {
            y <- format(x, "%Y-%m-%d %H:%M:%S")
        } else if (is.numeric(x)) {
            y <- ifelse(is.na(x), NA_character_,
                        ifelse(x == round(x) & abs(x) < 1e15,
                               formatC(x, format = "d", big.mark = ""),
                               format(x, digits = 15, trim = TRUE)))
        } else {
            y <- as.character(x)
        }
        y[is.na(x)] <- "NULL"
        return(y)
    })
    return(do.call(paste, c(cols, sep = "\t")))
}

### --- database ----------------------------------------------------------------

## Open a connection to DB, set up like a mysql client session.
## - Time zone: RMariaDB sets the session to +00:00, which would change
##   CURDATE() and NOW() (avoid dates, resolved_at...), so put it back to
##   the server's own zone.  Keep DATETIME values out of R (CAST them to
##   CHAR in SQL): R still reads them as UTC.
## - Transactions: RMariaDB runs with autocommit off and COMMITs after
##   every statement itself unless dbBegin() was called; a plain
##   START TRANSACTION statement would not hold.  sql.session() maps
##   START TRANSACTION / COMMIT / ROLLBACK to dbBegin/dbCommit/dbRollback.
## - sql.mode: the extract's --init-command.
db.open <- function(
    dbname,
    sql.mode = NULL)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(dbname),

            is.null(sql.mode) || is_string(sql.mode)
        )
    }

    ## CLIENT_LOCAL_FILES: allow LOAD DATA LOCAL INFILE (the upsert).
    db <- RMariaDB::dbConnect(drv = RMariaDB::MariaDB(), dbname = dbname,
                              bigint = "numeric",
                              client.flag = RMariaDB::CLIENT_LOCAL_FILES)
    ok <- FALSE
    on.exit(if (! ok) try(DBI::dbDisconnect(db), silent = TRUE))
    DBI::dbExecute(db, "SET time_zone = 'SYSTEM'", immediate = TRUE)
    if (! is.null(sql.mode)) {
        DBI::dbExecute(db, sprintf("SET SESSION sql_mode = '%s'", sql.mode),
                       immediate = TRUE)
    }
    ok <- TRUE
    return(db)
}

## RMariaDB's error text without its "Error executing query: " prefix.
db.error.text <- function(e)
{
    msg <- conditionMessage(e)
    msg <- sub("^Error executing query: ", "", msg)
    msg <- sub("^Failed to (prepare|fetch|execute)[^:]*: ", "", msg)
    return(msg)
}

## Run one statement on DB; returns the result-set lines (possibly none).
db.run.statement <- function(db, stmt)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_database(db),

            is_string(stmt)
        )
    }

    if (sql.returns.rows(stmt)) {
        return(rows.as.lines(DBI::dbGetQuery(db, stmt, immediate = TRUE)))
    }
    DBI::dbExecute(db, stmt, immediate = TRUE)
    return(character())
}

## Like `mysql -N -B DB [--init-command=sql_mode] < SCRIPT 2>&1`: one
## connection, statements in order, stop at the first error.  Returns
## list(ok, out) where out holds the result-set lines and, on error, an
## "ERROR ..." line.  On error an open transaction is rolled back (the
## mysql client gets the same by disconnecting).
## client.errors = TRUE: report errors exactly as the mysql client does,
## with the failed statement echoed between dashed lines and
## "ERROR <errno> (<sqlstate>) at line <n>: <message>" (the upsert, whose
## failure text goes into the log).
sql.session <- function(
    dbname, script,
    sql.mode      = NULL,
    client.errors = FALSE)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(dbname),

            is_string(script),

            is.null(sql.mode) || is_string(sql.mode),

            is_switch(client.errors)
        )
    }

    out <- character()
    db <- tryCatch(db.open(dbname, sql.mode), error = function(e) e)
    if (inherits(db, "error")) {
        return(list(ok = FALSE, out = sprintf("ERROR: %s", db.error.text(db))))
    }
    on.exit(try(DBI::dbDisconnect(db), silent = TRUE))
    in.txn <- FALSE
    parts <- sql.split.lines(script)

    for (k in seq_len(nrow(parts))) {
        stmt <- parts$stmt[k]
        word <- toupper(gsub("[[:space:]]+", " ", stmt))
        res <- tryCatch({
            if (word %in% c("START TRANSACTION", "BEGIN")) {
                DBI::dbBegin(db)
                in.txn <- TRUE
                character()
            } else if (word == "COMMIT") {
                if (in.txn) DBI::dbCommit(db)
                in.txn <- FALSE
                character()
            } else if (word == "ROLLBACK") {
                if (in.txn) DBI::dbRollback(db)
                in.txn <- FALSE
                character()
            } else {
                db.run.statement(db, stmt)
            }
        }, error = function(e) e)
        if (inherits(res, "error")) {
            if (in.txn) {
                try(DBI::dbRollback(db), silent = TRUE)
            }
            err <- if (client.errors) {
                mysql.error.block(db, parts$echo[k], parts$line[k], res)
            } else {
                sprintf("ERROR: %s", db.error.text(res))
            }
            return(list(ok = FALSE, out = c(out, err)))
        }
        out <- c(out, res)
    }
    if (in.txn) {
        ## The mysql client never commits for you: an unterminated
        ## transaction is rolled back at disconnect.
        try(DBI::dbRollback(db), silent = TRUE)
    }
    return(list(ok = TRUE, out = out))
}

## Like $(mysql -N -B DB -e "SQL"): the result as a data frame.  Errors
## propagate; callers decide whether to hide them (2>/dev/null || true).
db.query <- function(dbname, sql)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(dbname),

            is_string(sql)
        )
    }

    stmts <- sql.split(sql)
    if (length(stmts) != 1) {
        stop("db.query wants exactly one statement", call. = FALSE)
    }
    sql <- stmts[1]
    db <- db.open(dbname)
    on.exit(try(DBI::dbDisconnect(db), silent = TRUE))
    return(DBI::dbGetQuery(db, sql, immediate = TRUE))
}

## First column of the first row as a string ("" if no rows, "NULL" for NULL).
db.value <- function(dbname, sql)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_string(dbname),

            is_string(sql)
        )
    }

    lines <- rows.as.lines(db.query(dbname, sql)[, 1, drop = FALSE])
    if (length(lines) == 0) {
        return("")
    }
    return(lines[1])
}

## The error report the mysql client writes for a failed statement:
##   --------------
##   <statement as written, without its delimiter>
##   --------------
##
##   ERROR <errno> (<sqlstate>) at line <line>: <message>
## errno and sqlstate come from GET DIAGNOSTICS, since RMariaDB's error
## message carries only the text.
mysql.error.block <- function(db, echo, line, e)
{
    if (getOption("warn") > 0) {
        stopifnot(
            is_database(db),

            is_string(echo),

            length(line) == 1
        )
    }

    d <- tryCatch({
        DBI::dbExecute(db,
                       paste0("GET DIAGNOSTICS CONDITION 1 ",
                              "@shr_state = RETURNED_SQLSTATE, ",
                              "@shr_errno = MYSQL_ERRNO, @shr_msg = MESSAGE_TEXT"),
                       immediate = TRUE)
        DBI::dbGetQuery(
            db, "SELECT @shr_errno AS errno, @shr_state AS state, @shr_msg AS msg",
                        immediate = TRUE)
    }, error = function(e2) NULL)
    if (is.null(d) || nrow(d) == 0 || is.na(d$errno[1])) {
        head <- "ERROR"
        msg <- db.error.text(e)
    } else {
        head <- sprintf("ERROR %d (%s)", as.integer(d$errno[1]), d$state[1])
        msg <- d$msg[1]
    }
    at <- if (is.na(line)) "" else sprintf(" at line %d", line)
    return(c("--------------", strsplit(echo, "\n", fixed = TRUE)[[1]],
             "--------------", "",
      sprintf("%s%s: %s", head, at, msg)))
}
